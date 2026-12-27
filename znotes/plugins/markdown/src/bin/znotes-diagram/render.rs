//! Pixels of a clean SVG, for the places that show no SVG themselves.

use crate::diagram_wire::Part;
use crate::raster::Raster;
use resvg::tiny_skia::{Color, Pixmap, Transform};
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
