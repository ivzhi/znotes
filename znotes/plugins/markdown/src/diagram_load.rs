//! Runs `znotes-diagram`, the program that draws diagrams, in the background.
//!
//! A process lives as long as there is work and a minute more: it loads the engine once. It is stopped when a drawing
//! takes too long or its answer is wrong in anything. What it answers is cleaned here, on the thread of the process.
//! The same processes make pixels of a clean drawing.

use crate::diagram_wire::{read_drawing, read_failure, Drawing, Failure, Language, Part, Request};
use crate::raster::Raster;
use crate::{spawn, svg_clean};
use objc2::MainThreadMarker;
use objc2_web_kit::WKWebpagePreferences;
use std::collections::VecDeque;
use std::ffi::{c_int, c_short, CString};
use std::fs::File;
use std::io::{Error, ErrorKind, Read, Write};
use std::os::fd::{AsRawFd, RawFd};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::time::{Duration, Instant};

/// A drawing that takes longer is stopped.
const LONGEST: Duration = Duration::from_secs(10);
/// After this time others do not wait for it any more: they get a second process.
const PATIENCE: Duration = Duration::from_secs(2);
const PROCESSES: usize = 2;
/// A process without work ends.
const IDLE: Duration = Duration::from_secs(60);
/// A process that has more memory after a drawing ends too, in bytes: the engine does not give all of it back.
const MOST_MEMORY: u64 = 256 << 20;
/// How soon a thread sees that the plugin is gone.
const LOOK: Duration = Duration::from_millis(50);

/// Everything a picture depends on. The version of the engine is part of the plugin, and pictures do not outlive it.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Source {
    pub language: Language,
    pub dark: bool,
    pub text: Arc<str>,
}

/// Why there is no picture.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Trouble {
    /// The engine says what is wrong.
    Failed(Failure),
    TooLong,
    /// The process did not start.
    NoProcess(String),
    /// It ended, or its answer was wrong.
    NoAnswer,
}

/// Called on a background thread with the number of the job; `false`: the plugin is gone.
type Drawn = Arc<dyn Fn(u64, Result<Drawing, Trouble>) -> bool + Send + Sync>;

/// Gets the pixels of a part, on a background thread.
pub type Pictured = Box<dyn FnOnce(Result<Raster, Trouble>) + Send>;

enum Work {
    Draw(u64, Source),
    Raster(Box<Part>, Pictured),
}

/// A queue and processes for each language: a file with one of them does not pay for the engine of the other.
pub struct Drawer {
    queues: [Arc<Shared>; Language::ALL.len()],
    lockdown: fn() -> bool,
}

struct Shared {
    program: PathBuf,
    language: Language,
    done: Drawn,
    idle: Duration,
    state: Mutex<State>,
    change: Condvar,
}

#[derive(Default)]
struct State {
    jobs: VecDeque<Work>,
    threads: usize,
    /// Of them, those that wait for work.
    free: usize,
    /// macOS is in Lockdown Mode.
    lockdown: bool,
    stopped: bool,
}

impl Shared {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }
}

impl Drawer {
    pub fn new(program: PathBuf, done: Drawn) -> Drawer {
        Drawer::with(program, done, IDLE, lockdown)
    }

    /// `idle`: how long a process without work lives. `lockdown`: is macOS in Lockdown Mode?
    pub fn with(program: PathBuf, done: Drawn, idle: Duration, lockdown: fn() -> bool) -> Drawer {
        let queue = |language| {
            let (program, done) = (program.clone(), done.clone());
            Arc::new(Shared { program, language, done, idle, state: Mutex::default(), change: Condvar::new() })
        };
        Drawer { queues: Language::ALL.map(queue), lockdown }
    }

    /// On the main thread. The answer comes later, also when nothing can be started.
    pub fn draw(&self, job: u64, source: Source) {
        self.put(source.language, Work::Draw(job, source));
    }

    /// On the main thread. Pixels of a clean drawing, by the processes of its language.
    pub fn raster(&self, language: Language, part: Part, done: Pictured) {
        self.put(language, Work::Raster(Box::new(part), done));
    }

    fn put(&self, language: Language, work: Work) {
        let shared = &self.queues[language as usize];
        let mut state = shared.state();
        if state.threads == 0 {
            state.lockdown = (self.lockdown)();
        }
        state.jobs.push_back(work);
        if state.threads == 0 {
            start(shared, &mut state);
        }
        shared.change.notify_one();
    }

    /// `true`: it was still waiting, and there will be no answer.
    pub fn forget(&self, job: u64) -> bool {
        self.queues.iter().any(|shared| {
            let mut state = shared.state();
            let before = state.jobs.len();
            state.jobs.retain(|j| !matches!(j, Work::Draw(n, _) if *n == job));
            state.jobs.len() < before
        })
    }
}

impl Drop for Drawer {
    fn drop(&mut self) {
        for shared in &self.queues {
            let mut state = shared.state();
            state.stopped = true;
            state.jobs.clear();
            shared.change.notify_all();
        }
    }
}

