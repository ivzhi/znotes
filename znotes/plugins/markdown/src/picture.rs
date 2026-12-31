//! Images that are diagrams: the file of a diagram, or an address of plantuml.com, which has the whole text in it. Such
//! an image is never asked for from the server: the text is read here and drawn like the one of a block.
//!
//! In the preview the page shows it as a diagram of its own. In the formatted text it stays an image (wysiwyg.rs): only
//! its pixels come from the program that draws.

use crate::app::{later, App};
use crate::diagram::{self, Answer, Place};
use crate::diagram_load::{Source, Trouble};
use crate::diagram_sheet::{bitmap, is_app_dark};
use crate::diagram_wire::{Backing, Failure, Fault, Language, Part, LARGEST_TEXT, MOST_PIXELS};
use crate::figures::{list_of, Act, Origin, Wanted};
use crate::files;
use crate::image_load::{self, address, Picture};
use crate::image_view::{Allows, Button};
use crate::includes::{self, Access, Problem};
use crate::modes;
use crate::strings;
use crate::structurizr_text::is_structurizr;
use crate::tab::quote;
use crate::views::{self, Holder};
use objc2::rc::autoreleasepool;
use objc2_foundation::{NSString, NSURL};
use std::collections::HashMap;
use std::ffi::c_void;
use std::path::PathBuf;
use std::sync::Arc;

/// The generation of a `Place` of an image of the formatted text: pages count theirs from one (text_diagrams.rs has
/// the one before this).
pub const IN_PICTURE: u64 = u64::MAX - 1;
const WHITE: [u8; 4] = [255, 255, 255, 255];
const BLACK: [u8; 4] = [30, 30, 30, 255];
/// Longer addresses are not read: their text would not be drawn anyway.
const LONGEST_ADDRESS: usize = 2 * LARGEST_TEXT;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    /// The path of a file of a diagram.
    File(Language),
    /// An address of plantuml.com.
    Encoded,
}

/// `None`: an image like all others.
pub fn kind(url: &str) -> Option<Kind> {
    let url = url.trim();
    match address(url) {
        image_load::Address::Local => {
            // As files.rs reads it: with and without what looks like a query.
            let bare = url.split(['?', '#']).next().unwrap_or("");
            let language = |path: &str| modes::diagram_file(Some(&files::decode(path)));
            language(bare).or_else(|| language(url)).map(Kind::File)
        }
        image_load::Address::Web => encoded(url).map(|_| Kind::Encoded),
        image_load::Address::Other => None,
    }
}

/// The key of a view of Structurizr after `#`: `x.dsl#key`.
pub fn key(url: &str) -> Option<String> {
    let (path, key) = url.trim().split_once('#')?;
    // Otherwise the sign is in the name of the file, as in `a#b.dsl`.
    let is_file = kind(path) == Some(Kind::File(Language::Structurizr));
    Some(files::decode(key)).filter(|k| is_file && !k.is_empty())
}

/// Host in lower case and path of an address, as they would be asked for.
fn host_and_path(url: &str) -> Option<(String, String)> {
    let url = NSURL::URLWithString(&NSString::from_str(url.trim()))?;
    let host = url.host()?.to_string().to_ascii_lowercase();
    let whole = url.absoluteString()?.to_string();
    // Not `NSURL::path`: that one has already read the percent signs, and a slash there is not a part of the path.
    let after = whole.split_once("://")?.1;
    let path = &after[after.find('/').unwrap_or(after.len())..];
    let path = path.split(['?', '#']).next().unwrap_or("");
    Some((host.trim_end_matches('.').to_string(), path.to_string()))
}

/// The text of a diagram in an address of plantuml.com.
fn encoded(url: &str) -> Option<String> {
    const FORMS: [&str; 10] = ["png", "svg", "img", "uml", "txt", "utxt", "pdf", "eps", "dpng", "dsvg"];
    let (host, path) = host_and_path(url)?;
    if host != "plantuml.com" && host != "www.plantuml.com" {
        return None;
    }
    let (form, data) = path.strip_prefix("/plantuml/")?.split_once('/')?;
    (FORMS.contains(&form) && !data.is_empty()).then(|| data.to_string())
}

/// The server that would get the text of a diagram if the image were loaded from it.
pub fn sends_text(url: &str) -> Option<&'static str> {
    let (host, path) = host_and_path(url)?;
    let sends = host == "mermaid.ink" && ["/img/", "/svg/", "/pdf/"].iter().any(|p| path.starts_with(p));
    sends.then_some("mermaid.ink")
}

