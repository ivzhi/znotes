//! An engine of diagrams in JavaScriptCore, by its C interface. The scripts around the engines are assets/*-glue.js.

use crate::diagram_wire::*;
use crate::fonts::Fonts;
use crate::structurizr::{self, Drawn};
use std::ffi::{c_char, c_void};
use std::ptr::{null, null_mut};
use std::sync::Arc;

/// `COMPRESSION_LZMA` of macOS.
const LZMA: i32 = 0x306;
/// Name, length and packed text: build.rs makes them.
static PACKED: &[(&str, usize, &[u8])] = &include!(concat!(env!("OUT_DIR"), "/packed.rs"));
/// Each loads its engine and gives the functions that draw.
const MERMAID_GLUE: &str = include_str!("../../../assets/mermaid-glue.js");
const PLANTUML_GLUE: &str = include_str!("../../../assets/plantuml-glue.js");
const STRUCTURIZR_GLUE: &str = include_str!("../../../assets/structurizr-glue.js");
const LOCK: &str = include_str!("../../../assets/diagram-lock.js");

type Context = *mut c_void;
type Object = *mut c_void;
type Value = *const c_void;
type Text = *mut c_void;
type Native = unsafe extern "C" fn(Context, Object, Object, usize, *const Value, *mut Value) -> Value;

/// `kJSTypedArrayTypeUint8ClampedArray`.
const CLAMPED: i32 = 4;

#[link(name = "compression")]
extern "C" {
    fn compression_decode_buffer(
        to: *mut u8,
        room: usize,
        from: *const u8,
        length: usize,
        scratch: *mut u8,
        algorithm: i32,
    ) -> usize;
}

#[link(name = "JavaScriptCore", kind = "framework")]
extern "C" {
    fn JSGlobalContextCreate(class: *mut c_void) -> Context;
    fn JSEvaluateScript(ctx: Context, script: Text, this: Object, url: Text, line: i32, exception: *mut Value)
        -> Value;
    fn JSStringCreateWithCharacters(text: *const u16, length: usize) -> Text;
    fn JSStringGetLength(text: Text) -> usize;
    fn JSStringGetCharactersPtr(text: Text) -> *const u16;
    fn JSStringRelease(text: Text);
    fn JSStringCreateWithUTF8CString(text: *const c_char) -> Text;
    fn JSValueMakeNumber(ctx: Context, n: f64) -> Value;
    fn JSValueMakeBoolean(ctx: Context, b: bool) -> Value;
    fn JSValueMakeString(ctx: Context, text: Text) -> Value;
    fn JSValueMakeUndefined(ctx: Context) -> Value;
    fn JSValueToNumber(ctx: Context, value: Value, exception: *mut Value) -> f64;
    fn JSValueToStringCopy(ctx: Context, value: Value, exception: *mut Value) -> Text;
    fn JSValueProtect(ctx: Context, value: Value);
    fn JSValueToObject(ctx: Context, value: Value, exception: *mut Value) -> Object;
    fn JSValueGetTypedArrayType(ctx: Context, value: Value, exception: *mut Value) -> i32;
    fn JSObjectGetTypedArrayBytesPtr(ctx: Context, object: Object, exception: *mut Value) -> *mut c_void;
    fn JSObjectGetTypedArrayByteLength(ctx: Context, object: Object, exception: *mut Value) -> usize;
    fn JSObjectMake(ctx: Context, class: *mut c_void, data: *mut c_void) -> Object;
    fn JSObjectMakeFunctionWithCallback(ctx: Context, name: Text, call: Native) -> Object;
    fn JSObjectGetProperty(ctx: Context, object: Object, name: Text, exception: *mut Value) -> Value;
    fn JSObjectGetPropertyAtIndex(ctx: Context, object: Object, index: u32, exception: *mut Value) -> Value;
    fn JSObjectSetProperty(
        ctx: Context,
        object: Object,
        name: Text,
        value: Value,
        attributes: u32,
        exception: *mut Value,
    );
    fn JSObjectCallAsFunction(
        ctx: Context,
        function: Object,
        this: Object,
        count: usize,
        arguments: *const Value,
        exception: *mut Value,
    ) -> Value;
}

