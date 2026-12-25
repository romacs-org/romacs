//! Strokes: round lines through a few points, drawn with their edges' true
//! coverage at whatever size they are shown.

/// The most points in all of a film's strokes.
pub const MAX_POINTS: usize = 4096;
/// Places, widths and clearings are kept in so many parts of a column.
const PARTS: f64 = 1024.0;
/// The bytes of one point, and of what comes before a stroke's points.
const POINT: usize = 7;
const HEAD: usize = 4;

/// Where a stroke goes through: columns from the film's left end, and down
/// from the middle of the line, one as far as the other. Its breadth there,
/// in columns too, and how much of the text's colour it takes, 255 all.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, romacs_snapshot::Snapshot)]
pub struct Point { x: i16, y: i16, breadth: u16, ink: u8 }

impl Point {
    /// None for what no film shows: beyond 17 columns across, 4 up or down
    /// or 2 in breadth, or an ink that is not from 0 to 1.
    #[must_use]
    pub fn new([x, y, breadth, ink]: [f64; 4]) -> Option<Self> {
        let known = (-1.0..=17.0).contains(&x) && (-4.0..=4.0).contains(&y) && (0.0..=2.0).contains(&breadth) && (0.0..=1.0).contains(&ink);
        #[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "within the ranges above")]
        known.then(|| Self { x: (x * PARTS).round() as i16, y: (y * PARTS).round() as i16, breadth: (breadth * PARTS).round() as u16, ink: (ink * 255.0).round() as u8 })
    }
}

/// A line through its points, round at both ends. To its sides it clears so
/// much of what was drawn before, most in its middle and nothing at its ends:
/// it passes in front there, and joins what it goes on as.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, romacs_snapshot::Snapshot)]
pub struct Stroke { clear: u16, points: Vec<Point> }

impl Stroke {
    /// None without a point, or for a CLEAR that is not from 0 to 1.
    #[must_use]
    pub fn new(clear: f64, points: Vec<Point>) -> Option<Self> {
        let known = (0.0..=1.0).contains(&clear) && !points.is_empty() && points.len() <= MAX_POINTS;
        #[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "from 0 to 1")]
        known.then(|| Self { clear: (clear * PARTS).round() as u16, points })
    }

    /// How many points it goes through.
    #[must_use]
    pub fn points(&self) -> usize { self.points.len() }

    /// Whether some of it can be in COLUMN: a curve goes a little past its points.
    pub(crate) fn reaches(&self, column: u32) -> bool {
        let parts = |columns: u32| i64::from(columns) * 1024;
        let past = |point: &Point| i64::from(point.breadth / 2 + self.clear) + 256;
        self.points.iter().any(|point| i64::from(point.x) + past(point) > parts(column))
            && self.points.iter().any(|point| i64::from(point.x) - past(point) < parts(column + 1))
    }

    /// It as bytes at the end of OUT, for [`Self::read`].
    pub fn write(&self, out: &mut Vec<u8>) {
        out.extend(self.clear.to_le_bytes());
        out.extend(u16::try_from(self.points.len()).unwrap_or(u16::MAX).to_le_bytes());
        for point in &self.points {
            out.extend([point.x.to_le_bytes(), point.y.to_le_bytes(), point.breadth.to_le_bytes()].as_flattened());
            out.push(point.ink);
        }
    }

    /// The strokes written to BYTES: none for bytes that are nothing else.
    #[must_use]
    pub fn read(mut bytes: &[u8]) -> Option<Vec<Self>> {
        let mut strokes = vec![];
        while let Some((&[a, b, c, d], rest)) = bytes.split_first_chunk::<HEAD>() {
            let (points, after) = rest.split_at_checked(usize::from(u16::from_le_bytes([c, d])) * POINT)?;
            if points.is_empty() { return None; }
            let points = points.as_chunks::<POINT>().0.iter().map(|&[a, b, c, d, e, f, ink]| {
                Point { x: i16::from_le_bytes([a, b]), y: i16::from_le_bytes([c, d]), breadth: u16::from_le_bytes([e, f]), ink }
            }).collect();
            strokes.push(Self { clear: u16::from_le_bytes([a, b]), points });
            bytes = after;
        }
        bytes.is_empty().then_some(strokes)
    }

