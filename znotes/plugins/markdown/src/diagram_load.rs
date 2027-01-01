//! Runs `znotes-diagram`, the program that draws diagrams, in the background.
//!
//! A process lives as long as there is work and a minute more: it loads the engine once. It is stopped when a drawing
//! takes too long or its answer is wrong in anything. What it answers is cleaned here, on the thread of the process.
//! The same processes make pixels of a clean drawing.

use crate::bytes::Bytes;
use crate::diagram_wire::{
    read_drawing, read_failure, read_names, read_paths, read_view, Bounds, Drawing, Failure, Fault, Language, Part,
    Paths, Request, Views, Warning, ALL, ASKS_FOR_BASE, FAILED,
};
use crate::include_scan::scan_all;
use crate::includes::{Access, Included, Problem};
use crate::raster::{self, Raster};
use crate::structurizr_says::Says;
use crate::styling::{self, Decoded, Found};
use crate::{diagram_map, spawn, svg_clean};
use objc2::MainThreadMarker;
use objc2_web_kit::WKWebpagePreferences;
use roxmltree::Node;
use std::cell::RefCell;
use std::collections::{HashSet, VecDeque};
use std::ffi::{c_int, c_short, CString};
use std::fs::File;
use std::io::{Error, ErrorKind, Read, Write};
use std::os::fd::{AsRawFd, RawFd};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::mpsc::sync_channel;
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// A drawing that takes longer is stopped.
pub const LONGEST: Duration = Duration::from_secs(10);
/// After this time others do not wait for it any more: they get a second process.
const PATIENCE: Duration = Duration::from_secs(2);
const PROCESSES: usize = 2;
/// A process without work ends.
const IDLE: Duration = Duration::from_secs(60);
/// A process that has more memory after a drawing ends too, in bytes: the engine does not give all of it back.
const MOST_MEMORY: u64 = 256 << 20;
/// Of the time that is left: how much of it the program may take for diagrams of one text, when it looks for what they
/// include and when it draws them. The rest is for one that is slower than those before it, and for what comes after.
const TO_COLLECT: f64 = 0.3;
const TO_DRAW: f64 = 0.6;
/// How much of it icons may take. Those that do not come in time are not in the picture.
const TO_DECODE: f64 = 0.4;
/// Texts whose addresses the engine has put together, and themes whose icons it has named: the last ones are remembered.
const COLLECTED: usize = 16;
/// How long a program may take to end after it has closed its pipes.
const TO_END: Duration = Duration::from_secs(1);
/// How soon a thread sees that the plugin is gone.
const LOOK: Duration = Duration::from_millis(50);

/// Everything a picture depends on. The version of the engine is part of the plugin, and pictures do not outlive it.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Source {
    pub language: Language,
    pub dark: bool,
    pub text: Arc<str>,
    /// What the text may include. `None`: it includes nothing.
    pub includes: Option<Arc<Access>>,
    /// `View::id`, if it is not the default one.
    pub view: Option<u64>,
    /// The key of the only view that is wanted: an image may name it.
    pub key: Option<Arc<str>>,
}

/// Why there is no picture.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Trouble {
    /// The engine says what is wrong.
    Failed(Failure),
    /// Something that the diagram includes is not there.
    Include(Problem),
    TooLong,
    /// The address of a picture has no text of a diagram that can be read (picture.rs).
    BadLink,
    /// The file of a picture is called `.dsl`, but its text is in another language.
    NotStructurizr,
    /// The process did not start.
    NoProcess(String),
    /// It ended, or its answer was wrong.
    NoAnswer,
    /// One of the two above, after the list of views has come: another one may be drawn.
    OfView(Views, Box<Trouble>),
    /// `Failed` or `Include`, with the line it is about.
    At(Spot, Box<Trouble>),
}

/// A line of a text or of a file that it includes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Spot {
    /// Of the text, from 1. If it is about a file: the line that includes it.
    pub line: u32,
    /// The name of the file and the line in it.
    pub file: Option<(String, u32)>,
}

impl Spot {
    fn of(failure: &Failure, included: &Included) -> Spot {
        let in_file = || (included.name(failure.file), failure.line);
        match failure.file {
            0 => Spot { line: failure.line, file: None },
            _ => Spot { line: failure.top, file: Some(in_file()) },
        }
    }
}

