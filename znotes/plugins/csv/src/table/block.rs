//! The chosen cells: a rectangle between the cell where it was begun and the current one.

use super::data::Cell;
use std::ops::RangeInclusive;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Block {
    pub anchor: Cell,
    /// The current cell: commands work with it.
    pub head: Cell,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Move {
    Up,
    Down,
    Left,
    Right,
    /// So many rows down, or up.
    Page(isize),
    FirstRow,
    LastRow,
    FirstColumn,
    LastColumn,
}

impl Block {
    pub fn one(cell: Cell) -> Block {
        Block { anchor: cell, head: cell }
    }

    pub fn rows(&self) -> RangeInclusive<usize> {
        self.anchor.0.min(self.head.0)..=self.anchor.0.max(self.head.0)
    }

    pub fn columns(&self) -> RangeInclusive<usize> {
        self.anchor.1.min(self.head.1)..=self.anchor.1.max(self.head.1)
    }

    /// In a table that has cells. `extend`: the other corner stays.
    pub fn go(self, to: Move, extend: bool, rows: usize, columns: usize) -> Block {
        let (row, column) = self.head;
        let (last_row, last_column) = (rows - 1, columns - 1);
        let head = match to {
            Move::Up => (row.saturating_sub(1), column),
            Move::Down => (row + 1, column),
            Move::Left => (row, column.saturating_sub(1)),
            Move::Right => (row, column + 1),
            Move::Page(n) => (row.saturating_add_signed(n), column),
            Move::FirstRow => (0, column),
            Move::LastRow => (last_row, column),
            Move::FirstColumn => (row, 0),
            Move::LastColumn => (row, last_column),
        };
        let head = (head.0.min(last_row), head.1.min(last_column));
        Block { anchor: if extend { self.anchor } else { head }, head }
    }

    /// The same cells in a table of another size. `None`: it has no cells.
    pub fn within(self, rows: usize, columns: usize) -> Option<Block> {
        let clip = |c: Cell| Some((c.0.min(rows.checked_sub(1)?), c.1.min(columns.checked_sub(1)?)));
        Some(Block { anchor: clip(self.anchor)?, head: clip(self.head)? })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn moves_stay_in_the_table() {
        let b = Block::one((1, 1));
        let go = |to| b.go(to, false, 5, 3).head;
        assert_eq!([Move::Up, Move::Down, Move::Left, Move::Right].map(go), [(0, 1), (2, 1), (1, 0), (1, 2)]);
        assert_eq!([Move::Page(10), Move::Page(-10), Move::Page(2)].map(go), [(4, 1), (0, 1), (3, 1)]);
        assert_eq!(
            [Move::FirstRow, Move::LastRow, Move::FirstColumn, Move::LastColumn].map(go),
            [(0, 1), (4, 1), (1, 0), (1, 2)]
        );
        assert_eq!(Block::one((4, 2)).go(Move::Down, false, 5, 3).go(Move::Right, false, 5, 3).head, (4, 2));
    }

    #[test]
    fn a_block_grows_from_its_first_cell() {
        let b = Block::one((2, 2)).go(Move::Up, true, 5, 5).go(Move::Right, true, 5, 5);
        assert_eq!((b.rows(), b.columns(), b.head), (1..=2, 2..=3, (1, 3)));
        assert_eq!(b.go(Move::Left, false, 5, 5), Block::one((1, 2)));
        assert_eq!(b.within(2, 3), Some(Block { anchor: (1, 2), head: (1, 2) }));
        assert_eq!(b.within(0, 3), None);
    }
}