    /// The curve through its points as short straight pieces, on pixels
    /// COLUMN to a column.
    fn curve(&self, column: f32, middle: f32) -> Vec<Dot> {
        let scale = column / 1024.0;
        let dots: Vec<_> = self.points.iter().map(|point| Dot {
            x: f32::from(point.x) * scale, y: middle + f32::from(point.y) * scale,
            half: f32::from(point.breadth) * scale / 2.0, ink: f32::from(point.ink), clear: 0.0,
        }).collect();
        let mut curve = vec![dots[0]];
        for at in 1..dots.len() {
            let (from, to) = (dots[at - 1], dots[at]);
            // Past an end the line goes on as it came.
            let before = if at > 1 { dots[at - 2] } else { from.towards(to, -1.0) };
            let after = dots.get(at + 1).copied().unwrap_or_else(|| from.towards(to, 2.0));
            let steps = (1..=32_u8).find(|&steps| f32::from(steps) * PIECE >= from.far(to)).unwrap_or(32);
            curve.extend((1..=steps).map(|step| Dot::between([before, from, to, after], f32::from(step) / f32::from(steps))));
        }
        let last = pixels(curve.len() - 1);
        for (at, dot) in curve.iter_mut().enumerate() {
            let part = if last > 0.0 { pixels(at) / last } else { 0.5 };
            dot.clear = f32::from(self.clear) * scale * 4.0 * part * (1.0 - part);
        }
        curve
    }
}

/// How long a straight piece of a curve is at most, in pixels.
const PIECE: f32 = 0.75;

/// A place on a curve in pixels: half its breadth, its ink and how much it
/// clears to its sides there.
#[derive(Clone, Copy)]
struct Dot { x: f32, y: f32, half: f32, ink: f32, clear: f32 }

impl Dot {
    fn far(self, other: Self) -> f32 { (self.x - other.x).hypot(self.y - other.y) }

    /// PART of the way from it to OTHER.
    fn towards(self, other: Self, part: f32) -> Self {
        let mix = |a: f32, b: f32| (b - a).mul_add(part, a);
        Self {
            x: mix(self.x, other.x), y: mix(self.y, other.y),
            half: mix(self.half, other.half), ink: mix(self.ink, other.ink), clear: mix(self.clear, other.clear),
        }
    }

    /// The curve through A, B, C and D (Catmull and Rom's) at PART of the way from B to C.
    fn between([a, b, c, d]: [Self; 4], part: f32) -> Self {
        let through = |of: fn(Self) -> f32| {
            let [a, b, c, d] = [a, b, c, d].map(of);
            let bend = 3.0_f32.mul_add(b - c, d - a).mul_add(part, 2.0 * a - 5.0 * b + 4.0 * c - d);
            bend.mul_add(part, c - a).mul_add(part / 2.0, b)
        };
        let line = b.towards(c, part);
        Self { x: through(|dot| dot.x), y: through(|dot| dot.y), ..line }
    }
}

/// STROKES, a later one over those before it, on WIDTH by HEIGHT pixels,
/// COLUMN to a column: how much of the colour each takes, rows from the top.
pub(crate) fn drawn(strokes: &[Stroke], (width, height): (u32, u32), column: u32) -> Vec<u8> {
    let mut canvas = Canvas { width: width as usize, height: height as usize, ink: vec![0.0; width as usize * height as usize] };
    for stroke in strokes { canvas.draw(&stroke.curve(pixels(column as usize), pixels(height as usize) / 2.0)); }
    #[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "inks are from 0 to 255")]
    canvas.ink.into_iter().map(|ink| ink.round() as u8).collect()
}

/// A number of pixels, which are few.
fn pixels(side: usize) -> f32 { f32::from(u16::try_from(side).unwrap_or(u16::MAX)) }

struct Canvas { width: usize, height: usize, ink: Vec<f32> }

