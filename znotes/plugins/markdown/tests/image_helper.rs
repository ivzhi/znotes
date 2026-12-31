//! `znotes-markdown-image`, the process that decodes images, as the plugin starts it.

#[path = "../src/raster.rs"]
#[allow(dead_code)]
mod raster;
#[path = "../src/spawn.rs"]
mod spawn;

use objc2::rc::Retained;
use objc2::AnyThread;
use objc2_app_kit::*;
use objc2_foundation::*;
use raster::Raster;
use std::ffi::{c_char, c_int, c_void};
use std::io::Write;
use std::net::TcpListener;
use std::os::fd::AsRawFd;
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Command, Output, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

const PROGRAM: &str = env!("CARGO_BIN_EXE_znotes-markdown-image");

extern "C" {
    fn fcntl(fd: c_int, command: c_int, ...) -> c_int;
    fn proc_pidinfo(pid: c_int, what: c_int, arg: u64, buffer: *mut c_void, size: c_int) -> c_int;
    fn sandbox_check(pid: c_int, operation: *const c_char, kind: c_int, ...) -> c_int;
}

/// What started the tests may have left files open, as the runner of GitHub does: the program would refuse to work.
fn without_other_files(command: &mut Command) -> &mut Command {
    // SAFETY: between `fork` and `exec` it only sets a flag of files: FD_CLOEXEC.
    unsafe {
        command.pre_exec(|| {
            (3..256).for_each(|fd| _ = fcntl(fd, 2, 1));
            Ok(())
        })
    }
}

fn run(data: &[u8], (width, height): (u32, u32)) -> Output {
    let mut child = without_other_files(&mut Command::new(PROGRAM))
        .args([width.to_string(), height.to_string()])
        .env_clear()
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let mut to = child.stdin.take().unwrap();
    let data = data.to_vec();
    let write = std::thread::spawn(move || to.write_all(&data));
    let output = child.wait_with_output().unwrap();
    let _ = write.join().unwrap(); // it may have ended without reading all
    output
}

fn decode(data: &[u8], largest: (u32, u32)) -> Option<Raster> {
    let output = run(data, largest);
    let raster = Raster::read(output.stdout, largest);
    assert_eq!(raster.is_some(), output.status.success());
    raster
}

fn bitmap(w: isize, h: isize) -> Retained<NSBitmapImageRep> {
    unsafe {
        NSBitmapImageRep::initWithBitmapDataPlanes_pixelsWide_pixelsHigh_bitsPerSample_samplesPerPixel_hasAlpha_isPlanar_colorSpaceName_bytesPerRow_bitsPerPixel(
            NSBitmapImageRep::alloc(), std::ptr::null_mut(), w, h, 8, 4, true, false, NSDeviceRGBColorSpace, w * 4, 32,
        ).unwrap()
    }
}

/// Every pixel is `color(x, y)`: red, green, blue and alpha.
fn picture(
    w: isize,
    h: isize,
    space: &NSColorSpace,
    color: impl Fn(isize, isize) -> [u8; 4],
) -> Retained<NSBitmapImageRep> {
    let rep = bitmap(w, h);
    let to = unsafe { std::slice::from_raw_parts_mut(rep.bitmapData(), (w * h * 4) as usize) };
    for (i, pixel) in to.chunks_exact_mut(4).enumerate() {
        pixel.copy_from_slice(&color(i as isize % w, i as isize / w));
    }
    rep.bitmapImageRepByRetaggingWithColorSpace(space).unwrap()
}

fn file(rep: &NSBitmapImageRep, format: NSBitmapImageFileType) -> Vec<u8> {
    unsafe { rep.representationUsingType_properties(format, &NSDictionary::new()) }.unwrap().to_vec()
}

fn png(w: isize, h: isize) -> Vec<u8> {
    file(&picture(w, h, &NSColorSpace::sRGBColorSpace(), |_, _| [10, 200, 30, 255]), NSBitmapImageFileType::PNG)
}

/// The color at a point, 0…1 across and down.
fn color(r: &Raster, x: f64, y: f64) -> [u8; 4] {
    let at = (f64::from(r.height) * y) as usize * r.width as usize + (f64::from(r.width) * x) as usize;
    r.pixels[at * 4..at * 4 + 4].try_into().unwrap()
}

fn near(a: [u8; 4], b: [u8; 4]) -> bool {
    a.iter().zip(b).all(|(a, b)| a.abs_diff(b) <= 12)
}

fn svg(width: u32, height: u32, more: &str) -> Vec<u8> {
    format!("<?xml version=\"1.0\"?>\n<svg xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\" width=\"{width}\" height=\"{height}\"><rect width=\"{width}\" height=\"{height}\" fill=\"#f00\"/>{more}</svg>").into_bytes()
}

