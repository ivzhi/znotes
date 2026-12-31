//! What the plugin and `znotes-diagram`, the program that draws diagrams, say to each other. The file is a part of both.
//!
//! Neither side trusts the other: every length is compared with its limit before memory is taken, and an answer that is
//! wrong in anything is no answer at all.

#![allow(dead_code)] // each side writes what the other one reads

use crate::includes::Lacks;
use std::io::{self, Error, ErrorKind, Read, Write};
use std::sync::Arc;

/// The file of the program, next to the library of the plugin.
pub const PROGRAM: &str = "znotes-diagram";
/// Versions of the engines.
pub const MERMAID: &str = include_str!("../assets/mermaid.version");
pub const PLANTUML: &str = include_str!("../assets/plantuml.version");

/// In bytes. Mermaid itself takes 50 000 characters.
pub const LARGEST_TEXT: usize = 256 << 10;
pub const LARGEST_SVG: usize = 4 << 20;
/// A name of a font, a kind, a title, a warning, an error.
pub const LARGEST_NOTE: usize = 4 << 10;
pub const MOST_WARNINGS: usize = 16;
/// A file that a diagram includes, all of them, and how many there may be.
pub const LARGEST_FILE: usize = 1 << 20;
pub const LARGEST_FILES: usize = 10 << 20;
pub const MOST_FILES: usize = 100;
/// How many times they may be named.
pub const MOST_LINKS: usize = 1000;
/// Themes of a text of Structurizr, icons in one picture of it, and how many of them a theme may name.
pub const MOST_THEMES: usize = 20;
pub const MOST_ICONS: usize = 100;
pub const MOST_ICON_NAMES: usize = 10_000;
/// Of an icon, in pixels: there is no more of it than a sharp screen can show.
pub const ICON_SIDE: u32 = 128;
/// Of a diagram, in points.
pub const LARGEST_SIDE: f64 = 100_000.0;

/// Of the views of one text, how many there may be and how much they all take, in bytes.
pub const MOST_VIEWS: usize = 500;
pub const LARGEST_VIEWS: usize = 128 << 10;
/// Of a view, in bytes. `MOST_VIEWS` of the longest ones are within `LARGEST_VIEWS`.
pub const LARGEST_VIEW_NAME: usize = 160;
pub const LARGEST_VIEW_KEY: usize = 80;

const DRAW: &[u8; 4] = b"ZND7";
const COLLECT: &[u8; 4] = b"ZNC2";
const RASTER: &[u8; 4] = b"ZNP1";
const ICONS: &[u8; 4] = b"ZNT1";
const DRAWN: &[u8; 4] = b"ZNS3";
const VIEWS: &[u8; 4] = b"ZNV1";
const PATHS: &[u8; 4] = b"ZNI2";
const NAMES: &[u8; 4] = b"ZNA1";
/// An error, whatever was asked for.
pub const FAILED: &[u8; 4] = b"ZNE4";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Language {
    Mermaid,
    PlantUml,
    Structurizr,
}

impl Language {
    pub const ALL: [Language; 3] = [Language::Mermaid, Language::PlantUml, Language::Structurizr];

    /// The only argument of the program: a process has one engine.
    pub fn name(self) -> &'static str {
        match self {
            Language::Mermaid => "mermaid",
            Language::PlantUml => "plantuml",
            Language::Structurizr => "structurizr",
        }
    }
}

/// Of a text with several diagrams; the first one is drawn always. Mermaid has one in a text.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Bounds {
    /// By the clock of the system, in milliseconds of Unix: when the drawing must be ready.
    pub until: f64,
    pub most: u32,
}

/// Every diagram of a text.
pub const ALL: u32 = u32::MAX;

impl Bounds {
    pub const NONE: Bounds = Bounds { until: f64::MAX, most: ALL };
}

