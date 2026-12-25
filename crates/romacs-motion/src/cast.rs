//! The films drawn, each once however many copies of it there are.

use std::cmp::Ordering;
use std::sync::Arc;
use std::time::Duration;

use crate::{Cell, Film, Grid};

/// A film drawn in cells of one size, and which of its columns are, a bit
/// each. All its copies show one picture.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Showing { film: Arc<Film>, cell: Cell, columns: u16 }

impl Showing {
    #[must_use]
    pub fn film(&self) -> &Arc<Film> { &self.film }
    #[must_use]
    pub fn cell(&self) -> Cell { self.cell }

    fn order(&self, film: &Arc<Film>, cell: Cell) -> Ordering {
        let films = if Arc::ptr_eq(&self.film, film) { Ordering::Equal } else { self.film.cmp(film) };
        films.then(self.cell.cmp(&cell))
    }
}

/// The distinct films a frame draws. Nothing about when they change: a kept
/// frame outlives any such time.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Cast(Vec<Showing>);

/// When something changes: next, and where only every second change is drawn.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Change<T> {
    pub next: T,
    /// The next but one if that shows another picture than now, else the next:
    /// who draws at these alone never draws the same twice running.
    pub slow: T,
}

impl<T: Ord> Change<T> {
    /// It with each time as TO makes it.
    pub fn map<U>(self, to: impl Fn(T) -> U) -> Change<U> { Change { next: to(self.next), slow: to(self.slow) } }

    /// The first of this and OTHER, each way.
    #[must_use]
    pub fn first(self, other: Self) -> Self { Self { next: self.next.min(other.next), slow: self.slow.min(other.slow) } }
}

/// What a cast shows at one time.
#[derive(Debug, PartialEq, Eq)]
pub struct Play {
    /// The picture of each film, in the cast's order.
    pub pictures: Vec<usize>,
    /// When the first of them changes in a column drawn: none if never.
    pub change: Option<Change<Duration>>,
}

impl Cast {
    /// Note that column COLUMN of FILM is drawn in a cell of size CELL.
    pub fn show(&mut self, film: &Arc<Film>, cell: Cell, column: u32) {
        let columns = 1 << (column % film.columns());
        match self.0.binary_search_by(|shown| shown.order(film, cell)) {
            Ok(at) => self.0[at].columns |= columns,
            Err(at) => self.0.insert(at, Showing { film: film.clone(), cell, columns }),
        }
    }

    pub fn iter(&self) -> impl Iterator<Item = &Showing> { self.0.iter() }

    /// What is shown T after GRID began.
    #[must_use]
    pub fn play(&self, grid: Grid, t: Duration) -> Play {
        let tick = grid.tick(t);
        let (pictures, changes): (_, Vec<_>) = self.iter().map(|shown| shown.film.at(grid, tick, shown.columns)).unzip();
        Play { pictures, change: changes.into_iter().flatten().reduce(Change::first).map(|change| change.map(|tick| grid.start(tick))) }
    }

    /// What is shown T after GRID began where nothing moves: each film's
    /// still. If a film would move, `change` is T itself, so that who lets it
    /// move again draws at once.
    #[must_use]
    pub fn rest(&self, grid: Grid, t: Duration) -> Play {
        let change = self.play(grid, t).change.map(|change| change.map(|_| t));
        Play { pictures: self.iter().map(|shown| shown.film.still()).collect(), change }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::film::tests::{film, grid};

    const SMALL: Cell = Cell { width: 8, height: 16 };
    const LARGE: Cell = Cell { width: 10, height: 25 };

    fn cast(shown: &[(&Arc<Film>, Cell, u32)]) -> Cast {
        let mut cast = Cast::default();
        for &(film, cell, column) in shown { cast.show(film, cell, column); }
        cast
    }

    /// The pictures hold from the time asked until the time named, films of
    /// different holds never draw off the grid, and a still asks for nothing.
    #[test]
    fn a_play_holds_until_its_next_change() {
        let [quick, slow, still] = [&[(40, &[1][..]), (70, &[2])][..], &[(500, &[1]), (30, &[2]), (90, &[3])], &[(30, &[9]), (60, &[9])]].map(|frames| Arc::new(film(frames)));
        let shown = cast(&[(&quick, SMALL, 0), (&slow, SMALL, 0), (&still, LARGE, 0)]);
        let grid = grid(165, 33);
        let mut t = Duration::from_hours(30) + Duration::from_micros(12_345);
        for _ in 0..200 {
            let play = shown.play(grid, t);
            let next = play.change.unwrap().next;
            assert!(next > t && next == grid.start(grid.tick(next)));
            let last = next.checked_sub(Duration::from_nanos(1)).unwrap();
            assert_eq!(shown.play(grid, last), play);
            assert_ne!(shown.play(grid, next).pictures, play.pictures);
            t = next;
        }
        assert_eq!(cast(&[(&still, SMALL, 0)]).play(grid, t), Play { pictures: vec![0], change: None });
        assert_eq!(Cast::default().play(grid, t).change, None);
    }
}