#[test]
fn images_are_made_as_small_as_they_are_shown() {
    let png = png(400, 100);
    for (largest, pixels, whole) in [
        ((1000, 1000), (400, 100), true), // never larger than itself
        ((400, 100), (400, 100), true),
        ((200, 1000), (200, 50), false),
        ((1000, 10), (40, 10), false),
        ((1, 1), (1, 1), false),
    ] {
        let r = decode(&png, largest).unwrap();
        assert_eq!(
            (r.size, (r.width, r.height), r.whole, r.wide),
            ((400.0, 100.0), pixels, whole, false),
            "{largest:?}"
        );
        assert!(near(color(&r, 0.5, 0.5), [10, 200, 30, 255]));
    }
    for (largest, pixels, whole) in [
        ((1000, 1000), (80, 40), true), // twice as many pixels as points
        ((50, 1000), (50, 25), false),
        ((1000, 10), (20, 10), false),
    ] {
        let r = decode(&svg(40, 20, ""), largest).unwrap();
        assert_eq!((r.size, (r.width, r.height), r.whole), ((40.0, 20.0), pixels, whole), "{largest:?}");
        assert!(near(color(&r, 0.5, 0.5), [255, 0, 0, 255]));
    }
}

/// 4 of the plan: a narrow and very high image takes as little as it needs on the screen.
#[test]
fn high_images() {
    let largest = (3200, 2000);
    for data in [svg(800, 31_000, ""), png(1600, 60_000)] {
        // An answer at all says that the process stayed within its limits of memory and of processor time.
        let r = decode(&data, largest).unwrap();
        assert!(r.height == 2000 && (51..=54).contains(&r.width), "{}×{}", r.width, r.height);
    }
}

/// 19: the size is known from the header, before anything is decoded.
#[test]
fn what_cannot_be_shown() {
    let sized = |w: u32, h: u32| {
        let mut data = png(1, 1);
        data[16..20].copy_from_slice(&w.to_be_bytes());
        data[20..24].copy_from_slice(&h.to_be_bytes());
        let crc = data[12..29].iter().fold(!0u32, |c, b| {
            (0..8).fold(c ^ u32::from(*b), |c, _| if c & 1 == 1 { c >> 1 ^ 0xEDB8_8320 } else { c >> 1 })
        });
        data[29..33].copy_from_slice(&(!crc).to_be_bytes());
        data
    };
    assert!(decode(&sized(1, 1), (100, 100)).is_some(), "the header is still good");
    assert!(decode(&sized(20_000, 20_000), (100, 100)).is_none());
    for data in [&b"not an image"[..], b"", b"<html>", b"<svg"] {
        assert!(decode(data, (100, 100)).is_none());
    }
    for args in [&[][..], &["1"], &["0", "1"], &["1", "x"], &["1", "1", "1"]] {
        let output = Command::new(PROGRAM).args(args).stdin(Stdio::null()).output().unwrap();
        assert_eq!((output.status.code(), output.stdout.len()), (Some(64), 0), "{args:?}");
    }
}

/// 8 of the plan: the colors of a wide space stay, and a photo turned by the camera stands right.
#[test]
fn photos() {
    let p3 = NSColorSpace::displayP3ColorSpace();
    let data = file(&picture(20, 10, &p3, |_, _| [255, 0, 0, 255]), NSBitmapImageFileType::PNG);
    let r = decode(&data, (100, 100)).unwrap();
    assert!(r.wide && near(color(&r, 0.5, 0.5), [255, 0, 0, 255]), "the brightest red of Display P3");

    // Red on the left, blue on the right. "6": to be turned clockwise, so that the left side is on the top.
    let half = |x, _| if x < 40 { [255, 0, 0, 255] } else { [0, 0, 255, 255] };
    let mut data = file(&picture(80, 40, &NSColorSpace::sRGBColorSpace(), half), NSBitmapImageFileType::JPEG);
    let exif = b"\xff\xe1\x00\x22Exif\0\0MM\0\x2a\0\0\0\x08\0\x01\x01\x12\0\x03\0\0\0\x01\0\x06\0\0\0\0\0\0";
    data.splice(2..2, exif.iter().copied());
    for largest in [(1000, 1000), (20, 1000), (1000, 40)] {
        let r = decode(&data, largest).unwrap();
        assert_eq!((r.size, r.height), ((40.0, 80.0), r.width * 2), "{largest:?}");
        assert!(near(color(&r, 0.5, 0.2), [254, 0, 0, 255]) && near(color(&r, 0.5, 0.8), [0, 0, 254, 255]));
    }

    // What is transparent stays so, multiplied by alpha.
    let half = |x, _| if x < 10 { [0, 0, 0, 0] } else { [128, 0, 0, 128] };
    let data = file(&picture(20, 10, &NSColorSpace::sRGBColorSpace(), half), NSBitmapImageFileType::PNG);
    let r = decode(&data, (100, 100)).unwrap();
    assert!(near(color(&r, 0.2, 0.5), [0; 4]) && near(color(&r, 0.8, 0.5), [128, 0, 0, 128]));
}