#[derive(Debug, Clone, PartialEq)]
pub enum Request {
    /// In the language of the process.
    Draw {
        dark: bool,
        /// A list of families as in CSS. Empty: the one of the engine.
        font: String,
        text: String,
        /// What it includes. The program cannot read a file itself: it answers with `Fault::Asked`.
        files: Vec<Arc<str>>,
        links: Vec<Link>,
        bounds: Bounds,
        /// `View::id`, of a text with several views. `None`, or one that the text does not have: the default view.
        view: Option<u64>,
        /// The key of the only view that is wanted, also of one that is not in the list. The answer has no list then.
        key: Option<String>,
        styling: Styling,
    },
    /// Which icons does this theme of Structurizr name? The answer is a list of names, each of them once. The program has
    /// seen nothing else before it (diagram_load.rs).
    Icons {
        theme: Arc<str>,
    },
    /// What does the text include, if there is nothing in any file? The answer is `Paths`.
    Collect {
        text: String,
        /// See `Bounds`.
        until: f64,
    },
    Raster(Part),
}

/// Themes and icons of a text of Structurizr, as far as they are there. The picture is drawn without the rest.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Styling {
    /// JSON.
    pub themes: Vec<Arc<str>>,
    /// `to` is a theme, from 1. 0: it is not there, and the plugin says why.
    pub named: Vec<Link>,
    pub icons: Vec<Icon>,
    pub shown: Vec<IconLink>,
}

/// Pixels as in `Raster`: red, green, blue and alpha, colors multiplied by alpha. Neither side is longer than
/// `ICON_SIDE`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Icon {
    pub width: u32,
    pub height: u32,
    pub pixels: Arc<[u8]>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IconLink {
    pub by: By,
    /// As it is written there. It may be `data:` with all of the icon.
    pub name: Arc<str>,
    /// An icon, from 1. 0: as in `Styling::named`.
    pub to: u32,
}

/// Who names an icon.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum By {
    /// A text, as in `Link`.
    Text(u32),
    /// A theme, from 1.
    Theme(u32),
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct Paths {
    pub all: Vec<String>,
    /// So many first diagrams of the text they are of. There was no time for the others.
    pub most: u32,
}

/// `Failure::code` of `Fault::Asked`: the path is that of `workspace extends`, and only a file will do.
pub const ASKS_FOR_BASE: &str = "base";

/// Files have numbers from 1, and 0 is the text of the diagram.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Link {
    pub from: u32,
    /// As the engine names it there. In Structurizr a path may be a folder: then it has a link for each file, in order.
    pub path: String,
    pub to: u32,
}

/// A part of a clean SVG (svg_clean.rs) as pixels.
#[derive(Debug, Clone, PartialEq)]
pub struct Part {
    pub svg: String,
    /// Pixels in a point.
    pub scale: f64,
    /// In points of the SVG: left, top, width, height.
    pub area: [f64; 4],
    /// Red, green, blue, alpha.
    pub background: [u8; 4],
}

impl Part {
    pub fn pixels(&self) -> Option<(u32, u32)> {
        let good = self.scale > 0.0
            && self.scale <= 64.0
            && self.area.iter().all(|n| (0.0..=LARGEST_SIDE).contains(n))
            && self.area[2..].iter().all(|n| *n > 0.0);
        let side = |n: f64| (n * self.scale).round().max(1.0);
        let (width, height) = (side(self.area[2]), side(self.area[3]));
        (good && width * height <= MOST_PIXELS).then_some((width as u32, height as u32))
    }
}

/// Of one raster: 128 MB.
pub const MOST_PIXELS: f64 = 32e6;

/// What stands behind a diagram, so that its colors can be seen.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Backing {
    /// The diagram has no colors of its own: it is drawn in those of the app.
    App,
    Light,
    Dark,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Drawing {
    pub svg: String,
    pub size: (f64, f64),
    pub backing: Backing,
    /// How many diagrams of the text it shows, and how many there are.
    pub shown: (u32, u32),
    /// As the engine calls it: `flowchart-v2`, `sequence`.
    pub kind: String,
    pub title: String,
    pub warnings: Vec<Warning>,
    /// Empty in the languages where a text is one picture.
    pub views: Views,
    /// The program does not say it: the plugin finds it in the SVG (diagram_map.rs).
    pub spots: Vec<Spot>,
    /// Icons of themes that elements of this picture have and the request does not: the theme, from 1, and the name.
    pub wanted: Vec<(u32, Arc<str>)>,
    /// The program does not say it either: what the picture is drawn without (styling.rs).
    pub lacks: Lacks,
}