/// The text in an address for which `kind` is `Encoded`. It is no longer than a text that is drawn.
pub fn decode(url: &str) -> Result<String, Trouble> {
    let data = encoded(url).ok_or(Trouble::BadLink)?;
    if data.len() > LONGEST_ADDRESS {
        return Err(too_large());
    }
    let data = files::decode(&data);
    let bytes = if let Some(hex) = data.strip_prefix("~h") {
        unhex(hex).ok_or(Trouble::BadLink)?
    } else {
        inflate(&unpack(data.strip_prefix("~1").unwrap_or(&data)).ok_or(Trouble::BadLink)?)?
    };
    if bytes.len() > LARGEST_TEXT {
        return Err(too_large());
    }
    String::from_utf8(bytes).ok().filter(|t| !t.trim().is_empty()).ok_or(Trouble::BadLink)
}

fn too_large() -> Trouble {
    Trouble::Failed(Failure::new(Fault::Limit, 0, ""))
}

fn unhex(text: &str) -> Option<Vec<u8>> {
    let digit = |b: u8| char::from(b).to_digit(16);
    let pairs = text.as_bytes().chunks_exact(2);
    if !pairs.remainder().is_empty() {
        return None;
    }
    pairs.map(|p| Some((digit(p[0])? * 16 + digit(p[1])?) as u8)).collect()
}

/// The 64 signs of PlantUML: not those of base64, and in another order.
fn unpack(text: &str) -> Option<Vec<u8>> {
    let value = |c: u8| match c {
        b'0'..=b'9' => Some(u32::from(c - b'0')),
        b'A'..=b'Z' => Some(u32::from(c - b'A') + 10),
        b'a'..=b'z' => Some(u32::from(c - b'a') + 36),
        b'-' => Some(62),
        b'_' => Some(63),
        _ => None,
    };
    let mut out = Vec::with_capacity(text.len() / 4 * 3 + 3);
    let (mut bits, mut count) = (0u32, 0);
    for c in text.bytes() {
        bits = (bits << 6 | value(c)?) & 0xff_ffff;
        count += 6;
        if count >= 8 {
            count -= 8;
            out.push((bits >> count) as u8);
        }
    }
    Some(out)
}

/// `compression_stream` of macOS.
#[repr(C)]
struct Stream {
    to: *mut u8,
    room: usize,
    from: *const u8,
    left: usize,
    state: *mut c_void,
}

#[link(name = "compression")]
extern "C" {
    fn compression_stream_init(stream: *mut Stream, operation: i32, algorithm: i32) -> i32;
    fn compression_stream_process(stream: *mut Stream, flags: i32) -> i32;
    fn compression_stream_destroy(stream: *mut Stream) -> i32;
}

/// Raw DEFLATE, the only thing `COMPRESSION_ZLIB` reads. A few bytes may become very many, so no more than a byte over
/// the limit is ever written.
fn inflate(data: &[u8]) -> Result<Vec<u8>, Trouble> {
    const DECODE: i32 = 1;
    const ZLIB: i32 = 0x205;
    const FINALIZE: i32 = 1;
    const OK: i32 = 0;
    const END: i32 = 1;
    let mut out = vec![0; LARGEST_TEXT + 1];
    let mut stream =
        Stream { to: std::ptr::null_mut(), room: 0, from: std::ptr::null(), left: 0, state: std::ptr::null_mut() };
    // SAFETY: the structure has the layout of macOS and lives until it is destroyed.
    if unsafe { compression_stream_init(&mut stream, DECODE, ZLIB) } != OK {
        return Err(Trouble::BadLink);
    }
    // After `init`, which clears them.
    (stream.to, stream.room, stream.from, stream.left) = (out.as_mut_ptr(), out.len(), data.as_ptr(), data.len());
    let done = loop {
        let before = (stream.room, stream.left);
        // SAFETY: both buffers are as long as said, and `process` moves the pointers within them.
        let status = unsafe { compression_stream_process(&mut stream, FINALIZE) };
        if status == END {
            break Ok(out.len() - stream.room);
        }
        if status == OK && stream.room == 0 {
            break Err(too_large());
        }
        // Broken, or cut: nothing is read and nothing is written.
        if status != OK || before == (stream.room, stream.left) {
            break Err(Trouble::BadLink);
        }
    };
    // SAFETY: it has been made by `init`.
    unsafe { compression_stream_destroy(&mut stream) };
    out.truncate(done?);
    Ok(out)
}

