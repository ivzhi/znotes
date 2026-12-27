//! What is checked from inside: the engine after it is loaded, and what a process can do after `jail::enter`.
//! tests/diagram_program.rs checks the built program from outside.

use super::*;
use std::ffi::{c_char, c_int, CString};
use std::io::Error;
use std::process::Command;

fn draw(engine: &engine::Engine, text: &str) -> Drawing {
    engine.draw(text, false, "").unwrap_or_else(|e| panic!("{e:?}: {text}"))
}

/// The sandbox cannot be left, so a test that enters it goes on in a process of its own. `true`: this is that process.
fn alone(name: &str) -> bool {
    const AGAIN: &str = "ZNOTES_TEST_JAIL";
    if std::env::var_os(AGAIN).is_some() {
        return true;
    }
    let mut again = Command::new(std::env::current_exe().unwrap());
    let output = again
        .args(["--exact", &format!("tests::{name}"), "--nocapture"])
        .env(AGAIN, "1")
        .stdin(std::process::Stdio::null())
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    false
}

/// Every way to make code out of a string, after the engine is loaded.
#[test]
fn no_code_from_strings() {
    let engine = engine::Engine::load().unwrap();
    assert_eq!(engine.try_script("String(1 + 1)"), Ok("2".into()));
    let kinds = [
        "function(){}",
        "async function(){}",
        "function*(){}",
        "async function*(){}",
        "()=>1",
        "async()=>1",
        "class{}",
    ];
    let mut bad: Vec<String> = kinds.iter().map(|k| format!("({k}).constructor('return 1')")).collect();
    // Through the prototype, through a method of the language and through an object of the engine.
    bad.extend(kinds.map(|k| format!("Object.getPrototypeOf({k}).constructor('return 1')")));
    bad.extend(
        ["Map", "mermaid.render", "[].map", "Reflect.get", "Promise"].map(|k| format!("{k}.constructor('return 1')")),
    );
    bad.extend(
        [
            "eval('1')",
            "(0, eval)('1')",
            "globalThis.eval('1')",
            "Function('return 1')",
            "new Function('return 1')",
            "Reflect.construct(Function, ['return 1'])",
            "new (Object.getPrototypeOf(async function(){}).constructor)('return 1')",
            "setTimeout('1', 0)",
            "setTimeout(() => 1, 0)",
            "setInterval('1', 0)",
            "new WebAssembly.Module(new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0]))",
            "new ShadowRealm().evaluate('1')",
            "'use strict'; eval = 1",
            "'use strict'; delete globalThis.Function",
            "Object.defineProperty(globalThis, 'eval', { value: 1 })",
            "Object.defineProperty(Object.getPrototypeOf(function(){}), 'constructor', { value: 1 })",
            "import('data:text/javascript,1').then.x.y",
        ]
        .map(String::from),
    );
    for script in bad {
        let got = engine.try_script(&script);
        assert!(got.is_err(), "{script}: {got:?}");
    }
    // It draws without all that.
    assert_eq!(draw(&engine, "graph TD; A-->B").kind, "flowchart-v2");
}

/// The text of a document sets nothing that znotes has set, and nothing in it becomes a part of the program.
#[test]
fn a_text_cannot_change_the_engine() {
    let engine = engine::Engine::load().unwrap();
    let plain = draw(&engine, "graph TD; A-->B").svg;
    for start in [
        r#"%%{init: {"securityLevel": "loose", "themeCSS": "* { fill: url(https://e.com) }"}}%%"#,
        r#"%%{init: {"flowchart": {"htmlLabels": true}, "htmlLabels": true}}%%"#,
        r#"%%{init: {"fontFamily": "x</style><script>alert(1)</script>"}}%%"#,
        r#"%%{init: {"limits": {"maxNodes": 1e9}, "output": {"cssVariables": true}}}%%"#,
        r#"%%{init: {"__proto__": {"polluted": 1}, "constructor": {"prototype": {"polluted": 1}}}}%%"#,
        "---\nconfig:\n  securityLevel: loose\n  themeCSS: '* { fill: red }'\n---",
    ] {
        let svg = draw(&engine, &format!("{start}\ngraph TD; A[\"<img src=x onerror=alert(1)>\"]-->B")).svg;
        for bad in ["<style", "<script", "foreignObject", "onerror=\"", "e.com", "var(--"] {
            assert!(!svg.contains(bad), "{start}: {bad}: {svg}");
        }
    }
    assert_eq!(engine.try_script("String({}.polluted)"), Ok("undefined".into()));
    // Whatever was asked before, the next drawing is as the first.
    assert_eq!(draw(&engine, "graph TD; A-->B").svg, plain);
}

