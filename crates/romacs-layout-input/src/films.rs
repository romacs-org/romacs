//! Which of a window's characters show a film.
use romacs_motion::Film;
use std::ops::Range;
use std::sync::Arc;

/// Characters of one line that show FILM, the first its column COLUMN and
/// each one after it the next, round again past the film's last. Every
/// character counts, also one that no picture can show in.
#[derive(Clone, Debug, PartialEq, Eq, romacs_snapshot::Snapshot)]
pub struct FilmRun {
    pub bytes: Range<usize>,
    pub film: Arc<Film>,
    pub column: u32,
}

impl FilmRun {
    /// The part of it from byte FROM on, in TEXT.
    #[must_use]
    pub fn past(&self, text: &str, from: usize) -> Self {
        let start = from.max(self.bytes.start);
        let passed = text[self.bytes.start..start].chars().count();
        Self { bytes: start..self.bytes.end, film: self.film.clone(), column: self.film.column(self.column as usize + passed) }
    }
}
