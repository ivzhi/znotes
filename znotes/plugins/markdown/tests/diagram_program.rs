//! `znotes-diagram`, the program that draws diagrams, as the plugin starts it, and programs that only say they are it.

#[path = "../src/diagram_load.rs"]
#[allow(dead_code)]
mod diagram_load;
#[path = "../src/diagram_wire.rs"]
mod diagram_wire;
#[path = "../src/raster.rs"]
#[allow(dead_code)]
mod raster;
#[path = "../src/spawn.rs"]
mod spawn;
#[path = "../src/strings.rs"]
#[allow(dead_code)]
mod strings;
#[path = "../src/svg_clean.rs"]
mod svg_clean;
#[path = "../src/templates.rs"]
#[allow(dead_code)]
mod templates;

use diagram_load::{Drawer, Source, Trouble};
use diagram_wire::*;
use raster::Raster;
use std::collections::BTreeMap;
use std::ffi::{c_char, c_int, c_void};
use std::io::{Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{channel, Receiver};
use std::sync::{Arc, LazyLock, Mutex, PoisonError, RwLock};
use std::time::{Duration, Instant};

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
const LONG: Duration = Duration::from_secs(30);
/// Tests that draw a lot next to each other are slow on a busy machine, and a drawing has only 10 seconds. The one that
/// draws the most is alone, the others share.
static TURN: RwLock<()> = RwLock::new(());

type Answers = Receiver<(u64, Result<Drawing, Trouble>)>;

fn drawer(program: &Path) -> (Drawer, Answers) {
    idle_drawer(program, LONG)
}

fn idle_drawer(program: &Path, idle: Duration) -> (Drawer, Answers) {
    let (tx, rx) = channel();
    let tx = Mutex::new(tx);
    let done = Arc::new(move |job, drawn| tx.lock().unwrap().send((job, drawn)).is_ok());
    (Drawer::with(program.into(), done, idle, || false), rx)
}

fn source(text: &str) -> Source {
    Source { language: Language::Mermaid, dark: false, text: text.into() }
}

fn plantuml(text: &str) -> Source {
    Source { language: Language::PlantUml, ..source(text) }
}

/// The diagrams of a folder in `tests`, by their names.
fn files(folder: &str, kind: &str) -> Vec<(PathBuf, String)> {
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
    (0..1000).any(|_| what() || (std::thread::sleep(Duration::from_millis(10)), false).1)
}

/// A process that is asked without the plugin: what it says is not cleaned.
struct Raw(Child);

impl Raw {
    fn new(language: Language) -> Raw {
        let mut command = Command::new(&*PROGRAM);
        command.arg(language.name()).env_clear().stdin(Stdio::piped()).stdout(Stdio::piped());
        // What started the tests may have left files open, as the runner of GitHub does: the program would refuse to work.
        // SAFETY: between `fork` and `exec` it only sets a flag of files: FD_CLOEXEC.
        unsafe {
            command.pre_exec(|| {
                (3..256).for_each(|fd| _ = fcntl(fd, 2, 1));
                Ok(())
            })
        };
        Raw(command.spawn().unwrap())
    }

    fn draw(&mut self, text: &str) -> Result<Drawing, Failure> {
        let request = Request::Draw { dark: false, font: String::new(), text: text.into() };
        send(self.0.stdin.as_mut().unwrap(), &request.bytes()).unwrap();
        read_drawing(self.0.stdout.as_mut().unwrap()).unwrap()
    }

    fn raster(&mut self, svg: &str, size: (f64, f64)) -> Raster {
        let part = Part { svg: svg.into(), scale: 0.5, area: [0.0, 0.0, size.0, size.1], background: [255; 4] };
        let largest = part.pixels().unwrap();
        send(self.0.stdin.as_mut().unwrap(), &Request::Raster(part).bytes()).unwrap();
        let from = self.0.stdout.as_mut().unwrap();
        let mut answer = vec![0; Raster::HEADER];
        from.read_exact(&mut answer).unwrap();
        let length = Raster::about(&answer, largest).unwrap().length();
        answer.resize(Raster::HEADER + length, 0);
        from.read_exact(&mut answer[Raster::HEADER..]).unwrap();
        Raster::read(answer, largest).unwrap()
    }
}

impl Drop for Raw {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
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
    let _turn = TURN.read().unwrap_or_else(PoisonError::into_inner);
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
    let _turn = TURN.read().unwrap_or_else(PoisonError::into_inner);
    let mut raw = Raw::new(Language::Mermaid);
    let mut kinds = BTreeMap::new();
    for (file, text) in files("diagrams", "mmd") {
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
    let _turn = TURN.read().unwrap_or_else(PoisonError::into_inner);
    let mut raw = Raw::new(Language::PlantUml);
    let table = &files("plantuml", "txt")[0].1;
    let all = files("plantuml", "puml");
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
    assert_eq!(kinds, [same, same].concat());
}

/// C4 of GitHub is inside znotes, however its address is written. What only looks like it is not.
#[test]
fn c4_and_what_looks_like_it() {
    let _turn = TURN.read().unwrap_or_else(PoisonError::into_inner);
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
        assert_eq!(failure, Failure { fault: Fault::Missing, line: 2, message: address.into() });
    }
}

/// In Lockdown Mode programs may not make code while they run. Without that the engines are slower, and draw the same.
#[test]
fn lockdown_mode() {
    let _turn = TURN.read().unwrap_or_else(PoisonError::into_inner);
    let (tx, rx) = channel();
    let tx = Mutex::new(tx);
    let done = Arc::new(move |job, drawn| tx.lock().unwrap().send((job, drawn)).is_ok());
    let copy = std::env::temp_dir().join(format!("znotes-lockdown-{}", std::process::id()));
    std::fs::copy(&*PROGRAM, &copy).unwrap();
    let d = Drawer::with(copy.clone(), done, LONG, || true);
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
    let _turn = TURN.write().unwrap_or_else(PoisonError::into_inner);
    let copy = std::env::temp_dir().join(format!("znotes-memory-{}", std::process::id()));
    std::fs::copy(&*PROGRAM, &copy).unwrap();
    let name = copy.file_name().unwrap().to_str().unwrap();
    let (d, rx) = drawer(&copy);
    let all: Vec<_> = files("plantuml", "puml").into_iter().filter(|f| f.1.contains("C4")).cycle().take(20).collect();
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
    let _turn = TURN.read().unwrap_or_else(PoisonError::into_inner);
    let (d, rx) = drawer(Path::new(&*PROGRAM));
    let text = "flowchart TD\n  A@{ img: \"https://example.com/a.png\", label: \"L\", h: 60, w: 60 }\n  A --> B\n  \
        click B \"javascript:alert(1)\"\n  click A \"https://example.com/\"";
    let before = Raw::new(Language::Mermaid).draw(text).unwrap().svg;
    assert!(before.contains("https://example.com/a.png"), "the engine lets it through: {before}");
    d.draw(1, source(text));
    let svg = rx.recv_timeout(LONG).unwrap().1.unwrap().svg;
    assert!(!svg.contains("example.com") && !svg.contains("javascript") && svg.contains(">B<"), "{svg}");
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
    }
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
    let failure = Failure { fault: Fault::Text, line: 7, message: "<script>x</script>".into() };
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
            ("fault", [b"ZNE1\x09", &failure.bytes()[5..]].concat()),
            ("a-byte-more-after-an-error", [&failure.bytes()[..], b"x"].concat()),
        ] {
            s.spawn(move || assert_eq!(ask(name, &answer), Err(Trouble::NoAnswer), "{name}"));
        }
    });
}

