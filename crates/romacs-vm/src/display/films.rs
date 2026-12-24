//! The films a window's text shows. A walk notes the text it reads under a
//! `romacs-film` property (`Marks`), which it finds where it reads a face;
//! what was noted then becomes runs of films (`Vm::film_runs`).
use super::{ByteOffset, Result, Value, Vm};
use crate::properties::Key;
use crate::store_val::store_key;
use romacs_layout_input::FilmRun;
use rustc_hash::FxHashMap;
use std::ops::Range;
use std::sync::Arc;

/// Text shown as itself under one `romacs-film` property: its display
/// bytes, and the buffer byte the first shows.
pub(super) struct Marked {
    film: Value,
    display: Range<usize>,
    buffer: usize,
    /// The walk read the text before it, which is of another mark or none.
    starts: bool,
}

/// What a walk shows as itself of the text it reads, as far as films go.
#[derive(Default)]
pub(super) struct Marks {
    list: Vec<Marked>,
    /// The buffer byte the walk's last text ends at.
    read: Option<usize>,
}

impl Marks {
    /// Note the text at display bytes DISPLAY, which is the buffer's from
    /// byte BUFFER, under the property FILM.
    pub(super) fn note(&mut self, film: Value, display: Range<usize>, buffer: usize) {
        let follows = self.read.replace(buffer + display.len()) == Some(buffer);
        if film == Value::NIL { return; }
        let last = self.list.last_mut().filter(|last| last.film == film && last.buffer + last.display.len() == buffer);
        let starts = follows && last.is_none();
        match last {
            Some(last) if last.display.end == display.start => last.display.end = display.end,
            _ => self.list.push(Marked { film, display, buffer, starts }),
        }
    }
}

/// The films the last windows showed, by the compiled definition each was
/// read from: only as long as no collection could move or free one.
#[derive(Default, romacs_snapshot::Snapshot)]
pub(super) struct Films {
    collections: u64,
    read: FxHashMap<u64, Option<Arc<romacs_motion::Film>>>,
    /// Those read before the last collection, by id: a definition read
    /// again gives the film the windows have.
    before: FxHashMap<u64, Arc<romacs_motion::Film>>,
}

impl Films {
    /// Forget which definition each was read from after COLLECTIONS.
    fn collected(&mut self, collections: u64) {
        if self.collections == collections { return; }
        self.collections = collections;
        self.before = self.read.drain().filter_map(|(_, film)| film.map(|film| (film.id(), film))).collect();
    }

    /// FILM, as it was read before the last collection if it was.
    fn known(&self, film: romacs_motion::Film) -> Arc<romacs_motion::Film> {
        self.before.get(&film.id()).filter(|before| ***before == film).cloned().unwrap_or_else(|| Arc::new(film))
    }
}

/// The runs of FILMS in display bytes FROM..TO, counted from FROM, which
/// starts a line.
pub(super) fn within(films: &[FilmRun], from: usize, to: usize) -> Vec<FilmRun> {
    films.iter().filter(|run| (from..to).contains(&run.bytes.start))
        .map(|run| FilmRun { bytes: run.bytes.start - from..run.bytes.end.min(to) - from, ..run.clone() }).collect()
}

impl Vm {
    /// The runs of films that MARKS, of BUFFER's text shown in UTF8, show.
    pub(super) fn film_runs(&mut self, buffer: Value, marks: Marks, utf8: &str) -> Result<Vec<FilmRun>> {
        let mut runs = vec![];
        for Marked { film, display, buffer: at, starts } in marks.list {
            let Some(film) = self.film(film)? else { continue };
            let mut column = if starts { 0 } else { film.column(self.marked_before(buffer, at)?) };
            let mut start = display.start;
            // A line starts the film again.
            for line in utf8[display].split('\n') {
                let bytes = start..start + line.len();
                start = bytes.end + 1;
                if !bytes.is_empty() { runs.push(FilmRun { bytes, film: film.clone(), column }); }
                column = 0;
            }
        }
        Ok(runs)
    }

    /// How many characters are before byte AT of BUFFER on its line and
    /// under the same `romacs-film`, whatever hides them.
    fn marked_before(&self, buffer: Value, at: usize) -> Result<usize> {
        let text = self.shown_text(buffer)?.body();
        let line = text.byte_of_line(text.line_of_byte(ByteOffset(at))?)?.0;
        let (start, _) = self.shown_text(buffer)?.store().props()
            .single_prop_change(romacs_store::Dir::Backward, at + 1, line, store_key(Key::ROMACS_FILM));
        Ok(text.char_of_byte(ByteOffset(at))?.0 - text.char_of_byte(ByteOffset(start))?.0)
    }

    /// The film the symbol NAME is defined as; none when it is not one.
    fn film(&mut self, name: Value) -> Result<Option<Arc<romacs_motion::Film>>> {
        if Key::of(name).is_none() { return Ok(None); }
        let compiled = self.symbol_property(name, Key::ROMACS_FILM.symbol())?;
        let films = &mut self.display_state.films;
        films.collected(self.gc.stats.collections);
        if let Some(film) = films.read.get(&compiled.0) { return Ok(film.clone()); }
        let film = crate::prim::prims::film::read(self, compiled).map(|film| self.display_state.films.known(film));
        self.display_state.films.read.insert(compiled.0, film.clone());
        Ok(film)
    }
}
