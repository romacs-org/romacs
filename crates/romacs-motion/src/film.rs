//! A film: drawings a few text columns wide, each held for a while, in a loop.

use std::hash::{Hash, Hasher};
use std::ops::Range;
use std::time::Duration;

use rustc_hash::FxHasher;

use crate::stroke::{MAX_POINTS, Stroke};
use crate::{Change, Grid};

/// The limits a definition is held to: a film that would be dear to play
/// cannot be made.
const COLUMNS: u32 = 16;
/// The most samples of one column.
pub const MAX_CELL: Cell = Cell { width: 32, height: 64 };
/// The most frames of a film.
pub const MAX_FRAMES: usize = 64;
/// No hold is shorter than a tick of a display's capped grid need be.
const HOLD: Range<Duration> = Duration::from_millis(30)..Duration::from_mins(1);
/// The most samples in all of a film's frames.
pub const MAX_SAMPLES: usize = 64 << 10;

/// A size for each text column: samples in a film, pixels on a screen.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, romacs_snapshot::Snapshot)]
pub struct Cell { pub width: u32, pub height: u32 }

/// One drawing and how long it is held.
#[derive(Clone, Debug)]
pub struct Frame {
    pub hold: Duration,
    /// How much of its face's colour each sample takes, 0 none and 255 all:
    /// rows from the top, each through all the columns.
    pub samples: Vec<u8>,
}

/// One drawing in strokes, a later one over those before it, and how long it
/// is held.
#[derive(Clone, Debug)]
pub struct Sketch { pub hold: Duration, pub strokes: Vec<Stroke> }

/// Why a film is not made.
#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub enum Refusal {
    #[error("a film has 1 to {COLUMNS} columns, not {0}")]
    Columns(u32),
    #[error("a film's column has 1 to {} by 1 to {} samples, not {} by {}", MAX_CELL.width, MAX_CELL.height, .0.width, .0.height)]
    Cell(Cell),
    #[error("a film has 1 to {MAX_FRAMES} frames, not {0}")]
    Frames(usize),
    #[error("a film has at most {MAX_SAMPLES} samples in all its frames, not {0}")]
    Samples(usize),
    #[error("a film's strokes have at most {MAX_POINTS} points in all its frames, not {0}")]
    Points(usize),
    #[error("frame {frame} is held {} ms, not {} to {}", hold.as_millis(), HOLD.start.as_millis(), HOLD.end.as_millis())]
    Hold { frame: usize, hold: Duration },
    #[error("frame {frame} has {found} samples, not {expected}")]
    Drawing { frame: usize, expected: usize, found: usize },
    #[error("a film of {frames} frames has no frame {still} to hold still on")]
    Still { still: usize, frames: usize },
}

/// Frames that follow one another with one picture.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, romacs_snapshot::Snapshot)]
struct Run {
    hold: Duration,
    /// The columns, a bit each, that the next run draws otherwise.
    changes: u16,
}

/// A film's pictures, one for each run.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, romacs_snapshot::Snapshot)]
pub(crate) enum Art {
    /// So many samples in a column, and each picture's one after another.
    Samples(Cell, Vec<u8>),
    Strokes(Vec<Vec<Stroke>>),
}

/// A film, which never changes: defined again, it is another. Films are
/// ordered and compared by `id` first, which their content gives, then by
/// content: two with one id by chance are still two.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, romacs_snapshot::Snapshot)]
pub struct Film {
    id: u64,
    columns: u32,
    runs: Vec<Run>,
    art: Art,
    still: usize,
}

impl Film {
    /// The film of FRAMES, COLUMNS text columns wide with CELL samples in
    /// each, that rests on frame STILL where nothing moves.
    ///
    /// # Errors
    /// The first limit the film does not keep.
    pub fn new(columns: u32, cell: Cell, frames: &[Frame], still: usize) -> Result<Self, Refusal> {
        let holds: Vec<_> = frames.iter().map(|frame| frame.hold).collect();
        check(columns, &holds, still)?;
        check_samples(columns, cell, frames)?;
        let kept = kept(frames.len(), |a, b| frames[a].samples == frames[b].samples);
        let samples = kept.iter().flat_map(|&at| &frames[at].samples).copied().collect();
        Ok(Self::made(columns, Art::Samples(cell, samples), &holds, &kept, still))
    }

