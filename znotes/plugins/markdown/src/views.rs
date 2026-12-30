//! Which view of a diagram the user sees: a text of Structurizr describes many, and a list above the picture has them.
//! The choice lives as long as the tab does; it is never written to the document.

use crate::app::App;
use crate::diagram::{Answer, Place};
use crate::diagram_load::Trouble;
use crate::diagram_wire::{View, Views};
use crate::strings;
use std::collections::{HashMap, HashSet};
use std::hash::{BuildHasher, RandomState};

/// Blocks that no place shows now.
const MOST_KEPT: usize = 1000;

/// A place that shows a block: a holder on the page, or a widget of the formatted text. Each counts its own numbers.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Holder {
    Page(u32),
    Text(u32),
}

/// What the user chose for a block, one for all the places that show it.
struct Block {
    id: u64,
    /// Of the text there now.
    text: u64,
    /// Which of the blocks with this text it is, from 0.
    nth: u32,
    /// `View::id`. A text may not have such a view now, but it may come back. `None`: the default view.
    view: Option<u64>,
}

#[derive(Default)]
struct Shows {
    text: u64,
    nth: u32,
    /// `Block::id`. None until there is something to keep for this block.
    block: Option<u64>,
    /// Which request was answered so, and the views in the order of the list. Only their numbers: the names of all lists
    /// would take much memory.
    turn: u32,
    offered: Box<[u64]>,
}

/// The page says only which one of a list it is, and the list is what this very place was told.
#[derive(Default)]
pub struct Choices {
    places: HashMap<Holder, Shows>,
    /// The oldest first.
    blocks: Vec<Block>,
    last: u64,
    hasher: RandomState,
}

impl Choices {
    /// What to draw for a holder that has this text now. `None`: the default view. `nth`: which of the blocks with this
    /// text it is, if the place knows.
    pub fn of(&mut self, holder: Holder, text: &str, nth: Option<u32>) -> Option<u64> {
        let text = self.hasher.hash_one(text);
        let place = self.places.entry(holder).or_default();
        (place.text, place.nth) = (text, nth.unwrap_or(place.nth));
        let nth = place.nth;
        let block = match place.block {
            // The block goes where its text goes.
            Some(id) => self.blocks.iter_mut().find(|b| b.id == id).map(|b| {
                (b.text, b.nth) = (text, nth);
                b
            }),
            None => self.blocks.iter_mut().find(|b| (b.text, b.nth) == (text, nth)),
        };
        place.block = block.as_ref().map(|b| b.id);
        block?.view
    }

    pub fn chosen(&self, holder: Holder) -> Option<u64> {
        self.view(self.places.get(&holder)?.block?)
    }

    /// The block of a place that has asked for a picture, for what will outlive the place.
    pub fn block(&mut self, holder: Holder) -> Option<u64> {
        let place = self.places.get(&holder)?;
        if let Some(id) = place.block {
            return Some(id);
        }
        let (text, nth) = (place.text, place.nth);
        self.last += 1;
        let id = self.last;
        self.blocks.push(Block { id, text, nth, view: None });
        // Those that show the same block.
        for p in self.places.values_mut().filter(|p| p.block.is_none() && (p.text, p.nth) == (text, nth)) {
            p.block = Some(id);
        }
        self.make_room(id);
        Some(id)
    }

    pub fn view(&self, block: u64) -> Option<u64> {
        self.blocks.iter().find(|b| b.id == block)?.view
    }

    pub fn set(&mut self, block: u64, view: u64) {
        if let Some(b) = self.blocks.iter_mut().find(|b| b.id == block) {
            b.view = Some(view);
        }
    }

    /// The place shows this list from now on.
    pub fn offer(&mut self, holder: Holder, turn: u32, views: &[View]) {
        let Some(place) = self.places.get_mut(&holder).filter(|p| p.turn <= turn) else { return };
        place.turn = turn;
        place.offered = views.iter().map(|v| v.id).collect();
    }

    /// One from the list that this place was told with `turn`; one of another list means nothing. Returns the block.
    pub fn choose(&mut self, holder: Holder, turn: u32, number: usize) -> Option<u64> {
        let view = *self.places.get(&holder).filter(|p| p.turn == turn)?.offered.get(number)?;
        let block = self.block(holder)?;
        self.set(block, view);
        Some(block)
    }