#[test]
fn answers() {
    let engine = engine::Engine::load().unwrap();
    let fault = |text: &str| engine.draw(text, false, "").map_err(|f| (f.fault, f.line)).map(|d| d.kind);
    assert_eq!(fault("sequenceDiagram\n  A->>B: x\n  foo bar"), Err((Fault::Text, 3)));
    assert_eq!(fault("nothing known").unwrap_err().0, Fault::Kind);
    assert_eq!(fault(&format!("graph TD\n{}", "A-->B\n".repeat(20_000))).unwrap_err().0, Fault::Limit);
    let warned = draw(&engine, "%%{init: {\"layout\": \"elk\"}}%%\ngraph TD; A-->B");
    assert_eq!(warned.warnings[0].code, "ELK_NOT_INSTALLED");
    let title = "sequenceDiagram\n  accTitle: a <b>b</b>\n  A->>B: x";
    assert_eq!(draw(&engine, title).title, "a <b>b</b>");

    // Several in one block: the first is drawn, and there is a count. An error in the first is an error.
    let two = "graph TD; A-->B\nsequenceDiagram\n  A->>B: x\npie\n  \"a\" : 1";
    assert_eq!((draw(&engine, two).shown, draw(&engine, two).kind), ((1, 3), "flowchart-v2".into()));
    assert_eq!(draw(&engine, "graph TD; A-->B").shown, (1, 1));
    assert_eq!(fault("sequenceDiagram\n  foo bar\ngraph TD; A-->B"), Err((Fault::Text, 2)));
    // A word that starts diagrams does not hide an error in its line or above it.
    for line in
        ["graph", "graph TD", "pie", "pie x", "timeline of events", "mindmap", "graph\n  B->>A: y", "pie\n  B->>A: y"]
    {
        let answer = fault(&format!("sequenceDiagram\n  A->>B: x\n  {line}\n"));
        assert!(matches!(answer, Err((Fault::Text, 3..))), "{line:?}: {answer:?}");
    }
    assert!(fault("sequenceDiagram\n  A->>B: x\n  foo bar\n  graph\n").is_err());
    assert!(fault("graph TD; A-->B\nsequenceDiagram\n  foo bar").is_err());
    assert!(fault(&format!("sequenceDiagram\n  foo bar\n{}", "graph\n".repeat(8_000))).is_err());

    // Colors: of the app, unless the author has their own.
    for (text, light, dark) in [
        ("graph TD; A-->B", Backing::App, Backing::App),
        ("%%{init: {\"theme\": \"forest\"}}%%\ngraph TD; A-->B", Backing::Light, Backing::Light),
        ("%%{init: {\"theme\": \"dark\"}}%%\ngraph TD; A-->B", Backing::Dark, Backing::Dark),
        (
            "---\nconfig:\n  theme: base\n  themeVariables:\n    background: '#111'\n---\ngraph TD; A-->B",
            Backing::Dark,
            Backing::Dark,
        ),
        ("graph TD; A-->B\nstyle A fill:#f00", Backing::Light, Backing::Light),
    ] {
        let both = [false, true].map(|dark| engine.draw(text, dark, "").unwrap());
        assert_eq!([both[0].backing, both[1].backing], [light, dark], "{text}");
        assert_eq!(both[0].svg == both[1].svg, light != Backing::App, "{text}");
    }
}

