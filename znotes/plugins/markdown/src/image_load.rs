//! Images for the formatted text: downloads and decoding, both in the background and both with limits.
//!
//! The queues belong to the main thread. What is finished comes back through a sink and has to be given to `finished`.

use crate::images::LARGEST;
use block2::DynBlock;
use objc2::rc::{autoreleasepool, Allocated, Retained};
use objc2::runtime::{AnyObject, ProtocolObject};
use objc2::{define_class, msg_send, AnyThread, DefinedClass};
use objc2_app_kit::*;
use objc2_foundation::*;
use std::collections::{HashMap, VecDeque};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

const DOWNLOADS: usize = 4;
const DOWNLOAD_TIME: f64 = 30.0;
const REDIRECTS: usize = 10;
const DECODERS: usize = 2;
/// An image that takes longer is not shown.
pub const DECODE_TIME: Duration = Duration::from_secs(5);
const LARGEST_AREA: f64 = 100e6;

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

/// Called on a background thread with the number of a download; `false`: the plugin is gone.
type Done = Arc<dyn Fn(usize, Option<Vec<u8>>) -> bool + Send + Sync>;

#[derive(Default)]
struct Answer {
    data: Vec<u8>,
    redirects: usize,
    failed: bool,
}

struct Ivars {
    answers: Mutex<HashMap<usize, Answer>>,
    done: Done,
}

