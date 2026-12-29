//! Images for the formatted text: downloads and decoding, both in the background and both with limits.
//!
//! Both belong to the main thread. What is finished comes back through a sink and has to be given to `finished`.
//! What to load next is decided in `wysiwyg`.

use crate::bytes::Bytes;
use crate::raster::{Raster, PROGRAM};
use crate::spawn;
use block2::DynBlock;
use objc2::rc::{autoreleasepool, Retained};
use objc2::runtime::ProtocolObject;
use objc2::{define_class, msg_send, AnyThread, DefinedClass};
use objc2_app_kit::*;
use objc2_foundation::*;
use std::collections::{HashMap, VecDeque};
use std::ffi::{c_char, c_int, c_short, c_void, CStr, CString, OsStr};
use std::fs::File;
use std::io::{ErrorKind, Read, Write};
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::ffi::OsStrExt;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{channel, Receiver, Sender};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

const DOWNLOAD_TIME: f64 = 30.0;
const REDIRECTS: usize = 10;
/// Processes at once, for all tabs together.
const DECODERS: usize = 2;
/// An image that takes longer is not shown. The process ends itself after 5 s of work, but other programs may keep the
/// processor busy.
const DECODE_TIME: Duration = Duration::from_secs(10);
/// How soon a process that nobody needs any more is stopped.
const STOP_TIME: Duration = Duration::from_millis(20);

// ---- Addresses -----------------------------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Address {
    Web,
    Local,
    /// `data:`, `file:` and the like: a frame, as on the page.
    Other,
}

pub fn address(url: &str) -> Address {
    let url = url.trim();
    let scheme = url.split(['/', '?', '#']).next().and_then(|s| s.split_once(':')).map(|s| s.0.to_ascii_lowercase());
    match scheme.as_deref() {
        Some("http" | "https") => Address::Web,
        Some(_) => Address::Other,
        None if url.is_empty() => Address::Other,
        None => Address::Local,
    }
}

// ---- Downloads -----------------------------------------------------------------------------------------------

/// What a download has come to.
pub enum Loaded {
    Data(Bytes),
    /// All is well, and there is nothing in it.
    Empty,
    TooLarge,
    /// The server names another address, and nothing has been asked for there.
    Moved(String),
    Nothing,
}

/// Called on a background thread with the task of a download; `false`: the plugin is gone.
type Done = Arc<dyn Fn(u64, Loaded) -> bool + Send + Sync>;

#[derive(Debug, Clone, Copy)]
pub struct Rules {
    /// In bytes, after they are unpacked.
    pub largest: usize,
    /// Go where the server says?
    pub follow: bool,
}

struct Answer {
    task: u64,
    download: Retained<NSURLSessionDataTask>,
    data: Option<Bytes>,
    redirects: usize,
    failed: bool,
    large: bool,
    moved: Option<String>,
}

struct Ivars {
    /// By the number macOS gave the download: from before its start until it has ended.
    answers: Mutex<HashMap<usize, Answer>>,
    done: Done,
    rules: Rules,
}

impl Ivars {
    fn answers(&self) -> MutexGuard<'_, HashMap<usize, Answer>> {
        self.answers.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// A panic must not go into the code of macOS. The download fails then.
    fn change(&self, task: &NSURLSessionTask, f: impl FnOnce(&mut Answer) -> bool) -> bool {
        let good = catch_unwind(AssertUnwindSafe(|| {
            let mut answers = self.answers();
            let Some(answer) = answers.get_mut(&task.taskIdentifier()) else { return false };
            answer.failed |= !f(answer);
            !answer.failed
        }));
        let good = good.unwrap_or(false);
        if !good {
            task.cancel();
        }
        good
    }
}