/// Called on a background thread with the number of the job; `false`: the plugin is gone.
type Drawn = Arc<dyn Fn(u64, Result<Drawing, Trouble>) -> bool + Send + Sync>;

/// Gets the pixels of a part, on a background thread.
pub type Pictured = Box<dyn FnOnce(Result<Pixels, Trouble>) + Send>;

/// A raster whose pixels are not in it but in memory of their own (bytes.rs).
pub struct Pixels {
    pub raster: Raster,
    pub data: Bytes,
}

enum Work {
    Draw(u64, Source),
    Raster(Box<Part>, Pictured),
}

/// A queue and processes for each language: a file with one of them does not pay for the engine of the other.
pub struct Drawer {
    queues: [Arc<Shared>; Language::ALL.len()],
    lockdown: fn() -> bool,
}

/// Addresses of icons, as a theme has them.
type Names = HashSet<Arc<str>>;

struct Shared {
    program: PathBuf,
    language: Language,
    done: Drawn,
    longest: Duration,
    idle: Duration,
    state: Mutex<State>,
    change: Condvar,
    /// What texts include, by the engine.
    collected: Mutex<VecDeque<Collected>>,
    /// Themes and all the icons they name.
    named: Mutex<VecDeque<(Arc<str>, Arc<Names>)>>,
    decoded: Mutex<Decoded>,
}

/// A text and its paths.
type Collected = (Arc<str>, Arc<Paths>);

#[derive(Default)]
struct State {
    jobs: VecDeque<Work>,
    threads: usize,
    /// Of them, those that wait for work.
    free: usize,
    /// macOS is in Lockdown Mode.
    lockdown: bool,
    stopped: bool,
}

impl Shared {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }
}

impl Drawer {
    pub fn new(program: PathBuf, done: Drawn) -> Drawer {
        Drawer::with(program, done, LONGEST, IDLE, lockdown)
    }

    /// `longest`: how long one drawing may take. `idle`: how long a process without work lives. `lockdown`: is macOS in
    /// Lockdown Mode?
    pub fn with(program: PathBuf, done: Drawn, longest: Duration, idle: Duration, lockdown: fn() -> bool) -> Drawer {
        let queue = |language| {
            let (program, done) = (program.clone(), done.clone());
            let (state, change) = (Mutex::default(), Condvar::new());
            let (collected, named, decoded) = (Mutex::default(), Mutex::default(), Mutex::default());
            Arc::new(Shared { program, language, done, longest, idle, state, change, collected, named, decoded })
        };
        Drawer { queues: Language::ALL.map(queue), lockdown }
    }

    /// On the main thread. The answer comes later, also when nothing can be started.
    pub fn draw(&self, job: u64, source: Source) {
        self.put(source.language, Work::Draw(job, source));
    }

    /// On the main thread. Pixels of a clean drawing, by the processes of its language.
    pub fn raster(&self, language: Language, part: Part, done: Pictured) {
        self.put(language, Work::Raster(Box::new(part), done));
    }

    fn put(&self, language: Language, work: Work) {
        let shared = &self.queues[language as usize];
        let mut state = shared.state();
        if state.threads == 0 {
            state.lockdown = (self.lockdown)();
        }
        state.jobs.push_back(work);
        if state.threads == 0 {
            start(shared, &mut state);
        }
        shared.change.notify_one();
    }

    /// `true`: it was still waiting, and there will be no answer.
    pub fn forget(&self, job: u64) -> bool {
        self.queues.iter().any(|shared| {
            let mut state = shared.state();
            let before = state.jobs.len();
            state.jobs.retain(|j| !matches!(j, Work::Draw(n, _) if *n == job));
            state.jobs.len() < before
        })
    }
}

impl Drop for Drawer {
    fn drop(&mut self) {
        for shared in &self.queues {
            let mut state = shared.state();
            state.stopped = true;
            state.jobs.clear();
            shared.change.notify_all();
        }
    }
}

