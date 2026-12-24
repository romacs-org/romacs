//! Which glyphs of a frozen row show a film. Films change no glyph's
//! place, so nothing that wraps or measures reads them.
use crate::line::LineText;
use romacs_display_protocol::display_rows::{RowFilm, RowGlyph, RowInk, RowKind};
use romacs_layout_input::FilmRun;

/// The runs of LINE's films from byte FROM on, the first cut there.
pub(crate) fn past(line: &LineText, from: usize) -> impl Iterator<Item = FilmRun> + '_ {
    let first = line.films.partition_point(|run| run.bytes.end <= from);
    line.films[first..].iter().map(move |run| run.past(&line.text, from))
}

/// The first byte whose film, or column of it, differs between A and B, the
/// runs of two lines: where the shorter of two runs alike else ends.
pub(crate) fn first_difference(a: &[FilmRun], b: &[FilmRun]) -> usize {
    let same = a.iter().zip(b).take_while(|(a, b)| a == b).count();
    match (a.get(same), b.get(same)) {
        (Some(a), Some(b)) if (a.bytes.start, a.column, &a.film) == (b.bytes.start, b.column, &b.film) => a.bytes.end.min(b.bytes.end),
        (a, b) => a.into_iter().chain(b).map(|run| run.bytes.start).min().unwrap_or(usize::MAX),
    }
}

/// The films GLYPHS show, those of LINE's row that starts at byte START.
/// The glyphs are in the order they are seen in, which bidirectional text
/// has other than its bytes.
pub(crate) fn of_row(glyphs: &[RowGlyph], line: &LineText, start: usize) -> Vec<RowFilm> {
    let mut films: Vec<RowFilm> = vec![];
    if line.films.is_empty() { return films; }
    let mut place = Place::default();
    for (at, glyph) in (0..).zip(glyphs).filter(|(_, glyph)| glyph.byte != RowGlyph::NO_BYTE) {
        let byte = start + glyph.byte as usize;
        let Some(run) = run_at(&line.films, byte).filter(|_| takes_a_film(glyph, line, byte)) else { continue };
        let column = run.film.column(run.column as usize + place.go(&line.text, run.bytes.start, byte));
        match films.last_mut() {
            Some(last) if last.continues(at, &run.film, column) => last.glyphs.end += 1,
            _ => films.push(RowFilm { glyphs: at..at + 1, film: run.film.clone(), column }),
        }
    }
    films
}

/// The run of FILMS that has byte AT.
fn run_at(films: &[FilmRun], at: usize) -> Option<&FilmRun> {
    films.get(films.partition_point(|run| run.bytes.end <= at)).filter(|run| run.bytes.start <= at)
}

/// A byte of a text, and how many characters are before it from byte FROM.
#[derive(Default)]
struct Place { from: usize, byte: usize, nth: usize }

impl Place {
    /// How many characters TEXT has from byte FROM to byte AT: counted from
    /// where it was, so that neighbours in either direction are one step.
    fn go(&mut self, text: &str, from: usize, at: usize) -> usize {
        if self.from != from { *self = Self { from, byte: from, nth: 0 }; }
        self.nth = if at < self.byte { self.nth - text[at..self.byte].chars().count() } else { self.nth + text[self.byte..at].chars().count() };
        self.byte = at;
        self.nth
    }
}

/// Whether GLYPH is LINE's character at BYTE as itself, a text column wide
/// to the nearest: not its escape, its box, or a cell it shares with others.
fn takes_a_film(glyph: &RowGlyph, line: &LineText, byte: usize) -> bool {
    let column = line.faces[usize::from(glyph.slot)].metrics.2;
    glyph.kind == RowKind::Char && glyph.look.ink() == RowInk::Face
        && line.text.get(byte..).and_then(|rest| rest.chars().next()).is_some_and(|ch| glyph.ch == u32::from(ch))
        && (0.5..1.5).contains(&(glyph.width / column))
}
