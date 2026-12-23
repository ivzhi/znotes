//! The background thread: waits for a pause in typing, parses, and calls back after a delay.
//!
//! It knows nothing about the host: results go through `Sink`, which returns `false` when the plugin is gone. The
//! thread ends then, on `Worker::drop`, and after a while without work: after a panic of the plugin nobody drops the
//! worker, and an idle thread would never learn that. New work starts a new thread.

use crate::html::{render, Section};
use std::collections::{HashMap, VecDeque};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

/// A pause in typing after which the preview is updated, and the longest wait while typing goes on.
const PAUSE: Duration = Duration::from_millis(80);
const LONGEST_WAIT: Duration = Duration::from_millis(500);
const IDLE: Duration = Duration::from_secs(10);
/// Only reserved, not used up front. Trees are walked without recursion here; this is for the parser.
pub const STACK: usize = 64 * 1024 * 1024;

/// A tab (its document handle).
pub type Key = u64;

#[derive(Debug)]
pub enum Out {
    /// Typing paused: read the text.
    Due(Key),
    /// `None`: the parser panicked.
    Rendered { key: Key, job: u64, sections: Option<Vec<Section>> },
    /// The time asked for in `call_later` has come.
    Later { key: Key, tag: u64 },
}

pub type Sink = Arc<dyn Fn(Out) -> bool + Send + Sync>;

#[derive(Default)]
struct State {
    /// First and last change not reported yet.
    touched: HashMap<Key, (Instant, Instant)>,
    later: Vec<(Instant, Key, u64)>,
    jobs: VecDeque<(Key, u64, String)>,
    running: bool,
    stop: bool,
}

struct Shared {
    state: Mutex<State>,
    wake: Condvar,
    /// Tests: the next document makes the parser panic.
    panic_next: AtomicBool,
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }
}

pub struct Worker {
    shared: Arc<Shared>,
    sink: Sink,
    idle: Duration,
    thread: Option<JoinHandle<()>>,
}

impl Worker {
    pub fn new(sink: Sink) -> Self {
        let shared = Shared { state: Mutex::default(), wake: Condvar::new(), panic_next: AtomicBool::new(false) };
        Worker { shared: Arc::new(shared), sink, idle: IDLE, thread: None }
    }

    /// The text of a tab changed.
    pub fn touch(&mut self, key: Key) {
        let now = Instant::now();
        self.add(|s| s.touched.entry(key).or_insert((now, now)).1 = now);
    }

    /// Replaces an older job of this tab that has not started yet.
    pub fn parse(&mut self, key: Key, job: u64, text: String) {
        self.add(|s| {
            s.touched.remove(&key);
            s.jobs.retain(|j| j.0 != key);
            s.jobs.push_back((key, job, text));
        });
    }

    pub fn call_later(&mut self, key: Key, tag: u64, after: Duration) {
        self.add(|s| s.later.push((Instant::now() + after, key, tag)));
    }

    pub fn forget(&mut self, key: Key) {
        let mut s = self.shared.lock();
        s.touched.remove(&key);
        s.later.retain(|l| l.1 != key);
        s.jobs.retain(|j| j.0 != key);
    }

    pub fn panic_next(&self) {
        self.shared.panic_next.store(true, Ordering::Relaxed);
    }

    fn add(&mut self, f: impl FnOnce(&mut State)) {
        let mut s = self.shared.lock();
        f(&mut s);
        // Decided under the lock: a thread that is about to end has already said so.
        if s.running {
            self.shared.wake.notify_one();
            return;
        }
        let (shared, sink, idle) = (self.shared.clone(), self.sink.clone(), self.idle);
        let thread = std::thread::Builder::new()
            .name("znotes-markdown".into())
            .stack_size(STACK)
            .spawn(move || run(&shared, &sink, idle));
        s.running = thread.is_ok();
        self.thread = thread.ok();
    }
}

