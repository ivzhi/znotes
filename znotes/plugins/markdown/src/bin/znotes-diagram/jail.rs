//! What the program may do: almost nothing. After `enter` it can read the fonts of macOS and talk through the pipes it
//! was started with. `sandbox_init` is deprecated and its language is not documented, so every start proves that it works.

use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::io::Error;
use std::net::{Ipv4Addr, SocketAddr, TcpStream};
use std::time::{Duration, Instant};

pub const PROFILE: &str = "(version 1)
(deny default)
; fonts of macOS: to measure and to draw text
(allow file-read* (subpath \"/System/Library/Fonts\"))
; fonts installed for all users
(allow file-read* (subpath \"/Library/Fonts\"))
";

/// Memory in bytes, as Activity Monitor counts it.
const MEMORY: u64 = 768 << 20;
const EPERM: i32 = 1;
const PROC_PIDLISTFDS: c_int = 1;
const RUSAGE_INFO_V0: c_int = 0;

/// `rusage_info_v0` of macOS.
#[repr(C)]
#[derive(Default)]
struct Usage {
    id: [u8; 16],
    user_time: u64,
    system_time: u64,
    wakeups: [u64; 2],
    page_ins: u64,
    wired: u64,
    resident: u64,
    footprint: u64,
    start: u64,
    exit: u64,
}

/// `proc_fdinfo` of macOS.
#[repr(C)]
#[derive(Clone, Copy)]
struct File {
    number: i32,
    _kind: u32,
}

extern "C" {
    fn getpid() -> c_int;
    fn getppid() -> c_int;
    fn _exit(code: c_int) -> !;
    fn proc_pidinfo(pid: c_int, what: c_int, arg: u64, buffer: *mut c_void, size: c_int) -> c_int;
    fn proc_pid_rusage(pid: c_int, version: c_int, usage: *mut c_void) -> c_int;
    fn sandbox_init(profile: *const c_char, flags: u64, error: *mut *mut c_char) -> c_int;
}

/// Nothing is open but the input, the output and the place for errors. The sandbox asks when a file is opened, not when
/// one that is open already is read.
pub fn only_pipes() -> bool {
    let mut files = [File { number: -1, _kind: 0 }; 64];
    let size = size_of_val(&files) as c_int;
    // SAFETY: the buffer is as long as said.
    let used = unsafe { proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, files.as_mut_ptr().cast(), size) };
    let count = used.max(0) as usize / size_of::<File>();
    count > 0 && count < files.len() && files[..count].iter().all(|f| (0..3).contains(&f.number))
}

/// The process ends itself when it takes too much memory, and when znotes is gone.
pub fn watch() -> bool {
    // SAFETY: plain calls of the system with a structure of its own type.
    let parent = unsafe { getppid() };
    let watch = move || loop {
        let mut usage = Usage::default();
        // SAFETY: as above. `_exit` waits for nobody: the other thread may hold any lock.
        unsafe {
            let known = proc_pid_rusage(getpid(), RUSAGE_INFO_V0, (&raw mut usage).cast()) == 0;
            if !known || usage.footprint > MEMORY || getppid() != parent {
                _exit(3);
            }
        }
        std::thread::sleep(Duration::from_millis(50));
    };
    // 1: the parent has ended before the first question.
    parent != 1 && std::thread::Builder::new().spawn(watch).is_ok()
}

/// From here on the profile holds, for good. An error: it does not, and nothing from a document may be read.
pub fn enter(profile: &str) -> Result<(), String> {
    let profile = CString::new(profile).map_err(|e| e.to_string())?;
    let mut why = std::ptr::null_mut();
    // SAFETY: both strings end with a zero; the one with the error is never freed, as the process ends.
    unsafe {
        if sandbox_init(profile.as_ptr(), 0, &raw mut why) != 0 {
            let why = if why.is_null() { "no reason given".into() } else { CStr::from_ptr(why).to_string_lossy() };
            return Err(format!("no sandbox: {why}"));
        }
    }
    prove()
}

/// Three things that are always possible without a sandbox. Only `EPERM` is the right answer: a port where nobody
/// listens refuses in any case.
fn prove() -> Result<(), String> {
    let port = SocketAddr::from((Ipv4Addr::LOCALHOST, 9));
    let name = format!("/tmp/znotes-diagram-{}-{:?}", std::process::id(), Instant::now()).replace(' ', "");
    let written = std::fs::File::create_new(&name);
    if written.is_ok() {
        let _ = std::fs::remove_file(&name);
    }
    let tries = [
        ("reading", std::fs::File::open("/etc/hosts").map(drop)),
        ("writing", written.map(drop)),
        ("the network", TcpStream::connect_timeout(&port, Duration::from_secs(1)).map(drop)),
    ];
    for (what, result) in tries {
        let error = result.err().unwrap_or_else(|| Error::other("allowed"));
        if error.raw_os_error() != Some(EPERM) {
            return Err(format!("the sandbox does not work: {what}: {error}"));
        }
    }
    Ok(())
}
