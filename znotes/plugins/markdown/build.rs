//! Packs the engines of diagrams for `znotes-diagram`, which holds them inside: 9.7 MB become 2.7 MB.

use std::{env, fmt::Write, fs, path::Path};

/// `COMPRESSION_LZMA` of macOS.
const LZMA: i32 = 0x306;

#[link(name = "compression")]
extern "C" {
    fn compression_encode_buffer(
        to: *mut u8,
        room: usize,
        from: *const u8,
        length: usize,
        scratch: *mut u8,
        algorithm: i32,
    ) -> usize;
}

fn read(name: &str) -> String {
    println!("cargo:rerun-if-changed=assets/{name}");
    fs::read_to_string(Path::new("assets").join(name)).unwrap_or_else(|e| panic!("assets/{name}: {e}"))
}

/// The engine of PlantUML as a function of what it needs from a page. It is a module, and JavaScriptCore has no modules
/// for programs.
fn plantuml() -> String {
    // A new version may look another way, and then the build stops here.
    let changes = [
        // It asks its host for local files only, and drops the rest. Addresses go the same way: assets/plantuml-glue.js
        // knows which of them are inside of znotes.
        ("if(!BH(f,E(1227))){d=j;l=j;if(!BH(f,E(1228)))break d;}", "break d;"),
        (
            "if(a.cA2&&!BH(b,E(1227))&&!BH(b,E(1228))){if(!BH(b,E(1229)))break a;",
            "if(BH(b,E(1227))||BH(b,E(1228)))break a;if(a.cA2){if(!BH(b,E(1229)))break a;",
        ),
        ("if(!BH(d,E(1227))&&!BH(d,E(1228))){b=B5D(b,CIC(d,c),E(1531));", "{b=B5D(b,CIC(d,c),E(1531));"),
        // The same for themes: it would read their addresses itself, in a way that is not there.
        ("if(d!==null){if(CAM(d)){", "if(d!==null){if(CAM(d)||BH(d,E(1227))||BH(d,E(1228))){"),
        // It tries the kind of the last diagram first, and `A -> B` is right in several kinds: what one block looks like
        // must not depend on another.
        ("if(Bzz(d)<10)a.b4L=null;", "a.b4L=null;"),
        ("export{C as render,D as renderToString};", "return D;"),
        ("\"$version$\"", &format!("\"{}\"", read("plantuml.version").trim())),
    ];
    let mut engine = read("plantuml.js");
    for (from, to) in changes {
        assert_eq!(engine.matches(from).count(), 1, "plantuml.js has changed: {from}");
        engine = engine.replace(from, to);
    }
    format!("((window,document,console,setTimeout,clearTimeout,XMLSerializer,DOMParser)=>{{{engine}\n}})")
}

/// `name`, a line break and the text of every file, with a zero between them.
fn c4() -> String {
    let files = ["C4", "C4_Component", "C4_Container", "C4_Context", "C4_Deployment", "C4_Dynamic", "C4_Sequence"];
    files.map(|f| format!("{f}\n{}", read(&format!("c4/{f}.puml")))).join("\0")
}

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    let out = env::var("OUT_DIR").expect("set by cargo");
    // These two put their tables on `window`.
    let table = |name: &str| format!("(window=>{{{}\n}})(globalThis)", read(name));
    let mut list = String::from("[");
    for (name, text) in [
        ("mermaid", read("mermaid.min.js")),
        ("viz", read("viz-global.js")),
        ("plantuml", plantuml()),
        ("themes", read("themes.js")),
        ("emoji", table("emoji.js")),
        ("openiconic", table("openiconic.js")),
        ("c4", c4()),
    ] {
        let mut to = vec![0; text.len()];
        // SAFETY: both buffers are as long as said; without a scratch buffer the function makes its own.
        let length = unsafe {
            compression_encode_buffer(to.as_mut_ptr(), to.len(), text.as_ptr(), text.len(), std::ptr::null_mut(), LZMA)
        };
        assert!(length > 0, "{name} cannot be packed");
        let file = Path::new(&out).join(name);
        fs::write(&file, &to[..length]).expect("the packed file is written");
        writeln!(list, "({name:?}, {}, include_bytes!({file:?}) as &[u8]),", text.len()).expect("a string");
    }
    fs::write(Path::new(&out).join("packed.rs"), list + "]").expect("the list is written");
}
