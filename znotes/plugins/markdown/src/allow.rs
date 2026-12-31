//! What diagrams of a tab include from other places: the user allows it, for this tab and until it is closed.

use crate::address::Address;
use crate::app::{folder_of, later, App};
use crate::diagram::{Answer, Place};
use crate::diagram_load::Trouble;
use crate::diagram_wire::Language;
use crate::image_load::Loaded;
use crate::includes::{self, Access, Needs, Page, Problem};
use crate::{include_scan, structurizr_scan};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;

#[derive(Default)]
pub struct Includes {
    access: Arc<Access>,
    /// By the number of a holder: which of its requests has been answered so, and what the user has seen there.
    offered: HashMap<u32, (u32, Needs)>,
    /// On their way from the web, by the number of the task.
    loading: HashMap<u64, Address>,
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
            self.change_access(key, |a| a.pages.retain(|_, p| matches!(p, Page::Text(_) | Page::Moved(_))));
        }
    }

    /// What the page shows in this place from now on.
    pub fn offer(&mut self, place: Place, answer: &Answer) {
        let Some(tab) = self.tabs.get_mut(&place.tab).filter(|t| t.generation == place.generation) else { return };
        let offered = &mut tab.includes.offered;
        if offered.get(&place.holder).is_some_and(|o| o.0 > place.turn) {
            return;
        }
        match answer {
            Err(Trouble::Include(Problem::Needs(needs))) => {
                offered.insert(place.holder, (place.turn, needs.clone()));
            }
            _ => _ = offered.remove(&place.holder),
        }
    }

    /// A button under a diagram: `<holder> <turn> files|web`. It is about what stood there, and nothing else.
    pub fn allow(&mut self, key: u64, message: &str) -> Option<()> {
        let mut words = message.split(' ');
        let holder: u32 = words.next()?.parse().ok()?;
        let turn: u32 = words.next()?.parse().ok()?;
        let tab = self.tabs.get_mut(&key)?;
        let needs = tab.includes.offered.get(&holder).filter(|o| o.0 == turn).map(|o| o.1.clone())?;
        self.grant(key, needs, words.next()?);
        Some(())
    }

    /// The user allows it: `files` or `web`.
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
                for address in needs.addresses {
                    self.load_include(key, address);
                }
            }
            _ => {}
        }
    }

    fn load_include(&mut self, key: u64, address: Address) {
        let task = self.id();
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        if tab.includes.loading.values().any(|a| *a == address) || tab.includes.access.pages.contains_key(&address) {
            return;
        }
        let url = address.to_string();
        tab.includes.loading.insert(task, address);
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
        let Some(address) = tab.includes.loading.remove(&task) else { return };
        let last = tab.includes.loading.is_empty();
        let page = match loaded {
            Loaded::Data(data) => includes::text(&data).map_or(Page::TooLarge, Page::Text),
            Loaded::Empty => Page::Text("".into()),
            Loaded::TooLarge => Page::TooLarge,
            Loaded::Moved(to) => Address::built(&to).map_or(Page::Failed, Page::Moved),
            Loaded::Nothing => Page::Failed,
        };
        self.change_access(key, |a| _ = a.pages.insert(address, page));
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