/// 10 seconds, and not a part of the machine is taken after that. Others get their pictures meanwhile, by a second process.
#[test]
fn a_program_that_hangs() {
    let fake = Fake::new(
        "hangs",
        "if [ $(wc -l <pids) != 1 ]; then head -c 1 >/dev/null; cat answer; fi; while :; do sleep 0.2; done",
    );
    std::fs::write(fake.folder.join("answer"), good().bytes()).unwrap();
    let (d, rx) = drawer(&fake.path);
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

/// The real program ends without work, and is started again.
#[test]
fn an_idle_program_ends() {
    let _turn = TURN.read().unwrap_or_else(PoisonError::into_inner);
    let copy = std::env::temp_dir().join(format!("znotes-idle-{}", std::process::id()));
    std::fs::copy(&*PROGRAM, &copy).unwrap();
    let name = copy.file_name().unwrap().to_str().unwrap();
    let (d, rx) = idle_drawer(&copy, Duration::from_millis(500));
    assert_eq!(children(name).len(), 0, "nothing runs before it is needed");
    for i in 1..=2 {
        d.draw(i, source("graph TD; A-->B"));
        assert!(rx.recv_timeout(LONG).unwrap().1.is_ok());
        assert_eq!(children(name).len(), 1);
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
    assert!(wait(|| raw.0.try_wait().unwrap().is_some_and(|s| s.success())));
    let mut raw = Raw::new(Language::PlantUml);
    raw.0.stdin.as_mut().unwrap().write_all(b"ZND2\0\0\0\xff\xff\xff\xff").unwrap();
    assert!(wait(|| raw.0.try_wait().unwrap().is_some_and(|s| s.code() == Some(1))));
}
