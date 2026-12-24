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

/// The films GLYPHS show, those of LINE's row that starts at byte START.
pub(crate) fn of_row(glyphs: &[RowGlyph], line: &LineText, start: usize) -> Vec<RowFilm> {
    let mut films: Vec<RowFilm> = vec![];
    let mut glyphs = glyphs.iter().enumerate().filter(|(_, glyph)| glyph.byte != RowGlyph::NO_BYTE).peekable();
    for run in past(line, start) {
        for (byte, ch, column) in run.characters(&line.text) {
            let byte = byte - start;
            while glyphs.next_if(|(_, glyph)| (glyph.byte as usize) < byte).is_some() {}
            let Some(&(at, glyph)) = glyphs.peek() else { return films };
            if glyph.byte as usize != byte || !takes_a_film(glyph, ch, line) { continue; }
            let at = u32::try_from(at).unwrap_or(u32::MAX);
            match films.last_mut() {
                Some(last) if last.continues(at, &run.film, column) => last.glyphs.end += 1,
                _ => films.push(RowFilm { glyphs: at..at + 1, film: run.film.clone(), column }),
            }
        }
    }
    films
}

/// Whether GLYPH is CH as itself, a text column wide to the nearest: not
/// its escape, its box, or a cell it shares with others.
fn takes_a_film(glyph: &RowGlyph, ch: char, line: &LineText) -> bool {
    let column = line.faces[usize::from(glyph.slot)].metrics.2;
    glyph.kind == RowKind::Char && glyph.look.ink() == RowInk::Face && glyph.ch == u32::from(ch)
        && (0.5..1.5).contains(&(glyph.width / column))
}
