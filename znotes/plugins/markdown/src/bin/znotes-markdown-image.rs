//! Decodes one image for the Markdown plugin and exits: `znotes-markdown-image <width> <height>`, the largest size in
//! pixels. The file comes on the standard input, the answer (`raster::Raster`) goes to the standard output.
//! Without an answer the image cannot be shown.

#[path = "../decode.rs"]
mod decode;
#[path = "../raster.rs"]
#[allow(dead_code)] // the plugin reads what is written here
mod raster;

use std::ffi::{c_int, c_void};
use std::io::Read;
use std::process::ExitCode;
use std::time::Duration;

/// Time of the processor in seconds.
const TIME: u64 = 5;
/// Memory in bytes, as Activity Monitor counts it.
const MEMORY: u64 = 512 << 20;
/// As in `images`: the plugin gives no larger files.
const LARGEST_FILE: u64 = 50 << 20;

#[repr(C)]
struct Limit {
    now: u64,
    most: u64,
}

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

const RLIMIT_CPU: c_int = 0;
const RUSAGE_INFO_V0: c_int = 0;

extern "C" {
    fn setrlimit(what: c_int, limit: *const Limit) -> c_int;
    fn proc_pid_rusage(pid: c_int, version: c_int, usage: *mut c_void) -> c_int;
    fn getpid() -> c_int;
    fn getppid() -> c_int;
    fn _exit(code: c_int) -> !;
}

/// The process ends itself when the image needs too much, or when znotes is gone.
fn set_limits() -> bool {
    // SAFETY: plain calls of the system with structures of their own types.
    let (parent, limited) = unsafe { (getppid(), setrlimit(RLIMIT_CPU, &Limit { now: TIME, most: TIME }) == 0) };
    let watch = move || loop {
        let mut usage = Usage::default();
        // SAFETY: as above. `_exit` waits for nobody: the other thread may hold any lock.
        unsafe {
            let known = proc_pid_rusage(getpid(), RUSAGE_INFO_V0, (&raw mut usage).cast()) == 0;
            if !known || usage.footprint > MEMORY || getppid() != parent {
                _exit(2);
            }
        }
        std::thread::sleep(Duration::from_millis(10));
    };
    // 1: the parent has ended before the first question.
    limited && parent != 1 && std::thread::Builder::new().spawn(watch).is_ok()
}

fn main() -> ExitCode {
    let mut sizes = std::env::args().skip(1).map(|a| a.parse::<u32>().ok().filter(|n| *n > 0));
    let (Some(Some(width)), Some(Some(height)), None) = (sizes.next(), sizes.next(), sizes.next()) else {
        eprintln!("usage: {} <width> <height> <image >pixels", raster::PROGRAM);
        return ExitCode::from(64);
    };
    if !set_limits() {
        return ExitCode::from(2);
    }
    let mut file = Vec::new();
    if std::io::stdin().lock().take(LARGEST_FILE).read_to_end(&mut file).is_err() {
        return ExitCode::FAILURE;
    }
    let raster = objc2::rc::autoreleasepool(|_| decode::decode(&file, (width, height)));
    match raster.map(|r| r.write(&mut std::io::stdout().lock())) {
        Some(Ok(())) => ExitCode::SUCCESS,
        _ => ExitCode::FAILURE,
    }
}