impl Drop for Worker {
    fn drop(&mut self) {
        self.shared.lock().stop = true;
        self.shared.wake.notify_one();
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

fn run(shared: &Shared, sink: &Sink, idle: Duration) {
    let mut s = shared.lock();
    let mut last_work = Instant::now();
    loop {
        if s.stop {
            break;
        }
        let now = Instant::now();
        let due = |t: &(Instant, Instant)| (t.1 + PAUSE).min(t.0 + LONGEST_WAIT);
        let mut work = Vec::new();
        s.touched.retain(|key, t| {
            let wait = due(t) > now;
            if !wait {
                work.push(Out::Due(*key));
            }
            wait
        });
        s.later.retain(|l| {
            if l.0 <= now {
                work.push(Out::Later { key: l.1, tag: l.2 });
            }
            l.0 > now
        });
        let job = s.jobs.pop_front();
        if work.is_empty() && job.is_none() {
            let next = s.touched.values().map(due).chain(s.later.iter().map(|l| l.0)).min();
            if next.is_none() && now >= last_work + idle {
                break;
            }
            let until = next.unwrap_or(last_work + idle);
            s = shared.wake.wait_timeout(s, until.saturating_duration_since(now)).unwrap_or_else(|e| e.into_inner()).0;
            continue;
        }
        drop(s);
        if let Some((key, job, text)) = job {
            let panic_now = shared.panic_next.swap(false, Ordering::Relaxed);
            let sections = catch_unwind(AssertUnwindSafe(|| {
                assert!(!panic_now, "asked for by a test");
                render(&text)
            }));
            work.push(Out::Rendered { key, job, sections: sections.ok() });
        }
        let alive = work.into_iter().all(|w| sink(w));
        s = shared.lock();
        last_work = Instant::now();
        if !alive {
            break;
        }
    }
    s.running = false;
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc::{channel, Receiver};

    fn worker() -> (Worker, Receiver<Out>) {
        let (tx, rx) = channel();
        let tx = Mutex::new(tx);
        (Worker::new(Arc::new(move |o| tx.lock().unwrap().send(o).is_ok())), rx)
    }

    const LONG: Duration = Duration::from_secs(5);

    #[test]
    fn waits_for_a_pause_but_not_forever() {
        let (mut w, rx) = worker();
        let start = Instant::now();
        while start.elapsed() < Duration::from_millis(1200) {
            w.touch(1);
            std::thread::sleep(Duration::from_millis(20));
        }
        let while_typing = rx.try_iter().count();
        assert!((1..=3).contains(&while_typing), "{while_typing}");
        assert!(matches!(rx.recv_timeout(LONG), Ok(Out::Due(1))));
        assert!(rx.recv_timeout(Duration::from_millis(300)).is_err(), "one update after the pause");
    }

    #[test]
    fn a_panic_is_an_answer() {
        let (mut w, rx) = worker();
        w.panic_next();
        w.parse(1, 1, "a".into());
        assert!(matches!(rx.recv_timeout(LONG), Ok(Out::Rendered { job: 1, sections: None, .. })));
        w.parse(1, 2, "a".into());
        assert!(matches!(rx.recv_timeout(LONG), Ok(Out::Rendered { job: 2, sections: Some(s), .. }) if s.len() == 1));
    }

    #[test]
    fn the_thread_ends_and_starts_again() {
        let running = |w: &Worker| w.shared.lock().running;
        let ended = |w: &Worker| {
            let start = Instant::now();
            while running(w) && start.elapsed() < LONG {
                std::thread::sleep(Duration::from_millis(5));
            }
            !running(w)
        };
        // Without work.
        let (mut w, rx) = worker();
        w.idle = Duration::from_millis(50);
        w.touch(1);
        assert!(running(&w) && ended(&w));
        assert!(rx.try_recv().is_ok());
        w.call_later(2, 7, Duration::from_millis(1));
        assert!(matches!(rx.recv_timeout(LONG), Ok(Out::Later { key: 2, tag: 7 })));
        // When the plugin is gone.
        let (mut w, rx) = worker();
        drop(rx);
        w.touch(1);
        assert!(ended(&w));
        // On drop, with work left.
        let (mut w, _rx) = worker();
        w.call_later(1, 1, Duration::from_secs(1000));
        drop(w);
    }

    #[test]
    fn forgotten_tabs_are_silent() {
        let (mut w, rx) = worker();
        w.touch(1);
        w.call_later(1, 1, Duration::from_millis(10));
        w.forget(1);
        w.call_later(2, 2, Duration::from_millis(200));
        assert!(matches!(rx.recv_timeout(LONG), Ok(Out::Later { key: 2, .. })));
    }
}
