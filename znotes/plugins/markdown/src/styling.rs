//! Themes and icons of Structurizr: what may be read, what has to be asked for, and what the program that draws gets.
//!
//! Without them a picture is drawn all the same, so nothing here is an error: what is not there is in `Lacks`.
//!
//! Whoever chooses an address may put into it what they know. So a theme or an icon of a text is offered only if that one
//! text names it (structurizr_scan.rs), and the names of icons in a theme are read by a process that has seen nothing but
//! this theme (diagram_load.rs). The process that draws only says which of those names it needs.
//!
//! Nothing here runs on the main thread.

use crate::address::{has_scheme, Address};
use crate::diagram_wire::{
    By, Icon, IconLink, Link, Styling, ICON_SIDE, LARGEST_FILE, LARGEST_FILES, MOST_FILES, MOST_ICONS, MOST_LINKS,
    MOST_THEMES,
};
use crate::image_ask;
use crate::includes::{allowed, bytes, icon_page, page, whole, Access, Base, Included, Lacks, Needs, Problem, Target};
use crate::raster::Raster;
use crate::structurizr_scan::{is_data, looks};
use std::collections::{HashMap, VecDeque};
use std::hash::{BuildHasher, RandomState};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc::{channel, RecvTimeoutError};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// The one of Structurizr itself: https://docs.structurizr.com/dsl/language#theme.
const DEFAULT: &str = "https://static.structurizr.com/themes/default/theme.json";
/// So many problems are named under a picture.
const MOST_PROBLEMS: usize = 10;
/// Of a name in a message, in characters: one may have the whole icon in it.
const LONGEST_NAME: usize = 200;
/// Processes that decode icons of one picture at once.
const DECODERS: usize = 4;
/// Icons that are remembered.
const REMEMBERED: usize = 256;

struct Theme {
    text: Arc<str>,
    /// Where its icons are.
    base: Base,
    /// Whichever name it has been called by.
    origin: String,
}

/// An icon that is there, and is not decoded yet.
type Raw = (By, Arc<str>, Arc<[u8]>);

#[derive(Default)]
pub struct Found {
    themes: Vec<Theme>,
    named: Vec<Link>,
    icons: Vec<Icon>,
    shown: Vec<IconLink>,
    raw: Vec<Raw>,
    pub lacks: Lacks,
}

impl Found {
    /// All that the texts of a diagram name.
    pub fn find(text: &str, included: &Included) -> Found {
        let mut it = Found::default();
        let mut number = 0;
        let mut next: Option<Arc<str>> = Some(text.into());
        let mut size = 0;
        while let Some(text) = next {
            let looks = looks(&text);
            for name in looks.themes {
                if it.named.len() >= MOST_LINKS {
                    it.problem(Problem::TooMuch(name));
                    break;
                }
                let to = it.theme(included, number, &name).unwrap_or_else(|problem| {
                    it.problem(problem);
                    0
                });
                it.named.push(Link { from: number, path: name, to });
            }
            for name in looks.icons {
                if it.shown.len() >= MOST_LINKS - MOST_ICONS {
                    it.problem(Problem::TooMuch(short(&name)));
                    break;
                }
                let address = |a| Needs { icons: [a].into(), ..Needs::default() };
                let target = || included.target(number, &name);
                it.icon(included.access(), By::Text(number), name.as_str().into(), target, address, &mut size);
            }
            number += 1;
            next = included.text(number);
        }
        // As with files: more could not be drawn anyway.
        let needs = &mut it.lacks.needs;
        for all in [&mut needs.addresses, &mut needs.icons] {
            if all.len() > MOST_FILES {
                let last = std::mem::take(all).pop_last().map(|a| a.to_string()).unwrap_or_default();
                it.lacks.problems.push(Problem::TooMuch(last));
            }
        }
        it
    }

    fn problem(&mut self, problem: Problem) {
        let Lacks { needs, problems } = &mut self.lacks;
        match problem {
            Problem::Needs(more) => needs.add(*more),
            problem if problems.len() < MOST_PROBLEMS && !problems.contains(&problem) => problems.push(problem),
            _ => {}
        }
    }

    fn theme(&mut self, included: &Included, from: u32, name: &str) -> Result<u32, Problem> {
        let path = if name.eq_ignore_ascii_case("default") { DEFAULT } else { name };
        let (text, base, origin) = match included.target(from, path)? {
            Target::Web(address) => {
                let (address, text) = page(included.access(), address)?;
                let origin = address.to_string();
                (text, Base::Web(address), origin)
            }
            Target::File(path) => {
                let (file, real) = allowed(included.access(), &path, name)?;
                let folder = path.parent().unwrap_or(Path::new("/")).to_path_buf();
                (whole(file, name)?, Base::Folder(folder), real.to_string_lossy().into_owned())
            }
            Target::Own => return Err(Problem::Nonsense),
        };
        if let Some(known) = self.themes.iter().position(|t| t.origin == origin) {
            return Ok(known as u32 + 1);
        }
        let size: usize = self.themes.iter().map(|t| t.text.len()).sum();
        if self.themes.len() >= MOST_THEMES || size + text.len() > LARGEST_FILES {
            return Err(Problem::TooMuch(name.into()));
        }
        self.themes.push(Theme { text, base, origin });
        Ok(self.themes.len() as u32)
    }

