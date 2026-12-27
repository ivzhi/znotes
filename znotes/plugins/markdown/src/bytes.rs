//! Memory for whole files and pixels, straight from the system. It goes back the moment it is dropped, while malloc keeps
//! dozens of large buffers that are free: after a scroll through many images they would be hundreds of megabytes.

use std::ffi::{c_int, c_void};
use std::io::{ErrorKind, Read, Result};
use std::ops::Deref;
use std::ptr::{null_mut, NonNull};

const PROT_READ_WRITE: c_int = 3;
const MAP_PRIVATE_ANON: c_int = 0x1002;

extern "C" {
    fn mmap(at: *mut c_void, length: usize, access: c_int, flags: c_int, fd: c_int, offset: i64) -> *mut c_void;
    fn munmap(at: *mut c_void, length: usize) -> c_int;
    fn getpagesize() -> c_int;
}

pub struct Bytes {
    at: NonNull<u8>,
    length: usize,
    room: usize,
}

// SAFETY: the memory has one owner and is changed only through `&mut`.
unsafe impl Send for Bytes {}
unsafe impl Sync for Bytes {}

impl Bytes {
    /// Empty, for `room` bytes at most. Only what is written takes memory. `None`: there are no addresses for so many.
    pub fn with_room(room: usize) -> Option<Bytes> {
        // SAFETY: a new mapping of its own; its bytes are zeros.
        let at = unsafe { mmap(null_mut(), room.max(1), PROT_READ_WRITE, MAP_PRIVATE_ANON, -1, 0) };
        // MAP_FAILED is -1.
        (at as isize != -1).then_some(())?;
        Some(Bytes { at: NonNull::new(at.cast())?, length: 0, room: room.max(1) })
    }

    fn free(&mut self) -> &mut [u8] {
        // SAFETY: the rest of the mapping, which nobody else refers to.
        unsafe { std::slice::from_raw_parts_mut(self.at.as_ptr().add(self.length), self.room - self.length) }
    }

    /// `false`: there is no room for that, and nothing is added.
    pub fn push(&mut self, part: &[u8]) -> bool {
        let fits = self.free().get_mut(..part.len()).map(|free| free.copy_from_slice(part)).is_some();
        if fits {
            self.length += part.len();
        }
        fits
    }

    /// Reads to the end, or until there is no more room.
    pub fn fill(&mut self, from: &mut impl Read) -> Result<()> {
        while self.length < self.room {
            match from.read(self.free()) {
                Ok(0) => break,
                Ok(n) => self.length += n.min(self.room - self.length),
                Err(e) if e.kind() == ErrorKind::Interrupted => {}
                Err(e) => return Err(e),
            }
        }
        Ok(())
    }

    /// Gives back the addresses that were not needed.
    pub fn finished(mut self) -> Bytes {
        // SAFETY: a plain call.
        let page = unsafe { getpagesize() } as usize;
        let (used, all) = (self.length.max(1).next_multiple_of(page), self.room.next_multiple_of(page));
        // SAFETY: whole pages at the end of the mapping, with nothing written to them.
        if used < all && unsafe { munmap(self.at.as_ptr().add(used).cast(), all - used) } == 0 {
            self.room = used;
        }
        self
    }
}

impl Deref for Bytes {
    type Target = [u8];

    fn deref(&self) -> &[u8] {
        // SAFETY: the part of the mapping that has been written.
        unsafe { std::slice::from_raw_parts(self.at.as_ptr(), self.length) }
    }
}

impl Drop for Bytes {
    fn drop(&mut self) {
        // SAFETY: the mapping of this value; the system rounds its length up to whole pages.
        unsafe { munmap(self.at.as_ptr().cast(), self.room) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn no_more_than_there_is_room_for() {
        let mut b = Bytes::with_room(5).unwrap();
        assert!(b.is_empty() && b.push(b"abc") && !b.push(b"def") && b.push(b"de") && !b.push(b"f") && b.push(b""));
        assert_eq!(*b, *b"abcde");
        let mut b = Bytes::with_room(100_000).unwrap();
        b.fill(&mut &b"abc"[..]).unwrap();
        let mut b = b.finished();
        assert_eq!(*b, *b"abc");
        assert!(b.room < 100_000 && !b.push(&vec![0; b.room]) && b.push(b"d"));
        let mut full = Bytes::with_room(4).unwrap();
        full.fill(&mut &b"abcdef"[..]).unwrap();
        assert_eq!(*full.finished(), *b"abcd");
        assert!(Bytes::with_room(0).unwrap().finished().is_empty());
        assert!(Bytes::with_room(usize::MAX / 2).is_none());
    }
}
