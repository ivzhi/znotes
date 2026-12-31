//! How the author wants elements and relationships to look, by their tags.

use std::collections::HashMap;
use std::rc::Rc;

/// `#rrggbb`, whatever the author has written: nothing of the text gets into the picture as a color.
pub type Color = [u8; 3];

macro_rules! shapes {
    ($($name:ident,)*) => {
        /// Those of Structurizr. `Pipe` is a queue: a cylinder that lies.
        #[derive(Debug, Clone, Copy, PartialEq, Eq)]
        pub enum Shape { $($name,)* }

        impl Shape {
            const ALL: &[Shape] = &[$(Shape::$name),*];

            /// As in assets/structurizr-glue.js: small letters.
            pub fn name(self) -> String {
                match self { $(Shape::$name => stringify!($name),)* }.to_ascii_lowercase()
            }
        }
    };
}

shapes! {
    Box,
    RoundedBox,
    Circle,
    Ellipse,
    Hexagon,
    Diamond,
    Cylinder,
    Bucket,
    Pipe,
    Person,
    Robot,
    Folder,
    WebBrowser,
    Window,
    Terminal,
    Shell,
    MobileDevicePortrait,
    MobileDeviceLandscape,
    Component,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Dash {
    Solid,
    Dashed,
    Dotted,
}

/// Where in an element its icon is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Side {
    Top,
    Bottom,
    Left,
}