    /// Its bytes, or why they are not there. `address`: what to ask for if it is one of the web.
    fn icon(
        &mut self,
        access: &Access,
        by: By,
        name: Arc<str>,
        target: impl FnOnce() -> Result<Target, Problem>,
        address: impl FnOnce(Address) -> Needs,
        size: &mut usize,
    ) {
        let read = || {
            if is_data(&name) {
                return data(&name).ok_or_else(|| Problem::BadIcon(short(&name)));
            }
            match target()? {
                Target::Web(a) => icon_page(access, a).map_err(|e| match e {
                    Ok(a) => Problem::Needs(Box::new(address(a))),
                    Err(problem) => problem,
                }),
                Target::File(path) => {
                    let data = bytes(allowed(access, &path, &name)?.0, &name)?;
                    if data.len() > LARGEST_FILE {
                        return Err(Problem::TooLarge(short(&name)));
                    }
                    Ok(data.into())
                }
                Target::Own => Err(Problem::Nonsense),
            }
        };
        let is_ours = |b: By| matches!((b, by), (By::Text(_), By::Text(_)) | (By::Theme(_), By::Theme(_)));
        match read() {
            // Those of the texts and those of the themes apart: the themes must not notice how many others there are.
            Ok(data)
                if self.raw.iter().filter(|r| is_ours(r.0)).count() < MOST_ICONS
                    && *size + data.len() <= LARGEST_FILES =>
            {
                *size += data.len();
                self.raw.push((by, name, data));
            }
            Ok(_) => {
                self.problem(Problem::TooMuch(short(&name)));
                self.shown.push(IconLink { by, name, to: 0 });
            }
            Err(problem) => {
                self.problem(problem);
                self.shown.push(IconLink { by, name, to: 0 });
            }
        }
    }

    pub fn theme_text(&self, theme: u32) -> Option<Arc<str>> {
        self.themes.get((theme as usize).checked_sub(1)?).map(|t| t.text.clone())
    }

    /// Icons of themes that the picture has. Each of these names must be known to be one of its theme.
    pub fn want(&mut self, access: &Access, wanted: &[(u32, Arc<str>)]) {
        let mut size = 0;
        for (theme, name) in wanted {
            let Some(base) = self.themes.get((*theme as usize).wrapping_sub(1)).map(|t| t.base.clone()) else {
                continue;
            };
            let address = |a| Needs { of_themes: [a].into(), ..Needs::default() };
            self.icon(access, By::Theme(*theme), name.clone(), || of_theme(&base, name), address, &mut size);
        }
    }

    /// Icons that wait for it are decoded, each by a process of its own. `false`: there are none.
    pub fn decode(&mut self, decode: impl FnOnce(&[Arc<[u8]>]) -> Vec<Option<Icon>>) -> bool {
        let raw = std::mem::take(&mut self.raw);
        let data: Vec<_> = raw.iter().map(|r| r.2.clone()).collect();
        let mut icons = if data.is_empty() { Vec::new() } else { decode(&data) }.into_iter();
        let before = self.icons.len();
        for (by, name, _) in raw {
            let to = match icons.next().flatten() {
                Some(icon) => {
                    self.icons.push(icon);
                    self.icons.len() as u32
                }
                None => {
                    self.problem(Problem::BadIcon(short(&name)));
                    0
                }
            };
            self.shown.push(IconLink { by, name, to });
        }
        self.icons.len() > before
    }

    pub fn styling(&self) -> Styling {
        Styling {
            themes: self.themes.iter().map(|t| t.text.clone()).collect(),
            named: self.named.clone(),
            icons: self.icons.clone(),
            shown: self.shown.clone(),
        }
    }
}

/// What the name of an icon in a theme means. An address there has neither a query nor a port, so nothing can be put
/// into it but the path that the user is shown.
fn of_theme(base: &Base, name: &str) -> Result<Target, Problem> {
    let bad = || Problem::BadAddress(short(name));
    if has_scheme(name) {
        return Address::built(name).map(Target::Web).ok_or_else(bad);
    }
    match base {
        Base::Nowhere => Err(Problem::NotSaved),
        Base::Folder(folder) => Ok(Target::File(folder.join(name))),
        // A theme from the web gets nothing from the disk.
        Base::Web(_) if name.starts_with(['/', '~', '\\']) => Err(Problem::DiskFromWeb(short(name))),
        Base::Web(_) if name.split('/').next().is_some_and(|first| first.contains(':')) => Err(bad()),
        Base::Web(theme) => theme.join(name).and_then(|a| Address::built(a.as_str())).map(Target::Web).ok_or_else(bad),
    }
}