/// Images of the formatted text that wait for a drawing: by the number of the `Place`, the tab and the task.
#[derive(Default)]
pub struct Jobs {
    waiting: HashMap<u32, (u64, u64, Source)>,
    last: u32,
}

impl Jobs {
    /// Numbers of the tasks of this tab are not waited for any more.
    pub fn forget(&mut self, task: u64) -> Option<(u64, u32)> {
        let holder = *self.waiting.iter().find(|w| w.1 .1 == task)?.0;
        self.waiting.remove(&holder).map(|w| (w.0, holder))
    }
}

/// The text of a file and its folder.
type File = (Arc<str>, PathBuf);

/// Reads the file of an image off the main thread: it may be on a disk that does not answer.
fn read_in_background(
    path: String,
    language: Language,
    access: Arc<Access>,
    done: impl FnOnce(Result<File, Trouble>) + Send + 'static,
) -> std::io::Result<()> {
    let read = move || {
        let file = includes::picture(&path, &access).map_err(Trouble::Include)?;
        // The name `.dsl` belongs to many languages.
        if language == Language::Structurizr && !is_structurizr(&file.0) {
            return Err(Trouble::NotStructurizr);
        }
        Ok(file)
    };
    let work = move || done(read());
    std::thread::Builder::new().name("znotes-md-picture".into()).spawn(work).map(|_| ())
}

impl App {
    // ---- The formatted text --------------------------------------------------------------------------------

    /// The image of this task is a diagram: its text is found, drawn, and made into pixels.
    pub fn read_picture(&mut self, key: u64, task: u64, url: &str) {
        let Some(kind) = kind(url) else { return };
        let Kind::File(language) = kind else {
            let text = decode(url).map(|t| (Arc::from(t), None));
            // Later, as the answer for a file: this is called in the middle of a look at all images.
            later(self.host, move |a| a.picture_text(key, task, Language::PlantUml, text));
            return;
        };
        let (access, host) = (self.access_now(key), self.host);
        let done = move |read: Result<File, Trouble>| {
            let read = read.map(|(text, base)| (text, Some(base)));
            later(host, move |a| a.picture_text(key, task, language, read));
        };
        if let Err(e) = read_in_background(url.trim().to_string(), language, access, done) {
            later(host, move |a| a.picture_failed(key, task, Trouble::NoProcess(e.to_string())));
        }
    }

    /// The text of an image, and where its relative paths start.
    fn picture_text(
        &mut self,
        key: u64,
        task: u64,
        language: Language,
        read: Result<(Arc<str>, Option<PathBuf>), Trouble>,
    ) {
        let wanted = self.tabs.get(&key).and_then(|t| t.look.as_ref()).is_some_and(|l| l.waits_for(task));
        if !wanted {
            return;
        }
        let (text, base) = match read {
            Ok(read) => read,
            Err(trouble) => return self.picture_failed(key, task, trouble),
        };
        let includes = self.access_from(key, language, &text, base);
        let chosen = self.view_of_picture(key, task).filter(|_| language == Language::Structurizr);
        let (view, only) = chosen.unwrap_or_default();
        let source = Source { language, dark: is_app_dark(), text, includes, view, key: only };
        self.pictures.last = self.pictures.last.wrapping_add(1);
        let holder = self.pictures.last;
        self.pictures.waiting.insert(holder, (key, task, source.clone()));
        let place = Place { tab: key, generation: IN_PICTURE, holder, turn: 0, language };
        if let Some(answer) = self.diagrams.ask(place, source) {
            self.picture_drawn(holder, &answer);
        }
    }