macro_rules! look {
    ($($(#[$about:meta])* $name:ident: $type:ty,)*) => {
        /// What is not said has no value. Numbers are those of the text: what they mean in a picture is decided there.
        #[derive(Debug, Clone, Copy, PartialEq, Default)]
        pub struct Look { $($(#[$about])* pub $name: Option<$type>,)* }

        impl Look {
            /// This look, and what it does not say from another one.
            fn over(self, under: Look) -> Look {
                Look { $($name: self.$name.or(under.$name),)* }
            }
        }
    };
}

look! {
    background: Color,
    color: Color,
    stroke: Color,
    shape: Shape,
    /// Of the line of a relationship, or of the border of an element.
    dash: Dash,
    /// Of an element, or of the words of a relationship.
    width: u16,
    height: u16,
    stroke_width: u16,
    thickness: u16,
    font_size: u16,
    opacity: u16,
    /// Where on its line the words of a relationship stand, in percents.
    position: u16,
    metadata: bool,
    description: bool,
    /// Its number in `Work::icons`.
    icon: u32,
    side: Side,
}

/// In which theme a style is meant to be used: in any, or only in a light or a dark one.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Scheme {
    #[default]
    Any,
    Light,
    Dark,
}

/// By tags: of elements and of relationships, how they look in the light theme and in the dark one.
#[derive(Default)]
pub struct Sheet {
    elements: HashMap<Rc<str>, [Look; 2]>,
    relations: HashMap<Rc<str>, [Look; 2]>,
}

/// Those of the text, and those of its themes, which are weaker for the same tag.
#[derive(Default)]
pub struct Styles {
    pub own: Sheet,
    pub themes: Vec<Sheet>,
}

impl Sheet {
    /// Of the styles of one tag the later ones are stronger, whether they are for one theme or for any: as in
    /// Structurizr.
    pub fn add(&mut self, of_relations: bool, scheme: Scheme, tag: Rc<str>, look: Look) {
        let all = if of_relations { &mut self.relations } else { &mut self.elements };
        let [light, dark] = all.entry(tag).or_default();
        if scheme != Scheme::Dark {
            *light = look.over(*light);
        }
        if scheme != Scheme::Light {
            *dark = look.over(*dark);
        }
    }

    fn of(&self, of_relations: bool, dark: bool, tag: &Rc<str>) -> Option<Look> {
        let all = if of_relations { &self.relations } else { &self.elements };
        all.get(tag).map(|its| its[usize::from(dark)])
    }
}

impl Styles {
    /// Later tags are stronger, whoever says how they look: as in Structurizr.
    pub fn look<'a>(&self, of_relations: bool, dark: bool, tags: impl Iterator<Item = &'a Rc<str>>) -> Look {
        let of_tag = |tag| self.themes.iter().chain([&self.own]).filter_map(move |s| s.of(of_relations, dark, tag));
        tags.flat_map(of_tag).fold(Look::default(), |under, its| its.over(under))
    }
}

/// A field that is a number, by its name in small letters, and what it may be.
pub fn numbered<'a>(look: &'a mut Look, of_relations: bool, name: &str) -> Option<(&'a mut Option<u16>, u16, u16)> {
    match (of_relations, name) {
        (false, "width") => Some((&mut look.width, 50, 2000)),
        (false, "height") => Some((&mut look.height, 50, 2000)),
        (false, "strokewidth") => Some((&mut look.stroke_width, 1, 10)),
        (true, "width") => Some((&mut look.width, 50, 1000)),
        (true, "thickness") => Some((&mut look.thickness, 1, 10)),
        (true, "position") => Some((&mut look.position, 0, 100)),
        (_, "fontsize") => Some((&mut look.font_size, 8, 72)),
        (_, "opacity") => Some((&mut look.opacity, 0, 100)),
        _ => None,
    }
}

pub fn dash(name: &str) -> Option<Dash> {
    match name.to_ascii_lowercase().as_str() {
        "solid" => Some(Dash::Solid),
        "dashed" => Some(Dash::Dashed),
        "dotted" => Some(Dash::Dotted),
        _ => None,
    }
}

/// `dashed`: an old way to say it.
pub fn dashed(is_dashed: bool) -> Dash {
    if is_dashed {
        Dash::Dashed
    } else {
        Dash::Solid
    }
}

pub fn side(name: &str) -> Option<Side> {
    match name.to_ascii_lowercase().as_str() {
        "top" => Some(Side::Top),
        "bottom" => Some(Side::Bottom),
        "left" => Some(Side::Left),
        _ => None,
    }
}

/// `None`: there is no such shape.
pub fn shape(name: &str) -> Option<Shape> {
    Shape::ALL.iter().copied().find(|s| s.name().eq_ignore_ascii_case(name))
}

/// A whole number from `least` to `most`. The second: is it not as written? One that is too small or too large
/// becomes the nearest that may be, and what is no number is nothing.
pub fn number(text: &str, least: u16, most: u16) -> (Option<u16>, bool) {
    if text.is_empty() || !text.bytes().all(|b| b.is_ascii_digit()) {
        return (None, true);
    }
    let written = text.parse::<u64>().unwrap_or(u64::MAX);
    let taken = written.clamp(least.into(), most.into());
    (Some(taken as u16), taken != written)
}

/// `#rrggbb`, or a name of CSS.
pub fn color(text: &str) -> Option<Color> {
    let of = |n: u32| [(n >> 16) as u8, (n >> 8) as u8, n as u8];
    if let Some(digits) = text.strip_prefix('#') {
        let is_good = digits.len() == 6 && digits.bytes().all(|b| b.is_ascii_hexdigit());
        return is_good.then(|| u32::from_str_radix(digits, 16).ok()).flatten().map(of);
    }
    NAMES.iter().find(|n| n.0.eq_ignore_ascii_case(text)).map(|n| of(n.1))
}

const NAMES: [(&str, u32); 148] = [
    ("aliceblue", 0xF0F8FF),
    ("antiquewhite", 0xFAEBD7),
    ("aqua", 0x00FFFF),
    ("aquamarine", 0x7FFFD4),
    ("azure", 0xF0FFFF),
    ("beige", 0xF5F5DC),
    ("bisque", 0xFFE4C4),
    ("black", 0x000000),
    ("blanchedalmond", 0xFFEBCD),
    ("blue", 0x0000FF),
    ("blueviolet", 0x8A2BE2),
    ("brown", 0xA52A2A),
    ("burlywood", 0xDEB887),
    ("cadetblue", 0x5F9EA0),
    ("chartreuse", 0x7FFF00),
    ("chocolate", 0xD2691E),
    ("coral", 0xFF7F50),
    ("cornflowerblue", 0x6495ED),
    ("cornsilk", 0xFFF8DC),
    ("crimson", 0xDC143C),
    ("cyan", 0x00FFFF),
    ("darkblue", 0x00008B),
    ("darkcyan", 0x008B8B),
    ("darkgoldenrod", 0xB8860B),
    ("darkgray", 0xA9A9A9),
    ("darkgreen", 0x006400),
    ("darkgrey", 0xA9A9A9),
    ("darkkhaki", 0xBDB76B),
    ("darkmagenta", 0x8B008B),
    ("darkolivegreen", 0x556B2F),
    ("darkorange", 0xFF8C00),
    ("darkorchid", 0x9932CC),
    ("darkred", 0x8B0000),
    ("darksalmon", 0xE9967A),
    ("darkseagreen", 0x8FBC8F),
    ("darkslateblue", 0x483D8B),
    ("darkslategray", 0x2F4F4F),
    ("darkslategrey", 0x2F4F4F),
    ("darkturquoise", 0x00CED1),
    ("darkviolet", 0x9400D3),
    ("deeppink", 0xFF1493),
    ("deepskyblue", 0x00BFFF),
    ("dimgray", 0x696969),
    ("dimgrey", 0x696969),
    ("dodgerblue", 0x1E90FF),
    ("firebrick", 0xB22222),
    ("floralwhite", 0xFFFAF0),
    ("forestgreen", 0x228B22),
    ("fuchsia", 0xFF00FF),
    ("gainsboro", 0xDCDCDC),
    ("ghostwhite", 0xF8F8FF),
    ("gold", 0xFFD700),
    ("goldenrod", 0xDAA520),
    ("gray", 0x808080),
    ("green", 0x008000),
    ("greenyellow", 0xADFF2F),
    ("grey", 0x808080),
    ("honeydew", 0xF0FFF0),
    ("hotpink", 0xFF69B4),
    ("indianred", 0xCD5C5C),
    ("indigo", 0x4B0082),
    ("ivory", 0xFFFFF0),
    ("khaki", 0xF0E68C),
    ("lavender", 0xE6E6FA),
    ("lavenderblush", 0xFFF0F5),
    ("lawngreen", 0x7CFC00),
    ("lemonchiffon", 0xFFFACD),
    ("lightblue", 0xADD8E6),
    ("lightcoral", 0xF08080),
    ("lightcyan", 0xE0FFFF),
    ("lightgoldenrodyellow", 0xFAFAD2),
    ("lightgray", 0xD3D3D3),
    ("lightgreen", 0x90EE90),
    ("lightgrey", 0xD3D3D3),
    ("lightpink", 0xFFB6C1),
    ("lightsalmon", 0xFFA07A),
    ("lightseagreen", 0x20B2AA),
    ("lightskyblue", 0x87CEFA),
    ("lightslategray", 0x778899),
    ("lightslategrey", 0x778899),
    ("lightsteelblue", 0xB0C4DE),
    ("lightyellow", 0xFFFFE0),
    ("lime", 0x00FF00),
    ("limegreen", 0x32CD32),
    ("linen", 0xFAF0E6),
    ("magenta", 0xFF00FF),
    ("maroon", 0x800000),
    ("mediumaquamarine", 0x66CDAA),
    ("mediumblue", 0x0000CD),
    ("mediumorchid", 0xBA55D3),
    ("mediumpurple", 0x9370DB),
    ("mediumseagreen", 0x3CB371),
    ("mediumslateblue", 0x7B68EE),
    ("mediumspringgreen", 0x00FA9A),
    ("mediumturquoise", 0x48D1CC),
    ("mediumvioletred", 0xC71585),
    ("midnightblue", 0x191970),
    ("mintcream", 0xF5FFFA),
    ("mistyrose", 0xFFE4E1),
    ("moccasin", 0xFFE4B5),
    ("navajowhite", 0xFFDEAD),
    ("navy", 0x000080),
    ("oldlace", 0xFDF5E6),
    ("olive", 0x808000),
    ("olivedrab", 0x6B8E23),
    ("orange", 0xFFA500),
    ("orangered", 0xFF4500),
    ("orchid", 0xDA70D6),
    ("palegoldenrod", 0xEEE8AA),
    ("palegreen", 0x98FB98),
    ("paleturquoise", 0xAFEEEE),
    ("palevioletred", 0xDB7093),
    ("papayawhip", 0xFFEFD5),
    ("peachpuff", 0xFFDAB9),
    ("peru", 0xCD853F),
    ("pink", 0xFFC0CB),
    ("plum", 0xDDA0DD),
    ("powderblue", 0xB0E0E6),
    ("purple", 0x800080),
    ("rebeccapurple", 0x663399),
    ("red", 0xFF0000),
    ("rosybrown", 0xBC8F8F),
    ("royalblue", 0x4169E1),
    ("saddlebrown", 0x8B4513),
    ("salmon", 0xFA8072),
    ("sandybrown", 0xF4A460),
    ("seagreen", 0x2E8B57),
    ("seashell", 0xFFF5EE),
    ("sienna", 0xA0522D),
    ("silver", 0xC0C0C0),
    ("skyblue", 0x87CEEB),
    ("slateblue", 0x6A5ACD),
    ("slategray", 0x708090),
    ("slategrey", 0x708090),
    ("snow", 0xFFFAFA),
    ("springgreen", 0x00FF7F),
    ("steelblue", 0x4682B4),
    ("tan", 0xD2B48C),
    ("teal", 0x008080),
    ("thistle", 0xD8BFD8),
    ("tomato", 0xFF6347),
    ("turquoise", 0x40E0D0),
    ("violet", 0xEE82EE),
    ("wheat", 0xF5DEB3),
    ("white", 0xFFFFFF),
    ("whitesmoke", 0xF5F5F5),
    ("yellow", 0xFFFF00),
    ("yellowgreen", 0x9ACD32),
];
