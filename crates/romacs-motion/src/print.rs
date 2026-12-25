//! A film drawn for text cells of one size in pixels.

use crate::film::{Art, picture};
use crate::{Cell, Film, stroke};

/// The most pixels a print is wide or high.
const SIDE: u32 = 4096;
/// The most bytes a film's pictures take at one size.
const BYTES: usize = 4 << 20;
/// The most looks at a pixel that drawing one picture takes: some hundredths
/// of a second.
const LOOKS: usize = 1 << 20;

/// The pictures of a film at one size, each drawn when it is first shown, so
/// that no frame waits for more than one of a film's.
#[derive(Debug)]
pub struct Print { cell: Cell, size: (u32, u32), pictures: Vec<Option<Vec<u8>>> }

impl Print {
    /// The pixels across all the film's columns, and down.
    #[must_use]
    pub fn size(&self) -> (u32, u32) { self.size }

    /// How much each pixel of picture AT of FILM, whose print this is, takes
    /// of its colour, rows from the top.
    pub fn picture(&mut self, film: &Film, at: usize) -> &[u8] {
        self.pictures[at].get_or_insert_with(|| film.drawn(at, self.cell, self.size))
    }

    /// Keep none of its pictures: each is drawn again when shown again.
    pub fn forget(&mut self) { self.pictures.fill(None); }
}

impl Film {
    /// The film for cells CELL pixels in size: none for an empty cell, or
    /// where its pictures are too dear to draw or to keep.
    #[must_use]
    pub fn print(&self, cell: Cell) -> Option<Print> {
        let width = self.columns().checked_mul(cell.width)?;
        if [width, cell.height].iter().any(|side| !(1..=SIDE).contains(side)) { return None; }
        let bytes = width as usize * cell.height as usize * self.pictures();
        let light = || match self.art() {
            Art::Samples(..) => true,
            Art::Strokes(pictures) => stroke::drawn_within(LOOKS, pictures, (width, cell.height), cell.width),
        };
        (bytes <= BYTES && light()).then(|| Print { cell, size: (width, cell.height), pictures: vec![None; self.pictures()] })
    }

    /// Picture AT on WIDTH by HEIGHT pixels, in cells CELL pixels in size.
    /// Strokes are drawn at that size. Of samples each pixel is the mean of
    /// those it covers, and none mixes two columns.
    fn drawn(&self, at: usize, cell: Cell, (width, height): (u32, u32)) -> Vec<u8> {
        match self.art() {
            Art::Samples(of, samples) => {
                let row = self.columns() * of.width;
                let (across, down) = (spans(row, width), spans(of.height, height));
                let samples = picture(samples, self.pictures(), at);
                down.iter().flat_map(|down| across.iter().map(move |across| mean(samples, row as usize, across, down))).collect()
            }
            Art::Strokes(pictures) => stroke::drawn(&pictures[at], (width, height), cell.width),
        }
    }
}

/// The samples one pixel covers along an axis: the first, then how much of
/// each, out of a whole that is the axis's number of samples.
struct Span { first: usize, parts: Vec<u32> }

/// SAMPLES shared out over PIXELS.
fn spans(samples: u32, pixels: u32) -> Vec<Span> {
    (0..pixels).map(|pixel| {
        // In units a sample is PIXELS long and a pixel SAMPLES long.
        let (from, to) = (u64::from(pixel) * u64::from(samples), u64::from(pixel + 1) * u64::from(samples));
        let long = u64::from(pixels);
        let covered = from / long..to.div_ceil(long);
        let part = |sample: u64| u32::try_from(to.min((sample + 1) * long) - from.max(sample * long)).unwrap_or(0);
        Span { first: usize::try_from(covered.start).unwrap_or(0), parts: covered.map(part).collect() }
    }).collect()
}

/// The mean of the samples, ROW of them across, that ACROSS and DOWN cover.
fn mean(samples: &[u8], row: usize, across: &Span, down: &Span) -> u8 {
    let (mut sum, mut whole) = (0_u64, 0_u64);
    for (y, &tall) in down.parts.iter().enumerate() {
        let line = &samples[(down.first + y) * row + across.first..];
        for (&sample, &wide) in line.iter().zip(&across.parts) {
            let part = u64::from(tall) * u64::from(wide);
            (sum, whole) = (sum + part * u64::from(sample), whole + part);
        }
    }
    u8::try_from((sum + whole / 2) / whole).unwrap_or(u8::MAX)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Frame;
    use std::time::Duration;

    fn film(width: u32, height: u32, samples: &[u8]) -> Film {
        let columns = u32::try_from(samples.len()).unwrap() / (width * height);
        Film::new(columns, Cell { width, height }, &[Frame { hold: Duration::from_millis(30), samples: samples.to_vec() }], 0).unwrap()
    }

    /// The first picture of FILM in cells WIDTH by HEIGHT.
    fn shown(film: &Film, width: u32, height: u32) -> Vec<u8> {
        film.print(Cell { width, height }).unwrap().picture(film, 0).to_vec()
    }

    #[test]
    fn a_print_at_the_films_own_size_is_the_film() {
        let samples = [0, 10, 20, 30, 40, 50, 60, 255];
        assert_eq!(shown(&film(2, 2, &samples), 2, 2), samples);
    }

    /// Larger, smaller and uneven cells: ink stays in its column and in the
    /// same amount, so a film neither bleeds nor fades with the text size.
    #[test]
    fn a_print_keeps_each_columns_ink() {
        let mut samples = vec![0; 3 * 8 * 16];
        for (at, sample) in samples.iter_mut().enumerate() { if at % 24 / 8 == 1 { *sample = 200; } }
        let film = film(8, 16, &samples);
        for (width, height) in [(10, 25), (13, 31), (5, 11), (8, 40), (1, 1)] {
            assert_eq!(film.print(Cell { width, height }).unwrap().size(), (3 * width, height));
            for (at, &pixel) in shown(&film, width, height).iter().enumerate() {
                let inked = u32::try_from(at).unwrap() % (3 * width) / width == 1;
                assert_eq!(pixel, if inked { 200 } else { 0 }, "pixel {at} of {width} by {height}");
            }
        }
    }

    /// Three samples in two pixels: each has all of one and half the middle.
    #[test]
    fn a_pixel_takes_each_sample_by_how_much_it_covers() {
        let samples = [0, 90, 240];
        assert_eq!(shown(&film(3, 1, &samples), 2, 1), [30, 190]);
        assert_eq!(shown(&film(1, 3, &samples), 1, 2), [30, 190]);
    }

    #[test]
    fn a_cell_with_no_size_or_a_huge_one_has_no_print() {
        let film = film(1, 1, &[255, 255]);
        for (width, height) in [(0, 9), (9, 0), (u32::MAX, 1), (1, 4097), (2049, 1), (2048, 2048)] {
            assert!(film.print(Cell { width, height }).is_none(), "{width} by {height}");
        }
    }
}