    /// The drawing of an image is there, or why there is none.
    pub fn picture_drawn(&mut self, holder: u32, answer: &Answer) {
        let Some((key, task, source)) = self.pictures.waiting.remove(&holder) else { return };
        let list = list_of(self.host, views::of(answer), source.view);
        if let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) {
            look.picture_views(task, list);
        }
        let drawing = match answer {
            Ok((_, drawing)) => drawing.clone(),
            Err(trouble) => return self.picture_failed(key, task, trouble.clone()),
        };
        let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) else { return };
        if look.measure() {
            self.send_layer(key);
        }
        let Some(look) = self.tabs.get(&key).and_then(|t| t.look.as_ref()) else { return };
        let (width, height) = drawing.size;
        let shown = look.area.fit(drawing.size);
        let mut scale = (f64::from(shown.0) * look.area.scale / width).min((MOST_PIXELS / (width * height)).sqrt());
        // The text has the background of the app itself.
        let background = match drawing.backing {
            Backing::App => [0; 4],
            Backing::Light => WHITE,
            Backing::Dark => BLACK,
        };
        let mut part = Part { svg: drawing.svg.clone(), scale, area: [0.0, 0.0, width, height], background };
        // Sides are whole pixels: rounding may go over the limit.
        while part.pixels().is_none() && scale > 1e-6 {
            scale *= 0.99;
            part.scale = scale;
        }
        let (host, language, size) = (self.host, source.language, drawing.size);
        let done = Box::new(move |pixels: Result<crate::diagram_load::Pixels, Trouble>| {
            let picture = pixels.and_then(|p| {
                let made = autoreleasepool(|_| {
                    let pixels = (p.raster.width, p.raster.height);
                    let image = image_load::shown(&*bitmap(&p)?, size);
                    Some(Picture { image, size, pixels, whole: false })
                });
                made.ok_or(Trouble::NoAnswer)
            });
            later(host, move |a| a.picture_pixels(key, task, source, picture));
        });
        self.diagrams.raster(language, part, done);
    }

    fn picture_pixels(&mut self, key: u64, task: u64, source: Source, picture: Result<Picture, Trouble>) {
        let picture = match picture {
            Ok(picture) => picture,
            Err(trouble) => return self.picture_failed(key, task, trouble),
        };
        let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) else { return };
        if look.picture_ready(task, picture, source) {
            self.send_layer(key);
            self.next_images();
        }
    }

    fn picture_failed(&mut self, key: u64, task: u64, trouble: Trouble) {
        let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) else { return };
        if look.picture_failed(task, trouble) {
            self.send_layer(key);
            self.next_images();
        }
    }

    /// What the user may allow has been allowed: images that waited for it are read anew.
    pub fn retry_pictures(&mut self, key: u64) {
        let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) else { return };
        if look.retry_pictures() {
            self.send_layer(key);
            self.next_images();
        }
    }

    /// The button of a frame: "Allow" or "Load" of a diagram, otherwise images from the web.
    pub fn picture_button(&mut self, key: u64, allows: Allows) {
        match allows {
            Allows::Include { needs, what } => self.grant(key, needs, what),
            Allows::Images => self.load_images(key),
        }
    }

    /// An item of the menu of an image that is a diagram.
    pub fn picture_act(&mut self, key: u64, id: u64, act: Act) {
        let source = self.tabs.get(&key).and_then(|t| t.look.as_ref()).and_then(|l| l.source_of_picture(id));
        let Some(source) = source else {
            return self.tell(key, strings::NO_PICTURE.get(self.host).into_owned());
        };
        let block = self.block_of_picture(key, id).filter(|_| source.language == Language::Structurizr);
        // A copy of a diagram without colors of its own is light.
        let source = Source { dark: source.dark && act == Act::Open, ..source };
        self.want(Wanted { tab: key, act, source, from: Origin::Image, block, large: false, quiet: false });
    }

    /// The number of the choice for the image of this widget.
    fn block_of_picture(&mut self, key: u64, id: u64) -> Option<u64> {
        let tab = self.tabs.get_mut(&key)?;
        Some(tab.views.image(tab.look.as_ref()?.url_of(id)?))
    }

    /// The view that is chosen for the image of this task, and the key of the one that its address names.
    fn view_of_picture(&mut self, key: u64, task: u64) -> Option<(Option<u64>, Option<Arc<str>>)> {
        let tab = self.tabs.get_mut(&key)?;
        let block = tab.views.image(tab.look.as_ref()?.url_of_task(task)?);
        Some((tab.views.view(block), tab.views.key(block)))
    }

    /// A view from the menu of an image.
    pub fn picture_view(&mut self, key: u64, id: u64, view: u64) {
        let Some(block) = self.block_of_picture(key, id) else { return };
        self.tabs.entry(key).and_modify(|t| t.views.set(block, view));
        self.view_chosen(key, block, None);
    }

    /// The view of an image has been chosen somewhere: the formatted text shows it too.
    pub fn pictures_follow(&mut self, key: u64, block: u64) {
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        let Some(look) = &mut tab.look else { return };
        let views = &mut tab.views;
        if look.redraw_pictures(|url| views.image(url) == block) {
            self.next_images();
        }
    }

    /// A command of the menu when the cursor is in the line of such an image. `false`: it is not.
    pub fn picture_command(&mut self, key: u64, act: Act) -> bool {
        let found = self.tabs.get(&key).and_then(|t| {
            let look = t.look.as_ref()?;
            look.diagram_picture_at(&crate::wysiwyg::selected(t.doc))
        });
        let Some(id) = found else { return false };
        // There is no zoom in place: the large window has it.
        if !matches!(act, Act::In | Act::Out | Act::Fit) {
            self.picture_act(key, id, act);
        }
        true
    }

    // ---- The preview ---------------------------------------------------------------------------------------

    /// `<holder> <turn> <dark: 0 or 1> <address>`: the page asks for the text of an image that is a diagram.
    pub fn picture_asked(&mut self, key: u64, generation: u64, message: &str) -> Option<()> {
        let mut words = message.splitn(4, ' ');
        let holder: u32 = words.next()?.parse().ok()?;
        let turn: u32 = words.next()?.parse().ok()?;
        let _dark = words.next()?;
        let url = words.next()?.to_string();
        let kind = kind(&url);
        let language = match kind {
            Some(Kind::File(language)) => language,
            _ => Language::PlantUml,
        };
        let place = Place { tab: key, generation, holder, turn, language };
        match kind {
            Some(Kind::File(_)) => {
                if language == Language::Structurizr {
                    let tab = self.tabs.get_mut(&key).filter(|t| t.generation == generation)?;
                    tab.views.show_image(Holder::Page(holder), &url);
                }
                let (access, host) = (self.access_now(key), self.host);
                let done = move |read: Result<File, Trouble>| {
                    later(host, move |a| match read {
                        Ok((text, base)) => a.picture_for_page(place, &text, Some(base), false),
                        Err(trouble) => a.tell_diagram(place, &Err(trouble)),
                    });
                };
                if let Err(e) = read_in_background(url.trim().to_string(), language, access, done) {
                    self.tell_diagram(place, &Err(Trouble::NoProcess(e.to_string())));
                }
            }
            _ => match decode(&url) {
                Ok(text) => self.picture_for_page(place, &text, None, true),
                Err(trouble) => self.tell_diagram(place, &Err(trouble)),
            },
        }
        Some(())
    }

    /// The page gets the text, and then asks for its drawing like for the one of a block.
    fn picture_for_page(&mut self, place: Place, text: &str, base: Option<PathBuf>, encoded: bool) {
        let Some(tab) = self.tabs.get(&place.tab).filter(|t| t.generation == place.generation) else { return };
        let Some(view) = &tab.view else { return };
        let mut js = format!("zn.read({}, {}, {{ language: ", place.holder, place.turn);
        quote(place.language.name(), &mut js);
        js += ", text: ";
        quote(&text.replace("\r\n", "\n").replace('\r', "\n"), &mut js);
        js += ", base: ";
        quote(base.as_deref().and_then(|b| b.to_str()).unwrap_or(""), &mut js);
        js += ", note: ";
        let note = if encoded { strings::DRAWN_HERE.get(self.host) } else { "".into() };
        quote(&note, &mut js);
        js += " })";
        view.call(0, &js);
    }
}

