//! Starts the programs of the plugin: the one that draws diagrams and the one that decodes images. A program gets three
//! open files, the variables that are said here, and nothing else from znotes.

use std::ffi::{c_char, c_int, c_short, c_void, CStr, CString};
use std::fs::File;
use std::io::{Error, ErrorKind};
use std::os::fd::{AsRawFd, FromRawFd, RawFd};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::time::{Duration, Instant};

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

const WNOHANG: c_int = 1;

extern "C" {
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

/// A started program. It ends with this value, and is waited for.
pub struct Child {
    pid: c_int,
    /// It has ended and was waited for: its number may belong to another process.
    reaped: bool,
}

impl Child {
    /// Whether it has ended. `None`: there is no telling.
    #[allow(dead_code)] // the program that draws says so with the end of its pipe
    pub fn gone(&mut self) -> Option<bool> {
        if !self.reaped {
            // SAFETY: a child of this process, and no place for how it ended.
            match unsafe { waitpid(self.pid, std::ptr::null_mut(), WNOHANG) } {
                0 => {}
                pid if pid == self.pid => self.reaped = true,
                _ => return None,
            }
        }
        Some(self.reaped)
    }

    /// Whether a signal has ended it, as a crash does, and not the program itself. Its pipes are closed a moment before
    /// that is known: `patience` is how long to wait.
    #[allow(dead_code)] // of the program that draws
    pub fn crashed(&mut self, patience: Duration) -> bool {
        let start = Instant::now();
        while !self.reaped {
            let mut status = 0;
            // SAFETY: a child of this process and a place for how it ended.
            match unsafe { waitpid(self.pid, &raw mut status, WNOHANG) } {
                0 if start.elapsed() < patience => std::thread::sleep(Duration::from_millis(1)),
                pid if pid == self.pid => {
                    self.reaped = true;
                    // `WTERMSIG`: zero is an end by `exit`.
                    return status & 0x7f != 0;
                }
                _ => return false,
            }
        }
        false
    }

    /// Its memory in bytes, as Activity Monitor counts it. Zero: it is not known.
    #[allow(dead_code)] // the program that decodes images looks after its own
    pub fn memory(&self) -> u64 {
        // `rusage_info_v0`: 16 bytes of a name and ten numbers, of which this is the eighth.
        let mut all = [0; 12];
        // SAFETY: the structure has this size.
        let known = !self.reaped && unsafe { proc_pid_rusage(self.pid, 0, all.as_mut_ptr()) } == 0;
        if known {
            all[9]
        } else {
            0
        }
    }
}

impl Drop for Child {
    fn drop(&mut self) {
        if self.reaped {
            return;
        }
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

/// The program, the end of its input and the end of its output. Neither end makes the caller wait, and writing to a
/// program that is gone is an error, not a signal. What the program says about errors goes nowhere.
pub fn start(program: &Path, arguments: &[&CStr], environment: &[&CStr]) -> Result<(Child, File, File), Error> {
    let path = CString::new(program.as_os_str().as_bytes())?;
    let (its_input, to) = pipes()?;
    let (from, its_output) = pipes()?;
    let list = |first: Option<&CStr>, rest: &[&CStr]| -> Vec<*const c_char> {
        first.into_iter().chain(rest.iter().copied()).map(CStr::as_ptr).chain([std::ptr::null()]).collect()
    };
    let (arguments, environment) = (list(Some(&path), arguments), list(None, environment));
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
    let child = Child { pid, reaped: false };
    // SAFETY: calls for open files of this function.
    unsafe {
        for fd in [to.as_raw_fd(), from.as_raw_fd()] {
            if fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) < 0 {
                return Err(Error::last_os_error());
            }
        }
        if fcntl(to.as_raw_fd(), F_SETNOSIGPIPE, 1) < 0 {
            return Err(Error::last_os_error());
        }
    }
    Ok((child, to, from))
}
