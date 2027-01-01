//! Readers share one outstanding read per file. A changed buffer takes
//! precedence, and a fresh check never trusts a completed, abandoned ticket.
use super::{Fault, Leaf, Out, Value};
use crate::host;
use crate::text::FrozenText;
use crate::worker_jobs::{Ticket, Stop};
use romacs_core::bib::{Bibliography, Dialect};
use std::collections::HashMap;
use std::io;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::hash::{DefaultHasher, Hash, Hasher};
use romacs_core::fzf::Corpus;

#[derive(Default)]
pub(crate) struct References {
    files: HashMap<PathBuf, Slot>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Source {
    Buffer(u64, u64),
    Handler(i64),
    Disk { device: u64, inode: u64, size: u64, modified: (i64, i64), changed: (i64, i64), coding: Option<i64> },
}

fn stamp(path: &Path, coding: Option<i64>) -> io::Result<Source> {
    let m = host::metadata(path)?;
    if !m.file_type().is_file() { return Err(io::Error::other("Expected a regular bibliography file")); }
    Ok(Source::Disk { device: m.dev(), inode: m.ino(), size: m.len(), modified: (m.mtime(), m.mtime_nsec()), changed: (m.ctime(), m.ctime_nsec()), coding })
}

pub(crate) enum Content {
    Bib(Bibliography),
    Json(String),
}

struct Edition {
    revision: i64,
    bytes: usize,
    content: Arc<Content>,
    damaged: Vec<usize>,
}

type Answer = io::Result<Read>;

enum Read {
    Same,
    Decode(Source),
    Ready(Source, Edition),
}

fn disk_bytes(path: &Path, previous: Option<Source>, coding: Option<i64>, load: impl FnOnce(&Path) -> io::Result<Vec<u8>>)
    -> io::Result<Option<(Source, Vec<u8>)>> {
    let source = stamp(path, coding)?;
    if Some(source) == previous { return Ok(None); }
    let bytes = load(path)?;
    if source != stamp(path, coding)? { return Err(io::Error::other("Bibliography changed during read")); }
    Ok(Some((source, bytes)))
}

fn cancelled() -> io::Error { io::Error::other("Bibliography read cancelled") }

// A raw byte is one character in a multibyte buffer, even though its
// internal representation occupies two bytes. Never split it into two errors.
fn buffer_text(text: &FrozenText, fallback: bool, stop: Stop<'_>) -> io::Result<(String, Vec<usize>)> {
    let store = text.store_text();
    let mut result = String::with_capacity(store.len_bytes());
    let mut damaged = Vec::new();
    let mut line = 1;
    let chars = store.chars(0..store.len_bytes()).map_err(|_| io::Error::other("Invalid buffer range"))?;
    for (i, code) in chars.enumerate() {
        if i.is_multiple_of(16384) && stop() { return Err(cancelled()); }
        let ch = char::from_u32(code).filter(|c| *c != '\0' && (text.multibyte() || c.is_ascii()));
        if (ch.is_none() || (fallback && code > 127 && damaged.is_empty())) && damaged.last() != Some(&line) {
            damaged.push(line);
        }
        result.push(ch.unwrap_or(char::REPLACEMENT_CHARACTER));
        line += usize::from(ch == Some('\n'));
    }
    Ok((result, damaged))
}

// A JabRef "% Encoding:" comment is not a file-local coding setting.
fn coding_cookie(bytes: &[u8]) -> bool {
    let head = String::from_utf8_lossy(&bytes[..bytes.len().min(4096)]);
    let tail = String::from_utf8_lossy(&bytes[bytes.len().saturating_sub(4096)..]);
    let fields = |line: &str| line.split(';').any(|f| f.trim_start().starts_with("coding:"));
    head.lines().take(2).any(|line| line.split("-*-").nth(1).is_some_and(fields))
        || tail.split_once("Local Variables:").is_some_and(|(_, vars)| {
            vars.lines().any(|line| line.trim_start_matches(['%', ' ', '\t']).starts_with("coding:"))
        })
}

// Count characters, not bytes, as evidence for keeping the intact UTF-8.
// Record replacements here so a literal U+FFFD never counts as damage.
fn repair_utf8(bytes: &[u8], stop: Stop<'_>) -> io::Result<Option<(String, Vec<usize>)>> {
    let mut text = String::with_capacity(bytes.len());
    let mut lines = Vec::new();
    let (mut line, mut valid, mut bad) = (1, 0, 0);
    for chunk in bytes.utf8_chunks() {
        if stop() { return Err(cancelled()); }
        for (i, ch) in chunk.valid().chars().enumerate() {
            if i.is_multiple_of(16384) && stop() { return Err(cancelled()); }
            valid += usize::from(!ch.is_ascii());
            if ch == '\0' && lines.last() != Some(&line) { lines.push(line); }
            text.push(if ch == '\0' { char::REPLACEMENT_CHARACTER } else { ch });
            line += usize::from(ch == '\n');
        }
        if !chunk.invalid().is_empty() {
            if lines.last() != Some(&line) { lines.push(line); }
            bad += chunk.invalid().len();
            text.push(char::REPLACEMENT_CHARACTER);
        }
    }
    Ok((bad == 0 || valid > bad).then_some((text, lines)))
}

fn read_disk(path: &Path, previous: Option<Source>, coding: Option<i64>, stop: Stop<'_>) -> Answer {
    let Some((source, bytes)) = disk_bytes(path, previous, coding, |p| host::read_file(p))? else { return Ok(Read::Same) };
    if coding.is_some() { return Ok(Read::Decode(source)); }
    let bytes = match String::from_utf8(bytes) {
        Ok(text) if !text.contains('\0') => return index(path, source, text, vec![], stop),
        Ok(text) => text.into_bytes(),
        Err(e) if e.as_bytes().contains(&27) || coding_cookie(e.as_bytes()) => return Ok(Read::Decode(source)),
        Err(e) => e.into_bytes(),
    };
    match repair_utf8(&bytes, stop)? {
        Some((text, damaged)) => index(path, source, text, damaged, stop),
        None => Ok(Read::Decode(source)),
    }
}

fn index(path: &Path, source: Source, text: String, damaged: Vec<usize>, stop: Stop<'_>) -> Answer {
    if stop() { return Err(cancelled()); }
    let mut hash = DefaultHasher::new();
    text.hash(&mut hash);
    let revision = (hash.finish().cast_signed() & Value::MAX_FIXNUM).max(1);
    let bytes = text.len();
    let content = match path.extension().and_then(|s| s.to_str()) {
        Some("json") => Content::Json(text),
        Some("bib" | "bibtex") => {
            let dialect = if path.extension().is_some_and(|ext| ext == "bib") { Dialect::BibLatex } else { Dialect::BibTex };
            Content::Bib(Bibliography::parse_until(text, dialect, stop).ok_or_else(cancelled)?)
        }
        _ => return Err(io::Error::other("Expected .bib, .bibtex or .json")),
    };
    Ok(Read::Ready(source, Edition { revision, bytes, content: Arc::new(content), damaged }))
}

#[derive(Default)]
// CELL(Plain): the completion worker returns only native character buffers.
enum Index {
    #[default]
    Empty,
    Building(Ticket<Option<Corpus>>),
    Ready(Arc<Corpus>),
}

#[derive(Default)]
struct Slot {
    touched: Option<std::time::Instant>,
    source: Option<Source>,
    good: Option<Edition>,
    index: Index,
    error: Option<String>,
    broken: Vec<usize>,
    decode: Option<Source>,
    // CELL(Plain): a read returns owned data and never carries Lisp values.
    pending: Option<(Option<Source>, Ticket<Answer>)>,
}

impl Slot {
    fn accept(&mut self, answer: Answer) {
        let wanted = self.pending.take().and_then(|(source, _)| source);
        self.decode = None;
        match answer {
            Ok(Read::Ready(source, edition)) => {
                self.source = Some(source);
                self.broken.clear();
                if let Content::Bib(book) = edition.content.as_ref()
                    && book.entries.is_empty() && !book.problems.is_empty() && self.good.is_some() {
                    self.broken.clone_from(&book.problems);
                    self.error = Some("Malformed bibliography".into());
                    return;
                }
                self.error = None;
                if self.revision() != edition.revision { self.index = Index::Empty; }
                self.good = Some(edition);
            }
            Ok(Read::Same) => {}
            Ok(Read::Decode(source)) => self.decode = Some(source),
            Err(error) => {
                self.source = wanted;
                self.error = Some(error.to_string());
            }
        }
    }

