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

/// What a cast shows at one time.
#[derive(Debug, PartialEq, Eq)]
pub struct Play {
    /// The picture of each film, in the cast's order.
    pub pictures: Vec<usize>,
    /// When the first of them next changes in a column drawn: none if never.
    pub next: Option<Duration>,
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
        Play { pictures, next: changes.into_iter().flatten().min().map(|tick| grid.start(tick)) }
    }

    /// What is shown T after GRID began where nothing moves: each film's
    /// still. If a film would move, `next` is T itself, so that who lets it
    /// move again draws at once.
    #[must_use]
    pub fn rest(&self, grid: Grid, t: Duration) -> Play {
        let next = self.play(grid, t).next.map(|_| t);
        Play { pictures: self.iter().map(|shown| shown.film.still()).collect(), next }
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
            let next = play.next.unwrap();
            assert!(next > t && next == grid.start(grid.tick(next)));
            let last = next.checked_sub(Duration::from_nanos(1)).unwrap();
            assert_eq!(shown.play(grid, last), play);
            assert_ne!(shown.play(grid, next).pictures, play.pictures);
            t = next;
        }
        assert_eq!(cast(&[(&still, SMALL, 0)]).play(grid, t), Play { pictures: vec![0], next: None });
        assert_eq!(Cast::default().play(grid, t).next, None);
    }
}