thread_local! {
    static FONTS: std::cell::RefCell<Fonts> = std::cell::RefCell::default();
}

/// Lives as long as the process.
pub struct Engine {
    ctx: Context,
    /// What the glue returns.
    glue: Object,
}

impl Engine {
    /// Loads the engine. When it returns, no string can become code (assets/diagram-lock.js).
    pub fn load(language: Language) -> Result<Engine, String> {
        // SAFETY: a context with the usual global object; it is never released.
        let ctx = unsafe { JSGlobalContextCreate(null_mut()) };
        let mut it = Engine { ctx, glue: null_mut() };
        let glue = it.run(match language {
            Language::Mermaid => MERMAID_GLUE,
            Language::PlantUml => PLANTUML_GLUE,
            Language::Structurizr => STRUCTURIZR_GLUE,
        })?;
        // SAFETY: the values belong to this context, and the one kept is protected from collection.
        unsafe {
            let native = JSObjectMake(ctx, null_mut(), null_mut());
            let functions: [(&str, Native); 5] =
                [("width", width), ("metrics", metrics), ("ink", ink), ("png", png), ("load", load)];
            for (name, function) in functions {
                it.set(native, name, JSObjectMakeFunctionWithCallback(ctx, null_mut(), function));
            }
            it.glue = it.call(glue, &[native])?.cast_mut();
            JSValueProtect(ctx, it.glue);
        }
        it.run(LOCK)?;
        Ok(it)
    }

    /// Files for the next drawing.
    pub fn include(&self, files: &[Arc<str>], links: &[Link]) -> Result<(), Failure> {
        let broken = |message: String| Failure::new(Fault::Engine, 0, message);
        // SAFETY: as in `ask`.
        unsafe {
            for file in files {
                self.call(self.get(self.glue, "give"), &[self.string(file)]).map_err(broken)?;
            }
            for Link { from, path, to } in links {
                let number = |n: u32| JSValueMakeNumber(self.ctx, f64::from(n));
                let arguments = [number(*from), self.string(path), number(*to)];
                self.call(self.get(self.glue, "link"), &arguments).map_err(broken)?;
            }
        }
        Ok(())
    }

    /// The answer of the glue to a request.
    fn ask(&self, name: &str, arguments: &[Value]) -> Result<Vec<String>, String> {
        // SAFETY: the values belong to the context of the engine; those in use are on the stack, which is searched.
        let answer = unsafe {
            let work = || {
                self.call(self.get(self.glue, name), arguments)?;
                while self.number(self.call(self.get(self.glue, "step"), &[])?) != 0.0 {}
                Ok(())
            };
            // Also after an error: the next request gets nothing of this one.
            let (done, answer) = (work(), self.call(self.get(self.glue, "take"), &[]));
            done.and(answer)?.cast_mut()
        };
        let length = self.number(self.get(answer, "length")) as u32;
        // SAFETY: an array of strings that the glue has made.
        let part = |i: u32| unsafe { self.text(JSObjectGetPropertyAtIndex(self.ctx, answer, i, null_mut())) };
        Ok((0..length).map(part).collect())
    }

    /// See `Request::Collect`.
    pub fn collect(&self, text: &str, until: f64) -> Result<Paths, String> {
        // SAFETY: a context.
        let until = unsafe { JSValueMakeNumber(self.ctx, until) };
        let mut all = self.ask("collect", &[self.string(text), until])?.into_iter();
        let most = all.next().and_then(|n| n.parse().ok()).ok_or("no answer")?;
        Ok(Paths { all: all.collect(), most })
    }