    /// The holders of the page that show this block.
    pub fn on_page(&self, block: u64) -> impl Iterator<Item = u32> + '_ {
        self.places.iter().filter(move |(_, p)| p.block == Some(block)).filter_map(|(h, _)| match h {
            Holder::Page(number) => Some(*number),
            Holder::Text(_) => None,
        })
    }

    /// The page is gone. The next one has the same texts in other holders.
    pub fn close_page(&mut self) {
        self.places.retain(|h, _| !matches!(h, Holder::Page(_)));
    }

    /// The formatted text is gone.
    pub fn close_text(&mut self) {
        self.places.retain(|h, _| !matches!(h, Holder::Text(_)));
    }

    fn make_room(&mut self, newest: u64) {
        let mut extra = self.blocks.len().saturating_sub(MOST_KEPT);
        if extra == 0 {
            return;
        }
        let shown: HashSet<u64> = self.places.values().filter_map(|p| p.block).collect();
        self.blocks.retain(|b| {
            let goes = extra > 0 && b.id != newest && !shown.contains(&b.id);
            extra -= usize::from(goes);
            !goes
        });
    }
}

/// All views of the text that has been answered so.
pub fn of(answer: &Answer) -> &[View] {
    match answer {
        Ok((_, drawing)) => &drawing.views,
        Err(trouble) => of_trouble(trouble),
    }
}

pub fn of_trouble(trouble: &Trouble) -> &[View] {
    static NONE: Vec<View> = Vec::new();
    let views: Option<&Views> = match trouble {
        Trouble::Failed(failure) => Some(&failure.views),
        Trouble::OfView(views, _) => Some(views),
        _ => None,
    };
    views.map_or(&NONE, |v| v)
}

/// Which of them the answer is about.
pub fn shown(views: &[View], wanted: Option<u64>) -> usize {
    let is = |id| views.iter().position(|v| v.id == id);
    wanted.and_then(is).or_else(|| views.iter().position(|v| v.first)).unwrap_or(0)
}

impl App {
    /// `<holder> <turn> <number in the list>`: the reader of the page has chosen a view. The page asks for it itself.
    pub fn view_of_page(&mut self, key: u64, message: &str) -> Option<()> {
        let mut words = message.split(' ');
        let holder = Holder::Page(words.next()?.parse().ok()?);
        let turn = words.next()?.parse().ok()?;
        let number = words.next()?.parse().ok()?;
        if words.next().is_some() {
            return None;
        }
        let block = self.tabs.get_mut(&key)?.views.choose(holder, turn, number)?;
        self.view_chosen(key, block, Some(holder));
        Some(())
    }

    /// The view of a block is another one now: every place that shows the block has to show it. `by`: the one where it
    /// was chosen.
    pub fn view_chosen(&mut self, key: u64, block: u64, by: Option<Holder>) {
        let Some(tab) = self.tabs.get(&key) else { return };
        if let Some(page) = tab.view.as_ref().filter(|v| v.has_web() && tab.loaded) {
            for holder in tab.views.on_page(block).filter(|h| by != Some(Holder::Page(*h))) {
                page.call(0, &format!("zn.view({holder})"));
            }
        }
        self.large_follows(key, block);
        // The formatted text sees that its diagram is not the one it has asked for.
        self.next_diagrams();
    }

    /// The command that goes to the list of views: of the diagram with the cursor, or of the first one on the screen.
    pub fn list_command(&mut self, key: u64) {
        let Some(tab) = self.tabs.get(&key) else { return };
        if tab.look.is_some() {
            return self.text_list(key);
        }
        let page = tab.view.as_ref().filter(|v| v.has_web() && tab.loaded && tab.on_screen);
        let Some(page) = page else {
            return self.tell(key, strings::NO_DIAGRAM.get(self.host).into_owned());
        };
        let cursor = tab.doc.selection().ok().and_then(|s| s.ranges.last().map(|r| r.start));
        let at = cursor.and_then(|c| tab.page_place(c)).unwrap_or_else(|| "null".into());
        let keyboard = page.has_keyboard();
        page.focus_page();
        page.call(0, &format!("zn.list({at}, {keyboard})"));
    }

