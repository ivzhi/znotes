//! Decodes one image for the Markdown plugin and exits: `znotes-markdown-image <width> <height>`, the largest size in
//! pixels. The file comes on the standard input, the answer (`raster::Raster`) goes to the standard output.
//! Without an answer the image cannot be shown.
//!
//! The file may come from anywhere. So by the time its first byte is read, the process cannot open files, reach the
//! network or start programs.

#[path = "../decode.rs"]
mod decode;
#[path = "../jail.rs"]
mod jail;
#[path = "../raster.rs"]
#[allow(dead_code)] // the plugin reads what is written here
mod raster;

use std::ffi::c_int;
use std::fs::File;
use std::io::Read;
use std::os::fd::FromRawFd;
use std::path::Path;
use std::process::ExitCode;
use std::time::Duration;

/// Time of the processor in seconds.
const TIME: u64 = 5;
/// Memory in bytes, as Activity Monitor counts it.
const MEMORY: u64 = 512 << 20;
/// As in `images`: the plugin gives no larger files.
const LARGEST_FILE: u64 = 50 << 20;

/// Nothing but what ImageIO and AppKit need: without any of these an image of some format is not shown, or looks
/// different. `None`: a path that cannot be written into a profile.
fn profile() -> Option<String> {
    // The sandbox asks about real paths, and about every link on the way to them.
    let started = std::env::current_exe().ok()?;
    let real = started.canonicalize().ok()?;
    let home = std::env::home_dir()?;
    let home = home.canonicalize().unwrap_or(home);
    let text = |path: &Path| Some(path.to_str()?.replace('\\', "\\\\").replace('"', "\\\""));
    let mut about = String::new();
    for program in [&started, &real] {
        let (folder, program) = (text(program.parent()?)?, text(program)?);
        about += &format!(r#" (literal "{program}") (literal "{folder}") (path-ancestors "{program}")"#);
    }
    let home = text(&home)?;
    Some(format!(
        r##"(version 1)
(deny default)
; Core Foundation asks what the program and its folder are, to find out what kind of bundle it is in
(allow file-read-metadata{about})

; HEIC and AVIF: the decoder of video of macOS
(allow mach-lookup (global-name "com.apple.coremedia.videodecoder"))
; HEIC and AVIF: its plug-ins
(allow file-read* (subpath "/System/Library/Video/Plug-Ins"))
; HEIC and AVIF: the decoded picture is in memory shared with the hardware
(allow iokit-open (iokit-user-client-class "IOSurfaceRootUserClient"))
; HEIC and AVIF: the hardware that converts and scales such pictures
(allow iokit-open (iokit-user-client-class "IOSurfaceAcceleratorClient"))
; HEIC and AVIF: the size of the memory, without which the driver of the GPU stops the program
(allow sysctl-read (sysctl-name "hw.memsize"))
; whether this is a virtual machine: the driver of the GPU asks, to choose its way
(allow sysctl-read (sysctl-name "kern.hv_vmm_present"))

; SVG: how AppKit looks; it draws no SVG without it
(allow file-read* (subpath "/System/Library/CoreServices/SystemAppearance.bundle"))
; effects of an SVG, such as blur, are made by the GPU
(allow iokit-open (iokit-user-client-class "AGXDeviceUserClient"))
; its driver
(allow file-read* (subpath "/System/Library/Extensions"))
; its programs that come with macOS (MetalPerformanceShaders)
(allow file-read* (subpath "/System/Library/Frameworks"))
; the service that makes programs for it
(allow mach-lookup (global-name "com.apple.MTLCompilerService"))

; text of an SVG: fonts of macOS
(allow file-read* (subpath "/System/Library/Fonts"))
; fonts of macOS that are downloaded when they are needed
(allow file-read* (regex #"^/System/Library/AssetsV2/com_apple_MobileAsset_Font[0-9]*/"))
; fonts installed for all users
(allow file-read* (subpath "/Library/Fonts"))
; fonts of this user
(allow file-read* (subpath "{home}/Library/Fonts"))
; the service that says where the file of a font is
(allow mach-lookup (global-name "com.apple.fonts"))
; data of Unicode: without it some pixels of text differ
(allow file-read* (subpath "/usr/share/icu"))
"##
    ))
}

#[repr(C)]
struct Limit {
    now: u64,
    most: u64,
}

const RLIMIT_CPU: c_int = 0;

extern "C" {
    fn setrlimit(what: c_int, limit: *const Limit) -> c_int;
    fn dup(file: c_int) -> c_int;
    fn dup2(from: c_int, to: c_int) -> c_int;
}

/// The process ends itself when the image needs too much, or when znotes is gone.
fn set_limits() -> bool {
    // SAFETY: a plain call of the system with a structure of its own type.
    let limited = unsafe { setrlimit(RLIMIT_CPU, &Limit { now: TIME, most: TIME }) == 0 };
    limited && jail::watch(MEMORY, Duration::from_millis(10), 2)
}

/// The standard output, for the answer alone. What else is printed there from now on goes where errors go: frameworks of
/// macOS print too, as the decoder of HEIC and AVIF does on Intel, and the plugin takes no answer with anything more.
fn answer_alone() -> Option<File> {
    // SAFETY: plain calls of the system. The new file has one owner.
    unsafe {
        let answer = dup(1);
        (answer > 2 && dup2(2, 1) == 1).then(|| File::from_raw_fd(answer))
    }
}

fn main() -> ExitCode {
    let mut sizes = std::env::args().skip(1).map(|a| a.parse::<u32>().ok().filter(|n| *n > 0));
    let (Some(Some(width)), Some(Some(height)), None) = (sizes.next(), sizes.next(), sizes.next()) else {
        eprintln!("usage: {} <width> <height> <image >pixels", raster::PROGRAM);
        return ExitCode::from(64);
    };
    if !jail::only_pipes() {
        eprintln!("{}: something is open besides the standard input and output", raster::PROGRAM);
        return ExitCode::from(2);
    }
    if !set_limits() {
        return ExitCode::from(2);
    }
    let jailed = profile().ok_or_else(|| "no profile for these paths".to_string()).and_then(|p| jail::enter(&p));
    if let Err(e) = jailed {
        eprintln!("{}: {e}", raster::PROGRAM);
        return ExitCode::from(2);
    }
    let mut file = Vec::new();
    if std::io::stdin().lock().take(LARGEST_FILE).read_to_end(&mut file).is_err() {
        return ExitCode::FAILURE;
    }
    // Only now: while it waits for the image it has no more than the three files.
    let Some(mut answer) = answer_alone() else {
        return ExitCode::from(2);
    };
    let raster = objc2::rc::autoreleasepool(|_| decode::decode(&file, (width, height)));
    match raster.map(|r| r.write(&mut answer)) {
        Some(Ok(())) => ExitCode::SUCCESS,
        _ => ExitCode::FAILURE,
    }
}

/// What a process can do after `jail::enter`. tests/image_helper.rs checks the built program from outside.
#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::{c_char, CString};
    use std::io::Error;
    use std::net::{TcpListener, TcpStream};
    use std::process::{Command, Stdio};

    extern "C" {
        static bootstrap_port: u32;
        fn bootstrap_look_up(port: u32, name: *const c_char, to: *mut u32) -> c_int;
        fn kill(pid: c_int, signal: c_int) -> c_int;
        fn getppid() -> c_int;
    }

    /// The clipboard, opening of addresses and programs, AppleEvents, settings, passwords, the screen and names of hosts.
    const SERVICES: [&str; 8] = [
        "com.apple.pasteboard.1",
        "com.apple.coreservices.launchservicesd",
        "com.apple.lsd.open",
        "com.apple.coreservices.appleevents",
        "com.apple.cfprefsd.daemon",
        "com.apple.SecurityServer",
        "com.apple.windowserver.active",
        "com.apple.dnssd.service",
    ];

    fn service(name: &str) -> bool {
        let (name, mut port) = (CString::new(name).unwrap(), 0);
        // SAFETY: a name that ends with a zero and a place for a number.
        unsafe { bootstrap_look_up(bootstrap_port, name.as_ptr(), &raw mut port) == 0 }
    }

    #[test]
    fn nothing_is_allowed_inside() {
        // The sandbox cannot be left, so the test goes on in a process of its own.
        const AGAIN: &str = "ZNOTES_TEST_JAIL";
        if std::env::var_os(AGAIN).is_none() {
            let mut again = Command::new(std::env::current_exe().unwrap());
            again.args(["--exact", "tests::nothing_is_allowed_inside", "--nocapture"]).env(AGAIN, "1");
            let output = again.stdin(Stdio::null()).output().unwrap();
            assert!(output.status.success(), "{output:?}");
            return;
        }
        let home = std::env::var("HOME").unwrap();
        let own = std::env::current_exe().unwrap().into_os_string().into_string().unwrap();
        assert!([&home, &own].iter().all(|p| std::fs::File::open(p).is_ok()));
        let before = SERVICES.iter().filter(|s| service(s)).count();
        assert!(before >= 4, "the names are right: {before}");
        // A runner of GitHub may have no folder for fonts of the user: a file in it would be missing, not refused.
        std::fs::create_dir_all(format!("{home}/Library/Fonts")).unwrap();
        let programs = ["/usr/bin/true", "/usr/bin/open", "/bin/sh"];
        // With the files that are open already: a new one would be refused before the program is.
        let run = |program: &str| Command::new(program).status();
        for program in programs {
            assert!(run(program).is_ok(), "{program}");
        }
        jail::enter(&profile().unwrap()).unwrap();

        // Everything that is wrong is told at once: versions of macOS differ.
        let mut wrong = Vec::new();
        let mut refused = |what: &str, error: Option<Error>| {
            let code = error.map(|e| e.raw_os_error());
            if code != Some(Some(1)) {
                wrong.push(format!("{what}: {code:?}"));
            }
        };
        for path in ["/etc/hosts", "/etc/passwd", &home, &own] {
            refused(path, std::fs::File::open(path).err());
        }
        refused("a list of files", std::fs::read_dir(&home).err());
        for path in ["/tmp/znotes-test", &format!("{home}/znotes-test"), &format!("{home}/Library/Fonts/znotes-test")] {
            refused(path, std::fs::File::create(path).err());
        }
        for address in ["127.0.0.1:80", "1.1.1.1:443", "[::1]:80"] {
            refused(address, TcpStream::connect(address).err());
        }
        refused("a server", TcpListener::bind("127.0.0.1:0").err());
        // SAFETY: signal 0 only asks.
        refused("a signal", unsafe { (kill(getppid(), 0) != 0).then(Error::last_os_error) });
        // The code differs between versions of macOS. That they have just been started says enough.
        wrong.extend(programs.iter().filter_map(|p| run(p).ok().map(|status| format!("{p}: {status}"))));
        wrong.extend(SERVICES.iter().filter(|s| service(s)).map(|s| s.to_string()));
        assert!(wrong.is_empty(), "{wrong:#?}");
        // Fonts are still there.
        assert!(std::fs::read_dir("/System/Library/Fonts").is_ok_and(|d| d.count() > 0));
    }
}