    /// The film of SKETCHES, COLUMNS text columns wide, that rests on sketch
    /// STILL where nothing moves. It is drawn for the pixels of the cells
    /// that show it, so its edges are as sharp in text of any size.
    ///
    /// # Errors
    /// The first limit the film does not keep.
    pub fn sketched(columns: u32, sketches: Vec<Sketch>, still: usize) -> Result<Self, Refusal> {
        let holds: Vec<_> = sketches.iter().map(|sketch| sketch.hold).collect();
        check(columns, &holds, still)?;
        let points = sketches.iter().flat_map(|sketch| &sketch.strokes).map(Stroke::points).sum();
        if points > MAX_POINTS { return Err(Refusal::Points(points)); }
        let kept = kept(sketches.len(), |a, b| sketches[a].strokes == sketches[b].strokes);
        let pictures = sketches.into_iter().enumerate().filter(|(at, _)| kept.contains(at)).map(|(_, sketch)| sketch.strokes).collect();
        Ok(Self::made(columns, Art::Strokes(pictures), &holds, &kept, still))
    }

    /// The film of ART, its pictures the KEPT of the frames HOLDS holds.
    fn made(columns: u32, art: Art, holds: &[Duration], kept: &[usize], still: usize) -> Self {
        let ends = kept[1..].iter().copied().chain([holds.len()]);
        let runs = kept.iter().zip(ends).map(|(&from, to)| Run { hold: holds[from..to].iter().sum(), changes: 0 }).collect();
        let still = kept.partition_point(|&at| at <= still) - 1;
        let mut film = Self { id: 0, columns, runs, art, still };
        for run in 0..film.runs.len() {
            film.runs[run].changes = film.differing(run, (run + 1) % film.runs.len());
        }
        film.id = film.content_id();
        film
    }

    #[must_use]
    pub fn id(&self) -> u64 { self.id }
    #[must_use]
    pub fn columns(&self) -> u32 { self.columns }
    /// The column a mark's character shows, NTH from the mark's start.
    #[must_use]
    #[expect(clippy::cast_possible_truncation, reason = "less than the columns, a u32")]
    pub fn column(&self, nth: usize) -> u32 { (nth % self.columns as usize) as u32 }
    /// How many pictures there are. A picture's number is below it.
    #[must_use]
    pub fn pictures(&self) -> usize { self.runs.len() }
    /// The picture shown where nothing moves.
    #[must_use]
    pub fn still(&self) -> usize { self.still }

    pub(crate) fn art(&self) -> &Art { &self.art }

    /// The picture at TICK of GRID, and the ticks after it at which a column
    /// of VISIBLE, a bit each, is drawn otherwise: none if never.
    pub(crate) fn at(&self, grid: Grid, tick: u64, visible: u16) -> (usize, Option<Change<u64>>) {
        let ticks = |run: usize| grid.ticks(self.runs[run].hold);
        let into = tick % (0..self.runs.len()).map(ticks).sum::<u64>();
        let (mut shown, mut end) = (0, ticks(0));
        while end <= into {
            shown += 1;
            end += ticks(shown);
        }
        let (mut at, mut first) = (tick - into + end, None);
        for run in (shown..self.runs.len()).chain(0..shown) {
            let to = (run + 1) % self.runs.len();
            if self.runs[run].changes & visible != 0 {
                let Some(next) = first.replace(at) else { at += ticks(to); continue };
                // The next but one may be what is shown now, as in a film of two.
                let slow = if self.differing(shown, to) & visible == 0 { next } else { at };
                return (shown, Some(Change { next, slow }));
            }
            at += ticks(to);
        }
        (shown, None)
    }

