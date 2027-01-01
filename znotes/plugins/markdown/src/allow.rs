//! What diagrams of a tab include from other places: the user allows it, for this tab and until it is closed.

use crate::address::Address;
use crate::app::{folder_of, later, App};
use crate::diagram::{Answer, Place};
use crate::diagram_load::Trouble;
use crate::diagram_wire::Language;
use crate::image_load::Loaded;
use crate::includes::{self, Access, Needs, Page, Problem};
use crate::{include_scan, structurizr_scan};
use std::collections::{BTreeSet, HashMap};
use std::path::PathBuf;
use std::sync::Arc;

/// What the user can allow where this answer stands: a picture may be there already, without its theme or icons.
pub fn needs_of(answer: &Answer) -> Option<&Needs> {
    let needs = match answer {
        Err(Trouble::Include(Problem::Needs(needs))) => needs,
        Err(_) => return None,
        Ok((_, drawing)) => &drawing.lacks.needs,
    };
    (!needs.is_empty()).then_some(needs)
}

/// What a holder has been told may be allowed, and the requests that have been answered with exactly this list.
struct Offered {
    turns: BTreeSet<u32>,
    /// The newest request whose answer had something to allow.
    last: u32,
    needs: Needs,
}

/// The answer to request `turn` of a holder says that these can be allowed. Answers may come late.
fn note(offered: &mut HashMap<u32, Offered>, holder: u32, turn: u32, needs: Option<&Needs>) {
    if let Some(was) = offered.get_mut(&holder) {
        if needs == Some(&was.needs) {
            was.turns.insert(turn);
            was.last = was.last.max(turn);
            return;
        }
        if was.last > turn {
            return;
        }
    }
    match needs {
        Some(needs) => _ = offered.insert(holder, Offered { turns: [turn].into(), last: turn, needs: needs.clone() }),
        None => _ = offered.remove(&holder),
    }
}

/// What the button stood for that the page showed with the answer `turn`, if it is still what can be allowed. The page
/// may not have the last answer yet: the same list asked for again is the same question.
fn seen(offered: &HashMap<u32, Offered>, holder: u32, turn: u32) -> Option<&Needs> {
    offered.get(&holder).filter(|o| o.turns.contains(&turn)).map(|o| &o.needs)
}

#[derive(Default)]
pub struct Includes {
    access: Arc<Access>,
    /// By the number of a holder.
    offered: HashMap<u32, Offered>,
    /// On their way from the web, by the number of the task. The second: is it an icon?
    loading: HashMap<u64, (Address, bool)>,
}

impl Includes {
    /// The page is gone, and all its buttons.
    pub fn close_page(&mut self) {
        self.offered.clear();
    }
}

impl App {
    /// For a diagram with this text. `None`: it includes nothing.
    pub fn access(&mut self, key: u64, language: Language, text: &str) -> Option<Arc<Access>> {
        let includes = match language {
            Language::Mermaid => false,
            Language::PlantUml => include_scan::includes(text),
            Language::Structurizr => structurizr_scan::includes(text),
        };
        let tab = self.tabs.get(&key).filter(|_| includes)?;
        let folder = folder_of(tab.doc);
        if tab.includes.access.epoch == 0 || tab.includes.access.folder != folder {
            self.change_access(key, |a| a.folder = folder);
        }
        self.tabs.get(&key).map(|t| t.includes.access.clone())
    }

    /// Everything with files in it is drawn anew after this.
    fn change_access(&mut self, key: u64, change: impl FnOnce(&mut Access)) {
        let epoch = self.id();
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        let access = Arc::make_mut(&mut tab.includes.access);
        change(access);
        (access.tab, access.epoch) = (key, epoch);
        self.diagrams.forget_includes(key);
    }