/// Lockdown Mode of macOS forbids code made while a program runs. New web views take the mode of the system, and this is
/// the only place where macOS tells it to programs. It answers only on the main thread. On another one the answer is
/// yes: that is slower, and right in both modes.
pub fn lockdown() -> bool {
    // SAFETY: a plain object of WebKit, made on the main thread.
    MainThreadMarker::new().is_none_or(|mtm| unsafe { WKWebpagePreferences::new(mtm).isLockdownModeEnabled() })
}

fn start(shared: &Arc<Shared>, state: &mut State) {
    let mine = shared.clone();
    let work = move || {
        // Otherwise it has counted itself out.
        if catch_unwind(AssertUnwindSafe(|| serve(&mine))).is_err() {
            mine.state().threads -= 1;
        }
    };
    match std::thread::Builder::new().name("znotes-md-diagram".into()).spawn(work) {
        Ok(_) => state.threads += 1,
        Err(e) if state.threads == 0 => {
            for work in std::mem::take(&mut state.jobs) {
                let trouble = Trouble::NoProcess(e.to_string());
                match work {
                    Work::Draw(job, _) => {
                        (shared.done)(job, Err(trouble));
                    }
                    Work::Raster(_, done) => done(Err(trouble)),
                }
            }
        }
        Err(_) => {}
    }
}

/// One process and its work, until there is none for a while.
fn serve(shared: &Arc<Shared>) {
    let mut process = None;
    loop {
        let (work, lockdown) = {
            let mut state = shared.state();
            state.free += 1;
            let nothing = |s: &mut State| s.jobs.is_empty() && !s.stopped;
            let (mut state, _) =
                shared.change.wait_timeout_while(state, shared.idle, nothing).unwrap_or_else(|e| e.into_inner());
            state.free -= 1;
            // Under the same lock as the count of threads: a new job either is seen here or starts a new thread.
            let Some(work) = state.jobs.pop_front().filter(|_| !state.stopped) else {
                state.threads -= 1;
                return;
            };
            (work, state.lockdown)
        };
        let goes_on = match work {
            Work::Draw(job, source) => {
                let drawn = guarded(&mut process, |p| draw(shared, p, source, lockdown));
                !shared.state().stopped && (shared.done)(job, drawn)
            }
            Work::Raster(part, done) => {
                let pixels = guarded(&mut process, |p| raster(shared, p, *part, lockdown));
                let stopped = shared.state().stopped;
                if !stopped {
                    done(pixels);
                }
                !stopped
            }
        };
        if !goes_on {
            shared.state().threads -= 1;
            return;
        }
    }
}

/// A panic here leaves the process in an unknown state.
fn guarded<T>(
    process: &mut Option<Process>,
    f: impl FnOnce(&mut Option<Process>) -> Result<T, Trouble>,
) -> Result<T, Trouble> {
    catch_unwind(AssertUnwindSafe(|| f(process))).unwrap_or_else(|_| {
        *process = None;
        Err(Trouble::NoAnswer)
    })
}

fn draw(
    shared: &Arc<Shared>,
    process: &mut Option<Process>,
    source: Source,
    lockdown: bool,
) -> Result<Drawing, Trouble> {
    let (language, text) = (source.language, source.text.clone());
    let mut first = None;
    let drawn = draw_with_icons(shared, process, source, lockdown, &mut first);
    // Icons of a theme never take the picture away that was there without them.
    match (drawn, first) {
        (Err(_), Some(first)) => finished(process, first, language, &text, true),
        (drawn, _) => drawn,
    }
}

/// `is_without`: it lacks icons for a reason that is not in `lacks`.
fn finished(
    process: &mut Option<Process>,
    mut drawing: Drawing,
    language: Language,
    text: &str,
    is_without: bool,
) -> Result<Drawing, Trouble> {
    let map = |root: Node| diagram_map::spots(root, drawing.size, language, text);
    let Some((svg, spots)) = svg_clean::clean_and(&drawing.svg, drawing.size, map) else {
        *process = None;
        return Err(Trouble::NoAnswer);
    };
    let code = Says::NoIcons.code();
    if is_without && drawing.warnings.iter().all(|w| w.code != code) {
        drawing.warnings.push(Warning { code: code.into(), text: String::new() });
    }
    Ok(Drawing { svg, spots, wanted: Vec::new(), ..drawing })
}

