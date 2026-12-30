//! The background thread: waits for a pause in typing, collects the text piece by piece, checks it.
//!
//! It knows nothing about the host: it asks for pieces of the text and gives results through `Sink`, which returns `false`
//! when the plugin is gone. The thread ends then, on `Worker::drop`, and after a while without work: after a panic of the
//! plugin nobody drops the worker. New work starts a new thread.

use crate::check::{check, Report};
use crate::delimiter::detect;
use crate::parse::{sep_line, Delimiter};
use crate::table::data::Data;
use std::collections::HashMap;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

const IDLE: Duration = Duration::from_secs(10);
/// Work that takes longer shows how far it is, no more often than `PROGRESS_STEP`.
const LONG: Duration = Duration::from_secs(1);
const PROGRESS_STEP: Duration = Duration::from_millis(200);

/// A tab (its document handle).
pub type Key = u64;

pub enum Out {
    /// Give the text from this UTF-16 offset on.
    Read {
        key: Key,
        job: u64,
        at: u32,
    },
    Progress {
        key: Key,
        job: u64,
        percent: u8,
    },
    /// `None`: the check panicked.
    Done {
        key: Key,
        job: u64,
        report: Option<Box<Report>>,
        /// For `Task::keep`.
        table: Option<Box<Data>>,
    },
}

/// How the text is read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Reading {
    /// `None`: one column.
    By(Option<Delimiter>),
    /// The delimiter is found in the checked text, or in all of the text before and in it.
    Detect { tsv: bool, in_whole: bool },
}

#[derive(Debug, Clone, Copy)]
pub struct Task {
    /// A pause before the work: another task for the tab may come and replace this one.
    pub after: Duration,
    pub reading: Reading,
    /// The first record is names of columns.
    pub header: bool,
    /// The UTF-16 offset where the checked part starts. The text before it is needed for the numbers of lines.
    pub start: u32,
    /// The part of a CSV file: its first record is a header only at the start of the file.
    pub inside: bool,
    /// The text is needed after the check: a table shows it.
    pub keep: bool,
}

pub type Sink = Arc<dyn Fn(Out) -> bool + Send + Sync>;

enum Stage {
    Waiting(Instant),
    /// A piece was asked for.
    Asked,
    /// Its text, the offset behind it and the length of the whole.
    Given(String, u32, u32),
}

struct Work {
    job: u64,
    task: Task,
    stage: Stage,
    text: String,
    clock: Clock,
    stopped: Arc<AtomicBool>,
}

/// Says when it is time to show the progress.
struct Clock {
    start: Instant,
    told: Instant,
}

impl Clock {
    fn new(now: Instant) -> Self {
        Clock { start: now, told: now }
    }

    fn is_time(&mut self, now: Instant) -> bool {
        let is_time = now >= self.start + LONG && now >= self.told + PROGRESS_STEP;
        if is_time {
            self.told = now;
        }
        is_time
    }
}

#[derive(Default)]
struct State {
    works: HashMap<Key, Work>,
    /// The tab whose text is being checked now.
    checked: Option<(Key, Arc<AtomicBool>)>,
    running: bool,
    stop: bool,
}

impl State {
    fn forget(&mut self, key: Key) {
        self.works.remove(&key);
        if let Some((_, stopped)) = self.checked.take_if(|c| c.0 == key) {
            stopped.store(true, Ordering::Relaxed);
        }
    }

    /// A tab that has something to do now.
    fn ready(&self, now: Instant) -> Option<Key> {
        let is_ready = |w: &Work| match w.stage {
            Stage::Waiting(until) => until <= now,
            Stage::Asked => false,
            Stage::Given(..) => true,
        };
        self.works.iter().find(|(_, w)| is_ready(w)).map(|(key, _)| *key)
    }

    /// When the next pause is over.
    fn next(&self) -> Option<Instant> {
        self.works.values().filter_map(|w| if let Stage::Waiting(t) = w.stage { Some(t) } else { None }).min()
    }
}

