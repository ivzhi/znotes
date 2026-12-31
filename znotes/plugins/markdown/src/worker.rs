//! The background thread: waits for a pause in typing, parses, and calls back after a delay.
//!
//! It knows nothing about the host: results go through `Sink`, which returns `false` when the plugin is gone. The
//! thread ends then, on `Worker::drop`, and after a while without work: after a panic of the plugin nobody drops the
//! worker, and an idle thread would never learn that. New work starts a new thread.

use crate::decorate::{decorations_with, link_at, Decoration};
use crate::diagram_wire::Language;
use crate::dsl_blocks::Fences;
use crate::html::{file_text, render_file, render_with, view_blocks, Section};
use crate::parse::heading;
use crate::sync::Lines;
use crate::toolbox::Buttons;
use std::collections::{HashMap, VecDeque};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};
use znotes_plugin::Range16;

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
    /// `blocks`: `html::view_blocks`, or the whole text of a file of Structurizr. `fences`: the diagrams `dsl` of the text.
    Rendered { key: Key, job: u64, page: Option<(Vec<Section>, Lines)>, blocks: Option<Vec<String>>, fences: Fences },
    /// Offset of the heading asked for in `find`.
    Heading { key: Key, job: u64, at: Option<u32> },
    /// Address of the link asked for in `find`.
    Link { key: Key, href: Option<String> },
    /// `None`: the parser panicked. `took`: the time of the parser.
    Decorated {
        key: Key,
        job: u64,
        rev: u64,
        look: Option<Vec<Decoration>>,
        blocks: Vec<String>,
        fences: Fences,
        took: Duration,
    },
    /// `None`: the parser panicked.
    Buttons { key: Key, buttons: Option<Buttons> },
    /// The time asked for in `call_later` has come.
    Later { key: Key, tag: u64 },
}

/// What `find` looks for.
#[derive(Debug)]
pub enum Goal {
    /// By its name.
    Heading(String),
    /// By a place in it.
    Link(u32),
}

pub type Sink = Arc<dyn Fn(Out) -> bool + Send + Sync>;

#[derive(Default)]
struct State {
    /// First and last change not reported yet.
    touched: HashMap<Key, (Instant, Instant)>,
    later: Vec<(Instant, Key, u64)>,
    /// Texts for the page. With a language: the text of the file of a diagram.
    jobs: VecDeque<(Key, u64, String, Option<Language>, Fences)>,
    searches: VecDeque<(Key, u64, String, Goal)>,
    /// Texts with their revisions, for the formatted view.
    looks: VecDeque<(Key, u64, u64, Arc<String>, Fences)>,
    /// Texts and what is selected in them, for the toolbox. They wait until nothing else has to be done.
    buttons: VecDeque<(Key, Arc<String>, Vec<Range16>)>,
    running: bool,
    stop: bool,
}

/// The time rules. They get the moment from outside, so tests do not depend on the speed of the machine.
impl State {
    fn touch(&mut self, key: Key, now: Instant) {
        self.touched.entry(key).or_insert((now, now)).1 = now;
    }

    fn forget(&mut self, key: Key) {
        self.touched.remove(&key);
        self.later.retain(|l| l.1 != key);
        self.jobs.retain(|j| j.0 != key);
        self.searches.retain(|s| s.0 != key);
        self.looks.retain(|l| l.0 != key);
        self.buttons.retain(|b| b.0 != key);
    }

    fn due((first, last): (Instant, Instant)) -> Instant {
        (last + PAUSE).min(first + LONGEST_WAIT)
    }

    /// Takes out what has to be reported by now.
    fn ready(&mut self, now: Instant) -> Vec<Out> {
        let mut work = Vec::new();
        self.touched.retain(|key, t| {
            let wait = Self::due(*t) > now;
            if !wait {
                work.push(Out::Due(*key));
            }
            wait
        });
        self.later.retain(|l| {
            if l.0 <= now {
                work.push(Out::Later { key: l.1, tag: l.2 });
            }
            l.0 > now
        });
        work
    }

    /// When `ready` will have something next.
    fn next(&self) -> Option<Instant> {
        self.touched.values().map(|t| Self::due(*t)).chain(self.later.iter().map(|l| l.0)).min()
    }
}