/// Lockdown Mode of macOS forbids code made while a program runs. New web views take the mode of the system, and this is
/// the only place where macOS tells it to programs. It answers only on the main thread. On another one the answer is
/// yes: that is slower, and right in both modes.
pub fn lockdown() -> bool {
    // SAFETY: a plain object of WebKit, made on the main thread.
    MainThreadMarker::new().is_none_or(|mtm| unsafe { WKWebpagePreferences::new(mtm).isLockdownModeEnabled() })
}

fn start(shared: &Arc<Shared>, state: &mut State) {
    let mine = shared.clone();
    let work = move || {
        // Otherwise it has counted itself out.
        if catch_unwind(AssertUnwindSafe(|| serve(&mine))).is_err() {
            mine.state().threads -= 1;
        }
    };
    match std::thread::Builder::new().name("znotes-md-diagram".into()).spawn(work) {
        Ok(_) => state.threads += 1,
        Err(e) if state.threads == 0 => {
            for work in std::mem::take(&mut state.jobs) {
                let trouble = Trouble::NoProcess(e.to_string());
                match work {
                    Work::Draw(job, _) => {
                        (shared.done)(job, Err(trouble));
                    }
                    Work::Raster(_, done) => done(Err(trouble)),
                }
            }
        }
        Err(_) => {}
    }
}

/// One process and its work, until there is none for a while.
fn serve(shared: &Arc<Shared>) {
    let mut process = None;
    loop {
        let (work, lockdown) = {
            let mut state = shared.state();
            state.free += 1;
            let nothing = |s: &mut State| s.jobs.is_empty() && !s.stopped;
            let (mut state, _) =
                shared.change.wait_timeout_while(state, shared.idle, nothing).unwrap_or_else(|e| e.into_inner());
            state.free -= 1;
            // Under the same lock as the count of threads: a new job either is seen here or starts a new thread.
            let Some(work) = state.jobs.pop_front().filter(|_| !state.stopped) else {
                state.threads -= 1;
                return;
            };
            (work, state.lockdown)
        };
        let goes_on = match work {
            Work::Draw(job, source) => {
                let drawn = guarded(&mut process, |p| draw(shared, p, source, lockdown));
                !shared.state().stopped && (shared.done)(job, drawn)
            }
            Work::Raster(part, done) => {
                let pixels = guarded(&mut process, |p| raster(shared, p, *part, lockdown));
                let stopped = shared.state().stopped;
                if !stopped {
                    done(pixels);
                }
                !stopped
            }
        };
        if !goes_on {
            shared.state().threads -= 1;
            return;
        }
    }
}

/// A panic here leaves the process in an unknown state.
fn guarded<T>(
    process: &mut Option<Process>,
    f: impl FnOnce(&mut Option<Process>) -> Result<T, Trouble>,
) -> Result<T, Trouble> {
    catch_unwind(AssertUnwindSafe(|| f(process))).unwrap_or_else(|_| {
        *process = None;
        Err(Trouble::NoAnswer)
    })
}

fn draw(
    shared: &Arc<Shared>,
    process: &mut Option<Process>,
    source: Source,
    lockdown: bool,
) -> Result<Drawing, Trouble> {
    let Source { dark, text, .. } = source;
    let request = Request::Draw { dark, font: String::new(), text: text.to_string() }.bytes();
    let drawing = exchange(shared, process, &request, lockdown, |mut from| read_drawing(&mut from))?;
    match svg_clean::clean(&drawing.svg, drawing.size) {
        Some(svg) => Ok(Drawing { svg, ..drawing }),
        None => {
            *process = None;
            Err(Trouble::NoAnswer)
        }
    }
}

fn raster(shared: &Arc<Shared>, process: &mut Option<Process>, part: Part, lockdown: bool) -> Result<Raster, Trouble> {
    let pixels = part.pixels().ok_or(Trouble::NoAnswer)?;
    let request = Request::Raster(part).bytes();
    exchange(shared, process, &request, lockdown, |from| read_raster(from, pixels))
}

/// The answer has to be of exactly the size that was asked for.
fn read_raster(mut from: &mut dyn Read, size: (u32, u32)) -> Result<Result<Raster, Failure>, Error> {
    let mut head = [0; Raster::HEADER];
    from.read_exact(&mut head[..4])?;
    if &head[..4] == b"ZNE1" {
        return read_failure(&mut from).map(Err);
    }
    from.read_exact(&mut head[4..])?;
    let raster = Raster::about(&head, size).filter(|r| (r.width, r.height) == size);
    let mut raster = raster.ok_or(ErrorKind::InvalidData)?;
    raster.pixels = vec![0; raster.length()];
    from.read_exact(&mut raster.pixels)?;
    Ok(Ok(raster))
}

