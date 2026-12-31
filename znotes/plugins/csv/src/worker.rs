//! The background thread: waits for a pause in typing, collects the text piece by piece, checks it or changes its delimiter.
//!
//! It knows nothing about the host: it asks for pieces of the text and gives results through `Sink`, which returns `false`
//! when the plugin is gone. The thread ends then, on `Worker::drop`, and after a while without work: after a panic of the
//! plugin nobody drops the worker. New work starts a new thread.

use crate::check::{check, utf16, Finding, Report};
use crate::convert::{convert, edits, split_feeds};
use crate::delimiter::detect;
use crate::parse::{sep_line, Delimiter};
use crate::table::data::Data;
use std::collections::HashMap;
use std::hash::{DefaultHasher, Hasher};
use std::ops::Range;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

const IDLE: Duration = Duration::from_secs(10);
/// Work that takes longer shows how far it is, no more often than `PROGRESS_STEP`.
const LONG: Duration = Duration::from_secs(1);
const PROGRESS_STEP: Duration = Duration::from_millis(200);

/// znotes takes no more bytes than this in one edit.
const LARGEST_EDIT: usize = 64 << 20;

/// A tab (its document handle).
pub type Key = u64;

#[derive(Debug)]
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
    /// `None`: the work panicked.
    Done {
        key: Key,
        job: u64,
        done: Option<Done>,
    },
}

/// A text as it can be known again: its length in UTF-16 units and a hash.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Stamp {
    pub length: u32,
    pub hash: u64,
}

fn stamp(parts: &[&str]) -> Stamp {
    let (mut hasher, mut length) = (DefaultHasher::new(), 0);
    for part in parts {
        hasher.write(part.as_bytes());
        length += utf16(part.as_bytes()) as u32;
    }
    Stamp { length, hash: hasher.finish() }
}

/// The text with another delimiter, ready to be put into the document.
#[derive(Debug)]
pub struct Change {
    /// UTF-16 offset, length and the new text, from the start of the document to its end.
    pub edits: Vec<(u32, u32, String)>,
    pub replaced: u32,
    pub quoted: u32,
    /// The text does not have the delimiter to change from: there are no edits.
    pub is_absent: bool,
    /// The whole text before and after.
    pub before: Stamp,
    pub after: Stamp,
    /// The places of `Job::Convert::marks` in the new text.
    pub marks: [u32; 2],
    /// Where the changed part ends now.
    pub end: u32,
    /// The new delimiter is the one that is found in the new text.
    pub is_detected: bool,
}

#[derive(Debug)]
pub enum Done {
    /// With `Job::Check::stamp`: the stamp of the text. With `Task::keep`: the text for the table.
    Checked(Box<Report>, Option<Stamp>, Option<Box<Data>>),
    Stamped(Stamp),
    Converted(Box<Change>),
    /// The text has an error: nothing is changed.
    Refused(Box<Finding>),
    /// A piece of the new text is larger than znotes takes.
    TooLarge,
}

