//! Which view of a diagram the user sees: a text of Structurizr describes many, and a list above the picture has them.
//! The choice lives as long as the tab does; it is never written to the document.

use crate::app::App;
use crate::diagram::{Answer, Place};
use crate::diagram_load::Trouble;
use crate::diagram_wire::{View, Views};
use std::collections::HashMap;
use std::hash::{BuildHasher, RandomState};

/// Choices of pages that are gone.
const MOST_KEPT: usize = 1000;

/// By the numbers of the holders on the page. The page says only which one of a list it is, and the list is what this
/// very place was told.
#[derive(Default)]
pub struct Choices {
    places: HashMap<u32, Choice>,
    /// Of a page that is gone, in its order: what the blocks with these texts showed.
    kept: Vec<(u64, u64)>,
    hasher: RandomState,
}

#[derive(Default)]
struct Choice {
    /// Of the text there now.
    text: u64,
    /// `View::id`. A text may not have such a view now, but it may come back.
    view: Option<u64>,
    /// Which request was answered so, and the views in the order of the list. Only their numbers: the names of all lists
    /// would take much memory.
    turn: u32,
    offered: Box<[u64]>,
}

impl Choices {
    /// What to draw for a holder that has this text now. `None`: the default view.
    pub fn of(&mut self, holder: u32, text: &str) -> Option<u64> {
        let text = self.hasher.hash_one(text);
        let kept = &mut self.kept;
        let choice = self.places.entry(holder).or_insert_with(|| {
            let same = kept.iter().position(|k| k.0 == text);
            Choice { view: same.map(|k| kept.remove(k).1), ..Choice::default() }
        });
        choice.text = text;
        choice.view
    }

    pub fn chosen(&self, holder: u32) -> Option<u64> {
        self.places.get(&holder)?.view
    }

    /// The page shows this list from now on.
    pub fn offer(&mut self, holder: u32, turn: u32, views: &[View]) {
        let Some(choice) = self.places.get_mut(&holder).filter(|c| c.turn <= turn) else { return };
        choice.turn = turn;
        choice.offered = views.iter().map(|v| v.id).collect();
    }

    /// `<holder> <turn> <number in the list>`. One of another list means nothing.
    pub fn choose(&mut self, message: &str) -> Option<()> {
        let mut words = message.split(' ');
        let holder: u32 = words.next()?.parse().ok()?;
        let turn: u32 = words.next()?.parse().ok()?;
        let number: usize = words.next()?.parse().ok()?;
        let choice = self.places.get_mut(&holder).filter(|c| c.turn == turn && words.next().is_none())?;
        choice.view = Some(*choice.offered.get(number)?);
        Some(())
    }

    /// The page is gone. The next one has the same texts in other holders.
    pub fn close_page(&mut self) {
        let mut gone: Vec<(u32, Choice)> = self.places.drain().collect();
        gone.sort_unstable_by_key(|g| g.0);
        self.kept.extend(gone.into_iter().filter_map(|(_, c)| Some((c.text, c.view?))));
        let extra = self.kept.len().saturating_sub(MOST_KEPT);
        self.kept.drain(..extra);
    }
}

/// All views of the text that has been answered so.
pub fn of(answer: &Answer) -> &[View] {
    static NONE: Vec<View> = Vec::new();
    let views: Option<&Views> = match answer {
        Ok((_, drawing)) => Some(&drawing.views),
        Err(Trouble::Failed(failure)) => Some(&failure.views),
        Err(Trouble::OfView(views, _)) => Some(views),
        Err(_) => None,
    };
    views.map_or(&NONE, |v| v)
}

/// Which of them the answer is about.
pub fn shown(views: &[View], wanted: Option<u64>) -> usize {
    let is = |id| views.iter().position(|v| v.id == id);
    wanted.and_then(is).or_else(|| views.iter().position(|v| v.first)).unwrap_or(0)
}

impl App {
    /// The page got this answer.
    pub fn offer_views(&mut self, place: Place, answer: &Answer) {
        let tab = self.tabs.get_mut(&place.tab).filter(|t| t.generation == place.generation);
        if let Some(tab) = tab {
            tab.views.offer(place.holder, place.turn, of(answer));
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

    #[test]
    fn only_from_the_list_of_this_place() {
        let mut c = Choices::default();
        assert_eq!(c.of(7, "a"), None);
        assert_eq!(c.choose("7 0 0"), None, "nothing has been offered");
        c.offer(7, 3, &views(&[10, 20]));
        for bad in
            ["7 3 2", "7 2 1", "7 4 1", "8 3 1", "7 3", "7 3 -1", "7 3 1 1", "7 3 x", "", "7 3 99999999999999999999"]
        {
            assert_eq!(c.choose(bad), None, "{bad}");
            assert_eq!(c.of(7, "a"), None, "{bad}");
        }
        assert_eq!(c.choose("7 3 1"), Some(()));
        assert_eq!(c.of(7, "a"), Some(20));
        // An older answer comes after a newer one.
        c.offer(7, 2, &views(&[1]));
        assert_eq!((c.choose("7 2 0"), c.choose("7 3 0")), (None, Some(())));
        // The text has an error now: there is no list, and the choice is not lost.
        c.offer(7, 4, &[]);
        assert_eq!((c.choose("7 4 0"), c.of(7, "b")), (None, Some(10)));
    }

    #[test]
    fn the_next_page_has_the_choices_of_the_last_one() {
        let mut c = Choices::default();
        for (holder, text) in [(1, "a"), (2, "a"), (3, "b"), (4, "c")] {
            c.of(holder, text);
            c.offer(holder, 1, &views(&[u64::from(holder), 100]));
        }
        assert!(["1 1 0", "2 1 0", "4 1 1"].iter().all(|m| c.choose(m).is_some()));
        c.close_page();
        assert_eq!(c.choose("1 1 1"), None);
        assert_eq!([c.of(1, "a"), c.of(2, "a"), c.of(3, "a"), c.of(4, "b")], [Some(1), Some(2), None, None]);
        // One that has not been on the screen this time.
        c.close_page();
        assert_eq!(c.of(1, "c"), Some(100));
    }

    #[test]
    fn the_default_one_is_shown_instead_of_one_that_is_gone() {
        let all = views(&[1, 2, 3]);
        assert_eq!([shown(&all, None), shown(&all, Some(3)), shown(&all, Some(9)), shown(&[], Some(1))], [1, 2, 1, 0]);
    }
}