    /// The columns pictures A and B draw differently.
    fn differing(&self, a: usize, b: usize) -> u16 {
        let bits = |columns: &mut dyn Iterator<Item = usize>| columns.fold(0, |bits, at| bits | 1 << at);
        match &self.art {
            Art::Samples(cell, samples) => {
                let columns = self.columns as usize;
                let rows = |at| picture(samples, self.runs.len(), at).chunks_exact(cell.width as usize);
                bits(&mut rows(a).zip(rows(b)).enumerate().filter(|(_, (a, b))| a != b).map(|(at, _)| at % columns))
            }
            Art::Strokes(pictures) => bits(&mut (0..self.columns).filter(|&column| {
                let there = |at: usize| pictures[at].iter().filter(move |stroke| stroke.reaches(column));
                !there(a).eq(there(b))
            }).map(|column| column as usize)),
        }
    }

    fn content_id(&self) -> u64 {
        let mut hash = FxHasher::default();
        hash.write_u32(self.columns);
        for run in &self.runs { hash.write_u128(run.hold.as_nanos()); }
        hash.write_usize(self.still);
        self.art.hash(&mut hash);
        hash.finish()
    }
}

/// The samples of the AT-th of so many PICTURES, rows from the top.
pub(crate) fn picture(samples: &[u8], pictures: usize, at: usize) -> &[u8] {
    let size = samples.len() / pictures;
    &samples[at * size..][..size]
}

/// The first of each run of FRAMES that are the SAME.
fn kept(frames: usize, same: impl Fn(usize, usize) -> bool) -> Vec<usize> {
    (0..frames).filter(|&at| at == 0 || !same(at - 1, at)).collect()
}

fn check(columns: u32, holds: &[Duration], still: usize) -> Result<(), Refusal> {
    if !(1..=COLUMNS).contains(&columns) { return Err(Refusal::Columns(columns)); }
    if holds.is_empty() || holds.len() > MAX_FRAMES { return Err(Refusal::Frames(holds.len())); }
    if still >= holds.len() { return Err(Refusal::Still { still, frames: holds.len() }); }
    let bad = holds.iter().position(|hold| *hold < HOLD.start || *hold > HOLD.end);
    bad.map_or(Ok(()), |frame| Err(Refusal::Hold { frame, hold: holds[frame] }))
}