    /// The user wants to try again: files are read anew, and what has not come is asked for once more.
    pub fn refresh_includes(&mut self, key: u64) {
        if self.tabs.get(&key).is_some_and(|t| t.includes.access.epoch > 0) {
            let is_there = |p: &mut Page| matches!(p, Page::Text(_) | Page::Icon(_) | Page::Moved(_));
            self.change_access(key, |a| {
                a.pages.retain(|_, p| is_there(p));
                a.icons.retain(|_, p| is_there(p));
            });
        }
    }

    /// What the page shows in this place from now on.
    pub fn offer(&mut self, place: Place, answer: &Answer) {
        let Some(tab) = self.tabs.get_mut(&place.tab).filter(|t| t.generation == place.generation) else { return };
        note(&mut tab.includes.offered, place.holder, place.turn, needs_of(answer));
    }

    /// A button under a diagram: `<holder> <turn> files|web|icons`. It is about what stood there, and nothing else.
    pub fn allow(&mut self, key: u64, message: &str) -> Option<()> {
        let mut words = message.split(' ');
        let holder: u32 = words.next()?.parse().ok()?;
        let turn: u32 = words.next()?.parse().ok()?;
        let tab = self.tabs.get_mut(&key)?;
        let needs = seen(&tab.includes.offered, holder, turn)?.clone();
        self.grant(key, needs, words.next()?);
        Some(())
    }

    /// The user allows it: `files`, `web`, or `icons` that a theme names.
    pub fn grant(&mut self, key: u64, needs: Needs, what: &str) {
        match what {
            "files" => {
                self.change_access(key, |a| {
                    a.files.extend(needs.files);
                    a.folders.extend(needs.folders);
                });
                self.draw_again(key);
            }
            "web" => {
                needs.addresses.into_iter().for_each(|a| self.load_include(key, a, false));
                needs.icons.into_iter().for_each(|a| self.load_include(key, a, true));
            }
            "icons" => needs.of_themes.into_iter().for_each(|a| self.load_include(key, a, true)),
            _ => {}
        }
    }

    fn load_include(&mut self, key: u64, address: Address, is_icon: bool) {
        let task = self.id();
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        let Access { pages, icons, .. } = &*tab.includes.access;
        let is_there = if is_icon { icons } else { pages }.contains_key(&address);
        let url = address.to_string();
        let one = (address, is_icon);
        if is_there || tab.includes.loading.values().any(|l| *l == one) {
            return;
        }
        tab.includes.loading.insert(task, one);
        if self.testing {
            // Tests never reach the network.
            let loaded = self.web.get(&url).map_or(Loaded::Nothing, |answer| answer());
            self.requests.push(url);
            later(self.host, move |a| a.include_came(key, task, loaded));
        } else {
            self.texts.load(key, task, &url);
        }
    }

    pub fn include_downloaded(&mut self, task: u64, loaded: Loaded) {
        if let Some(key) = self.texts.finished(task) {
            self.include_came(key, task, loaded);
        }
    }

    fn include_came(&mut self, key: u64, task: u64, loaded: Loaded) {
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        let Some((address, is_icon)) = tab.includes.loading.remove(&task) else { return };
        let last = tab.includes.loading.is_empty();
        let page = match loaded {
            Loaded::Data(data) if is_icon => Page::Icon(data[..].into()),
            Loaded::Empty if is_icon => Page::Failed,
            Loaded::Data(data) => includes::text(&data).map_or(Page::TooLarge, Page::Text),
            Loaded::Empty => Page::Text("".into()),
            Loaded::TooLarge => Page::TooLarge,
            Loaded::Moved(to) => Address::built(&to).map_or(Page::Failed, Page::Moved),
            Loaded::Nothing => Page::Failed,
        };
        self.change_access(key, |a| _ = if is_icon { &mut a.icons } else { &mut a.pages }.insert(address, page));
        // Together: a diagram that needs several files is drawn once.
        if last {
            self.draw_again(key);
        }
    }

