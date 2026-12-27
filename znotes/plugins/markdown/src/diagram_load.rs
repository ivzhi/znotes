//! Runs `znotes-diagram`, the program that draws diagrams, in the background.
//!
//! A process lives as long as there is work and a minute more: it loads the engine once. It is stopped when a drawing
//! takes too long or its answer is wrong in anything. What it answers is cleaned here, on the thread of the process.

use crate::diagram_wire::{read_drawing, Drawing, Failure, Language, Request};
use crate::svg_clean;
use objc2::MainThreadMarker;
use objc2_web_kit::WKWebpagePreferences;
use std::collections::VecDeque;
use std::ffi::{c_char, c_int, c_short, c_void, CString};
use std::fs::File;
use std::io::{Error, ErrorKind, Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, RawFd};
use std::os::unix::ffi::OsStrExt;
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
    jobs: VecDeque<(u64, Source)>,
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
        let shared = &self.queues[source.language as usize];
        let mut state = shared.state();
        if state.threads == 0 {
            state.lockdown = (self.lockdown)();
        }
        state.jobs.push_back((job, source));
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
            state.jobs.retain(|j| j.0 != job);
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
            for (job, _) in std::mem::take(&mut state.jobs) {
                (shared.done)(job, Err(Trouble::NoProcess(e.to_string())));
            }
        }
        Err(_) => {}
    }
}

/// One process and its work, until there is none for a while.
fn serve(shared: &Arc<Shared>) {
    let mut process = None;
    loop {
        let (job, source, lockdown) = {
            let mut state = shared.state();
            state.free += 1;
            let nothing = |s: &mut State| s.jobs.is_empty() && !s.stopped;
            let (mut state, _) =
                shared.change.wait_timeout_while(state, shared.idle, nothing).unwrap_or_else(|e| e.into_inner());
            state.free -= 1;
            // Under the same lock as the count of threads: a new job either is seen here or starts a new thread.
            let Some((job, source)) = state.jobs.pop_front().filter(|_| !state.stopped) else {
                state.threads -= 1;
                return;
            };
            (job, source, state.lockdown)
        };
        let drawn = catch_unwind(AssertUnwindSafe(|| draw(shared, &mut process, source, lockdown)));
        let drawn = drawn.unwrap_or_else(|_| {
            process = None;
            Err(Trouble::NoAnswer)
        });
        if shared.state().stopped || !(shared.done)(job, drawn) {
            shared.state().threads -= 1;
            return;
        }
    }
}