/// Nothing an SVG refers to is asked for.
#[test]
fn no_requests() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let (port, count) = (listener.local_addr().unwrap().port(), Arc::new(AtomicUsize::new(0)));
    let counter = count.clone();
    std::thread::spawn(move || {
        for _ in listener.incoming() {
            counter.fetch_add(1, Ordering::Relaxed);
        }
    });
    let more = format!(
        "<image xlink:href=\"http://127.0.0.1:{port}/a.png\" width=\"9\" height=\"9\"/><use href=\"http://127.0.0.1:{port}/b.svg#x\"/>\
         <style>@import url(http://127.0.0.1:{port}/c.css);</style>"
    );
    assert!(decode(&svg(40, 20, &more), (100, 100)).is_some());
    std::thread::sleep(Duration::from_millis(200));
    assert_eq!(count.load(Ordering::Relaxed), 0);
}

/// 5 of the plan: the process ends itself.
#[test]
fn limits() {
    // No time of the clock here: it depends on what else the machine does. The way the process ends says which limit worked.
    // Every group is ten of the one before. The memory is full long before the time of the processor is over. Five levels:
    // past the limit it grows slowly. With more it takes gigabytes in a moment, and when the program is a little late
    // to look, or the machine is short of memory, the system kills it first.
    let path = "L1 1L2 0".repeat(1000);
    let mut groups = format!("<g id=\"a0\"><path d=\"M0 0{path}Z\" fill-opacity=\".1\"/></g>");
    for level in 1..=5 {
        groups += &format!("<g id=\"a{level}\">{}</g>", format!("<use href=\"#a{}\"/>", level - 1).repeat(10));
    }
    use std::os::unix::process::ExitStatusExt;
    let ended = || {
        let output = run(&svg(40, 20, &groups), (800, 600));
        (output.status.code(), output.status.signal(), output.stdout.len())
    };
    // SIGKILL is never of the program: the system had no memory for it, which says nothing about the limit.
    let ended = (0..3).map(|_| ended()).find(|e| e.1 != Some(9));
    assert_eq!(ended, Some((Some(2), None, 0)), "too much memory; None: the system killed it every time");

    // Little memory and much work: large areas one over another.
    let layers = "<path d=\"M0 0H2000V2000H0Z\" fill=\"#00f\" fill-opacity=\".01\"/>".repeat(100_000);
    let output = run(&svg(2000, 2000, &layers), (4000, 4000));
    assert_eq!((output.status.signal(), output.stdout.len()), (Some(24), 0), "SIGXCPU: too much time");
}

/// 3 of the plan: it does not outlive znotes, even when there is nothing to do.
#[test]
fn ends_with_its_parent() {
    // The shell starts it with an input that never ends, says its number and goes away.
    let script = "sleep 30 | \"$0\" 10 10 >/dev/null & sleep 1; pgrep -P $$ -f \"$0\"";
    let mut shell = Command::new("/bin/sh");
    let output = without_other_files(&mut shell).args(["-c", script, PROGRAM]).stderr(Stdio::null()).output().unwrap();
    let pid = String::from_utf8(output.stdout).unwrap().lines().last().unwrap_or_default().to_string();
    assert!(!pid.is_empty(), "it has started");
    let alive = || Command::new("/bin/kill").args(["-0", &pid]).stderr(Stdio::null()).status().unwrap().success();
    let start = Instant::now();
    while alive() && start.elapsed() < Duration::from_secs(5) {
        std::thread::sleep(Duration::from_millis(20));
    }
    assert!(!alive());
}