fn short(name: &str) -> String {
    let mut out: String = name.chars().take(LONGEST_NAME).collect();
    if out.len() < name.len() {
        out.push('…');
    }
    out
}

/// The bytes in `data:image/…;base64,…`.
fn data(address: &str) -> Option<Arc<[u8]>> {
    let (kind, text) = address.split_once(',')?;
    if !kind.to_ascii_lowercase().ends_with(";base64") || text.len() / 4 * 3 > LARGEST_FILE {
        return None;
    }
    let mut out = Vec::with_capacity(text.len() / 4 * 3);
    let (mut bits, mut count) = (0u32, 0);
    for c in text.trim_end_matches('=').bytes() {
        let digit = match c {
            b'A'..=b'Z' => c - b'A',
            b'a'..=b'z' => c - b'a' + 26,
            b'0'..=b'9' => c - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            _ => return None,
        };
        bits = bits << 6 | u32::from(digit);
        count += 6;
        if count >= 8 {
            count -= 8;
            out.push((bits >> count) as u8);
        }
    }
    (!out.is_empty()).then(|| out.into())
}

// ---- Decoding ------------------------------------------------------------------------------------------------

/// Icons that have been decoded, and files that are none, by their length and hash. Nobody outside knows the hash.
#[derive(Default)]
pub struct Decoded {
    state: RandomState,
    known: HashMap<(usize, u64), Option<Icon>>,
    order: VecDeque<(usize, u64)>,
}

impl Decoded {
    fn key(&self, data: &[u8]) -> (usize, u64) {
        (data.len(), self.state.hash_one(data))
    }

    fn put(&mut self, data: &[u8], icon: Option<Icon>) {
        let key = self.key(data);
        if self.known.insert(key, icon).is_none() {
            self.order.push_back(key);
            if self.order.len() > REMEMBERED {
                self.order.pop_front().map(|old| self.known.remove(&old));
            }
        }
    }
}

/// `None`: it is no picture, or there was no time for it. `program`: the one that decodes images.
pub fn decode(
    program: &Path,
    decoded: &Mutex<Decoded>,
    all: &[Arc<[u8]>],
    deadline: Instant,
    stopped: impl Fn() -> bool,
) -> Vec<Option<Icon>> {
    let lock = || decoded.lock().unwrap_or_else(|e| e.into_inner());
    let mut out: Vec<Option<Icon>> = vec![None; all.len()];
    let mut left = Vec::new();
    {
        let known = lock();
        for (i, data) in all.iter().enumerate() {
            match known.known.get(&known.key(data)) {
                Some(icon) => out[i] = icon.clone(),
                None => left.push(i),
            }
        }
    }
    let (next, stop) = (AtomicUsize::new(0), AtomicBool::new(false));
    let (tx, rx) = channel();
    std::thread::scope(|scope| {
        for _ in 0..DECODERS.min(left.len()) {
            let (tx, next, stop, left) = (tx.clone(), &next, &stop, &left);
            let work = move || {
                while let Some(i) = left.get(next.fetch_add(1, Ordering::Relaxed)) {
                    let icon = icon(program, &all[*i], stop);
                    if stop.load(Ordering::Relaxed) || tx.send((*i, icon)).is_err() {
                        return;
                    }
                }
            };
            // Without a thread there is no icon.
            let _ = std::thread::Builder::new().name("znotes-md-icon".into()).spawn_scoped(scope, work);
        }
        drop(tx);
        loop {
            match rx.recv_timeout(Duration::from_millis(50)) {
                Ok((i, Ok(icon))) => {
                    lock().put(&all[i], icon.clone());
                    out[i] = icon;
                }
                // The process did not start: the next time it may.
                Ok((_, Err(()))) => {}
                Err(RecvTimeoutError::Disconnected) => break,
                Err(RecvTimeoutError::Timeout) => {}
            }
            if Instant::now() >= deadline || stopped() {
                stop.store(true, Ordering::Relaxed);
            }
        }
    });
    out
}

fn icon(program: &Path, data: &[u8], stop: &AtomicBool) -> Result<Option<Icon>, ()> {
    match image_ask::ask(program, data, (ICON_SIDE, ICON_SIDE), stop) {
        Ok((raster, answer)) => {
            let pixels = answer[Raster::HEADER..].into();
            // Colors of Display P3 are taken for those of sRGB: on an icon that is hardly seen.
            Ok(Some(Icon { width: raster.width, height: raster.height, pixels }))
        }
        Err(image_ask::Trouble::NoPicture) => Ok(None),
        Err(image_ask::Trouble::NoProcess(_)) => Err(()),
    }
}
