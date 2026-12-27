//! The answer of `znotes-markdown-image`, the process that decodes images: the process writes it, the plugin reads it.
//! The file is a part of both.

use std::io::{self, Read, Write};

/// The file of the program, next to the library of the plugin.
pub const PROGRAM: &str = "znotes-markdown-image";
/// Larger images are not shown.
pub const LARGEST_AREA: f64 = 100e6;

/// Pixels as they go from the process to the plugin.
#[derive(Debug, Clone, PartialEq)]
pub struct Raster {
    pub width: u32,
    pub height: u32,
    /// Of the image in points, one for each pixel of the file.
    pub size: (f64, f64),
    /// There is nothing sharper in the file, or it has no pixels at all and this is enough for any screen.
    pub whole: bool,
    /// The colors are of Display P3, not of sRGB.
    pub wide: bool,
    /// Red, green, blue and alpha, a byte for each, colors multiplied by alpha. No gaps between rows.
    pub pixels: Vec<u8>,
}

impl Raster {
    pub const HEADER: usize = 30;

    /// Everything but the pixels.
    #[cfg_attr(not(test), allow(dead_code))] // the plugin only reads
    pub fn header(&self) -> [u8; Self::HEADER] {
        let mut out = [0; Self::HEADER];
        out[..4].copy_from_slice(b"ZNI1");
        out[4..8].copy_from_slice(&self.width.to_le_bytes());
        out[8..12].copy_from_slice(&self.height.to_le_bytes());
        out[12..20].copy_from_slice(&self.size.0.to_le_bytes());
        out[20..28].copy_from_slice(&self.size.1.to_le_bytes());
        out[28] = self.whole.into();
        out[29] = self.wide.into();
        out
    }

    #[cfg_attr(not(test), allow(dead_code))]
    pub fn write(&self, to: &mut impl Write) -> io::Result<()> {
        to.write_all(&self.header())?;
        to.write_all(&self.pixels)?;
        to.flush()
    }

    /// The whole answer of the process. `None`: it is not one, or not for a place of `largest` pixels.
    #[allow(dead_code)] // for `tests/image_helper.rs`: the plugin leaves the pixels where they are
    pub fn read(answer: Vec<u8>, largest: (u32, u32)) -> Option<Raster> {
        let raster = Raster::about_whole(&answer, largest)?;
        let mut pixels = answer;
        pixels.drain(..Self::HEADER);
        Some(Raster { pixels, ..raster })
    }

    /// The header of a whole answer: the pixels are after it.
    pub fn about_whole(answer: &[u8], largest: (u32, u32)) -> Option<Raster> {
        Raster::about(answer, largest).filter(|r| answer.len() == Self::HEADER + r.length())
    }

    /// The header alone.
    pub fn about(answer: &[u8], largest: (u32, u32)) -> Option<Raster> {
        let mut from = answer;
        let mut head = [0; Self::HEADER];
        from.read_exact(&mut head).ok()?;
        let whole = |at: usize| head[at..at + 4].try_into().ok().map(u32::from_le_bytes);
        let number = |at: usize| head[at..at + 8].try_into().ok().map(f64::from_le_bytes);
        let (width, height, size) = (whole(4)?, whole(8)?, (number(12)?, number(20)?));
        let good = head.starts_with(b"ZNI1")
            && (1..=largest.0).contains(&width)
            && (1..=largest.1).contains(&height)
            && [size.0, size.1].iter().all(|n| (1.0..=LARGEST_AREA).contains(n))
            && head[28..].iter().all(|b| *b < 2);
        good.then(|| Raster { width, height, size, whole: head[28] == 1, wide: head[29] == 1, pixels: Vec::new() })
    }

    /// How many bytes its pixels take.
    pub fn length(&self) -> usize {
        self.width as usize * self.height as usize * 4
    }
}