    fn revision(&self) -> i64 { self.good.as_ref().map_or(0, |e| e.revision) }

    fn current(&self, wanted: Option<Source>) -> bool {
        match self.source {
            None => self.error.is_some() && wanted.is_none(),
            Some(Source::Buffer(..)) => self.source == wanted,
            Some(_) => wanted.is_none(),
        }
    }

    fn needs_read(&mut self, wanted: Option<Source>, refresh: bool) -> bool {
        if self.pending.as_ref().is_some_and(|(source, _)| *source != wanted) {
            self.pending = None;
        }
        if let Some((_, ticket)) = &self.pending {
            let Some(answer) = ticket.take() else { return false };
            if refresh && matches!(answer, Ok(Read::Decode(_))) {
                self.pending = None;
                return true;
            }
            self.accept(answer);
            if !refresh { return false; }
        }
        refresh || !self.current(wanted)
    }

    fn start(&mut self, path: PathBuf, wanted: Option<Source>, coding: Option<i64>,
             snapshot: Option<FrozenText>, fallback: bool) -> Result<(), Fault> {
        let previous = self.source;
        let decoded = self.decode.take();
        let pool = Leaf::directory_pool().ok_or_else(|| Fault::Error("File workers unavailable".into()))?;
        let ticket = pool.start(move |stop| {
            let Some(text) = snapshot else { return read_disk(&path, previous, coding, stop) };
            let source = wanted.or(decoded).ok_or_else(cancelled)?;
            if let Source::Disk { coding, .. } = source && stamp(&path, coding)? != source {
                return Err(io::Error::other("Bibliography changed during read"));
            }
            let (text, damaged) = buffer_text(&text, fallback, stop)?;
            index(&path, source, text, damaged, stop)
        }, || Err(io::Error::other("Bibliography worker failed"))).map_err(|e| Fault::Error(e.to_string()))?;
        self.pending = Some((wanted, ticket));
        Ok(())
    }
}

impl Leaf<'_> {
    pub(crate) fn reference_trim(&mut self, bytes: usize, idle: u64) -> Out {
        let files = &self.vm.references.files;
        let mut total: usize = files.values().filter_map(|s| s.good.as_ref()).map(|e| e.bytes).sum();
        if total <= bytes { return Ok(Value::NIL); }
        let now = host::monotonic();
        let mut oldest: Vec<_> = files.iter().filter_map(|(file, slot)| {
            if slot.decode.is_some() { return None; }
            let time = slot.touched?;
            (now.duration_since(time).as_secs() >= idle)
                .then(|| (time, file.clone(), slot.good.as_ref().map_or(0, |e| e.bytes)))
        }).collect();
        oldest.sort_unstable();
        let mut removed = vec![];
        for (_, path, size) in oldest {
            if total <= bytes { break; }
            self.vm.references.files.remove(&path);
            removed.push(self.file_name_value(path.as_os_str().as_encoded_bytes()));
            total -= size;
        }
        Ok(self.list(&removed))
    }