fn draw(
    shared: &Arc<Shared>,
    process: &mut Option<Process>,
    source: Source,
    lockdown: bool,
) -> Result<Drawing, Trouble> {
    let Source { dark, text, .. } = source;
    let request = Request::Draw { dark, font: String::new(), text: text.to_string() }.bytes();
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
        let answer = it.ask(&request, started + LONGEST, shared);
        if it.memory() > MOST_MEMORY {
            *process = None;
        }
        let error = match answer {
            Ok(Ok(drawing)) => {
                if let Some(svg) = svg_clean::clean(&drawing.svg, drawing.size) {
                    return Ok(Drawing { svg, ..drawing });
                }
                ErrorKind::InvalidData
            }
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
const F_GETFL: c_int = 3;
const F_SETFL: c_int = 4;
const F_DUPFD_CLOEXEC: c_int = 67;
const F_SETNOSIGPIPE: c_int = 73;
const O_WRONLY: c_int = 1;
const O_NONBLOCK: c_int = 4;
const SIGKILL: c_int = 9;
/// Signals as if nobody had changed anything about them.
const SETSIGDEF: c_short = 0x4;
const SETSIGMASK: c_short = 0x8;
/// The process gets no open file but those it is given. An addition of macOS.
const CLOEXEC_DEFAULT: c_short = 0x4000;

extern "C" {
    fn poll(fds: *mut Poll, count: u32, ms: c_int) -> c_int;
    fn fcntl(fd: RawFd, command: c_int, ...) -> c_int;
    fn pipe(fds: *mut RawFd) -> c_int;
    fn kill(pid: c_int, signal: c_int) -> c_int;
    fn waitpid(pid: c_int, status: *mut c_int, options: c_int) -> c_int;
    fn proc_pid_rusage(pid: c_int, version: c_int, to: *mut u64) -> c_int;
    fn posix_spawn(
        pid: *mut c_int,
        path: *const c_char,
        actions: *const *mut c_void,
        attributes: *const *mut c_void,
        arguments: *const *const c_char,
        environment: *const *const c_char,
    ) -> c_int;
    fn posix_spawnattr_init(attributes: *mut *mut c_void) -> c_int;
    fn posix_spawnattr_destroy(attributes: *mut *mut c_void) -> c_int;
    fn posix_spawnattr_setflags(attributes: *mut *mut c_void, flags: c_short) -> c_int;
    fn posix_spawnattr_setsigdefault(attributes: *mut *mut c_void, signals: *const u32) -> c_int;
    fn posix_spawnattr_setsigmask(attributes: *mut *mut c_void, signals: *const u32) -> c_int;
    fn posix_spawn_file_actions_init(actions: *mut *mut c_void) -> c_int;
    fn posix_spawn_file_actions_destroy(actions: *mut *mut c_void) -> c_int;
    fn posix_spawn_file_actions_adddup2(actions: *mut *mut c_void, from: RawFd, to: RawFd) -> c_int;
    fn posix_spawn_file_actions_addopen(
        actions: *mut *mut c_void,
        fd: RawFd,
        path: *const c_char,
        flags: c_int,
        mode: u16,
    ) -> c_int;
}

struct Process {
    pid: c_int,
    to: File,
    from: File,
}

impl Drop for Process {
    fn drop(&mut self) {
        // SAFETY: the process is a child nobody has waited for yet, so the number is still its own.
        unsafe {
            kill(self.pid, SIGKILL);
            while waitpid(self.pid, std::ptr::null_mut(), 0) < 0
                && Error::last_os_error().kind() == ErrorKind::Interrupted
            {}
        }
    }
}

/// Zero is success.
fn good(code: c_int) -> Result<(), Error> {
    if code == 0 {
        Ok(())
    } else {
        Err(Error::from_raw_os_error(code))
    }
}

/// The end to read and the end to write. Neither gets into other programs, nor takes the place of 0, 1 or 2.
fn pipes() -> Result<(File, File), Error> {
    let mut fds = [0; 2];
    // SAFETY: a place for two numbers; every file gets one owner.
    unsafe {
        if pipe(fds.as_mut_ptr()) != 0 {
            return Err(Error::last_os_error());
        }
        let both = fds.map(|fd| File::from_raw_fd(fd));
        let safe = |file: &File| match fcntl(file.as_raw_fd(), F_DUPFD_CLOEXEC, 3) {
            fd if fd < 0 => Err(Error::last_os_error()),
            fd => Ok(File::from_raw_fd(fd)),
        };
        Ok((safe(&both[0])?, safe(&both[1])?))
    }
}

impl Process {
    /// The process gets three open files, two or three variables, and nothing else from znotes.
    fn start(program: &Path, language: Language, lockdown: bool) -> Result<Process, Error> {
        let path = CString::new(program.as_os_str().as_bytes())?;
        let (its_input, to) = pipes()?;
        let (from, its_output) = pipes()?;
        let language = CString::new(language.name())?;
        let arguments = [path.as_ptr(), language.as_ptr(), std::ptr::null()];
        // JavaScriptCore with less memory: a diagram is drawn in milliseconds anyway.
        let jit = if lockdown { c"JSC_useJIT=0".as_ptr() } else { std::ptr::null() };
        let environment = [c"JSC_forceMiniVMMode=1".as_ptr(), c"JSC_useFTLJIT=0".as_ptr(), jit, std::ptr::null()];
        let (mut actions, mut attributes, mut pid) = (std::ptr::null_mut(), std::ptr::null_mut(), 0);
        // SAFETY: both objects are made before they are used and destroyed after that; texts end with a zero and lists
        // with a null.
        unsafe {
            good(posix_spawn_file_actions_init(&raw mut actions))?;
            let done = good(posix_spawnattr_init(&raw mut attributes)).and_then(|()| {
                let started = (|| {
                    let flags = CLOEXEC_DEFAULT | SETSIGDEF | SETSIGMASK;
                    good(posix_spawnattr_setflags(&raw mut attributes, flags))?;
                    good(posix_spawnattr_setsigdefault(&raw mut attributes, &!0))?;
                    good(posix_spawnattr_setsigmask(&raw mut attributes, &0))?;
                    good(posix_spawn_file_actions_adddup2(&raw mut actions, its_input.as_raw_fd(), 0))?;
                    good(posix_spawn_file_actions_adddup2(&raw mut actions, its_output.as_raw_fd(), 1))?;
                    let nowhere = c"/dev/null".as_ptr();
                    good(posix_spawn_file_actions_addopen(&raw mut actions, 2, nowhere, O_WRONLY, 0))?;
                    let (arguments, environment) = (arguments.as_ptr(), environment.as_ptr());
                    good(posix_spawn(&raw mut pid, path.as_ptr(), &actions, &attributes, arguments, environment))
                })();
                posix_spawnattr_destroy(&raw mut attributes);
                started
            });
            posix_spawn_file_actions_destroy(&raw mut actions);
            done?;
        }
        let process = Process { pid, to, from };
        // SAFETY: calls for open files of this function. znotes would end with the first write to a process that is gone.
        unsafe {
            for fd in [process.to.as_raw_fd(), process.from.as_raw_fd()] {
                if fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) < 0 {
                    return Err(Error::last_os_error());
                }
            }
            if fcntl(process.to.as_raw_fd(), F_SETNOSIGPIPE, 1) < 0 {
                return Err(Error::last_os_error());
            }
        }
        Ok(process)
    }

    fn ask(
        &mut self,
        request: &[u8],
        deadline: Instant,
        shared: &Arc<Shared>,
    ) -> Result<Result<Drawing, Failure>, Error> {
        let mut talk = Talk { process: self, deadline, patience: Some(Instant::now() + PATIENCE), shared };
        talk.write_all(request)?;
        let answer = read_drawing(&mut talk)?;
        self.silence()?;
        Ok(answer)
    }

    /// In bytes, as Activity Monitor counts it. Zero: it is not known.
    fn memory(&self) -> u64 {
        // `rusage_info_v0`: 16 bytes of a name and ten numbers, of which this is the eighth.
        let mut all = [0; 12];
        // SAFETY: the structure has this size.
        let known = unsafe { proc_pid_rusage(self.pid, 0, all.as_mut_ptr()) } == 0;
        if known {
            all[9]
        } else {
            0
        }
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
