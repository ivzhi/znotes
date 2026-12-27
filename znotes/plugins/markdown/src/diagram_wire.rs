//! What the plugin and `znotes-diagram`, the program that draws diagrams, say to each other. The file is a part of both.
//!
//! Neither side trusts the other: every length is compared with its limit before memory is taken, and an answer that is
//! wrong in anything is no answer at all.

#![allow(dead_code)] // each side writes what the other one reads

use std::io::{self, Error, ErrorKind, Read, Write};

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
/// Of a diagram, in points.
pub const LARGEST_SIDE: f64 = 100_000.0;

const DRAW: &[u8; 4] = b"ZND2";
const RASTER: &[u8; 4] = b"ZNP1";
const DRAWN: &[u8; 4] = b"ZNS1";
const FAILED: &[u8; 4] = b"ZNE1";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Language {
    Mermaid,
    PlantUml,
}

impl Language {
    pub const ALL: [Language; 2] = [Language::Mermaid, Language::PlantUml];

    /// The only argument of the program: a process has one engine.
    pub fn name(self) -> &'static str {
        match self {
            Language::Mermaid => "mermaid",
            Language::PlantUml => "plantuml",
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum Request {
    /// In the language of the process.
    Draw {
        dark: bool,
        /// A list of families as in CSS. Empty: the one of the engine.
        font: String,
        text: String,
    },
    Raster(Part),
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
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Failure {
    pub fault: Fault,
    /// Of the text, from 1; 0: not known.
    pub line: u32,
    pub message: String,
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
                Request::Draw { dark: dark == 1, font: text(from, LARGEST_NOTE)?, text: text(from, LARGEST_TEXT)? }
            }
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

/// The answer to `Request::Draw`. The one to `Request::Raster` is a `Raster`, or `Failure`.
pub fn read_drawing(from: &mut impl Read) -> io::Result<Result<Drawing, Failure>> {
    match &array(from)? {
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
    let count = number(from)? as usize;
    if count > MOST_WARNINGS {
        return Err(wrong("too many warnings"));
    }
    let mut warnings = Vec::with_capacity(count);
    for _ in 0..count {
        warnings.push(Warning { code: text(from, LARGEST_NOTE)?, text: text(from, LARGEST_NOTE)? });
    }
    Ok(Ok(Drawing { svg: text(from, LARGEST_SVG)?, size, backing, shown, kind, title, warnings }))
}

/// After its sign.
pub fn read_failure(from: &mut impl Read) -> io::Result<Failure> {
    let fault = match array(from)? {
        [0] => Fault::Text,
        [1] => Fault::Kind,
        [2] => Fault::Limit,
        [3] => Fault::Engine,
        [4] => Fault::Missing,
        _ => return Err(wrong("unknown fault")),
    };
    Ok(Failure { fault, line: number(from)?, message: text(from, LARGEST_NOTE)? })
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

impl Request {
    pub fn bytes(&self) -> Vec<u8> {
        let mut out = Vec::new();
        match self {
            Request::Draw { dark, font, text } => {
                out.extend(DRAW);
                out.push(u8::from(*dark));
                put_note(&mut out, font);
                put(&mut out, text);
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
        });
        out.extend(self.line.to_le_bytes());
        put_note(&mut out, &self.message);
        out
    }
}

pub fn send(to: &mut impl Write, bytes: &[u8]) -> io::Result<()> {
    to.write_all(bytes)?;
    to.flush()
}