/// One of the pictures that a text of Structurizr describes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct View {
    /// The same whenever the text is read, and whatever other views it has.
    pub id: u64,
    pub kind: ViewKind,
    /// Its title, or what it is about. Cut, as the key is.
    pub name: String,
    /// Empty: the author has not given any.
    pub key: String,
    /// The text has no views, and this one is made by the rules of Structurizr.
    pub made: bool,
    /// The one that is seen first. There is one such in a list.
    pub first: bool,
}

/// Every answer about a text has all its views, in the order of the list for the user.
pub type Views = Arc<[View]>;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ViewKind {
    Landscape,
    Context,
    Container,
    Component,
    Dynamic,
    Deployment,
    Filtered,
    Custom,
    Image,
}

impl ViewKind {
    /// Its number here is its byte.
    pub const ALL: [ViewKind; 9] = [
        ViewKind::Landscape,
        ViewKind::Context,
        ViewKind::Container,
        ViewKind::Component,
        ViewKind::Dynamic,
        ViewKind::Deployment,
        ViewKind::Filtered,
        ViewKind::Custom,
        ViewKind::Image,
    ];

    /// The word of the language, and `Drawing::kind`.
    pub fn name(self) -> &'static str {
        match self {
            ViewKind::Landscape => "systemLandscape",
            ViewKind::Context => "systemContext",
            ViewKind::Container => "container",
            ViewKind::Component => "component",
            ViewKind::Dynamic => "dynamic",
            ViewKind::Deployment => "deployment",
            ViewKind::Filtered => "filtered",
            ViewKind::Custom => "custom",
            ViewKind::Image => "image",
        }
    }
}