    /// `font`: see `Request::Draw`.
    pub fn draw(&self, text: &str, dark: bool, font: &str, bounds: Bounds) -> Result<Drawing, Failure> {
        let broken = |message: String| Failure::new(Fault::Engine, 0, message);
        // SAFETY: a context.
        let number = |n: f64| unsafe { JSValueMakeNumber(self.ctx, n) };
        let (until, most) = (number(bounds.until), number(f64::from(bounds.most)));
        // SAFETY: a context.
        let dark = unsafe { JSValueMakeBoolean(self.ctx, dark) };
        let arguments = [self.string(text), dark, self.string(font), until, most];
        let mut answer = self.ask("draw", &arguments).map_err(broken)?;
        let length = answer.len();
        let mut part = |i: usize| answer.get_mut(i).map(std::mem::take).unwrap_or_default();
        let number = |text: String| text.parse::<f64>().unwrap_or(0.0);
        match part(0).as_str() {
            "drawn" if length >= 9 => {
                let svg = part(8);
                if svg.len() > LARGEST_SVG {
                    return Err(Failure::new(Fault::Limit, 0, ""));
                }
                let warnings = (9..length.min(9 + 2 * MOST_WARNINGS)).step_by(2);
                Ok(Drawing {
                    svg,
                    size: (number(part(1)).clamp(1.0, LARGEST_SIDE), number(part(2)).clamp(1.0, LARGEST_SIDE)),
                    backing: match number(part(3)) as u32 {
                        0 => Backing::App,
                        1 => Backing::Light,
                        _ => Backing::Dark,
                    },
                    shown: (number(part(4)) as u32, number(part(5)) as u32),
                    kind: part(6),
                    title: part(7),
                    warnings: warnings.map(|i| Warning { code: part(i), text: part(i + 1) }).collect(),
                    views: Views::default(),
                    spots: Vec::new(),
                    wanted: Vec::new(),
                    lacks: (),
                })
            }
            "failed" if length >= 4 => Err(Failure {
                fault: match part(1).as_str() {
                    "SYNTAX" | "SEMANTIC" => Fault::Text,
                    "UNSUPPORTED_DIAGRAM" => Fault::Kind,
                    "LIMIT" => Fault::Limit,
                    "MISSING" => Fault::Missing,
                    "ASKED" => Fault::Asked,
                    "CIRCLE" => Fault::Circle,
                    _ => Fault::Engine,
                },
                line: number(part(2)) as u32,
                message: part(3),
                file: number(part(4)) as u32,
                top: 0,
                code: String::new(),
                views: Views::default(),
            }),
            _ => Err(broken("no answer".into())),
        }
    }

    /// One view of a text of Structurizr: the text is read here, and the engine gets only what the view looks like.
    /// `tell`: see `structurizr::read`.
    pub fn draw_view(
        &self,
        text: &str,
        files: &structurizr::Files,
        dark: bool,
        font: &str,
        which: structurizr::Which,
        tell: impl FnOnce(&Views),
    ) -> Result<Drawing, Failure> {
        let Drawn { scene, kind, title, warnings, views, wanted } = structurizr::read(text, files, dark, which, tell)?;
        match self.draw(&scene, dark, font, Bounds::NONE) {
            Ok(drawing) => Ok(Drawing { kind: kind.into(), title, warnings, views, wanted, ..drawing }),
            Err(failure) => Err(Failure { views, ..failure }),
        }
    }

    fn run(&self, script: &str) -> Result<Value, String> {
        let mut error = null();
        // SAFETY: a context and a place for the error.
        let value = unsafe { run(self.ctx, script, &raw mut error) };
        self.or(value, error)
    }

    /// Everything that waits for a promise is done too when it returns.
    unsafe fn call(&self, function: Value, arguments: &[Value]) -> Result<Value, String> {
        let mut error = null();
        let (count, first) = (arguments.len(), arguments.as_ptr());
        let value = JSObjectCallAsFunction(self.ctx, function.cast_mut(), null_mut(), count, first, &raw mut error);
        self.or(value, error)
    }

    fn or(&self, value: Value, error: Value) -> Result<Value, String> {
        if error.is_null() && !value.is_null() {
            Ok(value)
        } else {
            Err(self.text(error))
        }
    }

    fn string(&self, text: &str) -> Value {
        // SAFETY: a context.
        unsafe { make(self.ctx, text) }
    }

    fn text(&self, value: Value) -> String {
        text(self.ctx, value)
    }

    fn number(&self, value: Value) -> f64 {
        // SAFETY: a value of this context.
        unsafe { JSValueToNumber(self.ctx, value, null_mut()) }
    }

