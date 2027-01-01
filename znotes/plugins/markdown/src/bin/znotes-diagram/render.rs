//! Pixels of a clean SVG, for the places that show no SVG themselves.

use crate::diagram_wire::{Icon, Part};
use crate::raster::Raster;
use resvg::tiny_skia::{Color, ColorU8, IntSize, Pixmap, Transform};
use resvg::usvg::{self, fontdb::Database, FontdbResolver, ImageHrefResolver, ImageKind, Options, Resolvers, Tree};
use std::sync::Arc;

pub struct Render {
    fonts: FontdbResolver,
}

impl Render {
    /// Fonts are looked for when the first text is drawn.
    pub fn new() -> Render {
        Render {
            fonts: FontdbResolver::new(|| {
                let mut fonts = Database::new();
                fonts.load_fonts_dir("/System/Library/Fonts");
                fonts.load_fonts_dir("/Library/Fonts");
                // As in fonts.rs.
                fonts.set_sans_serif_family("Helvetica");
                fonts.set_serif_family("Times");
                fonts.set_monospace_family("Courier");
                fonts.set_cursive_family("Apple Chancery");
                fonts.set_fantasy_family("Papyrus");
                fonts
            }),
        }
    }

    pub fn raster(&self, part: &Part) -> Result<Raster, String> {
        // The usual resolvers read files and take SVG inside of images.
        let images = ImageHrefResolver {
            resolve_data: Box::new(|kind, data: Arc<Vec<u8>>, _, _| {
                (kind == "image/png" && data.starts_with(b"\x89PNG\r\n\x1a\n")).then(|| ImageKind::PNG(data))
            }),
            resolve_string: Box::new(|_, _, _| None),
        };
        let resolvers = Resolvers { image_href: images, font: &self.fonts };
        let options = Options { font_family: "Helvetica".into(), max_depth: 256, ..Options::default() };
        let tree = Tree::from_str(&part.svg, &options, &resolvers).map_err(|e: usvg::Error| e.to_string())?;
        let (width, height) = part.pixels().ok_or("a wrong size")?;
        let mut pixels = Pixmap::new(width, height).ok_or("no memory for the pixels")?;
        let [r, g, b, a] = part.background;
        pixels.fill(Color::from_rgba8(r, g, b, a));
        let scale = part.scale as f32;
        let place = Transform::from_translate(-part.area[0] as f32, -part.area[1] as f32).post_scale(scale, scale);
        resvg::render(&tree, place, &mut pixels.as_mut());
        let size = (part.area[2], part.area[3]);
        Ok(Raster { width, height, size, whole: false, wide: false, pixels: pixels.take() })
    }
}

/// A picture as an address with the picture in it. `pixels`: red, green, blue and alpha, not multiplied.
pub fn png(width: u32, height: u32, pixels: &[u8]) -> Option<String> {
    let mut picture = Pixmap::new(width, height)?;
    for (to, from) in picture.pixels_mut().iter_mut().zip(pixels.chunks_exact(4)) {
        *to = ColorU8::from_rgba(from[0], from[1], from[2], from[3]).premultiply();
    }
    address(&picture)
}

/// The same for pixels whose colors are multiplied by alpha.
pub fn png_of(icon: &Icon) -> Option<String> {
    let size = IntSize::from_wh(icon.width, icon.height)?;
    address(&Pixmap::from_vec(icon.pixels.to_vec(), size)?)
}

fn address(picture: &Pixmap) -> Option<String> {
    const DIGITS: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::from("data:image/png;base64,");
    for three in picture.encode_png().ok()?.chunks(3) {
        let n = (0..3).fold(0u32, |n, i| n << 8 | u32::from(*three.get(i).unwrap_or(&0)));
        for i in 0..4 {
            let digit = DIGITS[(n >> (18 - 6 * i)) as usize & 63] as char;
            out.push(if i <= three.len() { digit } else { '=' });
        }
    }
    Some(out)
}