/// Where a part of a picture comes from, or leads to.
#[derive(Debug, Clone, PartialEq)]
pub struct Spot {
    /// In points of the picture: left, top, width, height.
    pub area: [f32; 4],
    /// Of the text, from 1; 0: not known.
    pub line: u32,
    /// As it is in the text.
    pub link: Option<Arc<str>>,
    /// How much of each side, around the middle, hides what has been drawn before: 1 is everything, 0 is nothing.
    pub hides: f32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Warning {
    pub code: String,
    pub text: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Fault {
    /// The text is wrong; the message says why.
    Text,
    /// The engine does not know such a diagram.
    Kind,
    /// More than the engine is allowed to draw.
    Limit,
    /// The engine failed.
    Engine,
    /// It includes something that is not in znotes; the message is its address.
    Missing,
    /// It includes a file that the request does not have; the message is its path.
    Asked,
    /// A file includes itself.
    Circle,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Failure {
    pub fault: Fault,
    /// Of the text, from 1; 0: not known.
    pub line: u32,
    pub message: String,
    /// Which text of znotes says it, with `message` in the places for values (structurizr_says.rs). Empty: `message` is
    /// in the words of the engine.
    pub code: String,
    /// Of a text whose list of views is known, though this one is not drawn.
    pub views: Views,
    /// `Asked`: where the path is written. `Circle`: which file it is. In Structurizr: always the file that `line` is of.
    pub file: u32,
    /// If it is a file of Structurizr: the line of the text that includes it, by itself or through others.
    pub top: u32,
}

impl Failure {
    pub fn new(fault: Fault, line: u32, message: impl Into<String>) -> Failure {
        Failure { fault, line, message: message.into(), code: String::new(), views: Views::default(), file: 0, top: 0 }
    }
}

fn wrong(what: &str) -> Error {
    Error::new(ErrorKind::InvalidData, what)
}

// ---- Reading -------------------------------------------------------------------------------------------------

fn array<const N: usize>(from: &mut impl Read) -> io::Result<[u8; N]> {
    let mut out = [0; N];
    from.read_exact(&mut out)?;
    Ok(out)
}

fn number(from: &mut impl Read) -> io::Result<u32> {
    array(from).map(u32::from_le_bytes)
}

fn decimal(from: &mut impl Read) -> io::Result<f64> {
    let n = array(from).map(f64::from_le_bytes)?;
    if n.is_finite() {
        Ok(n)
    } else {
        Err(wrong("not a number"))
    }
}

fn text(from: &mut impl Read, largest: usize) -> io::Result<String> {
    let length = number(from)? as usize;
    if length > largest {
        return Err(wrong("too long"));
    }
    let mut out = vec![0; length];
    from.read_exact(&mut out)?;
    String::from_utf8(out).map_err(|_| wrong("not a text"))
}

fn count(from: &mut impl Read, most: usize) -> io::Result<usize> {
    let count = number(from)? as usize;
    if count > most {
        return Err(wrong("too many"));
    }
    Ok(count)
}

impl Request {
    /// `None`: there will be no more of them.
    pub fn read(from: &mut impl Read) -> io::Result<Option<Request>> {
        let mut sign = [0; 4];
        if from.read(&mut sign[..1])? == 0 {
            return Ok(None);
        }
        from.read_exact(&mut sign[1..])?;
        Ok(Some(match &sign {
            DRAW => {
                let [dark] = array(from)?;
                if dark > 1 {
                    return Err(wrong("unknown theme"));
                }
                let (font, its) = (text(from, LARGEST_NOTE)?, text(from, LARGEST_TEXT)?);
                let count = count(from, MOST_FILES)?;
                let (mut files, mut left) = (Vec::with_capacity(count), LARGEST_FILES);
                for _ in 0..count {
                    let file = text(from, LARGEST_FILE.min(left))?;
                    left -= file.len();
                    files.push(file.into());
                }
                let links = (0..self::count(from, MOST_LINKS)?).map(|_| {
                    let link = Link { from: number(from)?, path: text(from, LARGEST_NOTE)?, to: number(from)? };
                    let good = link.from as usize <= count && (1..=count).contains(&(link.to as usize));
                    good.then_some(link).ok_or_else(|| wrong("a link to nowhere"))
                });
                let links = links.collect::<io::Result<_>>()?;
                let bounds = Bounds { until: decimal(from)?, most: number(from)? };
                let view = match array(from)? {
                    [0] => None,
                    [1] => Some(array(from).map(u64::from_le_bytes)?),
                    _ => return Err(wrong("unknown view")),
                };
                let key = match array(from)? {
                    [0] => None,
                    [1] => Some(text(from, LARGEST_NOTE)?),
                    _ => return Err(wrong("unknown key")),
                };
                let styling = read_styling(from, files.len())?;
                Request::Draw { dark: dark == 1, font, text: its, files, links, bounds, view, key, styling }
            }
            ICONS => Request::Icons { theme: text(from, LARGEST_FILE)?.into() },
            COLLECT => Request::Collect { text: text(from, LARGEST_TEXT)?, until: decimal(from)? },
            RASTER => {
                let scale = decimal(from)?;
                let area = [decimal(from)?, decimal(from)?, decimal(from)?, decimal(from)?];
                let part = Part { scale, area, background: array(from)?, svg: String::new() };
                part.pixels().ok_or_else(|| wrong("a part of a wrong size"))?;
                Request::Raster(Part { svg: text(from, LARGEST_SVG)?, ..part })
            }
            _ => return Err(wrong("unknown request")),
        }))
    }
}

/// `texts`: how many files the request has.
fn read_styling(from: &mut impl Read, texts: usize) -> io::Result<Styling> {
    let (mut out, mut left) = (Styling::default(), LARGEST_FILES);
    for _ in 0..count(from, MOST_THEMES)? {
        let theme = text(from, LARGEST_FILE.min(left))?;
        left -= theme.len();
        out.themes.push(theme.into());
    }
    let (is_text, is_theme) = (|n: u32| n as usize <= texts, |n: u32, all: usize| n as usize <= all);
    for _ in 0..count(from, MOST_LINKS)? {
        let link = Link { from: number(from)?, path: text(from, LARGEST_NOTE)?, to: number(from)? };
        if !is_text(link.from) || !is_theme(link.to, out.themes.len()) {
            return Err(wrong("a link to nowhere"));
        }
        out.named.push(link);
    }
    for _ in 0..count(from, 2 * MOST_ICONS)? {
        let (width, height) = (number(from)?, number(from)?);
        if ![width, height].iter().all(|n| (1..=ICON_SIDE).contains(n)) {
            return Err(wrong("an icon of a wrong size"));
        }
        let mut pixels = vec![0; (width * height * 4) as usize];
        from.read_exact(&mut pixels)?;
        out.icons.push(Icon { width, height, pixels: pixels.into() });
    }
    let mut left = LARGEST_FILES;
    for _ in 0..count(from, MOST_LINKS)? {
        let [kind] = array(from)?;
        let who = number(from)?;
        let by = match kind {
            0 if is_text(who) => By::Text(who),
            1 if who > 0 && is_theme(who, out.themes.len()) => By::Theme(who),
            _ => return Err(wrong("an icon of nobody")),
        };
        let name = text(from, LARGEST_FILE.min(left))?;
        left -= name.len();
        let to = number(from)?;
        if to as usize > out.icons.len() {
            return Err(wrong("a link to nowhere"));
        }
        out.shown.push(IconLink { by, name: name.into(), to });
    }
    Ok(out)
}

/// The answer to `Request::Icons`.
pub fn read_names(from: &mut impl Read) -> io::Result<Vec<Arc<str>>> {
    if &array(from)? != NAMES {
        return Err(wrong("unknown answer"));
    }
    let mut left = LARGEST_FILE;
    let names = (0..count(from, MOST_ICON_NAMES)?).map(|_| {
        let name = text(from, left)?;
        left -= name.len();
        Ok(name.into())
    });
    names.collect()
}

/// As much as `read_names` takes. The one who reads the theme keeps to the same limits, or else names that the picture
/// needs would not be in the list.
pub fn names_bytes(names: &[Arc<str>]) -> Vec<u8> {
    let mut left = LARGEST_FILE;
    let fits = |n: &&Arc<str>| {
        let rest = left.checked_sub(n.len());
        left = rest.unwrap_or(0);
        rest.is_some()
    };
    let names: Vec<&Arc<str>> = names.iter().take(MOST_ICON_NAMES).take_while(fits).collect();
    let mut out = NAMES.to_vec();
    out.extend((names.len() as u32).to_le_bytes());
    names.iter().for_each(|n| put(&mut out, n));
    out
}

/// The answer to `Request::Draw` in a language where a text has several views. Their list comes before the drawing, which
/// may take too long or fail: `tell` gets it at once. Without a list there is only the answer.
pub fn read_view(from: &mut impl Read, tell: impl FnOnce(Views)) -> io::Result<Result<Drawing, Failure>> {
    let mut sign = array(from)?;
    if &sign == VIEWS {
        tell(read_views(from)?);
        sign = array(from)?;
    }
    read_after(sign, from)
}

/// The answer to `Request::Draw`. The one to `Request::Raster` is a `Raster`, or `Failure`.
pub fn read_drawing(from: &mut impl Read) -> io::Result<Result<Drawing, Failure>> {
    read_after(array(from)?, from)
}

fn read_after(sign: [u8; 4], from: &mut impl Read) -> io::Result<Result<Drawing, Failure>> {
    match &sign {
        DRAWN => {}
        FAILED => return read_failure(from).map(Err),
        _ => return Err(wrong("unknown answer")),
    }
    let size = (decimal(from)?, decimal(from)?);
    if ![size.0, size.1].iter().all(|n| (1.0..=LARGEST_SIDE).contains(n)) {
        return Err(wrong("a wrong size"));
    }
    let backing = match array(from)? {
        [0] => Backing::App,
        [1] => Backing::Light,
        [2] => Backing::Dark,
        _ => return Err(wrong("unknown backing")),
    };
    let shown = (number(from)?, number(from)?);
    if shown.0 == 0 || shown.0 > shown.1 {
        return Err(wrong("a wrong count"));
    }
    let (kind, title) = (text(from, LARGEST_NOTE)?, text(from, LARGEST_NOTE)?);
    let count = count(from, MOST_WARNINGS)?;
    let mut warnings = Vec::with_capacity(count);
    for _ in 0..count {
        warnings.push(Warning { code: text(from, LARGEST_NOTE)?, text: text(from, LARGEST_NOTE)? });
    }
    let views = read_views(from)?;
    let mut left = LARGEST_FILES;
    let wanted = (0..self::count(from, MOST_ICONS)?).map(|_| {
        let theme = number(from)?;
        let name = text(from, LARGEST_FILE.min(left))?;
        left -= name.len();
        Ok((theme, name.into()))
    });
    let wanted = wanted.collect::<io::Result<_>>()?;
    let svg = text(from, LARGEST_SVG)?;
    let (spots, lacks) = (Vec::new(), Lacks::default());
    Ok(Ok(Drawing { svg, size, backing, shown, kind, title, warnings, views, spots, wanted, lacks }))
}

fn read_views(from: &mut impl Read) -> io::Result<Views> {
    let count = count(from, MOST_VIEWS)?;
    let (mut all, mut left) = (Vec::with_capacity(count), LARGEST_VIEWS);
    for _ in 0..count {
        let id = array(from).map(u64::from_le_bytes)?;
        let [kind, marks] = array(from)?;
        let kind = *ViewKind::ALL.get(usize::from(kind)).ok_or_else(|| wrong("unknown kind of a view"))?;
        if marks > 3 {
            return Err(wrong("unknown marks of a view"));
        }
        left = left.checked_sub(VIEW).ok_or_else(|| wrong("too many views"))?;
        let name = text(from, LARGEST_VIEW_NAME.min(left))?;
        left -= name.len();
        let key = text(from, LARGEST_VIEW_KEY.min(left))?;
        left -= key.len();
        all.push(View { id, kind, name, key, made: marks & 1 > 0, first: marks & 2 > 0 });
    }
    if all.iter().filter(|v| v.first).count() != all.len().min(1) {
        return Err(wrong("which view is the first?"));
    }
    Ok(all.into())
}

/// The answer to `Request::Collect`.
pub fn read_paths(from: &mut impl Read) -> io::Result<Paths> {
    if &array(from)? != PATHS {
        return Err(wrong("unknown answer"));
    }
    let most = number(from)?;
    let all = (0..count(from, MOST_FILES)?).map(|_| text(from, LARGEST_NOTE)).collect::<io::Result<_>>()?;
    Ok(Paths { all, most })
}

/// After its sign.
pub fn read_failure(from: &mut impl Read) -> io::Result<Failure> {
    let fault = match array(from)? {
        [0] => Fault::Text,
        [1] => Fault::Kind,
        [2] => Fault::Limit,
        [3] => Fault::Engine,
        [4] => Fault::Missing,
        [5] => Fault::Asked,
        [6] => Fault::Circle,
        _ => return Err(wrong("unknown fault")),
    };
    let (line, file, top) = (number(from)?, number(from)?, number(from)?);
    let (message, code) = (text(from, LARGEST_NOTE)?, text(from, LARGEST_NOTE)?);
    Ok(Failure { fault, line, file, top, message, code, views: read_views(from)? })
}

// ---- Writing -------------------------------------------------------------------------------------------------

/// As much of a text as `text` takes.
pub fn cut(text: &str, largest: usize) -> &str {
    let mut end = text.len().min(largest);
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    &text[..end]
}

fn put(out: &mut Vec<u8>, text: &str) {
    out.extend((text.len() as u32).to_le_bytes());
    out.extend(text.as_bytes());
}

fn put_note(out: &mut Vec<u8>, text: &str) {
    put(out, cut(text, LARGEST_NOTE));
}

/// See `read_view`.
pub fn views_bytes(views: &[View]) -> Vec<u8> {
    let mut out = VIEWS.to_vec();
    put_views(&mut out, views);
    out
}

/// Of a view besides its texts.
const VIEW: usize = 8 + 2 + 4 + 4;

fn put_views(out: &mut Vec<u8>, views: &[View]) {
    let views = &views[..views.len().min(MOST_VIEWS)];
    out.extend((views.len() as u32).to_le_bytes());
    for v in views {
        out.extend(v.id.to_le_bytes());
        out.push(v.kind as u8);
        out.push(u8::from(v.made) | u8::from(v.first) << 1);
        put(out, cut(&v.name, LARGEST_VIEW_NAME));
        put(out, cut(&v.key, LARGEST_VIEW_KEY));
    }
}

impl View {
    /// In memory, about.
    pub fn size(&self) -> usize {
        size_of::<View>() + self.name.len() + self.key.len()
    }
}

impl Request {
    pub fn bytes(&self) -> Vec<u8> {
        let mut out = Vec::new();
        match self {
            Request::Draw { dark, font, text, files, links, bounds, view, key, styling } => {
                out.extend(DRAW);
                out.push(u8::from(*dark));
                put_note(&mut out, font);
                put(&mut out, text);
                out.extend((files.len() as u32).to_le_bytes());
                files.iter().for_each(|f| put(&mut out, f));
                put_links(&mut out, links);
                out.extend(bounds.until.to_le_bytes());
                out.extend(bounds.most.to_le_bytes());
                out.push(u8::from(view.is_some()));
                out.extend(view.iter().flat_map(|v| v.to_le_bytes()));
                out.push(u8::from(key.is_some()));
                // The keys of views are shorter: one that is cut is none of them.
                key.iter().for_each(|k| put_note(&mut out, k));
                styling.put(&mut out);
            }
            Request::Icons { theme } => {
                out.extend(ICONS);
                put(&mut out, theme);
            }
            Request::Collect { text, until } => {
                out.extend(COLLECT);
                put(&mut out, text);
                out.extend(until.to_le_bytes());
            }
            Request::Raster(part) => {
                out.extend(RASTER);
                [part.scale].iter().chain(&part.area).for_each(|n| out.extend(n.to_le_bytes()));
                out.extend(part.background);
                put(&mut out, &part.svg);
            }
        }
        out
    }
}

fn put_links(out: &mut Vec<u8>, links: &[Link]) {
    out.extend((links.len() as u32).to_le_bytes());
    for link in links {
        out.extend(link.from.to_le_bytes());
        put_note(out, &link.path);
        out.extend(link.to.to_le_bytes());
    }
}

impl Styling {
    fn put(&self, out: &mut Vec<u8>) {
        out.extend((self.themes.len() as u32).to_le_bytes());
        self.themes.iter().for_each(|t| put(out, t));
        put_links(out, &self.named);
        out.extend((self.icons.len() as u32).to_le_bytes());
        for icon in &self.icons {
            out.extend(icon.width.to_le_bytes());
            out.extend(icon.height.to_le_bytes());
            out.extend(&*icon.pixels);
        }
        out.extend((self.shown.len() as u32).to_le_bytes());
        for link in &self.shown {
            let (kind, who) = match link.by {
                By::Text(n) => (0, n),
                By::Theme(n) => (1, n),
            };
            out.push(kind);
            out.extend(who.to_le_bytes());
            put(out, &link.name);
            out.extend(link.to.to_le_bytes());
        }
    }
}

impl Paths {
    /// A path that is too long is no path.
    pub fn bytes(&self) -> Vec<u8> {
        let all: Vec<&String> = self.all.iter().filter(|p| p.len() <= LARGEST_NOTE).take(MOST_FILES).collect();
        let mut out = PATHS.to_vec();
        out.extend(self.most.to_le_bytes());
        out.extend((all.len() as u32).to_le_bytes());
        all.iter().for_each(|p| put(&mut out, p));
        out
    }
}

impl Drawing {
    pub fn bytes(&self) -> Vec<u8> {
        let mut out = DRAWN.to_vec();
        out.extend(self.size.0.to_le_bytes());
        out.extend(self.size.1.to_le_bytes());
        out.push(match self.backing {
            Backing::App => 0,
            Backing::Light => 1,
            Backing::Dark => 2,
        });
        out.extend(self.shown.0.to_le_bytes());
        out.extend(self.shown.1.to_le_bytes());
        put_note(&mut out, &self.kind);
        put_note(&mut out, &self.title);
        let warnings = &self.warnings[..self.warnings.len().min(MOST_WARNINGS)];
        out.extend((warnings.len() as u32).to_le_bytes());
        for w in warnings {
            put_note(&mut out, &w.code);
            put_note(&mut out, &w.text);
        }
        put_views(&mut out, &self.views);
        let wanted = &self.wanted[..self.wanted.len().min(MOST_ICONS)];
        out.extend((wanted.len() as u32).to_le_bytes());
        for (theme, name) in wanted {
            out.extend(theme.to_le_bytes());
            put(&mut out, name);
        }
        put(&mut out, &self.svg);
        out
    }
}

impl Failure {
    pub fn bytes(&self) -> Vec<u8> {
        let mut out = FAILED.to_vec();
        out.push(match self.fault {
            Fault::Text => 0,
            Fault::Kind => 1,
            Fault::Limit => 2,
            Fault::Engine => 3,
            Fault::Missing => 4,
            Fault::Asked => 5,
            Fault::Circle => 6,
        });
        out.extend(self.line.to_le_bytes());
        out.extend(self.file.to_le_bytes());
        out.extend(self.top.to_le_bytes());
        put_note(&mut out, &self.message);
        put_note(&mut out, &self.code);
        put_views(&mut out, &self.views);
        out
    }
}

pub fn send(to: &mut impl Write, bytes: &[u8]) -> io::Result<()> {
    to.write_all(bytes)?;
    to.flush()
}