/// Why an image that is a diagram is a frame: the reason, or what has to be allowed with its button.
pub fn explain(host: znotes_plugin::Host, trouble: &Trouble) -> (String, Option<Button>) {
    let explained = diagram::explain(host, trouble);
    match (explained.needs.first(), trouble) {
        (Some(need), Trouble::Include(Problem::Needs(needs))) => {
            let allows = Allows::Include { needs: (**needs).clone(), what: need.what };
            let button = Button { title: need.button.clone(), allows };
            (format!("{}\n{}", need.text, need.list.join("\n")), Some(button))
        }
        _ => (explained.reason, None),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_is_a_diagram() {
        for (url, language) in [
            ("a.puml", Language::PlantUml),
            (" img/b.PU?raw=true ", Language::PlantUml),
            ("../c%20d.mmd#x", Language::Mermaid),
            ("a#b.plantuml", Language::PlantUml),
            ("/x/y.mermaid", Language::Mermaid),
            ("c4/workspace.DSL", Language::Structurizr),
            ("%D1%81%D1%85%D0%B5%D0%BC%D0%B0.puml", Language::PlantUml),
        ] {
            assert_eq!(kind(url), Some(Kind::File(language)), "{url}");
        }
        for url in [
            "http://plantuml.com/plantuml/png/x",
            "https://www.plantuml.com/plantuml/svg/~h41",
            "HTTPS://WWW.PlantUML.com:443/plantuml/img/x?a=b",
            "https://plantuml.com./plantuml/uml/x",
        ] {
            assert_eq!(kind(url), Some(Kind::Encoded), "{url}");
        }
        for url in [
            "a.png",
            "puml",
            "https://a.b/x.puml",
            "data:x.puml",
            "https://plantuml.com/logo.png",
            "https://www.plantuml.com/plantuml/proxy?src=https://a.b/x.puml",
            "https://plantuml.com/plantuml/png/",
            "https://plantuml.com.evil.example/plantuml/png/x",
            "https://evil.example/plantuml.com/plantuml/png/x",
            "https://plantuml.com@[::1]/plantuml/png/x",
        ] {
            assert_eq!(kind(url), None, "{url}");
        }
        assert_eq!(sends_text("https://mermaid.ink/img/pako:x"), Some("mermaid.ink"));
        assert_eq!(sends_text("http://MERMAID.ink/svg/x?theme=dark"), Some("mermaid.ink"));
        for url in ["https://mermaid.ink/", "https://mermaid.ink.evil.example/img/x", "img/x.png"] {
            assert_eq!(sends_text(url), None, "{url}");
        }
    }

    #[test]
    fn the_key_of_a_view() {
        for (url, want) in [
            ("x.dsl#around", Some("around")),
            (" c4/%D1%85.DSL?raw=1#a%5Fb ", Some("a_b")),
            ("x.dsl#a#b", Some("a#b")),
            ("a#b.dsl", None),
            ("x.dsl", None),
            ("x.dsl#", None),
            ("x.puml#a", None),
            ("https://a.b/x.dsl#a", None),
        ] {
            assert_eq!(key(url).as_deref(), want, "{url}");
        }
    }

    #[link(name = "compression")]
    extern "C" {
        fn compression_encode_buffer(
            to: *mut u8,
            room: usize,
            from: *const u8,
            length: usize,
            scratch: *mut c_void,
            algorithm: i32,
        ) -> usize;
    }

    fn deflate(data: &[u8]) -> Vec<u8> {
        let mut to = vec![0; data.len() / 2 + 1024];
        // SAFETY: both buffers are as long as said; without a scratch buffer the function makes its own.
        let length = unsafe {
            compression_encode_buffer(to.as_mut_ptr(), to.len(), data.as_ptr(), data.len(), std::ptr::null_mut(), 0x205)
        };
        assert!(length > 0);
        to.truncate(length);
        to
    }

    fn pack(data: &[u8]) -> String {
        const SIGNS: &[u8] = b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-_";
        let mut out = String::new();
        for three in data.chunks(3) {
            let n = three.iter().chain([0, 0].iter()).take(3).fold(0u32, |n, b| n << 8 | u32::from(*b));
            out.extend([18, 12, 6, 0].map(|s| char::from(SIGNS[(n >> s & 63) as usize])));
        }
        out
    }

    /// The addresses are made by the code of the documentation of PlantUML, with zlib.
    #[test]
    fn text_of_an_address() {
        let decode = |data: &str| super::decode(&format!("https://www.plantuml.com/plantuml/png/{data}"));
        let hello = "@startuml\nAlice -> Bob: Привет\n@enduml\n";
        for data in [
            "SoWkIImgAStDuNBCoKnELT2rKt3AJx9Ik33_OiE57HSsNTXwiOdB8JKl1QG40000",
            "~1SoWkIImgAStDuNBCoKnELT2rKt3AJx9Ik33_OiE57HSsNTXwiOdB8JKl1QG40000",
        ] {
            assert_eq!(decode(data).as_deref(), Ok(hello), "{data}");
        }
        assert_eq!(decode("~h41202d3e2042").as_deref(), Ok("A -> B"));
        for data in ["~h4", "~hzz", "~hff", "SoWkIImgAStDuNBCoKnELT2rKt3AJx9I", "____", "!!!", "~h", "~h20"] {
            assert_eq!(decode(data), Err(Trouble::BadLink), "{data}");
        }
        // Many megabytes in a few kilobytes: no more than the limit is unpacked.
        assert_eq!(decode(&pack(&deflate(&vec![b' '; 64 << 20]))), Err(too_large()));
        assert_eq!(decode(&pack(&deflate(&vec![b' '; LARGEST_TEXT + 1]))), Err(too_large()));
        let largest = "a".repeat(LARGEST_TEXT);
        assert_eq!(decode(&pack(&deflate(largest.as_bytes()))), Ok(largest));
        assert_eq!(decode(&"0".repeat(LONGEST_ADDRESS + 1)), Err(too_large()));
    }
}