define_class!(
    #[unsafe(super(NSObject))]
    #[name = "ZNMarkdownDownloads"]
    #[ivars = Ivars]
    struct Delegate;

    unsafe impl NSObjectProtocol for Delegate {}

    unsafe impl NSURLSessionDelegate for Delegate {}

    unsafe impl NSURLSessionTaskDelegate for Delegate {
        #[unsafe(method(URLSession:task:willPerformHTTPRedirection:newRequest:completionHandler:))]
        fn redirect(
            &self,
            _session: &NSURLSession,
            task: &NSURLSessionTask,
            _response: &NSHTTPURLResponse,
            request: &NSURLRequest,
            go: &DynBlock<dyn Fn(*mut NSURLRequest)>,
        ) {
            let follow = self.ivars().rules.follow;
            let good = self.ivars().change(task, |a| {
                a.redirects += 1;
                let url = request.URL().and_then(|u| u.absoluteString()).map(|u| u.to_string());
                if !follow {
                    a.moved = url;
                    return false;
                }
                a.redirects <= REDIRECTS && url.is_some_and(|u| address(&u) == Address::Web)
            });
            go.call((if good { std::ptr::from_ref(request).cast_mut() } else { std::ptr::null_mut() },));
        }

        #[unsafe(method(URLSession:task:didCompleteWithError:))]
        fn completed(&self, _session: &NSURLSession, task: &NSURLSessionTask, error: Option<&NSError>) {
            let _ = catch_unwind(AssertUnwindSafe(|| {
                let answer = self.ivars().answers().remove(&task.taskIdentifier());
                let Some(answer) = answer else { return };
                let good = error.is_none() && !answer.failed;
                let loaded = match (answer.moved, answer.data) {
                    (Some(url), _) => Loaded::Moved(url),
                    _ if answer.large => Loaded::TooLarge,
                    _ if !good => Loaded::Nothing,
                    (_, Some(data)) if !data.is_empty() => Loaded::Data(data.finished()),
                    _ => Loaded::Empty,
                };
                (self.ivars().done)(answer.task, loaded);
            }));
        }
    }

    unsafe impl NSURLSessionDataDelegate for Delegate {
        #[unsafe(method(URLSession:dataTask:didReceiveResponse:completionHandler:))]
        fn response(
            &self,
            _session: &NSURLSession,
            task: &NSURLSessionDataTask,
            response: &NSURLResponse,
            go: &DynBlock<dyn Fn(NSURLSessionResponseDisposition)>,
        ) {
            let largest = self.ivars().rules.largest as i64;
            let good = self.ivars().change(task, |a| {
                let status = response.downcast_ref::<NSHTTPURLResponse>().map(|r| r.statusCode());
                let good = status.is_some_and(|s| (200..300).contains(&s));
                a.large = good && response.expectedContentLength() > largest;
                good && !a.large
            });
            go.call((if good {
                NSURLSessionResponseDisposition::Allow
            } else {
                NSURLSessionResponseDisposition::Cancel
            },));
        }

        #[unsafe(method(URLSession:dataTask:didReceiveData:))]
        fn data(&self, _session: &NSURLSession, task: &NSURLSessionDataTask, data: &NSData) {
            let largest = self.ivars().rules.largest;
            self.ivars().change(task, |a| {
                if a.data.is_none() && !a.large {
                    a.data = Bytes::with_room(largest);
                }
                // SAFETY: nobody changes the data while it is copied.
                let part = unsafe { data.as_bytes_unchecked() };
                let good = !a.failed && a.data.as_mut().is_some_and(|d| d.push(part));
                if !good {
                    a.large |= !a.failed;
                    a.data = None;
                }
                good
            });
        }
    }
);

enum Order {
    Load(u64, String),
    Cancel(u64),
}

/// Files from the web. Nothing is written to the disk, and there are no cookies and no passwords.
///
/// Everything macOS does for a download is asked for on a thread of its own: it reads the disk when the first one starts,
/// and the window must not wait for that.
pub struct Downloads {
    done: Done,
    rules: Rules,
    /// Makes the session.
    session: fn(&Delegate) -> Retained<NSURLSession>,
    /// To the thread, which starts with the first download and ends when this is dropped.
    orders: Option<Sender<Order>>,
    /// Whose they are, by task.
    running: HashMap<u64, u64>,
}

impl Downloads {
    pub fn new(rules: Rules, done: Done) -> Downloads {
        Downloads { done, rules, session, orders: None, running: HashMap::new() }
    }

    /// The answer always comes, also when this is no address at all.
    pub fn load(&mut self, key: u64, task: u64, url: &str) {
        self.running.insert(task, key);
        if self.orders.is_none() {
            let ((to, orders), rules, done, session) = (channel(), self.rules, self.done.clone(), self.session);
            let work = move || download(&orders, rules, done, session);
            self.orders = std::thread::Builder::new().name("znotes-md-web".into()).spawn(work).ok().map(|_| to);
        }
        if !self.orders.as_ref().is_some_and(|o| o.send(Order::Load(task, url.trim().to_string())).is_ok()) {
            // No thread. The answer comes later in this case too, and the next download tries again.
            self.orders = None;
            (self.done)(task, Loaded::Nothing);
        }
    }

    /// Whose download it was: `None` if nobody waits for it any more.
    pub fn finished(&mut self, task: u64) -> Option<u64> {
        self.running.remove(&task)
    }

    pub fn forget(&mut self, task: u64) {
        if let (Some(_), Some(orders)) = (self.running.remove(&task), &self.orders) {
            let _ = orders.send(Order::Cancel(task));
        }
    }
}