/// `first`: the picture without the icons of its themes, while they are looked for and drawn.
fn draw_with_icons(
    shared: &Arc<Shared>,
    process: &mut Option<Process>,
    source: Source,
    lockdown: bool,
    first: &mut Option<Drawing>,
) -> Result<Drawing, Trouble> {
    let Source { language, dark, text, includes, view, key } = source;
    let mut work = Asking { shared, process, lockdown, deadline: Instant::now() + shared.longest, collected: None };
    // Paths of the others are not known.
    let mut most = ALL;
    let mut included = match includes {
        Some(access) => {
            let block = text.clone();
            // The program does not put addresses together for Structurizr: the plugin finds all there may be.
            let is_plantuml = language == Language::PlantUml;
            let uncertain = is_plantuml && work.within(move || scan_all(&block).uncertain)?;
            let built = if uncertain { work.collect(&text)? } else { Arc::default() };
            if uncertain {
                most = built.most;
            }
            let text = text.clone();
            Some(work.within(move || Included::find(&text, language, &built.all, access))?.map_err(Trouble::Include)?)
        }
        None => None,
    };
    // What the last picture was drawn without, once its icons have been looked for.
    let mut found: Option<Found> = None;
    loop {
        let is_last = found.is_some();
        let mut its = match (found.take(), included.take()) {
            (Some(found), it) => {
                included = it;
                found
            }
            (None, Some(it)) if language == Language::Structurizr => {
                let text = text.clone();
                let (mut its, it) = work.within(move || (Found::find(&text, &it), it))?;
                included = Some(it);
                work.decode(&mut its);
                its
            }
            (None, it) => {
                included = it;
                Found::default()
            }
        };
        let (files, links) = included.as_ref().map(|i| (i.files(), i.links())).unwrap_or_default();
        let bounds = Bounds { until: work.until(TO_DRAW), most };
        let (text_of_all, key) = (text.to_string(), key.as_deref().map(str::to_string));
        let (font, styling) = (String::new(), its.styling());
        let request = Request::Draw { dark, font, text: text_of_all, files, links, bounds, view, key, styling };
        // The list of the last try, if the first one crashed.
        let views = RefCell::new(None);
        let answer = work.ask(&request.bytes(), |talk| match language {
            Language::Structurizr => read_view(talk, |v| _ = views.replace(Some(v))),
            _ => read_drawing(talk),
        });
        let answer = answer.map_err(|trouble| match (trouble, views.take()) {
            (it @ (Trouble::TooLong | Trouble::NoAnswer), Some(views)) => Trouble::OfView(views, Box::new(it)),
            (it, _) => it,
        });
        let failure = match answer? {
            Ok(mut drawing) => {
                // The process that draws knows all of the texts. What it asks for is only a choice from the names that a
                // process without them has read in the theme.
                if !is_last && !drawing.wanted.is_empty() {
                    let kept = first.insert(Drawing { lacks: its.lacks.clone(), ..drawing.clone() });
                    if !work.are_named(&its, &drawing.wanted)? {
                        // Nothing of such a process is shown.
                        *first = None;
                        *work.process = None;
                        return Err(Trouble::NoAnswer);
                    }
                    if let Some(it) = included.take() {
                        let wanted = drawing.wanted.clone();
                        let (back, it) = work.within(move || {
                            its.want(it.access(), &wanted);
                            (its, it)
                        })?;
                        (its, included) = (back, Some(it));
                        let is_new = work.decode(&mut its);
                        kept.lacks = its.lacks.clone();
                        if is_new {
                            found = Some(its);
                            continue;
                        }
                    }
                }
                drawing.lacks = its.lacks;
                // There were more of them than are asked for at once.
                let is_without = is_last && !drawing.wanted.is_empty();
                return finished(work.process, drawing, language, &text, is_without);
            }
            Err(failure) => failure,
        };
        // PlantUML does not say so well where it is.
        let spot = included.as_ref().filter(|_| language == Language::Structurizr).map(|it| Spot::of(&failure, it));
        let at = |trouble| match spot {
            Some(spot) if spot.line > 0 => Trouble::At(spot, Box::new(trouble)),
            _ => trouble,
        };
        match (failure.fault, included.take()) {
            (Fault::Asked, Some(mut it)) => {
                let own = language == Language::PlantUml && failure.file == 0 && it.is_doubtful(0, &failure.message);
                let built = if own { work.collect(&text)? } else { Arc::default() };
                if own && built.most < most {
                    // It may have been one of those that will not be drawn now.
                    most = built.most;
                    included = Some(it);
                    continue;
                }
                if failure.code == ASKS_FOR_BASE {
                    it.is_base(failure.file, &failure.message);
                }
                let supply = move || it.supply(failure.file, &failure.message, &built.all).map(|()| it);
                match work.within(supply)? {
                    Ok(it) => included = Some(it),
                    Err(Problem::Nonsense) => {
                        *work.process = None;
                        return Err(Trouble::NoAnswer);
                    }
                    // The user is asked about all of them at once, without lines.
                    Err(problem @ Problem::Needs(_)) => return Err(Trouble::Include(problem)),
                    Err(problem) => return Err(at(Trouble::Include(problem))),
                }
            }
            (Fault::Asked, None) => {
                return Err(Trouble::Failed(Failure { fault: Fault::Missing, code: String::new(), ..failure }));
            }
            (Fault::Circle, Some(_)) if language == Language::Structurizr => {
                return Err(at(Trouble::Include(Problem::Circle(failure.message))));
            }
            (Fault::Circle, Some(it)) => return Err(Trouble::Include(Problem::Circle(it.name(failure.file)))),
            _ if failure.file > 0 => return Err(at(Trouble::Failed(failure))),
            _ => return Err(Trouble::Failed(failure)),
        }
    }
}