/// Widths and heights as WebKit gives them for its canvas: the page draws the text with the same fonts.
#[test]
fn text_is_measured_as_on_the_page() {
    let mut fonts = fonts::Fonts::default();
    let mut width = |text: &str, family: &str, weight, style| fonts.width(text, family, 14.0, weight, style);
    for (got, want) in [
        (width("Hello Привет", "Arimo, Arial", 400.0, 0), 82.4755859375),
        (width("Hello Привет", "Arial", 700.0, 0), 88.2177734375),
        (width("Hello Привет", "Arial", 400.0, 2), 87.80078125),
        (width("Hello Привет", "\"No Such Font\", sans-serif", 400.0, 0), 84.314),
        (width("", "Arial", 400.0, 0), 0.0),
    ] {
        assert!((got - want).abs() < 0.01, "{got} {want}");
    }
    let mut lines = |family: &str, size| fonts.metrics(family, size, 400.0);
    for (got, want) in [
        (lines("Arial", 14.0), (13.0, 3.0)),
        (lines("Helvetica", 14.0), (13.0, 3.0)),
        (lines("Courier New", 14.0), (12.0, 4.0)),
        (lines("Menlo", 14.0), (13.0, 3.0)),
        (lines("Verdana", 14.0), (14.0, 3.0)),
        (lines("Arial", 16.0), (14.0, 3.0)),
        (lines("Arial", 17.5), (16.0, 4.0)),
    ] {
        assert_eq!(got, want);
    }
}

extern "C" {
    static bootstrap_port: u32;
    fn bootstrap_look_up(port: u32, name: *const c_char, to: *mut u32) -> c_int;
    fn kill(pid: c_int, signal: c_int) -> c_int;
    fn getppid() -> c_int;
}

/// The clipboard, opening of addresses and programs, AppleEvents, settings, passwords and certificates, the screen.
const SERVICES: [&str; 10] = [
    "com.apple.pasteboard.1",
    "com.apple.coreservices.launchservicesd",
    "com.apple.lsd.open",
    "com.apple.coreservices.appleevents",
    "com.apple.cfprefsd.daemon",
    "com.apple.cfprefsd.agent",
    "com.apple.SecurityServer",
    "com.apple.trustd.agent",
    "com.apple.windowserver.active",
    "com.apple.dnssd.service",
];

fn service(name: &str) -> bool {
    let (name, mut port) = (CString::new(name).unwrap(), 0);
    // SAFETY: a name that ends with a zero and a place for a number.
    unsafe { bootstrap_look_up(bootstrap_port, name.as_ptr(), &raw mut port) == 0 }
}

#[test]
fn nothing_is_allowed_inside() {
    if !alone("nothing_is_allowed_inside") {
        return;
    }
    let home = std::env::var("HOME").unwrap();
    let own = std::env::current_exe().unwrap().into_os_string().into_string().unwrap();
    assert!([&home, &own].iter().all(|p| std::fs::File::open(p).is_ok()));
    let before = SERVICES.iter().filter(|s| service(s)).count();
    assert!(before >= 5, "the names are right: {before}");
    let programs = ["/usr/bin/true", "/usr/bin/open", "/bin/sh"];
    // With the files that are open already: a new one would be refused before the program is.
    let run = |program: &str| Command::new(program).status();
    for program in programs {
        assert!(run(program).is_ok(), "{program}");
    }
    jail::enter(jail::PROFILE).unwrap();

    // Everything that is wrong is told at once: versions of macOS differ.
    let mut wrong = Vec::new();
    let mut refused = |what: &str, error: Option<Error>| {
        let code = error.map(|e| e.raw_os_error());
        if code != Some(Some(1)) {
            wrong.push(format!("{what}: {code:?}"));
        }
    };
    // All of them exist: about others macOS may say so before it asks the sandbox.
    for path in ["/etc/hosts", "/etc/passwd", "/usr/lib/dyld", &home, &own] {
        refused(path, std::fs::File::open(path).err());
    }
    refused("a list of files", std::fs::read_dir(&home).err());
    for path in ["/tmp/znotes-test", &format!("{home}/znotes-test"), "/Library/Fonts/znotes-test"] {
        refused(path, std::fs::File::create(path).err());
    }
    for address in ["127.0.0.1:80", "1.1.1.1:443", "[::1]:80"] {
        refused(address, std::net::TcpStream::connect(address).err());
    }
    refused("a server", std::net::TcpListener::bind("127.0.0.1:0").err());
    // SAFETY: signal 0 only asks.
    refused("a signal", unsafe { (kill(getppid(), 0) != 0).then(Error::last_os_error) });
    // The code differs between versions of macOS. That they have just been started says enough.
    wrong.extend(programs.iter().filter_map(|p| run(p).ok().map(|status| format!("{p}: {status}"))));
    wrong.extend(SERVICES.iter().filter(|s| service(s)).map(|s| s.to_string()));
    assert!(wrong.is_empty(), "{wrong:#?}");
    // Fonts are still there, and the engine draws.
    assert!(std::fs::read_dir("/System/Library/Fonts").is_ok_and(|d| d.count() > 0));
    assert!(fonts::Fonts::default().width("abc", "Arial", 14.0, 400.0, 0) > 10.0);
}