impl Canvas {
    fn draw(&mut self, curve: &[Dot]) {
        let ends = |at: usize| [curve[at], curve[(at + 1).min(curve.len() - 1)]];
        // How far each pixel is from the curve, and what the nearest piece does
        // to it: the pieces of one stroke do not cover one another.
        let mut over = vec![(f32::INFINITY, 0.0, 0.0); self.ink.len()];
        for [from, to] in (0..curve.len().max(2) - 1).map(ends) {
            let reach = from.half.max(to.half) + from.clear.max(to.clear) + 1.0;
            let span = |a: f32, b: f32, most: usize| {
                #[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "cut to the canvas, negative ones to 0")]
                let (first, last) = ((a.min(b) - reach) as usize, (a.max(b) + reach).ceil() as usize);
                first..last.min(most)
            };
            for y in span(from.y, to.y, self.height) {
                for x in span(from.x, to.x, self.width) {
                    let new = covered([from, to], (pixels(x) + 0.5, pixels(y) + 0.5));
                    let over = &mut over[y * self.width + x];
                    if new.0 < over.0 { *over = new; }
                }
            }
        }
        for (ink, (_, new, cut)) in self.ink.iter_mut().zip(over) { *ink = (*ink * (1.0 - cut)).max(new); }
    }
}

/// How far the line between two DOTS is from the pixel whose middle is at X, Y,
/// how much it inks that and how much of the rest of it it clears.
fn covered([from, to]: [Dot; 2], (x, y): (f32, f32)) -> (f32, f32, f32) {
    let (along, down) = (to.x - from.x, to.y - from.y);
    let long = along.mul_add(along, down * down);
    let part = if long > 0.0 { (x - from.x).mul_add(along, (y - from.y) * down) / long } else { 0.0 };
    let near = from.towards(to, part.clamp(0.0, 1.0));
    let away = (x - near.x).hypot(y - near.y);
    // Across the line there, or from its end.
    let (over, up) = if away > 0.01 { ((x - near.x) / away, (y - near.y) / away) } else if long > 0.0 { (down / long.sqrt(), along / long.sqrt()) } else { (1.0, 0.0) };
    let within = |half: f32| (before((over, up), away + half) - before((over, up), away - half)).max(0.0);
    (away, near.ink * within(near.half), within(near.half + near.clear) - within(near.half))
}