struct Shared {
    state: Mutex<State>,
    wake: Condvar,
    /// Tests: milliseconds that every piece of a text takes longer, and a panic in the next check.
    slow: AtomicU64,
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
        let (slow, panic_next) = (AtomicU64::new(0), AtomicBool::new(false));
        let shared = Shared { state: Mutex::default(), wake: Condvar::new(), slow, panic_next };
        Worker { shared: Arc::new(shared), sink, idle: IDLE, thread: None }
    }

    /// Instead of everything that is being done for this tab.
    pub fn start(&mut self, key: Key, job: u64, task: Task) {
        self.add(|s, now| {
            s.forget(key);
            let stage = Stage::Waiting(now + task.after);
            s.works.insert(
                key,
                Work {
                    job,
                    task,
                    stage,
                    text: String::new(),
                    clock: Clock::new(now + task.after),
                    stopped: Arc::default(),
                },
            );
        });
    }

    /// The answer to `Out::Read`. `next`: the offset behind the piece, `total`: where the text ends.
    pub fn give(&mut self, key: Key, job: u64, piece: String, next: u32, total: u32) {
        self.add(|s, _| {
            if let Some(w) = s.works.get_mut(&key).filter(|w| w.job == job) {
                w.stage = Stage::Given(piece, next, total);
            }
        });
    }

    pub fn stop(&mut self, key: Key) {
        self.shared.lock().forget(key);
    }

    pub fn set_slow(&self, ms: u64) {
        self.shared.slow.store(ms, Ordering::Relaxed);
    }

    pub fn panic_next(&self) {
        self.shared.panic_next.store(true, Ordering::Relaxed);
    }

    fn add(&mut self, f: impl FnOnce(&mut State, Instant)) {
        let mut s = self.shared.lock();
        f(&mut s, Instant::now());
        // Decided under the lock: a thread that is about to end has already said so.
        if s.running {
            self.shared.wake.notify_one();
            return;
        }
        let (shared, sink, idle) = (self.shared.clone(), self.sink.clone(), self.idle);
        let thread = std::thread::Builder::new().name("znotes-csv".into()).spawn(move || run(&shared, &sink, idle));
        s.running = thread.is_ok();
        self.thread = thread.ok();
    }
}

