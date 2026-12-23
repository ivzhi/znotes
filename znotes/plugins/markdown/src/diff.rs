//! What to change in the page: only sections whose HTML is different.

use std::collections::{HashMap, VecDeque};
use std::ops::Range;

/// Remove `remove` sections at `at` and put the new sections `insert` there. `at` counts in the page as it is after the
/// splices before this one.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Splice {
    pub at: usize,
    pub remove: usize,
    pub insert: Range<usize>,
}

/// Splices that turn the page `old` into `new` (hashes of sections).
pub fn diff(old: &[u64], new: &[u64]) -> Vec<Splice> {
    let head = old.iter().zip(new).take_while(|(a, b)| a == b).count();
    let tail = old[head..].iter().rev().zip(new[head..].iter().rev()).take_while(|(a, b)| a == b).count();
    let kept = common(&old[head..old.len() - tail], &new[head..new.len() - tail]);
    let mut out = Vec::new();
    let (mut o, mut n) = (head, head);
    let ends = (old.len() - tail, new.len() - tail);
    for (i, j) in kept.into_iter().map(|(i, j)| (i + head, j + head)).chain([ends]) {
        if i > o || j > n {
            out.push(Splice { at: n, remove: i - o, insert: n..j });
        }
        (o, n) = (i + 1, j + 1);
    }
    out
}

/// Pairs of equal sections in increasing order on both sides: every new section takes the next unused equal old one,
/// then the longest increasing subsequence stays. O(n log n), unlike an exact comparison of two long lists.
fn common(old: &[u64], new: &[u64]) -> Vec<(usize, usize)> {
    let mut places: HashMap<u64, VecDeque<usize>> = HashMap::new();
    for (i, h) in old.iter().enumerate() {
        places.entry(*h).or_default().push_back(i);
    }
    let pairs: Vec<(usize, usize)> =
        new.iter().enumerate().filter_map(|(j, h)| Some((places.get_mut(h)?.pop_front()?, j))).collect();
    // tails[k]: the pair that ends the best subsequence of length k + 1.
    let mut tails: Vec<usize> = Vec::new();
    let mut previous = vec![usize::MAX; pairs.len()];
    for (p, pair) in pairs.iter().enumerate() {
        let k = tails.partition_point(|t| pairs[*t].0 < pair.0);
        if k > 0 {
            previous[p] = tails[k - 1];
        }
        if k == tails.len() {
            tails.push(p);
        } else {
            tails[k] = p;
        }
    }
    let mut out = Vec::with_capacity(tails.len());
    let mut p = tails.last().copied().unwrap_or(usize::MAX);
    while p != usize::MAX {
        out.push(pairs[p]);
        p = previous[p];
    }
    out.reverse();
    out
}

/// Cuts splices into calls of at most `sections` new sections and about `bytes` of HTML, so that the page shows a long
/// document part by part.
pub fn portions(
    splices: Vec<Splice>,
    sections: usize,
    bytes: usize,
    size: impl Fn(usize) -> usize,
) -> VecDeque<Vec<Splice>> {
    let mut out = VecDeque::new();
    let mut call: Vec<Splice> = Vec::new();
    let (mut n, mut b) = (0, 0);
    for s in splices {
        let mut part = Splice { insert: s.insert.start..s.insert.start, ..s };
        for i in s.insert {
            if n >= sections || (n > 0 && b + size(i) > bytes) {
                let next = Splice { at: part.at + part.insert.len(), remove: 0, insert: i..i };
                call.push(std::mem::replace(&mut part, next));
                out.push_back(std::mem::take(&mut call));
                (n, b) = (0, 0);
            }
            part.insert.end = i + 1;
            n += 1;
            b += size(i);
        }
        call.push(part);
    }
    if !call.is_empty() {
        out.push_back(call);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn apply<'a>(old: &[u64], new: &[u64], splices: impl IntoIterator<Item = &'a Splice>) -> Vec<u64> {
        let mut page = old.to_vec();
        for s in splices {
            page.splice(s.at..s.at + s.remove, new[s.insert.clone()].iter().copied());
        }
        page
    }

    #[test]
    fn small_edits_touch_only_their_sections() {
        let one = |at, remove, insert| vec![Splice { at, remove, insert }];
        assert_eq!(diff(&[1, 2, 3], &[1, 2, 3]), []);
        assert_eq!(diff(&[1, 2, 3], &[1, 9, 3]), one(1, 1, 1..2));
        assert_eq!(diff(&[1, 3], &[1, 2, 3]), one(1, 0, 1..2));
        assert_eq!(diff(&[1, 2, 3], &[1, 3]), one(1, 1, 1..1));
        assert_eq!(diff(&[], &[1, 2]), one(0, 0, 0..2));
        assert_eq!(diff(&[1, 2], &[]), one(0, 2, 0..0));
    }

    #[test]
    fn edits_at_both_ends_keep_the_middle() {
        let old: Vec<u64> = (0..100).collect();
        let mut new = old.clone();
        (new[0], new[99]) = (500, 501);
        assert_eq!(
            diff(&old, &new),
            [Splice { at: 0, remove: 1, insert: 0..1 }, Splice { at: 99, remove: 1, insert: 99..100 }]
        );
    }

    #[test]
    fn any_change_gives_the_new_page() {
        let mut seed = 7u64;
        let mut random = |n: u64| {
            seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (seed >> 33) % n
        };
        for _ in 0..2000 {
            let list = |len: u64, r: &mut dyn FnMut(u64) -> u64| (0..len).map(|_| r(6)).collect::<Vec<_>>();
            let (a, b) = (random(12), random(12));
            let (old, new) = (list(a, &mut random), list(b, &mut random));
            let splices = diff(&old, &new);
            assert_eq!(apply(&old, &new, &splices), new, "{old:?} → {new:?}");
            let calls = portions(splices, 3, 40, |i| new[i] as usize * 10);
            assert!(calls.iter().all(|c| c.iter().map(|s| s.insert.len()).sum::<usize>() <= 3));
            assert_eq!(apply(&old, &new, calls.iter().flatten()), new, "in portions: {old:?} → {new:?}");
        }
    }

    #[test]
    fn long_documents_are_compared_quickly() {
        let old: Vec<u64> = (0..200_000).collect();
        let new: Vec<u64> = (0..200_000).rev().collect();
        let t = std::time::Instant::now();
        assert_eq!(apply(&old, &new, &diff(&old, &new)[..0]), old);
        assert!(t.elapsed().as_secs() < 5);
    }
}
