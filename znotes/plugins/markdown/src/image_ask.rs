//! One image for `znotes-markdown-image`, the process that decodes it: the plugin reads no file of an image itself.

use crate::bytes::Bytes;
use crate::raster::Raster;
use crate::spawn;
use std::ffi::{c_int, c_short, CString};
use std::fs::File;
use std::io::{ErrorKind, Read, Write};
use std::os::fd::{AsRawFd, RawFd};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

/// An image that takes longer is not shown. The process ends itself after 5 s of work, but other programs may keep the
/// processor busy.
pub const DECODE_TIME: Duration = Duration::from_secs(10);
/// How soon a process that nobody needs any more is stopped.
const STOP_TIME: Duration = Duration::from_millis(20);

/// Why there is no picture.
#[derive(Debug, PartialEq)]
pub enum Trouble {
    /// The process did not start.
    NoProcess(String),
    /// It gave no picture, or not in time.
    NoPicture,
}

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

/// One image: the process gets the file and gives its answer, here with the header already read. When it returns, the
/// process is gone.
pub fn ask(program: &Path, data: &[u8], largest: (u32, u32), stop: &AtomicBool) -> Result<(Raster, Bytes), Trouble> {
    if stop.load(Ordering::Relaxed) {
        return Err(Trouble::NoPicture);
    }
    let side = |n: u32| CString::new(n.to_string()).map_err(|_| Trouble::NoPicture);
    let (width, height) = (side(largest.0)?, side(largest.1)?);
    let (mut child, to, from) = spawn::start(program, &[&width, &height], &[])
        .map_err(|e| Trouble::NoProcess(format!("{}: {e}", program.display())))?;
    talk(&mut child, to, from, data, largest, stop).ok_or(Trouble::NoPicture)
}

/// The pipes may be open in another process that was started at the same moment, so their end is not waited for alone.
fn talk(
    child: &mut spawn::Child,
    to: File,
    mut from: File,
    data: &[u8],
    largest: (u32, u32),
    stop: &AtomicBool,
) -> Option<(Raster, Bytes)> {
    let deadline = Instant::now() + DECODE_TIME;
    let mut to = Some(to);
    let (mut left, mut part) = (data, vec![0; 1 << 16]);
    let most = (largest.0 as usize).checked_mul(largest.1 as usize)?.checked_mul(4)?;
    let mut answer = Bytes::with_room(most.checked_add(Raster::HEADER + part.len())?)?;
    let whole = |answer: Bytes| Some((Raster::about_whole(&answer, largest)?, answer));
    // One byte more than expected is enough to see that the answer is wrong.
    let mut expected = Raster::HEADER;
    loop {
        if stop.load(Ordering::Relaxed) || Instant::now() >= deadline {
            return None;
        }
        // Asked before reading: what the process has written is then all there.
        let gone = child.gone()?;
        loop {
            match from.read(&mut part) {
                Ok(0) => return whole(answer),
                Ok(n) if answer.push(&part[..n]) => {}
                Ok(_) => return None,
                Err(e) if e.kind() == ErrorKind::Interrupted => continue,
                Err(e) if e.kind() == ErrorKind::WouldBlock => break,
                Err(_) => return None,
            }
            if expected == Raster::HEADER && answer.len() >= expected {
                expected += Raster::about(&answer, largest)?.length();
            }
            if answer.len() > expected {
                return None;
            }
        }
        if gone {
            return whole(answer);
        }
        while let Some(pipe) = to.as_mut() {
            match pipe.write(left) {
                Ok(n) => left = &left[n..],
                Err(e) if e.kind() == ErrorKind::Interrupted => continue,
                Err(e) if e.kind() == ErrorKind::WouldBlock => break,
                // It wants no more. The answer may still be there.
                Err(_) => left = &[],
            }
            if left.is_empty() {
                to = None;
            }
        }
        let wait = |fd, events| Poll { fd, events, revents: 0 };
        // A negative number is skipped.
        let mut fds = [wait(from.as_raw_fd(), POLLIN), wait(to.as_ref().map_or(-1, |t| t.as_raw_fd()), POLLOUT)];
        // SAFETY: two structures, as said.
        unsafe { poll(fds.as_mut_ptr(), 2, STOP_TIME.as_millis() as c_int) };
    }
}
