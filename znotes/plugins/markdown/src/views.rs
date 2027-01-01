//! Which view of a diagram the user sees: a text of Structurizr describes many, and a list above the picture has them.
//! The choice lives as long as the tab does; it is never written to the document.

use crate::app::App;
use crate::diagram::{Answer, Place};
use crate::diagram_load::Trouble;
use crate::diagram_wire::{View, Views};
use crate::picture::key;
use crate::strings;
use std::cmp::Reverse;
use std::collections::{BTreeSet, HashMap};
use std::hash::{BuildHasher, RandomState};
use std::sync::Arc;

/// Blocks that are not in the text now.
const MOST_KEPT: usize = 1000;

/// The most pairs of an old and a new block whose lines are compared.
const MOST_COMPARED: usize = 10_000;

/// A place that shows a block: a holder on the page, or a widget of the formatted text. Each counts its own numbers.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Holder {
    Page(u32),
    Text(u32),
}

/// What the user chose for a block, one for all the places that show it.
struct Block {
    id: u64,
    /// Of its text.
    text: u64,
    /// Of the different lines of its text, sorted: to tell which block an edited one was.
    lines: Box<[u64]>,
    /// `View::id`. A text may not have such a view now, but it may come back. `None`: the default view.
    view: Option<u64>,
}

/// An image whose file has views. It is none of the blocks: its text is not in the document.
struct Image {
    id: u64,
    view: Option<u64>,
    /// Its address names the view: there is nothing to choose.
    key: Option<Arc<str>>,
}

#[derive(Default)]
struct Shows {
    text: u64,
    /// Which of the blocks with this text it is, from 0.
    nth: u32,
    /// `Block::id` of the last time: for a place whose text is not that of the document any more.
    block: Option<u64>,
    /// `block` is that of an image, whatever the text is.
    image: bool,
    /// The view this place has been told to draw last.
    given: Option<u64>,
    /// The views in the order of the list, and the requests that have been answered with exactly this list. Only numbers of
    /// views: the names of all lists would take much memory.
    offered: Box<[u64]>,
    turns: BTreeSet<u32>,
    /// The newest request whose list this is.
    last_turn: u32,
}

/// The page says only which one of a list it is, and the list is what this very place was told.
#[derive(Default)]
pub struct Choices {
    places: HashMap<Holder, Shows>,
    /// All the blocks with views, as the document was parsed last, in its order. A place may be off the screen or gone
    /// while the text changes: it is here that the choice follows its block.
    blocks: Vec<Block>,
    /// Those that are not there and may come back, the oldest first.
    gone: Vec<Block>,
    /// By their addresses, as they are written in the document. They stay while the tab does.
    images: HashMap<String, Image>,
    last: u64,
    hasher: RandomState,
}

impl Choices {
    /// The document has these blocks now. A block is the one with the same text in its place, then one with the same
    /// text anywhere, then one of those that are left: its text has been changed. When there are fewer new texts than
    /// old blocks left, some are removed, and each text goes to the block that has most lines in common with it.
    /// Otherwise they are taken in order.
    pub fn sync(&mut self, texts: &[String]) {
        let new: Vec<u64> = texts.iter().map(|t| self.hasher.hash_one(t.as_str())).collect();
        let old = std::mem::take(&mut self.blocks);
        let same = |(b, t): &(&Block, &u64)| b.text == **t;
        let head = old.iter().zip(&new).take_while(same).count();
        let tail = old[head..].iter().rev().zip(new[head..].iter().rev()).take_while(same).count();
        let mut old: Vec<Option<Block>> = old.into_iter().map(Some).collect();
        let mut made: Vec<Option<Block>> = new.iter().map(|_| None).collect();
        for i in 0..head {
            made[i] = old[i].take();
        }
        for i in 1..=tail {
            let from = old.len() - i;
            made[new.len() - i] = old[from].take();
        }
        for (to, &text) in made.iter_mut().zip(&new).filter(|m| m.0.is_none()) {
            let moved = old.iter_mut().find(|b| b.as_ref().is_some_and(|b| b.text == text)).and_then(Option::take);
            *to = moved.or_else(|| {
                // One with a choice first: a block with the same text and none may have been removed with it.
                let same = |b: &Block| b.text == text;
                let chosen = self.gone.iter().rposition(|b| same(b) && b.view.is_some());
                let back = chosen.or_else(|| self.gone.iter().rposition(same));
                back.map(|i| self.gone.remove(i))
            });
        }
        let mut changed: Vec<Option<Block>> = old.into_iter().filter(Option::is_some).collect();
        let lines: Vec<Box<[u64]>> = made
            .iter()
            .zip(texts)
            .zip(&new)
            .map(|((block, t), &hash)| match block {
                Some(b) if b.text == hash && !b.lines.is_empty() => Box::default(),
                _ => self.lines(t),
            })
            .collect();
        let left: Vec<usize> = (0..made.len()).filter(|&i| made[i].is_none()).collect();
        if left.len() < changed.len() && left.len() * changed.len() <= MOST_COMPARED {
            let mut pairs = Vec::new();
            for &to in &left {
                for (from, block) in changed.iter().enumerate() {
                    let alike = block.as_ref().map_or(0, |b| alike(&b.lines, &lines[to]));
                    if alike > 0 {
                        pairs.push((alike, to, from));
                    }
                }
            }
            // The order of equal ones stays.
            pairs.sort_by_key(|p| Reverse(p.0));
            for (_, to, from) in pairs {
                if made[to].is_none() {
                    made[to] = changed[from].take();
                }
            }
        }
        let mut in_order = 0;
        for to in left {
            if made[to].is_none() {
                made[to] = changed.iter_mut().skip(in_order).find_map(|b| {
                    in_order += 1;
                    b.take()
                });
            }
        }
        for ((block, text), lines) in made.into_iter().zip(new).zip(lines) {
            let mut block = block.unwrap_or_else(|| {
                self.last += 1;
                Block { id: self.last, text, lines: Box::default(), view: None }
            });
            block.text = text;
            if !lines.is_empty() {
                block.lines = lines;
            }
            self.blocks.push(block);
        }
        // Also those without a choice: the large window may still be open on one.
        self.gone.extend(changed.into_iter().flatten());
        self.make_room();
    }