    fn reference_buffer(&mut self, buffer: Value) -> Result<Option<Source>, Fault> {
        if buffer == Value::NIL { return Ok(None); }
        let state = self.buffer_modification(buffer)?;
        if state.save_modiff >= state.modiff { return Ok(None); }
        let id = self.vm.assign_busy_buffer_id(buffer).ok_or_else(|| Fault::Wrong("bufferp", buffer))?;
        Ok(Some(Source::Buffer(id, state.chars_modiff)))
    }

    pub(crate) fn reference_sync(&mut self, file: Value, buffer: Value, mode: Value, coding: Value) -> Out {
        let path = self.file_name_path(file)?;
        let decoded = mode == self.intern("decoded");
        let handler = mode == self.intern("handler");
        let failure = (mode == self.intern("failed")).then(|| self.string_text(buffer)).transpose()?;
        let wanted = if decoded || failure.is_some() { None } else { self.reference_buffer(buffer)? };
        let refresh = (handler || mode == self.intern("refresh")) && wanted.is_none();
        let text = (decoded || mode != Value::NIL && wanted.is_some()).then(|| self.frozen_buffer_text(buffer)).transpose()?;
        let slot = self.vm.references.files.entry(path.clone()).or_default();
        slot.touched = Some(host::monotonic());
        // Only the caller that received Decode may perform file I/O.
        // Another turn can enter during insert-file-contents and must wait
        // for its owner to publish the snapshot or report an error.
        let decoding = slot.decode.is_some();
        if let Some(error) = failure {
            slot.pending = None;
            slot.accept(Err(io::Error::other(error)));
        } else if decoded {
            slot.start(path, None, None, text, coding == Value::TRUE)?;
        } else if !decoding && handler && refresh {
            let source = coding.integer_value().map(Source::Handler);
            if slot.needs_read(None, true) {
                slot.decode = source.filter(|s| slot.source != Some(*s));
            }
        } else if !decoding && mode != Value::NIL && slot.needs_read(wanted, refresh) {
            slot.start(path, wanted, coding.integer_value(), text, false)?;
        }
        let pending = slot.pending.is_some() || slot.decode.is_some() || !slot.current(wanted);
        let decode = Value::from_bool(!decoding && slot.decode.is_some());
        let revision = Value::integer(slot.revision()).map_err(Fault::Error)?;
        let damaged = Value::from_bool(slot.good.as_ref().is_some_and(|e| !e.damaged.is_empty()));
        let error = slot.error.clone().map_or(Value::NIL, |s| self.string(&s));
        Ok(self.plist(&[(":revision", revision), (":pending", Value::from_bool(pending)), (":error", error),
                        (":decode", decode), (":damaged", damaged)]))
    }