    /// The page got this answer.
    pub fn offer_views(&mut self, place: Place, answer: &Answer) {
        let tab = self.tabs.get_mut(&place.tab).filter(|t| t.generation == place.generation);
        if let Some(tab) = tab {
            tab.views.offer(Holder::Page(place.holder), place.turn, of(answer));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::diagram_wire::ViewKind;

    fn views(ids: &[u64]) -> Vec<View> {
        let one = |id: &u64| View {
            id: *id,
            kind: ViewKind::Container,
            name: String::new(),
            key: String::new(),
            made: false,
            first: *id == 2,
        };
        ids.iter().map(one).collect()
    }

    const ONE: Holder = Holder::Page(7);

    #[test]
    fn only_from_the_list_of_this_place() {
        let mut c = Choices::default();
        assert_eq!(c.of(ONE, "a", Some(0)), None);
        assert_eq!(c.choose(ONE, 0, 0), None, "nothing has been offered");
        c.offer(ONE, 3, &views(&[10, 20]));
        let others = [(ONE, 3, 2), (ONE, 2, 1), (ONE, 4, 1), (Holder::Page(8), 3, 1), (Holder::Text(7), 3, 1)];
        for (holder, turn, number) in others {
            assert_eq!(c.choose(holder, turn, number), None, "{holder:?} {turn} {number}");
            assert_eq!(c.of(ONE, "a", None), None);
        }
        assert!(c.choose(ONE, 3, 1).is_some());
        assert_eq!(c.of(ONE, "a", None), Some(20));
        // An older answer comes after a newer one.
        c.offer(ONE, 2, &views(&[1]));
        assert_eq!((c.choose(ONE, 2, 0), c.choose(ONE, 3, 0).is_some()), (None, true));
        // The text has an error now: there is no list, and the choice is not lost.
        c.offer(ONE, 4, &[]);
        assert_eq!((c.choose(ONE, 4, 0), c.of(ONE, "b", None)), (None, Some(10)));
    }

    /// The page stays while the formatted text is there, and a new one has other holders.
    #[test]
    fn one_choice_for_all_places_of_a_block() {
        let mut c = Choices::default();
        let (page, text) = (Holder::Page(1), Holder::Text(1));
        c.of(page, "a", Some(0));
        c.offer(page, 1, &views(&[10, 20, 30]));
        let block = c.choose(page, 1, 1).unwrap();
        // The formatted text has it, and what is typed there is the same block still.
        assert_eq!(c.of(text, "a", Some(0)), Some(20));
        assert_eq!(c.of(text, "ab", Some(0)), Some(20));
        assert_eq!(c.of(page, "ab", None), Some(20));
        // Chosen in the other place.
        c.offer(text, 5, &views(&[10, 20, 30]));
        assert_eq!(c.choose(text, 5, 2), Some(block));
        assert_eq!((c.chosen(page), c.view(block)), (Some(30), Some(30)));
        assert_eq!(c.on_page(block).collect::<Vec<_>>(), [1]);
        c.close_text();
        c.close_page();
        assert_eq!(c.choose(page, 1, 0), None);
        assert_eq!(c.of(Holder::Page(9), "ab", Some(0)), Some(30));
        assert_eq!(c.view(block), Some(30));
    }

    #[test]
    fn blocks_with_the_same_text_have_choices_of_their_own() {
        let mut c = Choices::default();
        for (holder, text, nth) in [(1, "a", 0), (2, "a", 1), (3, "b", 0)] {
            let holder = Holder::Page(holder);
            c.of(holder, text, Some(nth));
            c.offer(holder, 1, &views(&[10, 20, 30]));
        }
        c.choose(Holder::Page(1), 1, 0);
        c.choose(Holder::Page(2), 1, 2);
        assert_eq!(c.chosen(Holder::Page(1)), Some(10));
        c.close_page();
        let new = [(5, "a", 0), (6, "a", 1), (7, "a", 2), (8, "b", 0)];
        let all = new.map(|(h, t, n)| c.of(Holder::Page(h), t, Some(n)));
        assert_eq!(all, [Some(10), Some(30), None, None]);
    }

    #[test]
    fn only_so_many_blocks_are_kept() {
        let mut c = Choices::default();
        for i in 0..MOST_KEPT + 10 {
            let holder = Holder::Page(i as u32);
            c.of(holder, &i.to_string(), Some(0));
            c.block(holder);
            c.close_page();
        }
        assert_eq!(c.blocks.len(), MOST_KEPT);
        assert_eq!(c.blocks[0].id, 11);
    }

    #[test]
    fn the_default_one_is_shown_instead_of_one_that_is_gone() {
        let all = views(&[1, 2, 3]);
        assert_eq!([shown(&all, None), shown(&all, Some(3)), shown(&all, Some(9)), shown(&[], Some(1))], [1, 2, 1, 0]);
    }
}