impl Ivars {
    fn answers(&self) -> MutexGuard<'_, HashMap<usize, Answer>> {
        self.answers.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// A panic must not go into the code of macOS. The download fails then.
    fn change(&self, task: &NSURLSessionTask, f: impl FnOnce(&mut Answer) -> bool) -> bool {
        let good = catch_unwind(AssertUnwindSafe(|| {
            let mut answers = self.answers();
            let answer = answers.entry(task.taskIdentifier()).or_default();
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
            let good = self.ivars().change(task, |a| {
                a.redirects += 1;
                let url = request.URL().and_then(|u| u.absoluteString()).map(|u| u.to_string());
                a.redirects <= REDIRECTS && url.is_some_and(|u| address(&u) == Address::Web)
            });
            go.call((if good { std::ptr::from_ref(request).cast_mut() } else { std::ptr::null_mut() },));
        }

        #[unsafe(method(URLSession:task:didCompleteWithError:))]
        fn completed(&self, _session: &NSURLSession, task: &NSURLSessionTask, error: Option<&NSError>) {
            let _ = catch_unwind(AssertUnwindSafe(|| {
                let id = task.taskIdentifier();
                let answer = self.ivars().answers().remove(&id).unwrap_or_default();
                let good = error.is_none() && !answer.failed && !answer.data.is_empty();
                (self.ivars().done)(id, good.then_some(answer.data));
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
            let good = self.ivars().change(task, |_| {
                let status = response.downcast_ref::<NSHTTPURLResponse>().map(|r| r.statusCode());
                status.is_some_and(|s| (200..300).contains(&s)) && response.expectedContentLength() <= LARGEST as i64
            });
            go.call((if good {
                NSURLSessionResponseDisposition::Allow
            } else {
                NSURLSessionResponseDisposition::Cancel
            },));
        }

        #[unsafe(method(URLSession:dataTask:didReceiveData:))]
        fn data(&self, _session: &NSURLSession, task: &NSURLSessionDataTask, data: &NSData) {
            self.ivars().change(task, |a| {
                if a.failed || a.data.len() + data.length() > LARGEST as usize {
                    a.data = Vec::new();
                    return false;
                }
                a.data.extend(data.to_vec());
                true
            });
        }
    }
);

struct Running {
    key: u64,
    task: u64,
    download: Retained<NSURLSessionDataTask>,
}

/// Images from the web. Nothing is written to the disk, and there are no cookies and no passwords.
pub struct Downloads {
    done: Done,
    /// It keeps its delegate until it is invalidated.
    session: Option<Retained<NSURLSession>>,
    waiting: VecDeque<(u64, u64, String)>,
    running: HashMap<usize, Running>,
}

impl Downloads {
    pub fn new(done: Done) -> Downloads {
        Downloads { done, session: None, waiting: VecDeque::new(), running: HashMap::new() }
    }

    /// `false`: this is no address at all.
    pub fn load(&mut self, key: u64, task: u64, url: &str) -> bool {
        if NSURL::URLWithString(&NSString::from_str(url.trim())).is_none() {
            return false;
        }
        self.waiting.push_back((key, task, url.trim().to_string()));
        self.start();
        true
    }

    fn start(&mut self) {
        while self.running.len() < DOWNLOADS {
            let Some((key, task, url)) = self.waiting.pop_front() else { return };
            let Some(url) = NSURL::URLWithString(&NSString::from_str(&url)) else { continue };
            let session = self.session.get_or_insert_with(|| session(self.done.clone()));
            let download = session.dataTaskWithURL(&url);
            self.running.insert(download.taskIdentifier(), Running { key, task, download: download.clone() });
            download.resume();
        }
    }

    /// Whose download it was: `None` if nobody waits for it any more.
    pub fn finished(&mut self, id: usize) -> Option<(u64, u64)> {
        let running = self.running.remove(&id);
        self.start();
        running.map(|r| (r.key, r.task))
    }

    pub fn forget(&mut self, key: u64) {
        self.waiting.retain(|w| w.0 != key);
        self.running.retain(|_, r| {
            if r.key == key {
                r.download.cancel();
            }
            r.key != key
        });
        self.start();
    }
}

impl Drop for Downloads {
    fn drop(&mut self) {
        if let Some(s) = &self.session {
            s.invalidateAndCancel();
        }
    }
}

fn session(done: Done) -> Retained<NSURLSession> {
    let delegate = Delegate::alloc().set_ivars(Ivars { answers: Mutex::default(), done });
    // SAFETY: the init of NSObject. The delegate may be called on any thread: its state is behind a lock.
    unsafe {
        let delegate: Retained<Delegate> = msg_send![super(delegate), init];
        let config = NSURLSessionConfiguration::ephemeralSessionConfiguration();
        config.setURLCache(None);
        config.setHTTPCookieStorage(None);
        config.setHTTPShouldSetCookies(false);
        config.setURLCredentialStorage(None);
        config.setRequestCachePolicy(NSURLRequestCachePolicy::ReloadIgnoringLocalCacheData);
        config.setTimeoutIntervalForRequest(DOWNLOAD_TIME);
        config.setTimeoutIntervalForResource(DOWNLOAD_TIME);
        let delegate = ProtocolObject::from_ref(&*delegate);
        NSURLSession::sessionWithConfiguration_delegate_delegateQueue(&config, Some(delegate), None)
    }
}

// ---- Decoding ------------------------------------------------------------------------------------------------

/// Pixels ready for the screen.
pub struct Picture {
    pub image: Retained<NSImage>,
    /// In points, one for each pixel of the file.
    pub size: (f64, f64),
    /// There is nothing sharper in the file, or it has no pixels at all (then it is made for the width asked for).
    pub whole: bool,
}

// SAFETY: made on one thread and then only read: nothing changes an image after it has left its thread.
unsafe impl Send for Picture {}

/// Called on the decoding thread with the number of the job.
type Decoded = Arc<dyn Fn(u64, Option<Picture>) -> bool + Send + Sync>;

/// Every image has a thread of its own: one that hangs cannot be stopped, only left alone.
pub struct Decoder {
    done: Decoded,
    waiting: VecDeque<(u64, u64, Arc<Vec<u8>>, u32)>,
    running: HashMap<u64, u64>,
}

impl Decoder {
    pub fn new(done: Decoded) -> Decoder {
        Decoder { done, waiting: VecDeque::new(), running: HashMap::new() }
    }

    /// `width`: how many pixels wide it can be on the screen. Returns the jobs that have started: after `DECODE_TIME`
    /// each of them has to be given to `finished`.
    #[must_use]
    pub fn decode(&mut self, key: u64, task: u64, data: Arc<Vec<u8>>, width: u32) -> Vec<(u64, u64)> {
        self.waiting.push_back((key, task, data, width));
        self.start()
    }

    fn start(&mut self) -> Vec<(u64, u64)> {
        let mut started = Vec::new();
        while self.running.len() < DECODERS {
            let Some((key, task, data, width)) = self.waiting.pop_front() else { break };
            let done = self.done.clone();
            let thread = std::thread::Builder::new().name("znotes-md-decoder".into()).spawn(move || {
                let picture = autoreleasepool(|_| catch_unwind(|| decode(&data, width)).ok().flatten());
                done(task, picture);
            });
            if thread.is_ok() {
                self.running.insert(task, key);
                started.push((key, task));
            }
        }
        started
    }

    /// The answer has come, or its time is over. `None`: nobody waits for it any more.
    pub fn finished(&mut self, task: u64) -> (Option<u64>, Vec<(u64, u64)>) {
        (self.running.remove(&task), self.start())
    }

    /// Returns the jobs that have started instead.
    #[must_use]
    pub fn forget(&mut self, key: u64) -> Vec<(u64, u64)> {
        self.waiting.retain(|w| w.0 != key);
        // Their threads end by themselves.
        self.running.retain(|_, k| *k != key);
        self.start()
    }
}

/// The first frame, not wider than `width` pixels.
pub fn decode(data: &[u8], width: u32) -> Option<Picture> {
    let start = data.strip_prefix(b"\xef\xbb\xbf").unwrap_or(data).trim_ascii_start();
    if start.starts_with(b"<") {
        drawing(data, width)
    } else {
        pixels(data, width)
    }
}

#[link(name = "ImageIO", kind = "framework")]
extern "C-unwind" {
    // CFData, CFDictionary and CFString are NSData, NSDictionary and NSString. What `Create` and `Copy` give is owned.
    fn CGImageSourceCreateWithData(data: &NSData, options: Option<&Options>) -> *mut AnyObject;
    fn CGImageSourceCopyPropertiesAtIndex(source: &AnyObject, at: usize, options: Option<&Options>) -> *mut Options;
    fn CGImageSourceCreateThumbnailAtIndex(source: &AnyObject, at: usize, options: &Options) -> *mut AnyObject;
    static kCGImagePropertyPixelWidth: &'static NSString;
    static kCGImagePropertyPixelHeight: &'static NSString;
    static kCGImagePropertyOrientation: &'static NSString;
    static kCGImageSourceCreateThumbnailFromImageAlways: &'static NSString;
    static kCGImageSourceCreateThumbnailWithTransform: &'static NSString;
    static kCGImageSourceThumbnailMaxPixelSize: &'static NSString;
    static kCGImageSourceShouldCacheImmediately: &'static NSString;
}

type Options = NSDictionary<NSString, AnyObject>;

/// PNG, JPEG, GIF, HEIC, WebP…
fn pixels(data: &[u8], width: u32) -> Option<Picture> {
    let data = NSData::with_bytes(data);
    // SAFETY: the types are as described above, and the results are checked for NULL by `from_raw`.
    unsafe {
        let source = Retained::from_raw(CGImageSourceCreateWithData(&data, None))?;
        // Only the header is read here.
        let about = Retained::from_raw(CGImageSourceCopyPropertiesAtIndex(&source, 0, None))?;
        let number = |key| about.objectForKey(key)?.downcast_ref::<NSNumber>().map(|n| n.doubleValue());
        let (w, h) = (number(kCGImagePropertyPixelWidth)?, number(kCGImagePropertyPixelHeight)?);
        if w < 1.0 || h < 1.0 || w * h > LARGEST_AREA {
            return None;
        }
        // 5…8: the camera was turned on its side.
        let turned = number(kCGImagePropertyOrientation).is_some_and(|o| o >= 5.0);
        let size = if turned { (h, w) } else { (w, h) };
        let scale = (f64::from(width.max(1)) / size.0).min(1.0);
        let longest = (w.max(h) * scale).ceil().max(1.0);
        let (yes, longest) = (NSNumber::new_bool(true), NSNumber::new_f64(longest));
        let options = NSDictionary::<NSString, AnyObject>::from_slices(
            &[
                kCGImageSourceCreateThumbnailFromImageAlways,
                kCGImageSourceCreateThumbnailWithTransform,
                kCGImageSourceShouldCacheImmediately,
                kCGImageSourceThumbnailMaxPixelSize,
            ],
            &[&*yes, &*yes, &*yes, &*longest],
        );
        let image = Retained::from_raw(CGImageSourceCreateThumbnailAtIndex(&source, 0, &options))?;
        let image: *const AnyObject = &*image;
        let bitmap = NSBitmapImageRep::initWithCGImage(NSBitmapImageRep::alloc(), &*image.cast());
        Some(Picture { image: shown(&bitmap, size), size, whole: scale >= 1.0 })
    }
}

/// SVG. `NSImage` has no address to start from here, and it loads nothing that the file refers to.
fn drawing(data: &[u8], width: u32) -> Option<Picture> {
    let source = NSImage::initWithData(NSImage::alloc(), &NSData::with_bytes(data))?;
    let size = source.size();
    let sane = |n: f64| n.is_finite() && (1.0..1e6).contains(&n);
    if !sane(size.width) || !sane(size.height) {
        return None;
    }
    // It has no pixels of its own: twice as many as points are enough for any screen.
    let scale = (f64::from(width.max(1)) / size.width).min(2.0);
    let (w, h) = ((size.width * scale).ceil().max(1.0), (size.height * scale).ceil().max(1.0));
    if w * h > LARGEST_AREA {
        return None;
    }
    // SAFETY: with no planes given the bitmap has its own memory.
    let bitmap = unsafe {
        let rep: Allocated<NSBitmapImageRep> = NSBitmapImageRep::alloc();
        NSBitmapImageRep::initWithBitmapDataPlanes_pixelsWide_pixelsHigh_bitsPerSample_samplesPerPixel_hasAlpha_isPlanar_colorSpaceName_bytesPerRow_bitsPerPixel(
            rep, std::ptr::null_mut(), w as isize, h as isize, 8, 4, true, false, NSDeviceRGBColorSpace, 0, 0,
        )?
    };
    let bitmap = bitmap.bitmapImageRepByRetaggingWithColorSpace(&NSColorSpace::sRGBColorSpace())?;
    // The current context belongs to the thread.
    let context = NSGraphicsContext::graphicsContextWithBitmapImageRep(&bitmap)?;
    NSGraphicsContext::setCurrentContext(Some(&context));
    source.drawInRect(NSRect::new(NSPoint::ZERO, NSSize::new(w, h)));
    context.flushGraphics();
    NSGraphicsContext::setCurrentContext(None);
    let size = (size.width, size.height);
    Some(Picture { image: shown(&bitmap, size), size, whole: scale >= 2.0 })
}

/// `size` in points.
fn shown(bitmap: &NSBitmapImageRep, size: (f64, f64)) -> Retained<NSImage> {
    let size = NSSize::new(size.0, size.1);
    bitmap.setSize(size);
    let image = NSImage::initWithSize(NSImage::alloc(), size);
    image.addRepresentation(bitmap);
    image
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};
    use std::net::{TcpListener, TcpStream};
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::mpsc::{channel, Receiver};

    const LONG: Duration = Duration::from_secs(20);

    fn bitmap(w: isize, h: isize) -> Vec<u8> {
        unsafe {
            let rep = NSBitmapImageRep::initWithBitmapDataPlanes_pixelsWide_pixelsHigh_bitsPerSample_samplesPerPixel_hasAlpha_isPlanar_colorSpaceName_bytesPerRow_bitsPerPixel(
                NSBitmapImageRep::alloc(), std::ptr::null_mut(), w, h, 8, 1, false, false, NSDeviceWhiteColorSpace, 0, 0,
            ).unwrap();
            rep.representationUsingType_properties(NSBitmapImageFileType::PNG, &NSDictionary::new()).unwrap().to_vec()
        }
    }

    fn pixels_wide(p: &Picture) -> isize {
        p.image.representations().iter().map(|r| r.pixelsWide()).max().unwrap_or(0)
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

    #[test]
    fn images_are_made_as_small_as_they_are_shown() {
        let png = bitmap(400, 100);
        let p = decode(&png, 1000).unwrap();
        assert_eq!((p.size, p.whole, pixels_wide(&p)), ((400.0, 100.0), true, 400), "never larger than itself");
        let p = decode(&png, 200).unwrap();
        assert_eq!((p.size, p.whole, pixels_wide(&p)), ((400.0, 100.0), false, 200));
    }

    /// 19: the size is known from the header, before anything is decoded.
    #[test]
    fn too_many_pixels() {
        let png = |w: u32, h: u32| {
            let mut data = bitmap(1, 1);
            data[16..20].copy_from_slice(&w.to_be_bytes());
            data[20..24].copy_from_slice(&h.to_be_bytes());
            let crc = data[12..29].iter().fold(!0u32, |c, b| {
                (0..8).fold(c ^ u32::from(*b), |c, _| if c & 1 == 1 { c >> 1 ^ 0xEDB8_8320 } else { c >> 1 })
            });
            data[29..33].copy_from_slice(&(!crc).to_be_bytes());
            data
        };
        assert!(decode(&png(1, 1), 100).is_some(), "the header is still good");
        assert!(decode(&png(20_000, 20_000), 100).is_none());
        assert!(decode(b"not an image", 100).is_none());
        assert!(decode(b"", 100).is_none());
    }

    #[test]
    fn svg() {
        let svg = |more: &str| {
            format!("<?xml version=\"1.0\"?>\n<svg xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\" width=\"40\" height=\"20\"><rect width=\"40\" height=\"20\" fill=\"#f00\"/>{more}</svg>")
        };
        let p = decode(svg("").as_bytes(), 1000).unwrap();
        assert_eq!((p.size, p.whole, pixels_wide(&p)), ((40.0, 20.0), true, 80));
        let p = decode(svg("").as_bytes(), 50).unwrap();
        assert_eq!((p.size, p.whole, pixels_wide(&p)), ((40.0, 20.0), false, 50));
        assert!(decode(b"<html>", 100).is_none());
        // Nothing it refers to is asked for.
        let (port, count) = serve(|_, _| {});
        let more = format!(
            "<image xlink:href=\"http://127.0.0.1:{port}/a.png\" width=\"9\" height=\"9\"/><use href=\"http://127.0.0.1:{port}/b.svg#x\"/>\
             <style>@import url(http://127.0.0.1:{port}/c.css);</style>"
        );
        assert!(decode(svg(&more).as_bytes(), 100).is_some());
        std::thread::sleep(Duration::from_millis(200));
        assert_eq!(count.load(Ordering::Relaxed), 0);
    }

    #[test]
    fn decoding_goes_on_after_one_that_hangs() {
        let (tx, rx) = channel();
        let tx = Mutex::new(tx);
        let mut d = Decoder::new(Arc::new(move |task, p| tx.lock().unwrap().send((task, p.is_some())).is_ok()));
        let png = Arc::new(bitmap(10, 10));
        assert_eq!(d.decode(1, 10, png.clone(), 5), [(1, 10)]);
        assert_eq!(d.decode(1, 11, png.clone(), 5), [(1, 11)]);
        assert_eq!(d.decode(2, 12, png.clone(), 5), []);
        // The first one is given up, whether it has answered or not.
        assert_eq!(d.finished(10), (Some(1), vec![(2, 12)]));
        assert_eq!(d.finished(10).0, None);
        let mut got: Vec<_> = (0..3).map(|_| rx.recv_timeout(LONG).unwrap()).collect();
        got.sort_unstable();
        assert_eq!(got, [(10, true), (11, true), (12, true)]);
        assert_eq!(d.forget(1), []);
        assert_eq!(d.finished(11).0, None);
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

    fn downloads() -> (Downloads, Receiver<(usize, Option<usize>)>) {
        let (tx, rx) = channel();
        let tx = Mutex::new(tx);
        let done: Done = Arc::new(move |id, data| tx.lock().unwrap().send((id, data.map(|d| d.len()))).is_ok());
        (Downloads::new(done), rx)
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
            assert!(d.load(7, 70, &format!("http://127.0.0.1:{port}/{path}")), "{path}");
            let (id, got) = rx.recv_timeout(LONG).unwrap();
            assert_eq!((got, d.finished(id)), (want, Some((7, 70))), "{path}");
        }
        assert!(!d.load(7, 70, "http://[::1"));
    }

    #[test]
    fn four_at_once_and_none_after_the_tab_is_closed() {
        let (port, count) = serve(|_, _| std::thread::sleep(LONG));
        let (mut d, rx) = downloads();
        for i in 0..9 {
            d.load(i % 2, i, &format!("http://127.0.0.1:{port}/{i}"));
        }
        let wait = |n: usize| {
            (0..500).any(|_| (count.load(Ordering::Relaxed) >= n, std::thread::sleep(Duration::from_millis(10))).0)
        };
        assert!(wait(4));
        assert_eq!((d.running.len(), d.waiting.len()), (4, 5));
        d.forget(0);
        assert!(wait(6));
        assert_eq!((d.running.len(), d.waiting.len()), (4, 0));
        d.forget(1);
        assert!(d.running.is_empty() && d.waiting.is_empty());
        for _ in 0..6 {
            let (id, data) = rx.recv_timeout(LONG).unwrap();
            assert_eq!((d.finished(id), data), (None, None));
        }
    }
}