fn raster(shared: &Arc<Shared>, process: &mut Option<Process>, part: Part, lockdown: bool) -> Result<Pixels, Trouble> {
    let pixels = part.pixels().ok_or(Trouble::NoAnswer)?;
    let request = Request::Raster(part).bytes();
    let mut work = Asking { shared, process, lockdown, deadline: Instant::now() + shared.longest, collected: None };
    work.ask(&request, |talk| read_raster(talk, pixels))?.map_err(Trouble::Failed)
}

/// The answer has to be of exactly the size that was asked for.
fn read_raster(mut from: &mut dyn Read, size: (u32, u32)) -> Result<Result<Pixels, Failure>, Error> {
    let mut head = [0; Raster::HEADER];
    from.read_exact(&mut head[..4])?;
    if &head[..4] == FAILED {
        return read_failure(&mut from).map(Err);
    }
    from.read_exact(&mut head[4..])?;
    let raster = Raster::about(&head, size).filter(|r| (r.width, r.height) == size);
    let raster = raster.ok_or(ErrorKind::InvalidData)?;
    let mut data = Bytes::with_room(raster.length()).ok_or(ErrorKind::OutOfMemory)?;
    data.fill(&mut from.take(raster.length() as u64))?;
    if data.len() != raster.length() {
        return Err(ErrorKind::UnexpectedEof.into());
    }
    Ok(Ok(Pixels { raster, data }))
}

/// What one job of a thread asks of a process.
struct Asking<'a> {
    shared: &'a Arc<Shared>,
    process: &'a mut Option<Process>,
    lockdown: bool,
    deadline: Instant,
    collected: Option<Arc<Paths>>,
}

