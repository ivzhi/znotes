//! The engine of Mermaid in JavaScriptCore, by its C interface. The script around it is assets/diagram.js.

use crate::diagram_wire::*;
use crate::fonts::Fonts;
use std::ffi::{c_char, c_void};
use std::ptr::{null, null_mut};

/// As `COMPRESSION_LZFSE` of macOS; build.rs packs the engine.
const LZFSE: i32 = 0x801;
static PACKED: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/mermaid.lzfse"));
const LENGTH: &str = env!("MERMAID_LENGTH");
const GLUE: &str = include_str!("../../../assets/diagram.js");

type Context = *mut c_void;
type Object = *mut c_void;
type Value = *const c_void;
type Text = *mut c_void;
type Native = unsafe extern "C" fn(Context, Object, Object, usize, *const Value, *mut Value) -> Value;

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
    /// What assets/diagram.js returns.
    glue: Object,
}

impl Engine {
    /// Loads the engine. When it returns, no string can become code (assets/diagram.js).
    pub fn load() -> Result<Engine, String> {
        let engine = unpack().ok_or("the engine cannot be unpacked")?;
        // SAFETY: a context with the usual global object; it is never released.
        let ctx = unsafe { JSGlobalContextCreate(null_mut()) };
        let mut it = Engine { ctx, glue: null_mut() };
        it.run(&engine)?;
        let glue = it.run(GLUE)?;
        // SAFETY: the values belong to this context, and the one kept is protected from collection.
        unsafe {
            let native = JSObjectMake(ctx, null_mut(), null_mut());
            it.set(native, "width", JSObjectMakeFunctionWithCallback(ctx, null_mut(), width));
            it.set(native, "metrics", JSObjectMakeFunctionWithCallback(ctx, null_mut(), metrics));
            it.glue = it.call(glue, &[native])?.cast_mut();
            JSValueProtect(ctx, it.glue);
        }
        Ok(it)
    }

    /// `font`: see `Request::Draw`.
    pub fn draw(&self, text: &str, dark: bool, font: &str) -> Result<Drawing, Failure> {
        let broken = |message: String| Failure { fault: Fault::Engine, line: 0, message };
        // SAFETY: the values belong to the context of the engine; those in use are on the stack, which is searched.
        let answer = unsafe {
            let arguments = [self.string(text), JSValueMakeBoolean(self.ctx, dark), self.string(font)];
            self.call(self.get(self.glue, "draw"), &arguments).map_err(broken)?;
            self.call(self.get(self.glue, "take"), &[]).map_err(broken)?.cast_mut()
        };
        let length = self.number(self.get(answer, "length")) as u32;
        // SAFETY: an array of strings that assets/diagram.js has made.
        let part = |i: u32| unsafe { self.text(JSObjectGetPropertyAtIndex(self.ctx, answer, i, null_mut())) };
        let number = |i: u32| part(i).parse::<f64>().unwrap_or(0.0);
        match part(0).as_str() {
            "drawn" if length >= 8 => {
                let svg = part(7);
                if svg.len() > LARGEST_SVG {
                    return Err(Failure { fault: Fault::Limit, line: 0, message: String::new() });
                }
                let warnings = (8..length.min(8 + 2 * MOST_WARNINGS as u32)).step_by(2);
                Ok(Drawing {
                    svg,
                    size: (number(1).clamp(1.0, LARGEST_SIDE), number(2).clamp(1.0, LARGEST_SIDE)),
                    backing: match number(3) as u32 {
                        0 => Backing::App,
                        1 => Backing::Light,
                        _ => Backing::Dark,
                    },
                    shown: (1, (number(4) as u32).max(1)),
                    kind: part(5),
                    title: part(6),
                    warnings: warnings.map(|i| Warning { code: part(i), text: part(i + 1) }).collect(),
                })
            }
            "failed" if length >= 4 => Err(Failure {
                fault: match part(1).as_str() {
                    "SYNTAX" | "SEMANTIC" => Fault::Text,
                    "UNSUPPORTED_DIAGRAM" => Fault::Kind,
                    "LIMIT" => Fault::Limit,
                    _ => Fault::Engine,
                },
                line: number(2) as u32,
                message: part(3),
            }),
            _ => Err(broken("no answer".into())),
        }
    }

    fn run(&self, script: &str) -> Result<Value, String> {
        let mut error = null();
        // SAFETY: a script and a place for the error.
        let value = unsafe {
            let script = string(script);
            let value = JSEvaluateScript(self.ctx, script, null_mut(), null_mut(), 1, &raw mut error);
            JSStringRelease(script);
            value
        };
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
        let text = string(text);
        // SAFETY: the value takes a reference of its own.
        unsafe {
            let value = JSValueMakeString(self.ctx, text);
            JSStringRelease(text);
            value
        }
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

    /// The result of a script, as a text. For tests: the program itself runs only what is built into it.
    #[cfg(test)]
    pub fn try_script(&self, script: &str) -> Result<String, String> {
        self.run(script).map(|v| self.text(v))
    }
}

fn unpack() -> Option<String> {
    let mut to = vec![0; LENGTH.parse().ok()?];
    // SAFETY: both buffers are as long as said.
    let length = unsafe {
        compression_decode_buffer(to.as_mut_ptr(), to.len(), PACKED.as_ptr(), PACKED.len(), null_mut(), LZFSE)
    };
    (length == to.len()).then(|| String::from_utf8(to).ok()).flatten()
}

fn string(text: &str) -> Text {
    let text: Vec<u16> = text.encode_utf16().collect();
    // SAFETY: the characters are copied.
    unsafe { JSStringCreateWithCharacters(text.as_ptr(), text.len()) }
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
    let out = JSObjectMake(ctx, null_mut(), null_mut());
    for (name, n) in [(c"ascent", ascent), (c"descent", descent), (c"lineHeight", ascent + descent)] {
        let name = JSStringCreateWithUTF8CString(name.as_ptr());
        JSObjectSetProperty(ctx, out, name, JSValueMakeNumber(ctx, n), 0, null_mut());
        JSStringRelease(name);
    }
    out
}
