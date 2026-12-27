//! Measures text as WebKit does on its canvas, with CoreText: the engine puts lines and boxes around these numbers, and the
//! page draws the text with the same fonts.

use objc2_core_foundation::*;
use objc2_core_text::*;
use std::collections::HashMap;

/// Of the engine: `Style` in its measurer.
const BOLD: u32 = 1;
const ITALIC: u32 = 2;
const MONO: u32 = 4;
const SMALL: u32 = 8 | 16;
const SMALLER: f64 = 1.2;

/// Kept widths; more of them, and all are forgotten.
const MOST: usize = 20_000;

/// What the names of CSS mean in WebKit.
const GENERIC: [(&str, &str); 9] = [
    ("sans-serif", "Helvetica"),
    ("serif", "Times"),
    ("monospace", "Courier"),
    ("cursive", "Apple Chancery"),
    ("fantasy", "Papyrus"),
    ("system-ui", ".AppleSystemUIFont"),
    ("ui-sans-serif", ".AppleSystemUIFont"),
    ("-apple-system", ".AppleSystemUIFont"),
    ("blinkmacsystemfont", ".AppleSystemUIFont"),
];

/// A list of families, size, bold, italic.
type Key = (String, u64, bool, bool);

#[derive(Default)]
pub struct Fonts {
    fonts: HashMap<Key, CFRetained<CTFont>>,
    widths: HashMap<(Key, String), f64>,
}

impl Fonts {
    pub fn width(&mut self, text: &str, family: &str, size: f64, weight: f64, style: u32) -> f64 {
        let size = if style & SMALL != 0 { size / SMALLER } else { size };
        let family = if style & MONO != 0 { "monospace" } else { family };
        let key = key(family, size, weight >= 600.0 || style & BOLD != 0, style & ITALIC != 0);
        let entry = (key, text.to_string());
        if let Some(width) = self.widths.get(&entry) {
            return *width;
        }
        let width = width(&self.font(&entry.0), text);
        if self.widths.len() >= MOST {
            self.widths.clear();
        }
        self.widths.insert(entry, width);
        width
    }

    /// Above and below the line, as `fontBoundingBoxAscent` and `fontBoundingBoxDescent` of a canvas.
    pub fn metrics(&mut self, family: &str, size: f64, weight: f64) -> (f64, f64) {
        let font = self.font(&key(family, size, weight >= 600.0, false));
        // SAFETY: the font is alive.
        let (ascent, descent) = unsafe { (font.ascent().round(), font.descent().round()) };
        // WebKit makes the lines of these three as high as those of their counterparts on other systems.
        let low = ["Times", "Helvetica", "Courier"].contains(&name(&font).as_str());
        let more = if low { ((ascent + descent) * 0.15 + 0.5).floor() } else { 0.0 };
        (ascent + more, descent)
    }

    /// Above and below the line, as `actualBoundingBoxAscent` and `actualBoundingBoxDescent` of a canvas.
    pub fn ink(&mut self, text: &str, family: &str, size: f64, weight: f64, style: u32) -> (f64, f64) {
        let font = self.font(&key(family, size, weight >= 600.0 || style & BOLD != 0, style & ITALIC != 0));
        let Some(line) = line(&font, text) else { return (0.0, 0.0) };
        // SAFETY: the line is alive.
        let bounds = unsafe { line.bounds_with_options(CTLineBoundsOptions::UseGlyphPathBounds) };
        let (low, high) = (bounds.origin.y, bounds.origin.y + bounds.size.height);
        if low.is_finite() && high.is_finite() {
            (high, -low)
        } else {
            (0.0, 0.0)
        }
    }

    fn font(&mut self, key: &Key) -> CFRetained<CTFont> {
        if self.fonts.len() >= MOST {
            self.fonts.clear();
        }
        self.fonts.entry(key.clone()).or_insert_with(|| find(key)).clone()
    }
}

/// Measures a text in the fonts of most diagrams, so that macOS finds them.
pub fn warm_up() {
    let mut fonts = Fonts::default();
    for family in ["sans-serif", "monospace", "Arial"] {
        for weight in [400.0, 700.0] {
            fonts.metrics(family, 14.0, weight);
            fonts.ink("Aя", family, 14.0, weight, 0);
        }
    }
}

fn key(family: &str, size: f64, bold: bool, italic: bool) -> Key {
    let size = if size.is_finite() { size.clamp(0.0, 10_000.0) } else { 0.0 };
    (family.to_string(), size.to_bits(), bold, italic)
}

fn name(font: &CTFont) -> String {
    // SAFETY: the font is alive.
    unsafe { font.family_name() }.to_string()
}

/// The first family of the list that is there.
fn find((families, size, bold, italic): &Key) -> CFRetained<CTFont> {
    let size = f64::from_bits(*size);
    let names = families.split(',').map(|f| f.trim().trim_matches(['"', '\''])).filter(|f| !f.is_empty());
    let mut found = None;
    for family in names {
        let generic = GENERIC.iter().find(|g| g.0.eq_ignore_ascii_case(family));
        let family = generic.map_or(family, |g| g.1);
        // SAFETY: a name and a size; no matrix.
        let font = unsafe { CTFont::with_name(&CFString::from_str(family), size, std::ptr::null()) };
        // CoreText gives another font instead of one that is not there.
        if generic.is_some() || name(&font).eq_ignore_ascii_case(family) {
            found = Some(font);
            break;
        }
    }
    // SAFETY: as above.
    let font = found.unwrap_or_else(|| unsafe {
        CTFont::with_name(&CFString::from_static_str("Helvetica"), size, std::ptr::null())
    });
    let mut traits = CTFontSymbolicTraits(0);
    if *bold {
        traits |= CTFontSymbolicTraits::TraitBold;
    }
    if *italic {
        traits |= CTFontSymbolicTraits::TraitItalic;
    }
    // SAFETY: as above. Without such a face the plain one stays.
    unsafe { font.copy_with_symbolic_traits(0.0, std::ptr::null(), traits, traits) }.unwrap_or(font)
}

fn width(font: &CTFont, text: &str) -> f64 {
    // SAFETY: the line is alive, and nothing but the width is asked for.
    line(font, text).map_or(0.0, |line| unsafe {
        line.typographic_bounds(std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null_mut())
    })
}

/// `None`: there is nothing in it.
fn line(font: &CTFont, text: &str) -> Option<CFRetained<CTLine>> {
    if text.is_empty() {
        return None;
    }
    let text: String = text.chars().map(|c| if c.is_control() { ' ' } else { c }).collect();
    // SAFETY: the dictionary has one attribute, of the type CoreText expects.
    unsafe {
        let attributes = CFDictionary::from_slices(&[kCTFontAttributeName], &[font]);
        let text = CFAttributedString::new(None, Some(&CFString::from_str(&text)), Some(attributes.as_opaque()))?;
        Some(CTLine::with_attributed_string(&text))
    }
}