/// What is done with the text.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Job {
    Check {
        stamp: bool,
    },
    Stamp,
    /// `marks`: places to follow, UTF-16 offsets of the document.
    Convert {
        to: Delimiter,
        tsv: bool,
        marks: [u32; 2],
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
    /// Where it ends, when the text behind it is given too. `None`: with the given text.
    pub end: Option<u32>,
    /// The part of a CSV file: its first record is a header only at the start of the file.
    pub inside: bool,
    pub job: Job,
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
                let done = examine(shared, sink, key, &mut w);
                if !w.stopped.load(Ordering::Relaxed) {
                    is_alive = sink(Out::Done { key, job, done });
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

fn examine(shared: &Shared, sink: &Sink, key: Key, w: &mut Work) -> Option<Done> {
    let Work { job, task, text, clock, stopped, .. } = w;
    let slow = shared.slow.load(Ordering::Relaxed);
    pause(slow, stopped);
    let panic_now = shared.panic_next.swap(false, Ordering::Relaxed);
    // All that reads the text: a panic outside would end the thread, and no check would start any more.
    catch_unwind(AssertUnwindSafe(|| {
        assert!(!panic_now, "asked for by a test");
        // `from` and `to`: the percents that the step takes, `length`: the bytes it goes through.
        let mut tell = |done: usize, length: usize, from: usize, to: usize| {
            if clock.is_time(Instant::now()) {
                let percent = (from + done * (to - from) / length.max(1)) as u8;
                sink(Out::Progress { key, job: *job, percent });
            }
            !stopped.load(Ordering::Relaxed)
        };
        if task.job == Job::Stamp {
            return Some(Done::Stamped(stamp(&[text])));
        }
        let start = byte_at(text, task.start);
        let end = task.end.map_or(text.len(), |end| byte_at(text, end));
        let part = &text[start..end];
        let delimiter = match task.reading {
            Reading::By(d) => d,
            Reading::Detect { tsv, in_whole } => detect(if in_whole { text } else { part }, tsv),
        };
        match task.job {
            Job::Convert { to, tsv, marks } => {
                let report = check(text, start..end, delimiter, false, &mut |n| tell(n, part.len(), 50, 70))?;
                if let Some(error) = report.findings.into_iter().find(|f| f.kind.is_error()) {
                    return Some(Done::Refused(Box::new(error)));
                }
                let mut tick = |n| tell(n, part.len(), 70, 95);
                change(text, start..end, delimiter, (to, tsv), marks, &mut tick)
            }
            _ => {
                let first = sep_line(text).map_or(0, |l| l.end);
                let header = task.header && (!task.inside || start <= first);
                let report = check(text, start..end, delimiter, header, &mut |n| tell(n, part.len(), 50, 100))?;
                let stamp = matches!(task.job, Job::Check { stamp: true }).then(|| stamp(&[text]));
                let table = task.keep.then(|| Box::new(Data::new(std::mem::take(text), start, &report)));
                Some(Done::Checked(Box::new(report), stamp, table))
            }
        }
    }))
    .unwrap_or(None)
}

fn change(
    text: &str,
    range: Range<usize>,
    from: Option<Delimiter>,
    (to, tsv): (Delimiter, bool),
    marks: [u32; 2],
    tick: &mut dyn FnMut(usize) -> bool,
) -> Option<Done> {
    let (head, part, tail) = (&text[..range.start], &text[range.clone()], &text[range.end..]);
    let start = utf16(head.as_bytes()) as u32;
    let length = utf16(part.as_bytes()) as u32;
    let inside = |m: &u32| m.checked_sub(start).filter(|m| *m <= length);
    let places: Vec<usize> = marks.iter().filter_map(inside).map(|m| byte_at(part, m)).collect();
    let converted = convert(part, from, to, &places, tick)?;
    let new_length = utf16(converted.text.as_bytes()) as u32;
    let mut places = converted.marks.iter().map(|at| start + utf16(&converted.text.as_bytes()[..*at]) as u32);
    let marks = marks.map(|m| match inside(&m) {
        Some(_) => places.next().unwrap_or(start),
        None if m < start => m,
        None => m - length + new_length,
    });
    let split = split_feeds(text, part);
    let (mut unit, mut byte) = (start, 0);
    let mut out = Vec::new();
    for (at, new) in edits(part, &converted, split, head.ends_with('\r'), tail.starts_with('\n')) {
        if new.len() > LARGEST_EDIT {
            return Some(Done::TooLarge);
        }
        unit += utf16(&part.as_bytes()[byte..at.start]) as u32;
        let len = utf16(&part.as_bytes()[at.clone()]) as u32;
        out.push((unit, len, new.to_string()));
        (unit, byte) = (unit + len, at.end);
    }
    Some(Done::Converted(Box::new(Change {
        edits: out,
        replaced: converted.replaced,
        quoted: converted.quoted,
        is_absent: converted.is_absent,
        before: stamp(&[text]),
        after: stamp(&[head, &converted.text, tail]),
        marks,
        end: start + new_length,
        is_detected: detect(&converted.text, tsv) == Some(to),
    })))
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
        end: None,
        inside: false,
        job: Job::Check { stamp: false },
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
            Out::Done { key, job, done: Some(Done::Checked(r, ..)) } => (key, job, *r),
            other => panic!("{other:?}"),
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
        let out = serve(&mut w, &rx, "note\na;b\n1;2\n", 3);
        let Out::Done { done: Some(Done::Checked(_, _, Some(d))), .. } = out else { panic!("{out:?}") };
        assert_eq!((d.rows(), d.value((0, 1)), d.unit_of((0, 1))), (1, Some("2".into()), Some(11)));
        w.start(1, 2, TASK);
        let out = serve(&mut w, &rx, "a;b\n", 3);
        assert!(matches!(out, Out::Done { done: Some(Done::Checked(_, _, None)), .. }), "{out:?}");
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
    fn a_part_is_changed() {
        let (mut w, rx) = worker();
        let text = "я,я\r\n😀;\"b\nc\"\r\nd;e\r\n";
        let job = Job::Convert { to: Delimiter::Pipe, tsv: false, marks: [14, 17] };
        let part = Task { reading: Reading::By(Some(Delimiter::Semicolon)), start: 5, end: Some(15), job, ..TASK };
        w.start(1, 1, part);
        let Out::Done { done: Some(Done::Converted(c)), .. } = serve(&mut w, &rx, text, 4) else { panic!() };
        assert_eq!((c.replaced, c.quoted, c.marks, c.end), (1, 0, [14, 17], 15));
        // The line feed in the cell of a file with CRLF is not in the edit.
        assert_eq!(c.edits, [(5, 5, "😀|\"b".to_string())]);
        assert_eq!(c.before.length, c.after.length);
        assert_ne!(c.before.hash, c.after.hash);
        w.start(1, 2, Task { start: 0, end: None, job: Job::Stamp, ..part });
        let Out::Done { done: Some(Done::Stamped(s)), .. } = serve(&mut w, &rx, text, 4) else { panic!() };
        assert_eq!(s, c.before);
        w.start(1, 3, Task { start: 0, end: None, ..part });
        let out = serve(&mut w, &rx, "a;\"b", 4);
        assert!(matches!(out, Out::Done { done: Some(Done::Refused(_)), .. }), "{out:?}");
    }

    #[test]
    fn a_panic_is_an_answer() {
        let (mut w, rx) = worker();
        w.panic_next();
        w.start(1, 1, TASK);
        assert!(matches!(serve(&mut w, &rx, "a", 1), Out::Done { done: None, .. }));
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