    fn lines(&self, text: &str) -> Box<[u64]> {
        let each = text.lines().map(str::trim).filter(|l| !l.is_empty());
        let mut all: Vec<u64> = each.map(|l| self.hasher.hash_one(l)).collect();
        all.sort_unstable();
        all.dedup();
        all.into()
    }

    /// What to draw for a holder that has this text now. `None`: the default view. `nth`: which of the blocks with this
    /// text it is, if the place knows.
    pub fn of(&mut self, holder: Holder, text: &str, nth: Option<u32>) -> Option<u64> {
        let text = self.hasher.hash_one(text);
        let place = self.places.entry(holder).or_default();
        (place.text, place.nth) = (text, nth.unwrap_or(place.nth));
        place.block = block_of(&self.blocks, place);
        let view = place.block.and_then(|id| self.view(id));
        if let Some(place) = self.places.get_mut(&holder) {
            place.given = view;
        }
        view
    }

    pub fn chosen(&self, holder: Holder) -> Option<u64> {
        self.view(block_of(&self.blocks, self.places.get(&holder)?)?)
    }

    /// The block of a place that has asked for a picture, for what will outlive the place.
    pub fn block(&mut self, holder: Holder) -> Option<u64> {
        let place = self.places.get_mut(&holder)?;
        if let Some(id) = block_of(&self.blocks, place) {
            place.block = Some(id);
            return Some(id);
        }
        // The document has not been parsed with this text.
        self.last += 1;
        place.block = Some(self.last);
        self.gone.push(Block { id: self.last, text: place.text, lines: Box::default(), view: None });
        self.make_room();
        Some(self.last)
    }

    pub fn view(&self, block: u64) -> Option<u64> {
        let of_text = self.blocks.iter().chain(&self.gone).find(|b| b.id == block).map(|b| b.view);
        of_text.or_else(|| self.images.values().find(|i| i.id == block).map(|i| i.view))?
    }

    /// The number of an image, to be used like that of a block.
    pub fn image(&mut self, url: &str) -> u64 {
        if let Some(image) = self.images.get(url.trim()) {
            return image.id;
        }
        self.last += 1;
        self.images.insert(url.trim().to_string(), Image { id: self.last, view: None, key: key(url).map(Arc::from) });
        self.last
    }

    /// The key of the view that the address of this image names. `None` for a block.
    pub fn key(&self, block: u64) -> Option<Arc<str>> {
        self.images.values().find(|i| i.id == block)?.key.clone()
    }

    pub fn key_at(&self, holder: Holder) -> Option<Arc<str>> {
        self.key(block_of(&self.blocks, self.places.get(&holder)?)?)
    }

    /// This place shows an image.
    pub fn show_image(&mut self, holder: Holder, url: &str) {
        let id = self.image(url);
        let place = self.places.entry(holder).or_default();
        (place.image, place.block) = (true, Some(id));
    }

