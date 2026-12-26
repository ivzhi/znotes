//! Numbers of widgets. znotes keeps the view of a widget while its number stays in the layer, so the same object of the
//! document has to get the same number after every parse: an image must not blink when the text above it changes.

use std::collections::HashMap;
use znotes_plugin::Range16;

/// What has to be the same for an object to stay itself.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Kind {
    CheckBox,
    Rule,
    /// With its address.
    Image(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Object {
    id: u64,
    range: Range16,
    kind: Kind,
}

#[derive(Default)]
pub struct Identity {
    /// In the order of the text. They do not overlap.
    objects: Vec<Object>,
    last: u64,
}

impl Identity {
    /// `range` of the text got replaced by `length` units.
    pub fn edited(&mut self, range: Range16, length: u32) {
        self.objects.retain_mut(|o| {
            let r = o.range;
            if r.end() <= range.start {
                return true;
            }
            if r.start >= range.end() {
                o.range.start = r.start - range.len + length;
                return true;
            }
            // The new text belongs to the object that was changed inside. At its edges it does not.
            let start = if r.start <= range.start { r.start } else { range.start + length };
            let end = if r.end() >= range.end() { r.end() - range.len + length } else { range.start };
            o.range = Range16::new(start, end.saturating_sub(start));
            end > start
        });
    }

    /// Takes the objects of the text as it is now, in its order, and returns their numbers.
    pub fn assign(&mut self, now: Vec<(Range16, Kind)>) -> Vec<u64> {
        let old = std::mem::take(&mut self.objects);
        let mut free = vec![true; old.len()];
        let mut ids = vec![None; now.len()];
        let starts: HashMap<u32, usize> = old.iter().enumerate().map(|(i, o)| (o.range.start, i)).collect();
        for (id, (range, kind)) in ids.iter_mut().zip(&now) {
            if let Some(&i) = starts.get(&range.start).filter(|i| old[**i].kind == *kind) {
                free[i] = false;
                *id = Some(old[i].id);
            }
        }
        for (id, (range, kind)) in ids.iter_mut().zip(&now).filter(|(id, _)| id.is_none()) {
            let first = old.partition_point(|o| o.range.end() <= range.start);
            let near = (first..old.len()).take_while(|i| old[*i].range.start < range.end());
            let common = |i: &usize| {
                let o = old[*i].range;
                o.end().min(range.end()) - o.start.max(range.start)
            };
            if let Some(i) = near.filter(|i| free[*i] && old[*i].kind == *kind).max_by_key(common) {
                free[i] = false;
                *id = Some(old[i].id);
            }
        }
        let ids: Vec<u64> = ids
            .into_iter()
            .map(|id| {
                id.unwrap_or_else(|| {
                    self.last += 1;
                    self.last
                })
            })
            .collect();
        self.objects = now.into_iter().zip(&ids).map(|((range, kind), id)| Object { id: *id, range, kind }).collect();
        ids
    }

    /// Where an object is in the text as it is now.
    pub fn find(&self, id: u64) -> Option<(Range16, &Kind)> {
        self.objects.iter().find(|o| o.id == id).map(|o| (o.range, &o.kind))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn image(url: &str) -> Kind {
        Kind::Image(url.into())
    }

    fn at(start: u32, kind: Kind) -> (Range16, Kind) {
        (Range16::new(start, 10), kind)
    }

    #[test]
    fn objects_keep_their_numbers() {
        let mut ids = Identity::default();
        assert_eq!(ids.assign(vec![at(0, image("a")), at(20, image("a")), at(40, Kind::CheckBox)]), [1, 2, 3]);
        // Text above: all of them move.
        ids.edited(Range16::new(0, 0), 5);
        assert_eq!(ids.find(2).unwrap().0, Range16::new(25, 10));
        assert_eq!(ids.assign(vec![at(5, image("a")), at(25, image("a")), at(45, Kind::CheckBox)]), [1, 2, 3]);
        // The first one is gone, another one comes in between.
        ids.edited(Range16::new(0, 16), 0);
        let now = vec![at(9, image("a")), at(19, image("b")), at(29, Kind::CheckBox), at(40, Kind::Rule)];
        assert_eq!(ids.assign(now), [2, 4, 3, 5]);
        assert_eq!(ids.find(1), None);
    }

    #[test]
    fn another_address_or_kind_is_another_object() {
        let mut ids = Identity::default();
        assert_eq!(ids.assign(vec![at(0, image("a")), at(20, Kind::Rule)]), [1, 2]);
        assert_eq!(ids.assign(vec![at(0, image("b")), at(20, Kind::CheckBox)]), [3, 4]);
    }

    /// The start is not the same: the one with more in common wins.
    #[test]
    fn the_largest_overlap() {
        let mut ids = Identity::default();
        ids.assign(vec![at(0, image("a")), at(10, image("a"))]);
        assert_eq!(ids.assign(vec![at(7, image("a"))]), [2]);
        ids.assign(vec![at(0, image("a")), at(10, image("a"))]);
        let before = ids.objects.iter().map(|o| o.id).collect::<Vec<_>>();
        assert_eq!(ids.assign(vec![at(3, image("a"))]), [before[0]]);
        assert_eq!(ids.assign(vec![at(50, image("a"))]), [ids.last], "nothing in common");
    }

    #[test]
    fn edits_inside_and_over_objects() {
        // The edit of [start, len] → length, and where the object at 10…20 is after it.
        for (start, len, length, want) in [
            (0, 0, 3, Some((13, 10))),
            (10, 0, 3, Some((13, 10))),
            (20, 0, 3, Some((10, 10))),
            (12, 0, 3, Some((10, 13))),
            (12, 4, 1, Some((10, 7))),
            (5, 10, 2, Some((7, 5))),
            (15, 10, 2, Some((10, 5))),
            (10, 10, 4, Some((10, 4))),
            (5, 20, 4, None),
            (10, 10, 0, None),
        ] {
            let mut ids = Identity::default();
            ids.assign(vec![at(10, Kind::Rule)]);
            ids.edited(Range16::new(start, len), length);
            let now = ids.find(1).map(|o| (o.0.start, o.0.len));
            assert_eq!(now, want, "{start} {len} → {length}");
        }
    }
}