/// The thread of the downloads. Their answers come on threads of macOS.
fn download(orders: &Receiver<Order>, rules: Rules, done: Done, session: fn(&Delegate) -> Retained<NSURLSession>) {
    let delegate = Delegate::alloc().set_ivars(Ivars { answers: Mutex::default(), done, rules });
    // SAFETY: the init of NSObject.
    let delegate: Retained<Delegate> = unsafe { msg_send![super(delegate), init] };
    let session = autoreleasepool(|_| session(&delegate));
    for order in orders {
        autoreleasepool(|_| match order {
            Order::Load(task, url) => {
                let Some(url) = NSURL::URLWithString(&NSString::from_str(&url)) else {
                    (delegate.ivars().done)(task, Loaded::Nothing);
                    return;
                };
                let download = session.dataTaskWithURL(&url);
                let answer = Answer {
                    task,
                    download: download.clone(),
                    data: None,
                    redirects: 0,
                    failed: false,
                    large: false,
                    moved: None,
                };
                delegate.ivars().answers().insert(download.taskIdentifier(), answer);
                download.resume();
            }
            Order::Cancel(task) => {
                let download = delegate.ivars().answers().values().find(|a| a.task == task).map(|a| a.download.clone());
                if let Some(download) = download {
                    download.cancel();
                }
            }
        });
    }
    // It keeps its delegate until then.
    session.invalidateAndCancel();
}

fn session(delegate: &Delegate) -> Retained<NSURLSession> {
    let config = NSURLSessionConfiguration::ephemeralSessionConfiguration();
    config.setURLCache(None);
    config.setHTTPCookieStorage(None);
    config.setHTTPShouldSetCookies(false);
    config.setURLCredentialStorage(None);
    config.setRequestCachePolicy(NSURLRequestCachePolicy::ReloadIgnoringLocalCacheData);
    config.setTimeoutIntervalForRequest(DOWNLOAD_TIME);
    config.setTimeoutIntervalForResource(DOWNLOAD_TIME);
    let delegate = ProtocolObject::from_ref(delegate);
    // SAFETY: the delegate may be called on any thread: its state is behind a lock.
    unsafe { NSURLSession::sessionWithConfiguration_delegate_delegateQueue(&config, Some(delegate), None) }
}

// ---- Decoding ------------------------------------------------------------------------------------------------

/// Pixels ready for the screen.
pub struct Picture {
    pub image: Retained<NSImage>,
    /// In points, one for each pixel of the file.
    pub size: (f64, f64),
    /// What it is made of.
    pub pixels: (u32, u32),
    /// There is nothing sharper in the file.
    pub whole: bool,
}

// SAFETY: made on one thread and then only read: nothing changes an image after it has left its thread.
unsafe impl Send for Picture {}

impl Picture {
    fn new(raster: &Raster, data: &[u8]) -> Option<Picture> {
        let (w, h, row) = (raster.width as isize, raster.height as isize, raster.width as usize * 4);
        // SAFETY: with no planes given the bitmap has its own memory.
        let bitmap = unsafe {
            NSBitmapImageRep::initWithBitmapDataPlanes_pixelsWide_pixelsHigh_bitsPerSample_samplesPerPixel_hasAlpha_isPlanar_colorSpaceName_bytesPerRow_bitsPerPixel(
                NSBitmapImageRep::alloc(), std::ptr::null_mut(), w, h, 8, 4, true, false, NSDeviceRGBColorSpace, row as isize, 32,
            )?
        };
        let to = bitmap.bitmapData();
        if to.is_null() || bitmap.bytesPerRow() != row as isize || data.len() != raster.length() {
            return None;
        }
        // SAFETY: the bitmap has `h` rows of `row` bytes, that is `length`, and nobody else knows of it yet.
        unsafe { std::ptr::copy_nonoverlapping(data.as_ptr(), to, data.len()) };
        let space = if raster.wide { NSColorSpace::displayP3ColorSpace() } else { NSColorSpace::sRGBColorSpace() };
        let bitmap = bitmap.bitmapImageRepByRetaggingWithColorSpace(&space)?;
        let pixels = (raster.width, raster.height);
        Some(Picture { image: shown(&bitmap, raster.size), size: raster.size, pixels, whole: raster.whole })
    }

    /// Memory it takes once it has been on the screen: its view has a copy of the pixels, also while it is hidden.
    pub fn bytes(&self) -> usize {
        self.pixels.0 as usize * self.pixels.1 as usize * 4 * 2
    }
}

/// Why there is no picture.
#[derive(Debug, PartialEq)]
pub enum Trouble {
    /// The process did not start.
    NoProcess(String),
    /// It gave no picture, or not in time.
    NoPicture,
}