    pub fn set(&mut self, block: u64, view: u64) {
        if let Some(image) = self.images.values_mut().find(|i| i.id == block) {
            image.view = Some(view);
        }
        if let Some(b) = self.blocks.iter_mut().chain(&mut self.gone).find(|b| b.id == block) {
            b.view = Some(view);
        }
    }

    /// The answer to request `turn` of this place has this list. Answers may come late.
    pub fn offer(&mut self, holder: Holder, turn: u32, views: &[View]) {
        let Some(place) = self.places.get_mut(&holder) else { return };
        let list: Box<[u64]> = views.iter().map(|v| v.id).collect();
        if list != place.offered {
            if turn < place.last_turn {
                return;
            }
            place.offered = list;
            place.turns.clear();
        }
        place.turns.insert(turn);
        place.last_turn = place.last_turn.max(turn);
    }

    /// One from the list that the page showed with the answer `turn`, if the place still has this list: the page may not
    /// have the last answer yet. One of another list means nothing. Returns the block.
    pub fn choose(&mut self, holder: Holder, turn: u32, number: usize) -> Option<u64> {
        let view = *self.places.get(&holder).filter(|p| p.turns.contains(&turn))?.offered.get(number)?;
        let block = self.block(holder)?;
        self.set(block, view);
        Some(block)
    }

    /// The holders of the page that have another view than the one chosen for their block, but `by`. They are taken to
    /// be told now.
    pub fn outdated(&mut self, by: Option<Holder>) -> Vec<u32> {
        let mut out = Vec::new();
        let mut places = std::mem::take(&mut self.places);
        for (holder, place) in &mut places {
            let Holder::Page(number) = *holder else { continue };
            let Some(id) = block_of(&self.blocks, place) else { continue };
            let view = self.view(id);
            if by != Some(*holder) && view != place.given {
                (place.block, place.given) = (Some(id), view);
                out.push(number);
            }
        }
        self.places = places;
        out
    }

    /// The page is gone. The next one has the same texts in other holders.
    pub fn close_page(&mut self) {
        self.places.retain(|h, _| !matches!(h, Holder::Page(_)));
    }

    /// The formatted text is gone.
    pub fn close_text(&mut self) {
        self.places.retain(|h, _| !matches!(h, Holder::Text(_)));
    }

    fn make_room(&mut self) {
        let extra = self.gone.len().saturating_sub(MOST_KEPT);
        self.gone.drain(..extra);
    }
}

/// The share of common lines, in thousandths. Both are sorted.
fn alike(a: &[u64], b: &[u64]) -> usize {
    let common = a.iter().filter(|l| b.binary_search(l).is_ok()).count();
    (2000 * common).checked_div(a.len() + b.len()).unwrap_or(0)
}