/// How much of a pixel's square is before a straight edge FAR beyond its
/// middle in the direction ACROSS, which is one long: its exact area.
fn before(across: (f32, f32), far: f32) -> f32 {
    let (wide, narrow) = (across.0.abs().max(across.1.abs()), across.0.abs().min(across.1.abs()));
    let (corner, side) = (f32::midpoint(wide, narrow), (wide - narrow) / 2.0);
    let beyond = if far.abs() >= corner { 0.0 }
        else if far.abs() <= side { return far.mul_add(1.0 / wide, 0.5) }
        else { (corner - far.abs()).powi(2) / (2.0 * wide * narrow) };
    if far < 0.0 { beyond } else { 1.0 - beyond }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::film::tests::grid;
    use crate::{Cell, Film, Sketch};
    use std::time::Duration;

    fn stroke(clear: f64, points: &[[f64; 4]]) -> Stroke {
        Stroke::new(clear, points.iter().map(|&point| Point::new(point).unwrap()).collect()).unwrap()
    }

    /// COLUMNS of STROKES in cells WIDTH by HEIGHT.
    fn print(strokes: &[Stroke], columns: u32, (width, height): (u32, u32)) -> Vec<f32> {
        drawn(strokes, (columns * width, height), width).into_iter().map(f32::from).collect()
    }

    /// Lines at any slope, a dot and a wave: each pixel has as much ink as the shape
    /// covers of it, which is what makes an edge look smooth. Told by the same
    /// picture sixteen times as fine.
    #[test]
    fn a_pixel_takes_as_much_ink_as_is_covered_of_it() {
        const FINE: u32 = 16;
        let wave: Vec<_> = (-4..=20).map(|at| f64::from(at) / 8.0).map(|x| [x, 0.4 * (3.0 * x).sin(), 0.17, 1.0]).collect();
        // Beyond the cells at both ends: a point's round end is only nearly so.
        let shapes = [vec![[-0.5, -0.2, 0.17, 1.0], [2.5, 0.2, 0.17, 1.0]], vec![[-0.5, -2.0, 0.17, 1.0], [2.5, 2.0, 0.17, 1.0]],
                      vec![[0.8, 3.0, 0.05, 1.0], [1.0, -3.0, 0.05, 1.0]], vec![[1.0, 0.0, 0.9, 0.5]], wave];
        for (nth, shape) in shapes.iter().enumerate() {
            let shape = [stroke(0.0, shape)];
            for cell in [(11, 27), (7, 15)] {
                let (coarse, fine) = (print(&shape, 2, cell), print(&shape, 2, (cell.0 * FINE, cell.1 * FINE)));
                let (wide, side) = (2 * cell.0 as usize, FINE as usize);
                for (at, &ink) in coarse.iter().enumerate() {
                    let (x, y) = (at % wide * side, at / wide * side);
                    let sum: f32 = (0..side * side).map(|part| fine[(y + part / side) * wide * side + x + part % side]).sum();
                    let covered = sum / pixels(side * side);
                    assert!((ink - covered).abs() < 8.0, "shape {nth} in {cell:?}, pixel {at}: {ink} for {covered}");
                }
            }
        }
    }

    /// In front it parts what it crosses, and at its ends it goes on as that.
    #[test]
    fn a_stroke_parts_what_it_crosses_and_not_what_it_joins() {
        let behind = stroke(0.0, &[[0.1, 0.0, 0.2, 1.0], [3.9, 0.0, 0.2, 1.0]]);
        let (across, along) = (stroke(0.2, &[[2.0, -1.0, 0.2, 1.0], [2.0, 1.0, 0.2, 1.0]]), stroke(0.2, &[[2.0, 0.0, 0.2, 1.0], [3.9, 0.0, 0.2, 1.0]]));
        let line = |front: &Stroke| {
            let ink = print(&[behind.clone(), front.clone()], 4, (20, 50));
            ink[25 * 80..][..80].to_vec()
        };
        let crossed = line(&across);
        assert_eq!([33, 36, 40, 43, 47].map(|x| crossed[x] > 127.0), [true, false, true, false, true], "{crossed:?}");
        assert!(line(&along)[4..76].iter().all(|&ink| ink > 254.0), "{:?}", line(&along));
    }

    /// Only the columns whose strokes change wake a window that shows them.
    #[test]
    fn a_film_changes_where_its_strokes_do() {
        let still = stroke(0.0, &[[2.5, 0.0, 0.2, 1.0]]);
        let sketch = |x: f64| Sketch { hold: Duration::from_millis(100), strokes: vec![still.clone(), stroke(0.0, &[[x, 0.0, 0.2, 1.0]])] };
        let film = Film::sketched(4, vec![sketch(0.4), sketch(0.4), sketch(0.6)], 2).unwrap();
        assert_eq!((film.pictures(), film.still()), (2, 1));
        let change = |visible| film.at(grid(60, 33), 0, visible).1.map(|change| change.next);
        assert_eq!([change(0b0001), change(0b1110)], [Some(6), None]);
        let print = film.print(Cell { width: 8, height: 16 }).unwrap();
        assert_ne!(print.picture(0), print.picture(1));
    }

    #[test]
    fn strokes_are_read_as_written_and_nothing_else_is() {
        let strokes = vec![stroke(0.1, &[[0.0, -1.5, 0.17, 0.75], [15.9, 2.0, 0.0, 0.0]]), stroke(0.0, &[[1.0, 0.0, 0.1, 1.0]])];
        let mut bytes = vec![];
        for stroke in &strokes { stroke.write(&mut bytes); }
        assert_eq!(Stroke::read(&bytes), Some(strokes));
        for end in (1..bytes.len()).filter(|&end| end != HEAD + 2 * POINT) { assert_eq!(Stroke::read(&bytes[..end]), None, "{end} bytes"); }
        assert_eq!(Stroke::read(&[0; HEAD]), None);
    }
}