/// One request and its answer, by the process there is or by a new one.
fn exchange<T>(
    shared: &Arc<Shared>,
    process: &mut Option<Process>,
    request: &[u8],
    lockdown: bool,
    read: impl Fn(&mut dyn Read) -> Result<Result<T, Failure>, Error>,
) -> Result<T, Trouble> {
    let started = Instant::now();
    if process.as_mut().is_some_and(|p| p.silence().is_err()) {
        *process = None;
    }
    loop {
        // One that has worked before may have ended since, and that says nothing about this text.
        let used = process.is_some();
        let it = match process {
            Some(p) => p,
            None => process.insert(
                Process::start(&shared.program, shared.language, lockdown)
                    .map_err(|e| Trouble::NoProcess(format!("{}: {e}", shared.program.display())))?,
            ),
        };
        let answer = it.ask(request, started + LONGEST, shared, &read);
        if it.child.memory() > MOST_MEMORY {
            *process = None;
        }
        let error = match answer {
            Ok(Ok(answer)) => return Ok(answer),
            Ok(Err(failure)) => return Err(Trouble::Failed(failure)),
            Err(e) => e.kind(),
        };
        *process = None;
        match error {
            ErrorKind::TimedOut => return Err(Trouble::TooLong),
            ErrorKind::BrokenPipe | ErrorKind::UnexpectedEof if used => {}
            _ => return Err(Trouble::NoAnswer),
        }
    }
}

// ---- The process ---------------------------------------------------------------------------------------------

/// `pollfd` of macOS.
#[repr(C)]
struct Poll {
    fd: RawFd,
    events: c_short,
    revents: c_short,
}

const POLLIN: c_short = 1;
const POLLOUT: c_short = 4;

extern "C" {
    fn poll(fds: *mut Poll, count: u32, ms: c_int) -> c_int;
}

struct Process {
    /// Stops the program when it is dropped.
    child: spawn::Child,
    to: File,
    from: File,
}

impl Process {
    /// The process gets three open files, two or three variables, and nothing else from znotes.
    fn start(program: &Path, language: Language, lockdown: bool) -> Result<Process, Error> {
        let language = CString::new(language.name())?;
        // JavaScriptCore with less memory: a diagram is drawn in milliseconds anyway.
        let mut environment = vec![c"JSC_forceMiniVMMode=1", c"JSC_useFTLJIT=0"];
        environment.extend(lockdown.then_some(c"JSC_useJIT=0"));
        let (child, to, from) = spawn::start(program, &[&language], &environment)?;
        Ok(Process { child, to, from })
    }

    fn ask<T>(
        &mut self,
        request: &[u8],
        deadline: Instant,
        shared: &Arc<Shared>,
        read: impl Fn(&mut dyn Read) -> Result<T, Error>,
    ) -> Result<T, Error> {
        let mut talk = Talk { process: self, deadline, patience: Some(Instant::now() + PATIENCE), shared };
        talk.write_all(request)?;
        let answer = read(&mut talk)?;
        self.silence()?;
        Ok(answer)
    }

    /// Nothing comes that was not asked for.
    fn silence(&mut self) -> Result<(), Error> {
        match self.from.read(&mut [0]) {
            Err(e) if e.kind() == ErrorKind::WouldBlock => Ok(()),
            Err(e) => Err(e),
            Ok(0) => Err(ErrorKind::UnexpectedEof.into()),
            Ok(_) => Err(ErrorKind::InvalidData.into()),
        }
    }
}

/// The pipes of a process, for the time of one request.
struct Talk<'a> {
    process: &'a mut Process,
    deadline: Instant,
    /// When another process has to be started for those who wait.
    patience: Option<Instant>,
    shared: &'a Arc<Shared>,
}

impl Talk<'_> {
    fn wait(&mut self, fd: RawFd, events: c_short) -> Result<(), Error> {
        let now = Instant::now();
        if now >= self.deadline {
            return Err(ErrorKind::TimedOut.into());
        }
        let mut state = self.shared.state();
        if state.stopped {
            return Err(ErrorKind::ConnectionAborted.into());
        }
        if self.patience.is_some_and(|p| now >= p) && !state.jobs.is_empty() {
            self.patience = None;
            if state.free == 0 && state.threads < PROCESSES {
                start(self.shared, &mut state);
            }
        }
        drop(state);
        let wait = LOOK.min(self.deadline - now).as_millis() as c_int + 1;
        // SAFETY: one structure, as said.
        unsafe { poll(&mut Poll { fd, events, revents: 0 }, 1, wait) };
        Ok(())
    }
}

impl Read for Talk<'_> {
    fn read(&mut self, to: &mut [u8]) -> Result<usize, Error> {
        loop {
            match self.process.from.read(to) {
                Err(e) if e.kind() == ErrorKind::WouldBlock => self.wait(self.process.from.as_raw_fd(), POLLIN)?,
                other => return other,
            }
        }
    }
}

impl Write for Talk<'_> {
    fn write(&mut self, bytes: &[u8]) -> Result<usize, Error> {
        loop {
            match self.process.to.write(bytes) {
                Err(e) if e.kind() == ErrorKind::WouldBlock => self.wait(self.process.to.as_raw_fd(), POLLOUT)?,
                other => return other,
            }
        }
    }

    fn flush(&mut self) -> Result<(), Error> {
        Ok(())
    }
}
