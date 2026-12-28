//! For tests with a limit of time. The time on the clock grows while a test waits for its turn behind the others, so
//! they count the time of their thread on a processor. It does not say how fast the machine is: for that, `linear`
//! compares a work with a shorter one on the same machine.

use std::time::Duration;

/// How long this thread has been on a processor.
pub fn thread_time() -> Duration {
    #[repr(C)]
    struct TimeSpec {
        seconds: i64,
        nanos: i64,
    }
    extern "C" {
        fn clock_gettime(clock: u32, time: *mut TimeSpec) -> i32;
    }
    const THREAD_CPUTIME_ID: u32 = 16;
    let mut t = TimeSpec { seconds: 0, nanos: 0 };
    // SAFETY: `TimeSpec` is `timespec` of 64-bit macOS, and the call only writes there.
    assert_eq!(unsafe { clock_gettime(THREAD_CPUTIME_ID, &mut t) }, 0);
    Duration::new(t.seconds as u64, t.nanos as u32)
}

/// What `work` took of this thread. Work that it gives to other threads does not count.
pub fn took(work: impl FnOnce()) -> Duration {
    let start = thread_time();
    work();
    thread_time() - start
}

/// The time of `work` grows with the size no faster than the size: for a size four times larger it takes about 4 times
/// longer, and about 16 times if it grows as the square.
#[track_caller]
pub fn linear<T>(what: &str, size: usize, make: impl Fn(usize) -> T, work: impl Fn(&T)) {
    let (small, large) = (make(size), make(4 * size));
    // In turns, and the best of each: a processor may be slower for a while.
    let (mut short, mut long) = (Duration::MAX, Duration::MAX);
    for _ in 0..5 {
        short = short.min(took(|| work(&small)));
        long = long.min(took(|| work(&large)));
    }
    assert!(long < short * 10, "{what}: {short:?} for {size}, {long:?} for {}", 4 * size);
}