struct Shared {
    state: Mutex<State>,
    wake: Condvar,
    /// Tests: the next document makes the parser panic.
    panic_next: AtomicBool,
    /// Tests: milliseconds every look takes longer.
    slow: AtomicU64,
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
        let (panic_next, slow) = (AtomicBool::new(false), AtomicU64::new(0));
        let shared = Shared { state: Mutex::default(), wake: Condvar::new(), panic_next, slow };
        Worker { shared: Arc::new(shared), sink, idle: IDLE, thread: None }
    }

    /// The text of a tab changed.
    pub fn touch(&mut self, key: Key) {
        self.add(|s| s.touch(key, Instant::now()));
    }

    /// Replaces an older job of this tab that has not started yet.
    pub fn parse(&mut self, key: Key, job: u64, text: String, file: Option<Language>, fences: Fences) {
        self.add(|s| {
            s.touched.remove(&key);
            s.jobs.retain(|j| j.0 != key);
            s.jobs.push_back((key, job, text, file, fences));
        });
    }

    /// Without a pause, unlike `parse`: the formatted text is what the user types in.
    pub fn decorate(&mut self, key: Key, job: u64, rev: u64, text: Arc<String>, fences: Fences) {
        self.add(|s| {
            s.looks.retain(|l| l.0 != key);
            s.looks.push_back((key, job, rev, text, fences));
        });
    }

    pub fn buttons(&mut self, key: Key, text: Arc<String>, selection: Vec<Range16>) {
        self.add(|s| {
            s.buttons.retain(|b| b.0 != key);
            s.buttons.push_back((key, text, selection));
        });
    }

    /// Looks for a heading or a link instead of what was asked for before.
    pub fn find(&mut self, key: Key, job: u64, text: String, goal: Goal) {
        self.add(|s| {
            s.searches.retain(|s| s.0 != key);
            s.searches.push_back((key, job, text, goal));
        });
    }

    pub fn call_later(&mut self, key: Key, tag: u64, after: Duration) {
        self.add(|s| s.later.push((Instant::now() + after, key, tag)));
    }

    pub fn forget(&mut self, key: Key) {
        self.shared.lock().forget(key);
    }

    pub fn panic_next(&self) {
        self.shared.panic_next.store(true, Ordering::Relaxed);
    }

    pub fn set_slow(&self, ms: u64) {
        self.shared.slow.store(ms, Ordering::Relaxed);
    }

    /// Looks are made only here, not by the main thread.
    pub fn is_slow(&self) -> bool {
        self.shared.slow.load(Ordering::Relaxed) > 0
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
        let mut work = s.ready(now);
        let (job, search, look) = (s.jobs.pop_front(), s.searches.pop_front(), s.looks.pop_front());
        let idle_now = work.is_empty() && job.is_none() && search.is_none() && look.is_none();
        let buttons = if idle_now { s.buttons.pop_front() } else { None };
        if idle_now && buttons.is_none() {
            let next = s.next();
            if next.is_none() && now >= last_work + idle {
                break;
            }
            let until = next.unwrap_or(last_work + idle);
            s = shared.wake.wait_timeout(s, until.saturating_duration_since(now)).unwrap_or_else(|e| e.into_inner()).0;
            continue;
        }
        drop(s);
        if let Some((key, text, selection)) = buttons {
            let buttons = catch_unwind(|| Buttons::of(&text, &selection)).ok();
            work.push(Out::Buttons { key, buttons });
        }
        if let Some((key, job, rev, text, mut fences)) = look {
            std::thread::sleep(Duration::from_millis(shared.slow.load(Ordering::Relaxed)));
            let panic_now = shared.panic_next.swap(false, Ordering::Relaxed);
            let start = Instant::now();
            let look = catch_unwind(AssertUnwindSafe(|| {
                assert!(!panic_now, "asked for by a test");
                decorations_with(&text, &mut fences)
            }));
            let took = start.elapsed();
            let blocks = catch_unwind(AssertUnwindSafe(|| view_blocks(&text, &mut fences))).unwrap_or_default();
            work.push(Out::Decorated { key, job, rev, look: look.ok(), blocks, fences, took });
        }
        if let Some((key, job, text, goal)) = search {
            work.push(match goal {
                Goal::Heading(name) => {
                    Out::Heading { key, job, at: catch_unwind(|| heading(&text, &name)).unwrap_or(None) }
                }
                Goal::Link(at) => Out::Link { key, href: catch_unwind(|| link_at(&text, at)).unwrap_or(None) },
            });
        }
        if let Some((key, job, text, file, mut fences)) = job {
            let panic_now = shared.panic_next.swap(false, Ordering::Relaxed);
            let page = catch_unwind(AssertUnwindSafe(|| {
                assert!(!panic_now, "asked for by a test");
                let sections = match file {
                    None => render_with(&text, &mut fences),
                    Some(language) => render_file(&text, language),
                };
                (sections, Lines::new(&text))
            }));
            let blocks = match file {
                None => catch_unwind(AssertUnwindSafe(|| view_blocks(&text, &mut fences))).ok(),
                Some(Language::Structurizr) => Some(vec![file_text(&text)]),
                Some(_) => None,
            };
            work.push(Out::Rendered { key, job, page: page.ok(), blocks, fences });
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

    /// Goes through 2 s in steps of 1 ms, with a change at each of `touches`, and returns when updates were due.
    fn updates(touches: impl Fn(u64) -> bool) -> Vec<u64> {
        let (mut s, start) = (State::default(), Instant::now());
        let mut out = Vec::new();
        for ms in 0..2000 {
            let now = start + Duration::from_millis(ms);
            if touches(ms) {
                s.touch(1, now);
            }
            let expected = s.next().is_some_and(|t| t <= now);
            let work = s.ready(now);
            assert_eq!(expected, !work.is_empty(), "the thread would sleep until another moment, {ms} ms");
            out.extend(work.iter().map(|w| {
                assert!(matches!(w, Out::Due(1)));
                ms
            }));
        }
        out
    }

    #[test]
    fn waits_for_a_pause_but_not_forever() {
        assert_eq!(updates(|ms| ms == 0), [80]);
        assert_eq!(updates(|ms| ms == 0 || ms == 79), [159], "not a pause yet");
        assert_eq!(updates(|ms| ms == 0 || ms == 81), [80, 161], "a pause");
        assert_eq!(updates(|ms| ms <= 1200 && ms % 20 == 0), [500, 1020, 1280], "typing goes on, then stops");
    }

    #[test]
    fn a_change_wakes_the_thread() {
        let (mut w, rx) = worker();
        w.touch(1);
        assert!(matches!(rx.recv_timeout(LONG), Ok(Out::Due(1))));
    }

    #[test]
    fn a_panic_is_an_answer() {
        let (mut w, rx) = worker();
        w.panic_next();
        w.parse(1, 1, "a".into(), None, Fences::new());
        assert!(matches!(rx.recv_timeout(LONG), Ok(Out::Rendered { job: 1, page: None, .. })));
        w.parse(1, 2, "a".into(), None, Fences::new());
        assert!(matches!(rx.recv_timeout(LONG), Ok(Out::Rendered { job: 2, page: Some((s, _)), .. }) if s.len() == 1));
    }

    #[test]
    fn looks_and_links() {
        let (mut w, rx) = worker();
        w.panic_next();
        w.decorate(1, 1, 5, Arc::new("**a**".into()), Fences::new());
        assert!(matches!(rx.recv_timeout(LONG), Ok(Out::Decorated { job: 1, rev: 5, look: None, .. })));
        w.decorate(1, 2, 6, Arc::new("**a**".into()), Fences::new());
        assert!(matches!(rx.recv_timeout(LONG), Ok(Out::Decorated { job: 2, look: Some(l), .. }) if l.len() == 4));
        w.find(1, 3, "a [b](c)".into(), Goal::Link(3));
        assert!(matches!(rx.recv_timeout(LONG), Ok(Out::Link { key: 1, href: Some(h) }) if h == "c"));
        let bold = |b: Option<Buttons>| b == Some(Buttons::of("**a**", &[Range16::new(2, 1)]));
        w.buttons(1, Arc::new("**a**".into()), vec![Range16::new(2, 1)]);
        assert!(matches!(rx.recv_timeout(LONG), Ok(Out::Buttons { key: 1, buttons }) if bold(buttons)));
    }

    /// The buttons of a tab with a hard markup do not keep the preview of another one waiting.
    #[test]
    fn buttons_do_not_hold_the_thread() {
        // The first answer takes seconds of a processor in a debug build, and other tests want it too. What is checked
        // here is the order of the answers, not the time.
        const HARD: Duration = Duration::from_secs(60);
        let (mut w, rx) = worker();
        let text = "a".repeat(50_000) + " " + &"*a* ".repeat(25_000);
        let start = Instant::now();
        w.buttons(1, Arc::new(text), vec![Range16::new(0, 0)]);
        while !w.shared.lock().buttons.is_empty() {
            assert!(start.elapsed() < LONG);
            std::thread::sleep(Duration::from_millis(1));
        }
        w.parse(2, 1, "a".into(), None, Fences::new());
        let first = rx.recv_timeout(HARD);
        assert!(matches!(first, Ok(Out::Buttons { key: 1, buttons: Some(Buttons::UNKNOWN) })), "{first:?}");
        assert!(matches!(rx.recv_timeout(LONG), Ok(Out::Rendered { key: 2, job: 1, page: Some(_), .. })));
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
        assert!(ended(&w));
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
        let (mut s, now) = (State::default(), Instant::now());
        for key in [1, 2] {
            s.touch(key, now);
            s.later.push((now, key, 7));
            s.jobs.push_back((key, 1, String::new(), None, Fences::new()));
        }
        s.forget(1);
        let work = s.ready(now + LONGEST_WAIT);
        assert!(matches!(work[..], [Out::Due(2), Out::Later { key: 2, tag: 7 }]), "{work:?}");
        assert!(s.jobs.iter().map(|j| j.0).eq([2]));
    }
}