impl Asking<'_> {
    /// A part of the time that is left, for the program: its start counts too.
    fn until(&self, part: f64) -> f64 {
        let left = self.deadline.saturating_duration_since(Instant::now());
        let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
        (now + left.mul_f64(part)).as_secs_f64() * 1000.0
    }

    /// What the text includes, by the engine. A process that has seen anything else, such as a file, is not asked: it
    /// may put that into an address.
    fn collect(&mut self, text: &Arc<str>) -> Result<Arc<Paths>, Trouble> {
        if let Some(paths) = &self.collected {
            return Ok(paths.clone());
        }
        let shared = self.shared;
        let known = shared.collected.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((_, paths)) = known.iter().find(|k| k.0 == *text) {
            return Ok(paths.clone());
        }
        drop(known);
        *self.process = None;
        let request = Request::Collect { text: text.to_string(), until: self.until(TO_COLLECT) };
        let paths = Arc::new(self.ask(&request.bytes(), |talk| read_paths(talk))?);
        self.collected = Some(paths.clone());
        // Next time there may be enough time for all.
        if paths.most < ALL {
            return Ok(paths);
        }
        let mut known = shared.collected.lock().unwrap_or_else(|e| e.into_inner());
        known.push_back((text.clone(), paths.clone()));
        if known.len() > COLLECTED {
            known.pop_front();
        }
        Ok(paths)
    }

    /// Does each theme name these icons, by a process that has seen no other text?
    fn are_named(&mut self, found: &Found, wanted: &[(u32, Arc<str>)]) -> Result<bool, Trouble> {
        let mut themes: Vec<u32> = wanted.iter().map(|w| w.0).collect();
        themes.sort_unstable();
        themes.dedup();
        for theme in themes {
            let Some(text) = found.theme_text(theme) else { return Ok(false) };
            let names = self.names(&text)?;
            if !wanted.iter().filter(|w| w.0 == theme).all(|w| names.contains(&w.1)) {
                return Ok(false);
            }
        }
        Ok(true)
    }

    /// All icons that a theme names.
    fn names(&mut self, theme: &Arc<str>) -> Result<Arc<Names>, Trouble> {
        let shared = self.shared;
        let known = || shared.named.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((_, names)) = known().iter().find(|k| k.0 == *theme) {
            return Ok(names.clone());
        }
        // The one that has drawn knows the diagram, and the one before knows another theme.
        *self.process = None;
        let request = Request::Icons { theme: theme.clone() };
        let names = self.ask(&request.bytes(), |talk| read_names(talk))?;
        let names: Arc<HashSet<_>> = Arc::new(names.into_iter().collect());
        let mut known = known();
        known.push_back((theme.clone(), names.clone()));
        if known.len() > COLLECTED {
            known.pop_front();
        }
        Ok(names)
    }

    /// `false`: there are no new icons.
    fn decode(&self, found: &mut Found) -> bool {
        let program = self.shared.program.with_file_name(raster::PROGRAM);
        let left = self.deadline.saturating_duration_since(Instant::now());
        let deadline = Instant::now() + left.mul_f64(TO_DECODE);
        let stopped = || self.shared.state().stopped;
        found.decode(|all| styling::decode(&program, &self.shared.decoded, all, deadline, stopped))
    }

    /// The disk may be slow, or not there any more: then the thread that waits for it is left alone.
    fn within<T: Send + 'static>(&self, read: impl FnOnce() -> T + Send + 'static) -> Result<T, Trouble> {
        let (tx, rx) = sync_channel(1);
        let work = move || _ = tx.send(read());
        std::thread::Builder::new()
            .name("znotes-md-include".into())
            .spawn(work)
            .map_err(|e| Trouble::NoProcess(e.to_string()))?;
        rx.recv_timeout(self.deadline.saturating_duration_since(Instant::now())).map_err(|_| Trouble::TooLong)
    }

    fn ask<T>(&mut self, request: &[u8], read: impl Fn(&mut Talk) -> Result<T, Error>) -> Result<T, Trouble> {
        if self.process.as_mut().is_some_and(|p| p.silence().is_err()) {
            *self.process = None;
        }
        let mut crashed = false;
        loop {
            // One that has worked before may have ended since, and that says nothing about this text.
            let used = self.process.is_some();
            let program = &self.shared.program;
            let it = match &mut *self.process {
                Some(p) => p,
                None => self.process.insert(
                    Process::start(program, self.shared.language, self.lockdown)
                        .map_err(|e| Trouble::NoProcess(format!("{}: {e}", program.display())))?,
                ),
            };
            let answer = it.ask(request, self.deadline, self.shared, &read);
            if it.child.memory() > MOST_MEMORY {
                *self.process = None;
            }
            let error = match answer {
                Ok(answer) => return Ok(answer),
                Err(e) => e.kind(),
            };
            let ended = matches!(error, ErrorKind::BrokenPipe | ErrorKind::UnexpectedEof);
            // JavaScriptCore of macOS crashes once in a long while when its threads take memory at the same time
            // (https://bugs.webkit.org/show_bug.cgi?id=311776). A second crash is about the text.
            let by_chance =
                ended && !used && !crashed && self.process.as_mut().is_some_and(|p| p.child.crashed(TO_END));
            crashed |= by_chance;
            *self.process = None;
            match error {
                ErrorKind::TimedOut => return Err(Trouble::TooLong),
                _ if by_chance || ended && used => {}
                _ => return Err(Trouble::NoAnswer),
            }
        }
    }
}