    fn get(&self, object: Object, name: &str) -> Value {
        let name = string(name);
        // SAFETY: an object of this context and a name that is released after use.
        unsafe {
            let value = JSObjectGetProperty(self.ctx, object, name, null_mut());
            JSStringRelease(name);
            value
        }
    }

    unsafe fn set(&self, object: Object, name: &str, value: Object) {
        let name = string(name);
        JSObjectSetProperty(self.ctx, object, name, value, 0, null_mut());
        JSStringRelease(name);
    }

    /// What Graphviz has got for the last view.
    #[cfg(test)]
    pub fn dot(&self) -> String {
        // SAFETY: as in `ask`.
        let answer = unsafe { self.call(self.get(self.glue, "dot"), &[]) }.unwrap().cast_mut();
        // SAFETY: an array of one string.
        self.text(unsafe { JSObjectGetPropertyAtIndex(self.ctx, answer, 0, null_mut()) })
    }

    /// The result of a script, as a text. For tests: the program itself runs only what is built into it.
    #[cfg(test)]
    pub fn try_script(&self, script: &str) -> Result<String, String> {
        self.run(script).map(|v| self.text(v))
    }
}

unsafe fn run(ctx: Context, script: &str, error: *mut Value) -> Value {
    let script = string(script);
    let value = JSEvaluateScript(ctx, script, null_mut(), null_mut(), 1, error);
    JSStringRelease(script);
    value
}

fn unpack(name: &str) -> Option<String> {
    let (_, length, packed) = PACKED.iter().find(|p| p.0 == name)?;
    let mut to = vec![0; *length];
    // SAFETY: both buffers are as long as said.
    let length = unsafe {
        compression_decode_buffer(to.as_mut_ptr(), to.len(), packed.as_ptr(), packed.len(), null_mut(), LZMA)
    };
    (length == to.len()).then(|| String::from_utf8(to).ok()).flatten()
}

fn string(text: &str) -> Text {
    let text: Vec<u16> = text.encode_utf16().collect();
    // SAFETY: the characters are copied.
    unsafe { JSStringCreateWithCharacters(text.as_ptr(), text.len()) }
}

unsafe fn make(ctx: Context, text: &str) -> Value {
    let text = string(text);
    // The value takes a reference of its own.
    let value = JSValueMakeString(ctx, text);
    JSStringRelease(text);
    value
}

fn text(ctx: Context, value: Value) -> String {
    if value.is_null() {
        return String::new();
    }
    // SAFETY: a value of this context; the copy is released after use.
    unsafe {
        let copy = JSValueToStringCopy(ctx, value, null_mut());
        if copy.is_null() {
            return String::new();
        }
        let length = JSStringGetLength(copy);
        let units = if length == 0 { &[] } else { std::slice::from_raw_parts(JSStringGetCharactersPtr(copy), length) };
        let text = String::from_utf16_lossy(units);
        JSStringRelease(copy);
        text
    }
}

/// What a function called from JavaScript has got.
unsafe fn arguments<'a>(count: usize, first: *const Value) -> &'a [Value] {
    if count == 0 {
        &[]
    } else {
        std::slice::from_raw_parts(first, count)
    }
}

/// `width(text, family, size, weight, style)`.
unsafe extern "C" fn width(
    ctx: Context,
    _: Object,
    _: Object,
    count: usize,
    first: *const Value,
    _: *mut Value,
) -> Value {
    let &[what, family, size, weight, style] = arguments(count, first) else { return JSValueMakeUndefined(ctx) };
    let number = |v| JSValueToNumber(ctx, v, null_mut());
    let (what, family) = (text(ctx, what), text(ctx, family));
    let (size, weight, style) = (number(size), number(weight), number(style) as u32);
    let width = std::panic::catch_unwind(|| {
        objc2::rc::autoreleasepool(|_| FONTS.with_borrow_mut(|f| f.width(&what, &family, size, weight, style)))
    });
    JSValueMakeNumber(ctx, width.unwrap_or(0.0))
}