/// The block of the document that a place shows, or the one it showed before the text became another one.
fn block_of(blocks: &[Block], place: &Shows) -> Option<u64> {
    if place.image {
        return place.block;
    }
    let now = blocks.iter().filter(|b| b.text == place.text).nth(place.nth as usize);
    now.map(|b| b.id).or(place.block)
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
        Trouble::At(_, trouble) => return of_trouble(trouble),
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
        self.refresh_views(key, by);
        self.large_follows(key, block);
        self.pictures_follow(key, block);
        // The formatted text sees that its diagram is not the one it has asked for.
        self.next_diagrams();
    }

    /// The page does not ask again for a text that has not changed: it is told where another view is chosen now. It may
    /// be hidden, so also when it comes back.
    pub fn refresh_views(&mut self, key: u64, by: Option<Holder>) {
        let Some(tab) = self.tabs.get_mut(&key).filter(|t| t.loaded) else { return };
        let Some(page) = tab.view.as_ref().filter(|v| v.has_web()) else { return };
        for holder in tab.views.outdated(by) {
            page.call(0, &format!("zn.view({holder})"));
        }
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

    #[test]
    fn the_same_list_asked_again_is_the_same_list() {
        let mut c = Choices::default();
        c.of(ONE, "a", Some(0));
        let (a, b) = (views(&[10, 20]), views(&[20, 10]));
        c.offer(ONE, 1, &a);
        c.offer(ONE, 3, &a);
        // The page may not have the last answer yet.
        assert!(c.choose(ONE, 1, 0).is_some() && c.choose(ONE, 3, 0).is_some());
        // Nothing has been shown with this one.
        assert_eq!(c.choose(ONE, 2, 0), None);
        // A late answer with another list: its number must not stand for the newer one.
        c.offer(ONE, 2, &b);
        assert_eq!(c.choose(ONE, 2, 0), None);
        // A late one with the same list counts.
        c.offer(ONE, 2, &a);
        assert!(c.choose(ONE, 2, 1).is_some());
        // Another list, and then the first one again: a list of before the other one stays dead.
        c.offer(ONE, 4, &b);
        assert_eq!(c.choose(ONE, 3, 0), None);
        c.offer(ONE, 5, &a);
        assert_eq!((c.choose(ONE, 3, 0), c.choose(ONE, 4, 0)), (None, None));
        assert!(c.choose(ONE, 5, 0).is_some());
    }

    fn texts(all: &[&str]) -> Vec<String> {
        all.iter().map(|t| (*t).to_string()).collect()
    }

    /// The views of the blocks of the document.
    fn of_blocks(c: &Choices) -> Vec<Option<u64>> {
        c.blocks.iter().map(|b| b.view).collect()
    }

    /// A document with these blocks, and a choice for the block `number`.
    fn chosen(all: &[&str], number: usize) -> Choices {
        let mut c = Choices::default();
        c.sync(&texts(all));
        c.set(c.blocks[number].id, 20);
        c
    }

    /// The page stays while the formatted text is there, and a new one has other holders.
    #[test]
    fn one_choice_for_all_places_of_a_block() {
        let mut c = Choices::default();
        c.sync(&texts(&["a"]));
        let (page, text) = (Holder::Page(1), Holder::Text(1));
        c.of(page, "a", Some(0));
        c.offer(page, 1, &views(&[10, 20, 30]));
        let block = c.choose(page, 1, 1).unwrap();
        assert_eq!(c.of(text, "a", Some(0)), Some(20));
        // Chosen in the other place: the page has to be told, once.
        let same = c.block(text).unwrap();
        c.set(same, 30);
        assert_eq!((c.chosen(page), c.view(block)), (Some(30), Some(30)));
        assert_eq!(c.outdated(Some(page)), [0; 0]);
        assert_eq!((c.outdated(None), c.outdated(None)), (vec![1], vec![]));
        c.close_text();
        c.close_page();
        assert_eq!(c.choose(page, 1, 0), None);
        assert_eq!(c.of(Holder::Page(9), "a", Some(0)), Some(30));
    }

    /// Nobody has to ask for a picture for the choice to follow its block.
    #[test]
    fn the_choice_follows_the_text_of_its_block() {
        for (before, number, after, want) in [
            (&["a"][..], 0, &["ab"][..], &[Some(20)][..]),
            // The first of two with one text is edited.
            (&["a", "a"], 1, &["ab", "a"], &[None, Some(20)]),
            (&["a", "a"], 0, &["ab", "a"], &[Some(20), None]),
            // Blocks come, go and change places.
            (&["a", "b"], 1, &["new", "a", "b"], &[None, None, Some(20)]),
            (&["a", "b"], 1, &["b", "a"], &[Some(20), None]),
            (&["a", "b", "c"], 1, &["a", "c"], &[None, None]),
            (&["a", "b", "c"], 1, &["a", "bb", "c"], &[None, Some(20), None]),
        ] {
            let mut c = chosen(before, number);
            c.sync(&texts(after));
            assert_eq!(of_blocks(&c), want, "{before:?} {after:?}");
        }
    }

    /// A block is removed and another one is edited before the text is parsed again.
    #[test]
    fn an_edited_block_is_told_from_a_removed_one_by_its_lines() {
        let (x, a, edited) = ("w {\n x\n y\n}", "w {\n a\n b\n}", "w {\n a\n c\n}");
        for (before, number, after, want) in [
            (&[x, a][..], 1, &[edited][..], &[Some(20)][..]),
            (&[a, x], 0, &[edited], &[Some(20)]),
            (&["p", x, a, "q"], 2, &["p", edited, "q"], &[None, Some(20), None]),
            (&[x, "m", a], 2, &["m", edited], &[None, Some(20)]),
            // Two are edited and one is removed: each finds its own.
            (&[x, "m\nn", a], 2, &["m\no", edited], &[None, Some(20)]),
            // Nothing in common: the first one left.
            (&["b", "c"], 0, &["d"], &[Some(20)]),
        ] {
            let mut c = chosen(before, number);
            c.sync(&texts(after));
            assert_eq!(of_blocks(&c), want, "{before:?} {after:?}");
        }
    }

    /// The large window stays open on a block that is removed, or cut and put back, and a view is chosen there.
    #[test]
    fn a_removed_block_without_a_choice_can_still_be_given_one() {
        let mut c = Choices::default();
        c.sync(&texts(&["a", "b"]));
        let block = c.blocks[1].id;
        c.sync(&texts(&["a"]));
        c.set(block, 20);
        assert_eq!(c.view(block), Some(20));
        c.sync(&texts(&["a", "b"]));
        assert_eq!((c.blocks[1].id, of_blocks(&c)), (block, vec![None, Some(20)]));
    }

    #[test]
    fn a_choice_does_not_go_to_a_removed_block_with_the_same_text() {
        for (all, number, between, back, want) in [
            (&["p", "a", "a"][..], 1, &["p"][..], &["p", "a", "a"][..], &[None, Some(20), None][..]),
            (&["a", "a"], 0, &[], &["a"], &[Some(20)]),
        ] {
            let mut c = chosen(all, number);
            c.sync(&texts(between));
            c.sync(&texts(back));
            assert_eq!(of_blocks(&c), want, "{all:?} {back:?}");
        }
    }

    #[test]
    fn a_block_that_comes_back_has_its_choice() {
        let mut c = chosen(&["a", "b"], 1);
        c.sync(&texts(&["a"]));
        c.sync(&texts(&["a", "b"]));
        assert_eq!(of_blocks(&c), [None, Some(20)]);
    }

    /// The page has not been patched yet, or is hidden: it shows the text of before.
    #[test]
    fn a_place_with_an_old_text_is_still_of_its_block() {
        let mut c = chosen(&["a"], 0);
        let page = Holder::Page(1);
        assert_eq!(c.of(page, "a", Some(0)), Some(20));
        c.sync(&texts(&["ab"]));
        assert_eq!(c.of(page, "a", None), Some(20));
        assert_eq!(c.of(page, "ab", None), Some(20));
    }

    #[test]
    fn blocks_with_the_same_text_have_choices_of_their_own() {
        let mut c = Choices::default();
        c.sync(&texts(&["a", "a", "b"]));
        for (holder, text, nth) in [(1, "a", 0), (2, "a", 1), (3, "b", 0)] {
            let holder = Holder::Page(holder);
            c.of(holder, text, Some(nth));
            c.offer(holder, 1, &views(&[10, 20, 30]));
        }
        c.choose(Holder::Page(1), 1, 0);
        c.choose(Holder::Page(2), 1, 2);
        c.close_page();
        let new = [(5, "a", 0), (6, "a", 1), (7, "a", 2), (8, "b", 0)];
        let all = new.map(|(h, t, n)| c.of(Holder::Page(h), t, Some(n)));
        assert_eq!(all, [Some(10), Some(30), None, None]);
    }

    /// The text of an image may be the one of a block, too.
    #[test]
    fn an_image_has_a_choice_of_its_own() {
        let mut c = Choices::default();
        c.sync(&texts(&["a"]));
        let (image, block) = (Holder::Page(1), Holder::Page(2));
        c.show_image(image, " x.dsl ");
        for holder in [image, block] {
            assert_eq!(c.of(holder, "a", Some(0)), None);
            c.offer(holder, 1, &views(&[10, 20]));
        }
        let id = c.choose(image, 1, 1).unwrap();
        assert_eq!((id, c.block(image)), (c.image("x.dsl"), Some(id)));
        assert_eq!((c.chosen(image), c.chosen(block), c.view(c.blocks[0].id)), (Some(20), None, None));
        // The file has been changed, and the page has been made anew.
        c.close_page();
        c.sync(&[]);
        c.show_image(block, "x.dsl");
        assert_eq!(c.of(block, "b", Some(0)), Some(20));
        // Chosen in the formatted text.
        c.set(id, 10);
        assert_eq!((c.outdated(None), c.outdated(None)), (vec![2], vec![]));
        assert_ne!(c.image("y.dsl"), id);
    }

    #[test]
    fn only_so_many_blocks_that_are_gone_are_kept() {
        let mut c = Choices::default();
        for i in 0..MOST_KEPT + 10 {
            c.sync(&[i.to_string()]);
            c.sync(&[]);
        }
        assert_eq!(c.gone.len(), MOST_KEPT);
    }

    #[test]
    fn the_default_one_is_shown_instead_of_one_that_is_gone() {
        let all = views(&[1, 2, 3]);
        assert_eq!([shown(&all, None), shown(&all, Some(3)), shown(&all, Some(9)), shown(&[], Some(1))], [1, 2, 1, 0]);
    }
}