/// Called on a background thread with the number of the job, when its process is gone.
type Decoded = Arc<dyn Fn(u64, Result<Picture, Trouble>) -> bool + Send + Sync>;

struct Job {
    key: u64,
    task: u64,
    data: Arc<Bytes>,
    largest: (u32, u32),
}

/// Every image is decoded by a process of its own (`raster::PROGRAM`), which can be stopped at any moment.
pub struct Decoder {
    program: PathBuf,
    done: Decoded,
    waiting: VecDeque<Job>,
    /// By task: whose it is, and the sign for its thread to stop the process.
    running: HashMap<u64, (u64, Arc<AtomicBool>)>,
}

impl Decoder {
    pub fn new(program: PathBuf, done: Decoded) -> Decoder {
        Decoder { program, done, waiting: VecDeque::new(), running: HashMap::new() }
    }

    /// `largest`: how many pixels wide and high it can be on the screen.
    pub fn decode(&mut self, key: u64, task: u64, data: Arc<Bytes>, largest: (u32, u32)) {
        self.waiting.push_back(Job { key, task, data, largest });
        self.start();
    }

    fn start(&mut self) {
        while self.running.len() < DECODERS {
            let Some(Job { key, task, data, largest }) = self.waiting.pop_front() else { break };
            let (done, program, stop) = (self.done.clone(), self.program.clone(), Arc::new(AtomicBool::new(false)));
            self.running.insert(task, (key, stop.clone()));
            let work = move || {
                let picture = catch_unwind(|| {
                    let (raster, answer) = ask(&program, &data, largest, &stop)?;
                    let pixels = &answer[Raster::HEADER..];
                    autoreleasepool(|_| Picture::new(&raster, pixels)).ok_or(Trouble::NoPicture)
                });
                done(task, picture.unwrap_or(Err(Trouble::NoPicture)));
            };
            if let Err(e) = std::thread::Builder::new().name("znotes-md-image".into()).spawn(work) {
                // The answer comes later in this case too.
                (self.done)(task, Err(Trouble::NoProcess(e.to_string())));
            }
        }
    }

    /// The answer has come. `None`: nobody waits for it any more.
    pub fn finished(&mut self, task: u64) -> Option<u64> {
        let running = self.running.remove(&task);
        self.start();
        running.filter(|r| !r.1.load(Ordering::Relaxed)).map(|r| r.0)
    }

    /// Its place is free only when the process is gone: `finished` is called for it as for all others.
    pub fn forget(&mut self, task: u64) {
        self.waiting.retain(|w| w.task != task);
        if let Some((_, stop)) = self.running.get(&task) {
            stop.store(true, Ordering::Relaxed);
        }
    }
}

impl Drop for Decoder {
    fn drop(&mut self) {
        self.running.values().for_each(|r| r.1.store(true, Ordering::Relaxed));
    }
}

/// The program next to the library this code is in.
pub fn program() -> PathBuf {
    let mut about =
        Library { file: std::ptr::null(), base: std::ptr::null(), name: std::ptr::null(), at: std::ptr::null() };
    let here: fn() -> PathBuf = program;
    // SAFETY: the address is one of this library, and the name lives as long as the library.
    let library = unsafe {
        let found = dladdr(here as *const c_void, &raw mut about) != 0 && !about.file.is_null();
        found.then(|| Path::new(OsStr::from_bytes(CStr::from_ptr(about.file).to_bytes())))
    };
    library.and_then(Path::parent).unwrap_or(Path::new("/")).join(PROGRAM)
}

/// `Dl_info` of macOS.
#[repr(C)]
struct Library {
    file: *const c_char,
    base: *const c_void,
    name: *const c_char,
    at: *const c_void,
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
    fn dladdr(address: *const c_void, about: *mut Library) -> c_int;
    fn poll(fds: *mut Poll, count: u32, ms: c_int) -> c_int;
}