    pub(crate) fn reference_index(&mut self, file: Value, content: Arc<Content>,
        build: fn(&Content, Stop<'_>) -> Option<Corpus>) -> Result<Option<Arc<Corpus>>, Fault> {
        let path = self.file_name_path(file)?;
        let slot = self.vm.references.files.get_mut(&path).ok_or_else(|| Fault::Error("Stale bibliography".into()))?;
        match &slot.index {
            Index::Ready(corpus) => return Ok(Some(corpus.clone())),
            Index::Building(ticket) => {
                if let Some(result) = ticket.take() {
                    slot.index = Index::Empty;
                    let corpus = Arc::new(result.ok_or_else(|| Fault::Error("Indexing bibliography failed".into()))?);
                    slot.index = Index::Ready(corpus.clone());
                    return Ok(Some(corpus));
                }
            }
            Index::Empty => {
                let pool = Self::directory_pool().ok_or_else(|| Fault::Error("File workers unavailable".into()))?;
                let ticket = pool.start(move |stop| build(&content, stop), || None)
                    .map_err(|e| Fault::Error(e.to_string()))?;
                slot.index = Index::Building(ticket);
            }
        }
        Ok(None)
    }

    pub(crate) fn reference_problems(&self, file: Value, damaged: bool) -> Result<&[usize], Fault> {
        let path = self.file_name_path(file)?;
        let Some(slot) = self.vm.references.files.get(&path) else { return Ok(&[]) };
        if !damaged { return Ok(&slot.broken); }
        Ok(slot.good.as_ref().map_or(&[], |e| e.damaged.as_slice()))
    }

    pub(crate) fn reference_content(&self, file: Value, revision: Value) -> Result<Option<Arc<Content>>, Fault> {
        let path = self.file_name_path(file)?;
        if revision.integer_value() == Some(0) { return Ok(None); }
        let slot = self.vm.references.files.get(&path)
            .filter(|s| Some(s.revision()) == revision.integer_value())
            .ok_or_else(|| Fault::Error("Stale bibliography revision".into()))?;
        Ok(slot.good.as_ref().map(|e| e.content.clone()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    #[test]
    fn replacement_between_stat_and_read_or_before_refresh_rejects_the_snapshot() -> io::Result<()> {
        let mut file = tempfile::NamedTempFile::new()?;
        file.write_all(b"@book{k,title={old}}")?;
        let path = file.path().to_owned();
        let result = disk_bytes(&path, None, None, |path| {
            let bytes = host::read_file(path)?;
            file.write_all(b"\n@book{second}")?;
            Ok(bytes)
        });
        let (ticket, answer) = Ticket::promised(host::monotonic(), || Err(cancelled()), || Err(cancelled()))?;
        answer.keep(Ok(Read::Same));
        let mut slot = Slot { pending: Some((None, ticket)), ..Slot::default() };
        // A refresh after a quit has to check again even if the answer is ready.
        let fresh = slot.needs_read(None, true);
        assert_eq!((result.is_err(), fresh), (true, true));
        Ok(())
    }
}