impl Drop for Worker {
    fn drop(&mut self) {
        let mut s = self.shared.lock();
        s.stop = true;
        if let Some((_, stopped)) = &s.checked {
            stopped.store(true, Ordering::Relaxed);
        }
        drop(s);
        self.shared.wake.notify_one();
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

fn run(shared: &Shared, sink: &Sink, idle: Duration) {
    let mut s = shared.lock();
    let mut last_work = Instant::now();
    while !s.stop {
        let now = Instant::now();
        let Some(key) = s.ready(now) else {
            let next = s.next();
            // A piece that was asked for comes with `give`, which starts a new thread if need be.
            if next.is_none() && now >= last_work + idle {
                break;
            }
            let until = next.unwrap_or(last_work + idle);
            s = shared.wake.wait_timeout(s, until.saturating_duration_since(now)).unwrap_or_else(|e| e.into_inner()).0;
            continue;
        };
        let Some(mut w) = s.works.remove(&key) else { continue };
        let job = w.job;
        let mut is_alive = true;
        match std::mem::replace(&mut w.stage, Stage::Asked) {
            Stage::Given(piece, next, total) if next >= total => {
                s.checked = Some((key, w.stopped.clone()));
                drop(s);
                w.text.push_str(&piece);
                let (report, table) = examine(shared, sink, key, &mut w).unzip();
                if !w.stopped.load(Ordering::Relaxed) {
                    let (report, table) = (report.map(Box::new), table.flatten().map(Box::new));
                    is_alive = sink(Out::Done { key, job, report, table });
                }
                s = shared.lock();
                s.checked.take_if(|c| Arc::ptr_eq(&c.1, &w.stopped));
            }
            stage => {
                let mut at = 0;
                let mut percent = None;
                if let Stage::Given(piece, next, total) = stage {
                    // Most text is ASCII: one byte for a unit.
                    w.text.reserve((total as usize).saturating_sub(w.text.len()).max(piece.len()));
                    w.text.push_str(&piece);
                    at = next;
                    percent = Some((u64::from(next) * 50 / u64::from(total.max(1))) as u8);
                }
                // Back before the question: the answer may come at once.
                let slow = shared.slow.load(Ordering::Relaxed);
                let stopped = w.stopped.clone();
                let is_time = w.clock.is_time(now);
                s.works.insert(key, w);
                drop(s);
                pause(slow, &stopped);
                if let Some(percent) = percent.filter(|_| is_time) {
                    is_alive = sink(Out::Progress { key, job, percent });
                }
                is_alive = is_alive && sink(Out::Read { key, job, at });
                s = shared.lock();
            }
        }
        last_work = Instant::now();
        if !is_alive {
            s.works.clear();
            break;
        }
    }
    s.running = false;
}

/// Tests: the work takes longer.
fn pause(ms: u64, stopped: &AtomicBool) {
    let end = Instant::now() + Duration::from_millis(ms);
    while Instant::now() < end && !stopped.load(Ordering::Relaxed) {
        std::thread::sleep(Duration::from_millis(5));
    }
}

fn examine(shared: &Shared, sink: &Sink, key: Key, w: &mut Work) -> Option<(Report, Option<Data>)> {
    let Work { job, task, text, clock, stopped, .. } = w;
    let slow = shared.slow.load(Ordering::Relaxed);
    pause(slow, stopped);
    let panic_now = shared.panic_next.swap(false, Ordering::Relaxed);
    // All that reads the text: a panic outside would end the thread, and no check would start any more.
    catch_unwind(AssertUnwindSafe(|| {
        assert!(!panic_now, "asked for by a test");
        let start = byte_at(text, task.start);
        let part = &text[start..];
        let delimiter = match task.reading {
            Reading::By(d) => d,
            Reading::Detect { tsv, in_whole } => detect(if in_whole { text } else { part }, tsv),
        };
        let first = sep_line(text).map_or(0, |l| l.end);
        let header = task.header && (!task.inside || start <= first);
        let length = part.len().max(1);
        let mut tick = |done: usize| {
            if clock.is_time(Instant::now()) {
                let percent = 50 + (done * 50 / length) as u8;
                sink(Out::Progress { key, job: *job, percent });
            }
            !stopped.load(Ordering::Relaxed)
        };
        let report = check(text, start..text.len(), delimiter, header, &mut tick)?;
        let table = task.keep.then(|| Data::new(std::mem::take(text), start, &report));
        Some((report, table))
    }))
    .unwrap_or(None)
}

/// The byte of a UTF-16 offset.
fn byte_at(text: &str, unit: u32) -> usize {
    let mut left = unit as usize;
    if left == 0 {
        return 0;
    }
    for (at, c) in text.char_indices() {
        if left == 0 {
            return at;
        }
        left = left.saturating_sub(c.len_utf16());
    }
    text.len()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc::{channel, Receiver, RecvTimeoutError};

    const WAIT: Duration = Duration::from_secs(5);
    const TASK: Task = Task {
        after: Duration::ZERO,
        reading: Reading::Detect { tsv: false, in_whole: false },
        header: true,
        start: 0,
        inside: false,
        keep: false,
    };

    fn worker() -> (Worker, Receiver<Out>) {
        let (tx, rx) = channel();
        let tx = Mutex::new(tx);
        (Worker::new(Arc::new(move |o| tx.lock().unwrap().send(o).is_ok())), rx)
    }

    /// Answers the worker with pieces of `size` characters until something else than a question comes.
    fn serve(w: &mut Worker, rx: &Receiver<Out>, text: &str, size: usize) -> Out {
        let units: Vec<u16> = text.encode_utf16().collect();
        loop {
            match rx.recv_timeout(WAIT).unwrap() {
                Out::Read { key, job, at } => {
                    let next = (at as usize + size).min(units.len());
                    let piece = String::from_utf16(&units[at as usize..next]).unwrap();
                    w.give(key, job, piece, next as u32, units.len() as u32);
                }
                other => return other,
            }
        }
    }

    fn report(out: Out) -> (Key, u64, Report) {
        match out {
            Out::Done { key, job, report: Some(r), .. } => (key, job, *r),
            _ => panic!("no report"),
        }
    }

    #[test]
    fn a_text_is_read_in_pieces() {
        let (mut w, rx) = worker();
        w.start(7, 1, TASK);
        let text = "имя;b\n1;2\n3\n";
        let (key, job, r) = report(serve(&mut w, &rx, text, 3));
        assert_eq!((key, job, r.delimiter, r.records), (7, 1, Some(Delimiter::Semicolon), 3));
        assert_eq!((r.findings.len(), r.findings[0].at), (1, 10));
        w.start(7, 2, TASK);
        assert_eq!(report(serve(&mut w, &rx, "", 3)).2.records, 0);
    }

    #[test]
    fn a_part_has_its_own_delimiter_and_no_header() {
        let (mut w, rx) = worker();
        let text = "a,b,c\nx;y;y\n1;1\n";
        let part = Task { start: 6, ..TASK };
        w.start(1, 1, part);
        let r = report(serve(&mut w, &rx, text, 100)).2;
        assert_eq!((r.delimiter, r.warnings), (Some(Delimiter::Semicolon), 2), "names and the number of fields");
        assert_eq!(r.findings[0].line, 2);
        w.start(1, 2, Task { inside: true, ..part });
        assert_eq!(report(serve(&mut w, &rx, text, 100)).2.warnings, 1);
        w.start(1, 3, Task { inside: true, start: 0, ..part });
        assert_eq!(report(serve(&mut w, &rx, "a,a\n", 100)).2.warnings, 1, "the start of the file");
        w.start(1, 4, Task { reading: Reading::Detect { tsv: true, in_whole: true }, ..part });
        assert_eq!(report(serve(&mut w, &rx, "a\tb,c\nd,e\n", 100)).2.delimiter, Some(Delimiter::Tab));
    }

    #[test]
    fn new_work_replaces_the_old() {
        let (mut w, rx) = worker();
        w.start(1, 1, Task { after: Duration::from_millis(100), ..TASK });
        w.start(1, 2, TASK);
        assert_eq!(report(serve(&mut w, &rx, "a", 1)).1, 2);
        // An answer to a question of the old work is not taken for one to the new.
        w.start(1, 3, TASK);
        assert!(matches!(rx.recv_timeout(WAIT), Ok(Out::Read { job: 3, .. })));
        w.start(1, 4, TASK);
        w.give(1, 3, "a".into(), 1, 1);
        assert_eq!(report(serve(&mut w, &rx, "b", 1)).1, 4);
        w.start(1, 5, Task { after: Duration::from_millis(50), ..TASK });
        w.stop(1);
        assert_eq!(rx.recv_timeout(Duration::from_millis(150)).err(), Some(RecvTimeoutError::Timeout));
    }

    #[test]
    fn a_table_gets_the_text() {
        let (mut w, rx) = worker();
        w.start(1, 1, Task { keep: true, start: 5, ..TASK });
        let Out::Done { table: Some(d), .. } = serve(&mut w, &rx, "note\na;b\n1;2\n", 3) else { panic!() };
        assert_eq!((d.rows(), d.value((0, 1)), d.unit_of((0, 1))), (1, Some("2".into()), Some(11)));
        w.start(1, 2, TASK);
        assert!(matches!(serve(&mut w, &rx, "a;b\n", 3), Out::Done { table: None, .. }));
    }

    #[test]
    fn a_pause_comes_first() {
        let (mut w, rx) = worker();
        let start = Instant::now();
        w.start(1, 1, Task { after: Duration::from_millis(80), ..TASK });
        assert!(matches!(rx.recv_timeout(WAIT), Ok(Out::Read { at: 0, .. })));
        assert!(start.elapsed() >= Duration::from_millis(80));
    }

    #[test]
    fn long_work_tells_how_far_it_is_and_can_be_stopped() {
        let (mut w, rx) = worker();
        w.set_slow(600);
        w.start(1, 1, TASK);
        let Out::Progress { percent, job: 1, .. } = serve(&mut w, &rx, "a,b\nc", 1) else { panic!() };
        assert!((1..=50).contains(&percent));
        let start = Instant::now();
        w.stop(1);
        drop(w);
        assert!(start.elapsed() < Duration::from_millis(500));
        assert!(!rx.try_iter().any(|o| matches!(o, Out::Done { .. })));
    }

    #[test]
    fn a_panic_is_an_answer() {
        let (mut w, rx) = worker();
        w.panic_next();
        w.start(1, 1, TASK);
        assert!(matches!(serve(&mut w, &rx, "a", 1), Out::Done { report: None, .. }));
        w.start(1, 2, TASK);
        assert_eq!(report(serve(&mut w, &rx, "a", 1)).1, 2);
    }

    #[test]
    fn the_thread_ends_without_work_and_starts_again() {
        let (mut w, rx) = worker();
        w.idle = Duration::from_millis(20);
        for job in 1..3 {
            w.start(1, job, TASK);
            assert_eq!(report(serve(&mut w, &rx, "a", 1)).1, job);
            let end = Instant::now() + WAIT;
            while w.shared.lock().running {
                assert!(Instant::now() < end);
                std::thread::sleep(Duration::from_millis(5));
            }
        }
    }

    #[test]
    fn offsets_become_bytes() {
        let text = "aя😀b";
        assert_eq!([0, 1, 2, 4, 5, 9].map(|u| byte_at(text, u)), [0, 1, 3, 7, 8, 8]);
    }
}