/// `metrics(family, size, weight)`.
unsafe extern "C" fn metrics(
    ctx: Context,
    _: Object,
    _: Object,
    count: usize,
    first: *const Value,
    _: *mut Value,
) -> Value {
    let &[family, size, weight] = arguments(count, first) else { return JSValueMakeUndefined(ctx) };
    let number = |v| JSValueToNumber(ctx, v, null_mut());
    let (family, size, weight) = (text(ctx, family), number(size), number(weight));
    let (ascent, descent) = std::panic::catch_unwind(|| {
        objc2::rc::autoreleasepool(|_| FONTS.with_borrow_mut(|f| f.metrics(&family, size, weight)))
    })
    .unwrap_or((size, 0.0));
    sides(ctx, ascent, descent)
}

unsafe fn sides(ctx: Context, ascent: f64, descent: f64) -> Value {
    let out = JSObjectMake(ctx, null_mut(), null_mut());
    for (name, n) in [(c"ascent", ascent), (c"descent", descent), (c"lineHeight", ascent + descent)] {
        let name = JSStringCreateWithUTF8CString(name.as_ptr());
        JSObjectSetProperty(ctx, out, name, JSValueMakeNumber(ctx, n), 0, null_mut());
        JSStringRelease(name);
    }
    out
}

/// `ink(text, family, size, weight, style)`: how far the letters themselves go above and below the line.
unsafe extern "C" fn ink(
    ctx: Context,
    _: Object,
    _: Object,
    count: usize,
    first: *const Value,
    _: *mut Value,
) -> Value {
    let &[what, family, size, weight, style] = arguments(count, first) else { return JSValueMakeUndefined(ctx) };
    let number = |v| JSValueToNumber(ctx, v, null_mut());
    let (what, family) = (text(ctx, what), text(ctx, family));
    let (size, weight, style) = (number(size), number(weight), number(style) as u32);
    let (ascent, descent) = std::panic::catch_unwind(|| {
        objc2::rc::autoreleasepool(|_| FONTS.with_borrow_mut(|f| f.ink(&what, &family, size, weight, style)))
    })
    .unwrap_or_default();
    sides(ctx, ascent, descent)
}

/// `png(width, height, pixels)`: the address of a picture, with the picture in it. `pixels`: red, green, blue and alpha.
unsafe extern "C" fn png(
    ctx: Context,
    _: Object,
    _: Object,
    count: usize,
    first: *const Value,
    _: *mut Value,
) -> Value {
    let &[width, height, pixels] = arguments(count, first) else { return JSValueMakeUndefined(ctx) };
    let side = |v| JSValueToNumber(ctx, v, null_mut()) as u32;
    let (width, height) = (side(width), side(height));
    let mut error = null();
    let array = JSValueToObject(ctx, pixels, &raw mut error);
    if array.is_null() || JSValueGetTypedArrayType(ctx, pixels, null_mut()) != CLAMPED {
        return JSValueMakeUndefined(ctx);
    }
    let length = JSObjectGetTypedArrayByteLength(ctx, array, null_mut());
    let start = JSObjectGetTypedArrayBytesPtr(ctx, array, null_mut());
    if start.is_null() || length != 4 * width as usize * height as usize {
        return JSValueMakeUndefined(ctx);
    }
    let bytes = std::slice::from_raw_parts(start.cast::<u8>(), length).to_vec();
    let address = std::panic::catch_unwind(|| crate::render::png(width, height, &bytes)).ok().flatten();
    make(ctx, &address.unwrap_or_default())
}

/// `load(name)`: what is built into the program. A script is run, and this is its value; C4 is a text.
unsafe extern "C" fn load(
    ctx: Context,
    _: Object,
    _: Object,
    count: usize,
    first: *const Value,
    error: *mut Value,
) -> Value {
    let &[name] = arguments(count, first) else { return JSValueMakeUndefined(ctx) };
    let name = text(ctx, name);
    match unpack(&name) {
        Some(text) if name == "c4" => make(ctx, &text),
        Some(script) => {
            let value = run(ctx, &script, error);
            if value.is_null() {
                JSValueMakeUndefined(ctx)
            } else {
                value
            }
        }
        None => JSValueMakeUndefined(ctx),
    }
}