/// Red on the left, blue on the right: formats that are decoded with hardware of the machine, and an effect of an SVG
/// that the GPU makes. In the sandbox each of them needs something of its own.
#[test]
fn formats_that_need_more() {
    let svg = b"<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"64\" height=\"40\">\
        <filter id=\"b\"><feGaussianBlur stdDeviation=\"1\"/></filter><g filter=\"url(#b)\">\
        <rect width=\"32\" height=\"40\" fill=\"#f00\"/><rect x=\"32\" width=\"32\" height=\"40\" fill=\"#00f\"/></g></svg>";
    for (name, data) in [
        ("HEIC", &include_bytes!("images/halves.heic")[..]),
        ("AVIF", include_bytes!("images/halves.avif")),
        ("WebP", include_bytes!("images/halves.webp")),
        ("SVG", svg),
    ] {
        let r = decode(data, (1000, 1000)).unwrap_or_else(|| panic!("{name}: {:?}", run(data, (1000, 1000))));
        assert_eq!(r.size, (64.0, 40.0), "{name}");
        let near = |a: [u8; 4], b: [u8; 4]| a.iter().zip(b).all(|(a, b)| a.abs_diff(b) <= 40);
        assert!(near(color(&r, 0.25, 0.5), [255, 0, 0, 255]), "{name}: {:?}", color(&r, 0.25, 0.5));
        assert!(near(color(&r, 0.75, 0.5), [0, 0, 255, 255]), "{name}: {:?}", color(&r, 0.75, 0.5));
    }
}

/// Numbers of the files a process has open.
fn open_files(pid: c_int) -> Vec<i32> {
    let mut files = [[-1i32; 2]; 256];
    // SAFETY: the buffer is as long as said: a list of `proc_fdinfo`.
    let used = unsafe { proc_pidinfo(pid, 1, 0, files.as_mut_ptr().cast(), size_of_val(&files) as c_int) };
    let mut out: Vec<i32> = files[..used.max(0) as usize / 8].iter().map(|f| f[0]).collect();
    out.sort_unstable();
    out
}

fn wait(mut what: impl FnMut() -> bool) -> bool {
    (0..1000).any(|_| what() || (std::thread::sleep(Duration::from_millis(10)), false).1)
}

/// Started as the plugin starts it, while it waits for the image: three open files and a sandbox that refuses all the
/// rest. znotes has files open; the program must get none of them, whatever is wrong with their flags.
#[test]
fn what_the_program_is_given() {
    let file = std::fs::File::open("/etc/hosts").unwrap();
    // SAFETY: the flag that closes the file in new processes is taken away.
    assert_eq!(unsafe { fcntl(file.as_raw_fd(), 2, 0) }, 0);
    let (mut child, to, _from) = spawn::start(Path::new(PROGRAM), &[c"10", c"10"], &[]).unwrap();
    let found = Command::new("/usr/bin/pgrep")
        .args(["-P", &std::process::id().to_string(), "-f", "znotes-markdown-image 10 10$"])
        .output()
        .unwrap();
    let pid: c_int = String::from_utf8(found.stdout).unwrap().trim().parse().unwrap();
    // SAFETY: no operation: whether there is a sandbox at all.
    assert!(wait(|| unsafe { sandbox_check(pid, std::ptr::null(), 0) } == 1), "no sandbox");
    assert!(wait(|| open_files(pid) == [0, 1, 2]), "{:?}", open_files(pid));

    // SAFETY: names that end with a zero. 1: a path, 2: a service.
    let allowed = |operation: &std::ffi::CStr, kind: c_int, what: &std::ffi::CStr| unsafe {
        sandbox_check(pid, operation.as_ptr(), kind, what.as_ptr()) == 0
    };
    let mut wrong = Vec::new();
    for operation in [
        c"network-outbound",
        c"network-bind",
        c"process-exec",
        c"process-fork",
        c"signal",
        c"appleevent-send",
        c"lsopen",
        c"file-write-create",
        c"file-write-data",
        c"mach-register",
        c"user-preference-read",
        c"user-preference-write",
    ] {
        if allowed(operation, 0, c"") {
            wrong.push(format!("{operation:?}"));
        }
    }
    for path in [c"/etc/hosts", c"/private/etc/passwd", c"/private/var/db"] {
        if allowed(c"file-read-data", 1, path) {
            wrong.push(format!("reading {path:?}"));
        }
    }
    for service in [c"com.apple.pasteboard.1", c"com.apple.coreservices.launchservicesd", c"com.apple.SecurityServer"] {
        if allowed(c"mach-lookup", 2, service) {
            wrong.push(format!("{service:?}"));
        }
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
    assert!(child.gone() == Some(false), "it waits for the image");
    drop(to);
    assert!(wait(|| child.gone() == Some(true)));

    // With something more it refuses to start: here the shell does not close a file.
    let output = Command::new("/bin/sh").args(["-c", "exec \"$0\" 5 5 5</etc/hosts", PROGRAM]).output().unwrap();
    assert_eq!((output.status.code(), output.stdout.len()), (Some(2), 0), "{output:?}");
}