/// If macOS stops to understand the profile, or takes it and does nothing, nothing is drawn.
#[test]
fn a_sandbox_that_does_not_work_is_noticed() {
    if alone("a_sandbox_that_does_not_work_is_noticed") {
        assert!(jail::enter("(version 1)\n(allow default)\n").is_err_and(|e| e.contains("reading")));
    }
}

#[test]
fn a_sandbox_that_lets_something_through() {
    if !alone("a_sandbox_that_lets_something_through") {
        return;
    }
    assert!(jail::enter("not a profile").is_err());
    let network =
        "(version 1)\n(deny default)\n(allow network*)\n(allow file-read* (subpath \"/System/Library/Fonts\"))";
    assert!(jail::enter(network).is_err_and(|e| e.contains("network")));
}

#[test]
fn pixels() {
    let render = render::Render::new();
    let svg = |inside: &str| {
        format!(
            "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"10\" viewBox=\"0 0 10 10\">{inside}</svg>"
        )
    };
    let raster = |inside: &str, area| {
        render.raster(&Part { svg: svg(inside), scale: 2.0, area, background: [255, 255, 255, 255] }).unwrap()
    };
    let all = [0.0, 0.0, 10.0, 10.0];
    let half = raster("<rect width=\"5\" height=\"10\" fill=\"#ff0000\"/>", all);
    assert_eq!((half.width, half.height, half.size, half.pixels.len()), (20, 20, (10.0, 10.0), 1600));
    assert_eq!((&half.pixels[..4], &half.pixels[76..80]), (&[255, 0, 0, 255][..], &[255; 4][..]));
    let part = raster("<rect width=\"5\" height=\"10\" fill=\"#ff0000\"/>", [4.0, 0.0, 2.0, 1.0]);
    assert_eq!((part.width, part.height), (4, 2));
    assert_eq!((&part.pixels[4..8], &part.pixels[8..12]), (&[255, 0, 0, 255][..], &[255; 4][..]));
    let dark = |r: &raster::Raster| r.pixels.chunks(4).filter(|p| p[0] < 128).count();
    assert!(dark(&raster("<text y=\"9\" font-size=\"10\" font-family=\"Arial\">Ы</text>", all)) > 20);
    // Neither files nor SVG inside of an image.
    for href in ["/System/Library/Desktop%20Pictures/a.png", "data:image/svg+xml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciPjxyZWN0IHdpZHRoPSI5IiBoZWlnaHQ9IjkiLz48L3N2Zz4="] {
        assert_eq!(dark(&raster(&format!("<image width=\"10\" height=\"10\" href=\"{href}\"/>"), all)), 0, "{href}");
    }
    let wrong = Part { svg: "<svg".into(), scale: 1.0, area: all, background: [0; 4] };
    assert!(render.raster(&wrong).is_err());
}