/// One image: the process gets the file and gives its answer, here with the header already read. When it returns, the
/// process is gone.
fn ask(program: &Path, data: &[u8], largest: (u32, u32), stop: &AtomicBool) -> Result<(Raster, Bytes), Trouble> {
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

/// `size` in points.
pub fn shown(bitmap: &NSBitmapImageRep, size: (f64, f64)) -> Retained<NSImage> {
    let size = NSSize::new(size.0, size.1);
    bitmap.setSize(size);
    let image = NSImage::initWithSize(NSImage::alloc(), size);
    image.addRepresentation(bitmap);
    image
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::files::tests::Folder;
    use crate::images::LARGEST;
    use std::net::{TcpListener, TcpStream};
    use std::os::unix::fs::PermissionsExt;
    use std::process::{Command, Stdio};
    use std::sync::atomic::AtomicUsize;

    const LONG: Duration = Duration::from_secs(20);

    /// A program instead of the real one. The answer of the script goes to the plugin.
    struct Program(Folder, PathBuf);

    impl Program {
        fn new(name: &str, script: &str) -> Program {
            let folder = Folder::new(name);
            let path = folder.file("program");
            std::fs::write(&path, format!("#!/bin/sh\n{script}\n")).unwrap();
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
            Program(folder, path)
        }

        /// It answers with these bytes.
        fn answering(name: &str, answer: &[u8]) -> Program {
            let program = Program::new(name, "cat >/dev/null; cat \"${0%program}answer\"");
            std::fs::write(program.0 .0.join("answer"), answer).unwrap();
            program
        }

        fn ask(&self, data: &[u8]) -> Result<(Raster, Bytes), Trouble> {
            ask(&self.1, data, (8, 8), &AtomicBool::new(false))
        }
    }

    fn answer(width: u32, height: u32) -> Vec<u8> {
        let mut raster = Raster { width, height, size: (4.0, 2.0), whole: true, wide: false, pixels: Vec::new() };
        raster.pixels = vec![255; raster.length()];
        let mut out = Vec::new();
        raster.write(&mut out).unwrap();
        out
    }

    #[test]
    fn addresses() {
        for (url, want) in [
            ("http://a.b/c.png", Address::Web),
            (" HTTPS://a", Address::Web),
            ("img/a.png", Address::Local),
            ("/a.png", Address::Local),
            ("a/b:c.png", Address::Local),
            ("file:///a.png", Address::Other),
            ("data:image/png;base64,AA", Address::Other),
            ("javascript:x", Address::Other),
            ("", Address::Other),
        ] {
            assert_eq!(address(url), want, "{url}");
        }
    }

    /// 7 of the plan: only an answer that is right in everything becomes a picture.
    #[test]
    fn wrong_answers() {
        let good = answer(4, 2);
        let program = Program::answering("good", &good);
        let (raster, whole) = program.ask(b"abc").unwrap();
        let pixels = &whole[Raster::HEADER..];
        assert_eq!((raster.width, raster.height, pixels), (4, 2, &[255; 32][..]));
        let picture = Picture::new(&raster, pixels).unwrap();
        assert_eq!((picture.size, picture.pixels, picture.whole), ((4.0, 2.0), (4, 2), true));
        let space = |wide| {
            let picture = Picture::new(&Raster { wide, ..raster.clone() }, pixels).unwrap();
            let bitmap = picture.image.representations().firstObject().unwrap().downcast::<NSBitmapImageRep>().unwrap();
            bitmap.colorSpace()
        };
        assert_eq!((space(true), space(false)), (NSColorSpace::displayP3ColorSpace(), NSColorSpace::sRGBColorSpace()));
        let with = |at: usize, byte: u8| {
            let mut a = good.clone();
            a[at] = byte;
            a
        };
        let mut endless_size = good.clone();
        endless_size[12..20].copy_from_slice(&f64::NAN.to_le_bytes());
        for (name, bytes) in [
            ("empty", Vec::new()),
            ("part of the header", good[..20].to_vec()),
            ("no pixels", good[..Raster::HEADER].to_vec()),
            ("a byte less", good[..good.len() - 1].to_vec()),
            ("a byte more", [&good[..], b"x"].concat()),
            ("much more", [&good[..], &[0; 1 << 20]].concat()),
            ("wider than asked", answer(9, 2)),
            ("higher than asked", answer(2, 9)),
            ("no width", answer(0, 2)),
            ("huge", with(7, 255)),
            ("another format", with(0, b'X')),
            ("not a yes or no", with(28, 2)),
            ("no size", endless_size),
        ] {
            let answer = Program::answering("wrong", &bytes).ask(b"abc");
            assert_eq!(answer.err(), Some(Trouble::NoPicture), "{name}");
        }
    }

    /// 6 of the plan: the process ends while it is given a large file. Without F_SETNOSIGPIPE the signal ends the
    /// program that writes, so the test runs itself once more with the default action, as in znotes.
    #[test]
    fn a_process_that_ends_early() {
        const AGAIN: &str = "ZNOTES_TEST_SIGPIPE";
        if std::env::var_os(AGAIN).is_none() {
            let mut again = Command::new(std::env::current_exe().unwrap());
            again.args(["--exact", "image_load::tests::a_process_that_ends_early"]).env(AGAIN, "1");
            let output = again.output().unwrap();
            assert!(output.status.success(), "{output:?}");
            return;
        }
        extern "C" {
            fn signal(number: c_int, action: usize) -> usize;
        }
        // SAFETY: SIGPIPE gets its default action.
        unsafe { signal(13, 0) };
        let large = vec![0; 20 << 20];
        // The first one takes no more, but its answer may still come: the plugin goes on writing.
        for script in ["exec 0<&-; sleep 0.5", "exit 0", "head -c 100000 >/dev/null; exit 1", "kill -9 $$"] {
            assert_eq!(Program::new("early", script).ask(&large).err(), Some(Trouble::NoPicture), "{script}");
        }
        // It has all it needs before the end of the file.
        let program = Program::answering("half", &answer(4, 2));
        std::fs::write(&program.1, "#!/bin/sh\nexec cat \"${0%program}answer\"\n").unwrap();
        assert!(program.ask(&large).is_ok());
        let none = ask(Path::new("/no/such/program"), &large, (8, 8), &AtomicBool::new(false));
        assert!(matches!(none, Err(Trouble::NoProcess(why)) if why.contains("/no/such/program")));
    }

    fn bytes(data: &[u8]) -> Arc<Bytes> {
        let mut bytes = Bytes::with_room(data.len()).unwrap();
        assert!(bytes.push(data));
        Arc::new(bytes)
    }

    type Answers = Receiver<(u64, bool)>;

    fn decoder(program: &Program) -> (Decoder, Answers) {
        let (tx, rx) = channel();
        let tx = Mutex::new(tx);
        let done: Decoded = Arc::new(move |task, p| tx.lock().unwrap().send((task, p.is_ok())).is_ok());
        (Decoder::new(program.1.clone(), done), rx)
    }

    /// Numbers of the processes that have started, from the file they write.
    fn started(program: &Program, count: usize) -> Vec<String> {
        let read = || std::fs::read_to_string(program.0 .0.join("pids")).unwrap_or_default();
        for _ in 0..1000 {
            if read().lines().count() >= count {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        read().lines().map(str::to_string).collect()
    }

    fn alive(pid: &str) -> bool {
        Command::new("/bin/kill").args(["-0", pid]).stderr(Stdio::null()).status().unwrap().success()
    }

    #[test]
    fn two_processes_at_once() {
        let program = Program::new("two", "echo $$ >>\"${0%program}pids\"; exec sleep 100");
        let (mut d, rx) = decoder(&program);
        let data = bytes(b"abc");
        for task in 10..15 {
            d.decode(task % 2, task, data.clone(), (8, 8));
        }
        let first = started(&program, 2);
        assert_eq!((first.len(), d.running.len(), d.waiting.len()), (2, 2, 3));
        // One that waits is only taken out. One that runs keeps its place until its process is gone.
        d.forget(12);
        d.forget(10);
        assert_eq!((d.running.len(), d.waiting.len()), (2, 2));
        assert_eq!(rx.recv_timeout(LONG), Ok((10, false)));
        assert_eq!(d.finished(10), None, "nobody waits for it");
        assert_eq!((d.running.len(), d.waiting.len()), (2, 1));
        assert_eq!(d.finished(10), None);
        let all = started(&program, 3);
        assert_eq!(all.iter().map(|p| alive(p)).filter(|a| *a).count(), 2);
        // The plugin is turned off.
        drop(d);
        for _ in 0..2 {
            assert!(!rx.recv_timeout(LONG).unwrap().1);
        }
        assert!(!all.iter().any(|p| alive(p)));
    }

    #[test]
    fn a_process_that_hangs_is_stopped() {
        let program = Program::new("hangs", "echo $$ >>\"${0%program}pids\"; exec sleep 100");
        let (mut d, rx) = decoder(&program);
        let start = Instant::now();
        d.decode(1, 10, bytes(&vec![0; 1 << 20]), (8, 8));
        assert_eq!(rx.recv_timeout(LONG), Ok((10, false)));
        assert!(start.elapsed() >= DECODE_TIME);
        assert_eq!(d.finished(10), Some(1));
        assert!(!alive(&started(&program, 1)[0]));
    }

    /// Another process of znotes, such as a shell, may have got the end of the pipe.
    #[test]
    fn a_pipe_open_elsewhere() {
        let program = Program::answering("elsewhere", &answer(4, 2));
        std::fs::write(&program.1, "#!/bin/sh\nsleep 5 &\nexec cat \"${0%program}answer\"\n").unwrap();
        let start = Instant::now();
        assert!(program.ask(b"abc").is_ok());
        assert!(start.elapsed() < Duration::from_secs(4));
    }

    /// A server that counts its connections.
    fn serve(answer: impl Fn(&str, &mut TcpStream) + Send + Sync + 'static) -> (u16, Arc<AtomicUsize>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let (port, count) = (listener.local_addr().unwrap().port(), Arc::new(AtomicUsize::new(0)));
        let (counter, answer) = (count.clone(), Arc::new(answer));
        std::thread::spawn(move || {
            for mut s in listener.incoming().flatten() {
                counter.fetch_add(1, Ordering::Relaxed);
                let answer = answer.clone();
                std::thread::spawn(move || {
                    let mut request = [0; 2048];
                    let n = s.read(&mut request).unwrap_or(0);
                    let request = String::from_utf8_lossy(&request[..n]).into_owned();
                    answer(request.split(' ').nth(1).unwrap_or(""), &mut s);
                });
            }
        });
        (port, count)
    }

    fn downloads() -> (Downloads, Receiver<(u64, Option<usize>)>) {
        let (tx, rx) = channel();
        let tx = Mutex::new(tx);
        let done: Done = Arc::new(move |task, loaded| {
            let length = if let Loaded::Data(d) = loaded { Some(d.len()) } else { None };
            tx.lock().unwrap().send((task, length)).is_ok()
        });
        (Downloads::new(Rules { largest: LARGEST as usize, follow: true }, done), rx)
    }

    /// 19: what comes from the web has limits.
    #[test]
    fn limits_of_downloads() {
        let (port, _) = serve(|path, s| {
            let _ = match path {
                "/good" => s.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 3\r\nConnection: close\r\n\r\nabc"),
                "/file" => s.write_all(b"HTTP/1.1 302 Found\r\nLocation: file:///etc/hosts\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"),
                "/again" => s.write_all(b"HTTP/1.1 302 Found\r\nLocation: /good\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"),
                "/loop" => s.write_all(b"HTTP/1.1 302 Found\r\nLocation: /loop\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"),
                "/said" => s.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 60000000\r\n\r\nabc"),
                "/endless" => {
                    let _ = s.write_all(b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n");
                    let part = vec![b'x'; 1 << 20];
                    while s.write_all(&part).is_ok() {}
                    Ok(())
                }
                _ => s.write_all(b"HTTP/1.1 404 No\r\nContent-Length: 3\r\nConnection: close\r\n\r\nabc"),
            };
        });
        let (mut d, rx) = downloads();
        for (path, want) in [
            ("good", Some(3)),
            ("again", Some(3)),
            ("file", None),
            ("loop", None),
            ("said", None),
            ("endless", None),
            ("no", None),
        ] {
            d.load(7, 70, &format!("http://127.0.0.1:{port}/{path}"));
            let (task, got) = rx.recv_timeout(LONG).unwrap();
            assert_eq!((task, got, d.finished(task)), (70, want, Some(7)), "{path}");
        }
        d.load(7, 70, "http://[::1");
        assert_eq!(rx.recv_timeout(LONG), Ok((70, None)), "no address");
        assert_eq!(d.finished(70), Some(7));
        assert!(d.running.is_empty());
    }

    /// Texts that diagrams include: nobody goes to another address by themselves, and the limit is for what is unpacked.
    #[test]
    fn a_download_that_stays_where_it_is() {
        let asked = Arc::new(Mutex::new(Vec::new()));
        let log = asked.clone();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let packed = Folder::new("packed");
        let file = packed.file("zeros");
        std::fs::write(&file, vec![b'x'; 3 << 20]).unwrap();
        assert!(Command::new("/usr/bin/gzip").arg(&file).status().unwrap().success());
        let packed = std::fs::read(file.with_extension("gz")).unwrap();
        assert!(packed.len() < 10_000);
        std::thread::spawn(move || {
            for mut s in listener.incoming().flatten() {
                let mut request = [0; 4096];
                let n = s.read(&mut request).unwrap_or(0);
                let request = String::from_utf8_lossy(&request[..n]).into_owned();
                let path = request.split(' ').nth(1).unwrap_or("").to_string();
                log.lock().unwrap().push(request);
                let (status, more, body) = match path.as_str() {
                    "/good" => ("200 OK", "Set-Cookie: a=b; Path=/\r\nCache-Control: max-age=1000\r\n", &b"abc"[..]),
                    "/empty" => ("200 OK", "", &b""[..]),
                    "/packed" => ("200 OK", "Content-Encoding: gzip\r\n", &packed[..]),
                    "/http" => ("302 Found", "Location: http://a.b/x\r\n", &b""[..]),
                    "/file" => ("301 Moved", "Location: file:///etc/hosts\r\n", &b""[..]),
                    "/near" => ("307 Moved", "Location: /good\r\n", &b"text"[..]),
                    "/login" => ("401 No", "WWW-Authenticate: Basic realm=\"x\"\r\n", &b"text"[..]),
                    _ => ("404 No", "", &b"text"[..]),
                };
                let head =
                    format!("HTTP/1.1 {status}\r\n{more}Content-Length: {}\r\nConnection: close\r\n\r\n", body.len());
                let _ = s.write_all(head.as_bytes()).and_then(|()| s.write_all(body));
            }
        });
        let (tx, rx) = channel();
        let tx = Mutex::new(tx);
        let done: Done = Arc::new(move |_, loaded| {
            let text = match loaded {
                Loaded::Data(d) => String::from_utf8_lossy(&d).into_owned(),
                Loaded::Empty => "empty".into(),
                Loaded::TooLarge => "large".into(),
                Loaded::Moved(url) => format!("to {url}"),
                Loaded::Nothing => "nothing".into(),
            };
            tx.lock().unwrap().send(text).is_ok()
        });
        let mut d = Downloads::new(Rules { largest: 1 << 20, follow: false }, done);
        let home = format!("http://127.0.0.1:{port}");
        let near = format!("to {home}/good");
        for (path, want) in [
            ("good", "abc"),
            ("good", "abc"),
            ("empty", "empty"),
            ("packed", "large"),
            ("http", "to http://a.b/x"),
            ("near", &near),
            ("login", "nothing"),
            ("no", "nothing"),
        ] {
            d.load(1, 1, &format!("{home}/{path}"));
            assert_eq!(rx.recv_timeout(LONG).unwrap(), want, "{path}");
        }
        d.load(1, 1, &format!("{home}/file"));
        assert!(["to file:///etc/hosts", "nothing"].contains(&&*rx.recv_timeout(LONG).unwrap()));
        let asked = asked.lock().unwrap();
        let count = |path: &str| asked.iter().filter(|r| r.starts_with(&format!("GET {path} "))).count();
        assert_eq!(count("/good"), 2, "it could have been kept: {asked:?}");
        assert_eq!(asked.len() - count("/login"), 8, "{asked:?}");
        let secret = |r: &String| ["cookie:", "authorization:"].iter().any(|h| r.to_ascii_lowercase().contains(h));
        assert!(!asked.iter().any(secret), "{asked:?}");
    }

    #[test]
    fn forgotten_downloads_are_cancelled() {
        let (port, count) = serve(|_, _| std::thread::sleep(LONG));
        let (mut d, rx) = downloads();
        for i in 0..4 {
            d.load(1, i, &format!("http://127.0.0.1:{port}/{i}"));
        }
        let all =
            (0..500).any(|_| (count.load(Ordering::Relaxed) >= 4, std::thread::sleep(Duration::from_millis(10))).0);
        assert!(all);
        d.forget(0);
        assert_eq!(d.running.len(), 3);
        (1..4).for_each(|i| d.forget(i));
        assert!(d.running.is_empty());
        for _ in 0..4 {
            let (task, data) = rx.recv_timeout(LONG).unwrap();
            assert_eq!((d.finished(task), data), (None, None));
        }
    }

    /// The first download makes macOS read the disk. Nobody waits for that, and what was asked for meanwhile is done.
    #[test]
    fn session_is_made_in_the_background() {
        static DISK: Mutex<()> = Mutex::new(());
        let (port, count) = serve(|_, s| {
            let _ = s.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 3\r\nConnection: close\r\n\r\nabc");
        });
        let (mut d, rx) = downloads();
        d.session = |delegate| {
            drop(DISK.lock());
            session(delegate)
        };
        // If the session were made here, this would never end.
        let busy = DISK.lock().unwrap();
        for task in 1..=3 {
            d.load(task * 10, task, &format!("http://127.0.0.1:{port}/{task}"));
        }
        d.forget(2);
        assert!(rx.recv_timeout(Duration::from_millis(100)).is_err());
        assert_eq!(count.load(Ordering::Relaxed), 0);
        drop(busy);
        let mut got: Vec<_> = (0..3).map(|_| rx.recv_timeout(LONG).unwrap()).map(|(t, _)| (t, d.finished(t))).collect();
        got.sort();
        assert_eq!(got, [(1, Some(10)), (2, None), (3, Some(30))]);
    }

    #[test]
    fn downloads_end_with_the_plugin() {
        let (port, count) = serve(|_, _| std::thread::sleep(LONG));
        let (mut d, rx) = downloads();
        d.load(1, 5, &format!("http://127.0.0.1:{port}/"));
        let asked =
            (0..500).any(|_| (count.load(Ordering::Relaxed) >= 1, std::thread::sleep(Duration::from_millis(10))).0);
        assert!(asked);
        drop(d);
        assert_eq!(rx.recv_timeout(LONG / 2), Ok((5, None)));
    }
}