// ---- The process ---------------------------------------------------------------------------------------------

/// `pollfd` of macOS.
#[repr(C)]
struct Poll {
    fd: RawFd,
    events: c_short,
    revents: c_short,
}

const POLLIN: c_short = 1;
const POLLOUT: c_short = 4;

extern "C" {
    fn poll(fds: *mut Poll, count: u32, ms: c_int) -> c_int;
}

struct Process {
    /// Stops the program when it is dropped.
    child: spawn::Child,
    to: File,
    from: File,
}

impl Process {
    /// The process gets three open files, two or three variables, and nothing else from znotes.
    fn start(program: &Path, language: Language, lockdown: bool) -> Result<Process, Error> {
        let language = CString::new(language.name())?;
        // JavaScriptCore with less memory: a diagram is drawn in milliseconds anyway.
        let mut environment = vec![c"JSC_forceMiniVMMode=1", c"JSC_useFTLJIT=0"];
        environment.extend(lockdown.then_some(c"JSC_useJIT=0"));
        let (child, to, from) = spawn::start(program, &[&language], &environment)?;
        Ok(Process { child, to, from })
    }

    fn ask<T>(
        &mut self,
        request: &[u8],
        deadline: Instant,
        shared: &Arc<Shared>,
        read: impl Fn(&mut Talk) -> Result<T, Error>,
    ) -> Result<T, Error> {
        let mut talk = Talk { process: self, deadline, patience: Some(Instant::now() + PATIENCE), shared };
        talk.write_all(request)?;
        let answer = read(&mut talk)?;
        self.silence()?;
        Ok(answer)
    }

    /// Nothing comes that was not asked for.
    fn silence(&mut self) -> Result<(), Error> {
        match self.from.read(&mut [0]) {
            Err(e) if e.kind() == ErrorKind::WouldBlock => Ok(()),
            Err(e) => Err(e),
            Ok(0) => Err(ErrorKind::UnexpectedEof.into()),
            Ok(_) => Err(ErrorKind::InvalidData.into()),
        }
    }
}

/// The pipes of a process, for the time of one request.
struct Talk<'a> {
    process: &'a mut Process,
    deadline: Instant,
    /// When another process has to be started for those who wait.
    patience: Option<Instant>,
    shared: &'a Arc<Shared>,
}

impl Talk<'_> {
    fn wait(&mut self, fd: RawFd, events: c_short) -> Result<(), Error> {
        let now = Instant::now();
        if now >= self.deadline {
            return Err(ErrorKind::TimedOut.into());
        }
        let mut state = self.shared.state();
        if state.stopped {
            return Err(ErrorKind::ConnectionAborted.into());
        }
        if self.patience.is_some_and(|p| now >= p) && !state.jobs.is_empty() {
            self.patience = None;
            if state.free == 0 && state.threads < PROCESSES {
                start(self.shared, &mut state);
            }
        }
        drop(state);
        let wait = LOOK.min(self.deadline - now).as_millis() as c_int + 1;
        // SAFETY: one structure, as said.
        unsafe { poll(&mut Poll { fd, events, revents: 0 }, 1, wait) };
        Ok(())
    }
}

impl Read for Talk<'_> {
    fn read(&mut self, to: &mut [u8]) -> Result<usize, Error> {
        loop {
            match self.process.from.read(to) {
                Err(e) if e.kind() == ErrorKind::WouldBlock => self.wait(self.process.from.as_raw_fd(), POLLIN)?,
                other => return other,
            }
        }
    }
}

impl Write for Talk<'_> {
    fn write(&mut self, bytes: &[u8]) -> Result<usize, Error> {
        loop {
            match self.process.to.write(bytes) {
                Err(e) if e.kind() == ErrorKind::WouldBlock => self.wait(self.process.to.as_raw_fd(), POLLOUT)?,
                other => return other,
            }
        }
    }

    fn flush(&mut self) -> Result<(), Error> {
        Ok(())
    }
}