fn check_samples(columns: u32, cell: Cell, frames: &[Frame]) -> Result<(), Refusal> {
    let within = |size: u32, most: u32| (1..=most).contains(&size);
    if !within(cell.width, MAX_CELL.width) || !within(cell.height, MAX_CELL.height) { return Err(Refusal::Cell(cell)); }
    let expected = (columns * cell.width * cell.height) as usize;
    if expected * frames.len() > MAX_SAMPLES { return Err(Refusal::Samples(expected * frames.len())); }
    let bad = frames.iter().position(|frame| frame.samples.len() != expected);
    bad.map_or(Ok(()), |frame| Err(Refusal::Drawing { frame, expected, found: frames[frame].samples.len() }))
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::num::NonZeroU32;

    pub(crate) fn grid(hz: u32, cap: u32) -> Grid { Grid::new(NonZeroU32::new(hz).unwrap(), NonZeroU32::new(cap).unwrap()) }

    /// A film with one sample a column, FRAMES its holds in ms and samples.
    pub(crate) fn film(frames: &[(u64, &[u8])]) -> Film {
        let drawn: Vec<_> = frames.iter().map(|&(ms, samples)| Frame { hold: Duration::from_millis(ms), samples: samples.to_vec() }).collect();
        Film::new(u32::try_from(frames[0].1.len()).unwrap(), Cell { width: 1, height: 1 }, &drawn, 0).unwrap()
    }

    pub(crate) fn drawn(film: &Film, at: usize) -> &[u8] {
        let Art::Samples(_, samples) = film.art() else { panic!("a film of strokes") };
        picture(samples, film.pictures(), at)
    }

    /// Every tick over several loops: the named change is the first tick
    /// that draws a visible column otherwise, whatever equal frames, equal
    /// ends or changes in hidden columns lie between; the slow one is the
    /// change after it, unless that shows again what is shown now.
    #[test]
    fn the_next_change_is_the_first_visible_one() {
        let films = [film(&[(60, &[1, 1]), (60, &[1, 1]), (90, &[2, 1]), (30, &[2, 7]), (400, &[1, 1])]),
                     film(&[(30, &[0, 9]), (30, &[3, 9])]), film(&[(50, &[4, 4]), (70, &[4, 4])]),
                     film(&[(99, &[1, 5]), (30, &[2, 5]), (30, &[3, 6]), (60, &[2, 7])])];
        for film in &films {
            for grid in [grid(60, 33), grid(165, 33), grid(75, 33), grid(10, 33)] {
                for visible in [0b01_u16, 0b10, 0b11] {
                    let seen = |tick| {
                        let picture = drawn(film, film.at(grid, tick, visible).0);
                        (0..2).filter(|column| visible >> column & 1 == 1).map(|column| picture[column]).collect::<Vec<_>>()
                    };
                    for tick in 0..200 {
                        let after = |tick: u64| (tick + 1..tick + 100).find(|&later| seen(later) != seen(tick));
                        let changed = after(tick).map(|next| Change { next, slow: after(next).filter(|&slow| seen(slow) != seen(tick)).unwrap_or(next) });
                        assert_eq!(film.at(grid, tick, visible).1, changed, "tick {tick} of {grid:?}, columns {visible:b}, {film:?}");
                    }
                }
            }
        }
    }

    /// Each hold, equal frames' together, is the same whole number of ticks
    /// every time round.
    #[test]
    fn holds_are_whole_ticks_and_none_is_skipped() {
        let film = film(&[(30, &[1]), (30, &[1]), (30, &[2]), (100, &[3])]);
        for (hz, expected) in [(60, [2, 1, 3]), (165, [2, 1, 3]), (75, [2, 1, 3]), (10, [1, 1, 1])] {
            let grid = grid(hz, 33);
            let round: u64 = expected.iter().sum();
            let shown: Vec<_> = (0..round * 3).map(|tick| film.at(grid, tick, 1).0).collect();
            let once: Vec<_> = (0..3).flat_map(|picture| (0..expected[picture]).map(move |_| picture)).collect();
            assert_eq!(shown, once.repeat(3), "{hz} Hz");
        }
    }

    #[test]
    fn a_film_too_dear_or_misdrawn_is_refused() {
        let frame = |ms, samples| Frame { hold: Duration::from_millis(ms), samples: vec![0; samples] };
        let make = |columns, width, height, frames: &[Frame], still| Film::new(columns, Cell { width, height }, frames, still).unwrap_err();
        assert_eq!(make(17, 1, 1, &[frame(30, 17)], 0), Refusal::Columns(17));
        assert_eq!(make(1, u32::MAX, 1, &[frame(30, 1)], 0), Refusal::Cell(Cell { width: u32::MAX, height: 1 }));
        assert_eq!(make(1, 1, 1, &[], 0), Refusal::Frames(0));
        assert_eq!(make(1, 1, 1, &vec![frame(30, 1); 65], 0), Refusal::Frames(65));
        assert_eq!(make(16, 32, 64, &vec![frame(30, 32 << 10); 3], 0), Refusal::Samples(96 << 10));
        assert_eq!(make(1, 1, 1, &[frame(30, 1), frame(29, 1)], 0), Refusal::Hold { frame: 1, hold: Duration::from_millis(29) });
        assert_eq!(make(2, 2, 2, &[frame(30, 7)], 0), Refusal::Drawing { frame: 0, expected: 8, found: 7 });
        assert_eq!(make(1, 1, 1, &[frame(30, 1)], 1), Refusal::Still { still: 1, frames: 1 });
    }

    /// The still frame is found again after equal frames became one picture.
    #[test]
    fn equal_neighbours_are_one_picture_and_the_still_follows() {
        let frame = |sample| Frame { hold: Duration::from_millis(30), samples: vec![sample] };
        let film = Film::new(1, Cell { width: 1, height: 1 }, &[frame(1), frame(1), frame(2), frame(2)], 3).unwrap();
        assert_eq!((film.pictures(), film.still(), drawn(&film, film.still())), (2, 1, &[2][..]));
    }
}