    /// As `access`, for the text of a picture: its relative paths start in the folder of its file.
    pub fn access_from(
        &mut self,
        key: u64,
        language: Language,
        text: &str,
        base: Option<PathBuf>,
    ) -> Option<Arc<Access>> {
        let access = self.access(key, language, text)?;
        match base {
            Some(base) if access.folder.as_ref() != Some(&base) => {
                let mut access = (*access).clone();
                access.base = Some(base);
                Some(Arc::new(access))
            }
            _ => Some(access),
        }
    }

    /// What the tab may read now.
    pub fn access_now(&mut self, key: u64) -> Arc<Access> {
        let Some(tab) = self.tabs.get(&key) else { return Arc::default() };
        let folder = folder_of(tab.doc);
        if tab.includes.access.epoch == 0 || tab.includes.access.folder != folder {
            self.change_access(key, |a| a.folder = folder);
        }
        self.tabs.get(&key).map(|t| t.includes.access.clone()).unwrap_or_default()
    }

    fn draw_again(&mut self, key: u64) {
        if let Some(v) = self.tabs.get(&key).filter(|t| t.loaded).and_then(|t| t.view.as_ref()) {
            v.call(0, "zn.again()");
        }
        self.retry_pictures(key);
        self.next_diagrams();
    }

    /// The tab is closed.
    pub fn forget_includes(&mut self, key: u64) {
        if let Some(tab) = self.tabs.get(&key) {
            tab.includes.loading.keys().for_each(|task| self.texts.forget(*task));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn files(name: &str) -> Needs {
        Needs { files: [name.into()].into(), ..Needs::default() }
    }

    #[test]
    fn the_same_list_asked_again_is_the_same_question() {
        let (mut offered, a) = (HashMap::new(), files("a"));
        note(&mut offered, 1, 2, Some(&a));
        note(&mut offered, 1, 4, Some(&a));
        assert_eq!(seen(&offered, 1, 2), Some(&a));
        assert_eq!(seen(&offered, 1, 4), Some(&a));
        // Nothing has been shown with these.
        assert_eq!(seen(&offered, 1, 3), None);
        assert_eq!(seen(&offered, 1, 5), None);
        assert_eq!(seen(&offered, 2, 2), None);
    }

    // The page may show a late answer: its number must not stand for the list of the newer one.
    #[test]
    fn a_late_answer_with_another_list_is_not_the_same_question() {
        let (mut offered, a, b) = (HashMap::new(), files("a"), files("b"));
        note(&mut offered, 1, 1, Some(&a));
        note(&mut offered, 1, 3, Some(&a));
        note(&mut offered, 1, 2, Some(&b));
        assert_eq!(seen(&offered, 1, 2), None);
        assert_eq!(seen(&offered, 1, 1), Some(&a));
        assert_eq!(seen(&offered, 1, 3), Some(&a));
    }

    #[test]
    fn a_late_answer_with_the_same_list_counts() {
        let (mut offered, a) = (HashMap::new(), files("a"));
        note(&mut offered, 1, 3, Some(&a));
        note(&mut offered, 1, 2, Some(&a));
        assert_eq!(seen(&offered, 1, 2), Some(&a));
        assert_eq!(seen(&offered, 1, 3), Some(&a));
    }

    #[test]
    fn a_button_of_another_list_means_nothing() {
        let (mut offered, a, b) = (HashMap::new(), files("a"), files("b"));
        note(&mut offered, 1, 1, Some(&a));
        note(&mut offered, 1, 2, Some(&b));
        assert_eq!(seen(&offered, 1, 1), None);
        // The first list again: a button of before the second one stays dead.
        note(&mut offered, 1, 3, Some(&a));
        assert_eq!(seen(&offered, 1, 1), None);
        // An older answer that comes late changes nothing.
        note(&mut offered, 1, 2, Some(&b));
        assert_eq!(seen(&offered, 1, 3), Some(&a));
        // Nothing to allow, and then the same again.
        note(&mut offered, 1, 4, None);
        assert_eq!(seen(&offered, 1, 3), None);
        note(&mut offered, 1, 5, Some(&a));
        assert_eq!(seen(&offered, 1, 3), None);
    }
}
