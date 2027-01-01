//! One outstanding read per file. A replacement drops its predecessor's
//! ticket before taking an answer, even when the previous job has finished.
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
    serial: i64,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Source {
    Buffer(u64, u64),
    Decoded(u64),
    Disk { device: u64, inode: u64, size: u64, modified: (i64, i64), changed: (i64, i64) },
}

fn stamp(path: &Path) -> io::Result<Source> {
    let m = host::metadata(path)?;
    if !m.file_type().is_file() { return Err(io::Error::other("Expected a regular bibliography file")); }
    Ok(Source::Disk { device: m.dev(), inode: m.ino(), size: m.len(), modified: (m.mtime(), m.mtime_nsec()), changed: (m.ctime(), m.ctime_nsec()) })
}

pub(crate) enum Content {
    Bib(Bibliography),
    Json(String),
}

type Answer = io::Result<Read>;

enum Read {
    Same,
    Decode,
    Ready(Source, Arc<Content>),
}

fn disk_bytes(path: &Path, previous: Option<Source>, load: impl FnOnce(&Path) -> io::Result<Vec<u8>>)
    -> io::Result<Option<(Source, Vec<u8>)>> {
    let source = stamp(path)?;
    if Some(source) == previous { return Ok(None); }
    let bytes = load(path)?;
    if source != stamp(path)? { return Err(io::Error::other("Bibliography changed during read")); }
    Ok(Some((source, bytes)))
}

fn marked_encoding(bytes: &[u8]) -> bool {
    bytes.starts_with(b"\xfe\xff") || bytes.starts_with(b"\xff\xfe")
        || bytes[..bytes.len().min(3072)].windows(7).any(|s| s.eq_ignore_ascii_case(b"coding:"))
}

fn cancelled() -> io::Error { io::Error::other("Bibliography read cancelled") }

fn read(path: &Path, previous: Option<Source>, wanted: Option<Source>, text: Option<FrozenText>, stop: Stop<'_>) -> Answer {
    let (source, bytes) = if let Some(text) = text {
        let mut bytes = Vec::with_capacity(text.store_text().len_bytes());
        for block in text.internal_blocks() {
            if stop() { return Err(cancelled()); }
            bytes.extend_from_slice(&block);
        }
        let source = wanted.unwrap_or_else(|| {
            let mut hash = DefaultHasher::new();
            bytes.hash(&mut hash);
            Source::Decoded(hash.finish())
        });
        if Some(source) == previous { return Ok(Read::Same); }
        if std::str::from_utf8(&bytes).is_err() { return Err(io::Error::other("Undecodable bibliography text")); }
        (source, bytes)
    } else {
        let Some((source, bytes)) = disk_bytes(path, previous, |p| host::read_file(p))? else { return Ok(Read::Same) };
        if marked_encoding(&bytes) { return Ok(Read::Decode); }
        if bytes.contains(&0) || std::str::from_utf8(&bytes).is_err() {
            return Err(io::Error::other("Undecodable bibliography: specify a file coding system"));
        }
        (source, bytes)
    };
    if stop() { return Err(cancelled()); }
    let content = match path.extension().and_then(|s| s.to_str()) {
        Some("json") => Content::Json(String::from_utf8(bytes).map_err(io::Error::other)?),
        Some("bib" | "bibtex") => {
            let dialect = if path.extension().is_some_and(|ext| ext == "bib") { Dialect::BibLatex } else { Dialect::BibTex };
            Content::Bib(Bibliography::parse_until(bytes, dialect, stop).ok_or_else(cancelled)?)
        }
        _ => return Err(io::Error::other("Expected .bib, .bibtex or .json")),
    };
    Ok(Read::Ready(source, Arc::new(content)))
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
    revision: i64,
    source: Option<Source>,
    good: Option<Arc<Content>>,
    index: Index,
    error: Option<(Option<Source>, String)>,
    broken: Vec<usize>,
    decode: bool,
    // CELL(Plain): a read returns owned data and never carries Lisp values.
    pending: Option<(Option<Source>, Ticket<Answer>)>,
}

impl Slot {
    fn accept(&mut self, answer: Answer, serial: &mut i64) {
        let wanted = self.pending.take().and_then(|(source, _)| source);
        self.error = None;
        self.broken.clear();
        self.decode = false;
        match answer {
            Ok(Read::Ready(source, content)) => {
                if let Content::Bib(book) = content.as_ref()
                    && book.entries.is_empty() && !book.problems.is_empty() && self.good.is_some() {
                    self.broken.clone_from(&book.problems);
                    self.error = Some((wanted, "Malformed bibliography".into()));
                    return;
                }
                *serial += 1;
                self.revision = *serial;
                self.source = Some(source);
                self.good = Some(content);
                self.index = Index::Empty;
            }
            Ok(Read::Same) => {}
            Ok(Read::Decode) => self.decode = true,
            Err(error) => self.error = Some((wanted, error.to_string())),
        }
    }

    fn current(&self, buffer: Option<Source>) -> bool {
        if let Some((wanted, _)) = &self.error { return *wanted == buffer; }
        match (self.source, buffer) {
            (Some(Source::Disk { .. } | Source::Decoded(_)), None) => true,
            (Some(source), Some(wanted)) => source == wanted,
            _ => false,
        }
    }

    fn needs_read(&mut self, wanted: Option<Source>, refresh: bool, serial: &mut i64) -> bool {
        if refresh || self.pending.as_ref().is_some_and(|(source, _)| *source != wanted) {
            self.pending = None;
            self.decode = false;
        }
        if let Some(answer) = self.pending.as_ref().and_then(|(_, ticket)| ticket.take()) {
            self.accept(answer, serial);
            return false;
        }
        self.pending.is_none() && (refresh || !self.current(wanted))
    }
}

impl Leaf<'_> {
    fn reference_buffer(&mut self, buffer: Value) -> Result<Option<Source>, Fault> {
        if buffer == Value::NIL { return Ok(None); }
        let state = self.buffer_modification(buffer)?;
        if state.save_modiff >= state.modiff { return Ok(None); }
        let id = self.vm.assign_busy_buffer_id(buffer).ok_or_else(|| Fault::Wrong("bufferp", buffer))?;
        Ok(Some(Source::Buffer(id, state.chars_modiff)))
    }

    pub(crate) fn reference_sync(&mut self, file: Value, buffer: Value, mode: Value) -> Out {
        let path = self.file_name_path(file)?;
        if mode == self.intern("release") {
            self.vm.references.files.remove(&path);
            return Ok(Value::NIL);
        }
        let decoded = mode == self.intern("decoded");
        let failed = (mode == self.intern("failed")).then(|| self.string_text(buffer)).transpose()?;
        let wanted = if decoded || failed.is_some() { None } else { self.reference_buffer(buffer)? };
        let refresh = decoded || (mode == self.intern("refresh") && wanted.is_none());
        let refs = &mut self.vm.references;
        if mode == Value::NIL && !refs.files.contains_key(&path) {
            return Ok(self.plist(&[(":revision", Value::integer(0).map_err(Fault::Error)?), (":pending", Value::TRUE)]));
        }
        let slot = refs.files.entry(path.clone()).or_default();
        if let Some(error) = failed {
            slot.pending = None;
            slot.accept(Err(io::Error::other(error)), &mut refs.serial);
        } else if mode != Value::NIL && slot.needs_read(wanted, refresh, &mut refs.serial) {
            let previous = slot.source;
            let text = (decoded || wanted.is_some()).then(|| self.frozen_buffer_text(buffer)).transpose()?;
            let pool = Self::directory_pool().ok_or_else(|| Fault::Error("File workers unavailable".into()))?;
            let name = path.clone();
            let ticket = pool.start(move |stop| read(&name, previous, wanted, text, stop),
                || Err(io::Error::other("Bibliography worker failed"))).map_err(|e| Fault::Error(e.to_string()))?;
            self.vm.references.files.entry(path.clone()).or_default().pending = Some((wanted, ticket));
        }
        let slot = &self.vm.references.files[&path];
        let pending = slot.pending.is_some() || slot.decode || !slot.current(wanted);
        let decode = Value::from_bool(slot.decode);
        let revision = Value::integer(slot.revision).map_err(Fault::Error)?;
        let error = slot.error.clone().map_or(Value::NIL, |(_, s)| self.string(&s));
        Ok(self.plist(&[(":revision", revision), (":pending", Value::from_bool(pending)), (":error", error), (":decode", decode)]))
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

    pub(crate) fn reference_broken(&self, file: Value) -> Result<&[usize], Fault> {
        let path = self.file_name_path(file)?;
        Ok(self.vm.references.files.get(&path).map_or(&[], |slot| slot.broken.as_slice()))
    }

    pub(crate) fn reference_content(&self, file: Value, revision: Value) -> Result<Option<Arc<Content>>, Fault> {
        let path = self.file_name_path(file)?;
        if revision.integer_value() == Some(0) { return Ok(None); }
        let slot = self.vm.references.files.get(&path)
            .filter(|s| Some(s.revision) == revision.integer_value())
            .ok_or_else(|| Fault::Error("Stale bibliography revision".into()))?;
        Ok(slot.good.clone())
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
        let result = disk_bytes(&path, None, |path| {
            let bytes = host::read_file(path)?;
            file.write_all(b"\n@book{second}")?;
            Ok(bytes)
        });
        let (ticket, answer) = Ticket::promised(host::monotonic(), || Err(cancelled()), || Err(cancelled()))?;
        answer.keep(Ok(Read::Same));
        let mut slot = Slot { pending: Some((None, ticket)), ..Slot::default() };
        // A refresh after a quit has to check again even if the answer is ready.
        let fresh = slot.needs_read(None, true, &mut 0);
        assert_eq!((result.is_err(), fresh), (true, true));
        Ok(())
    }
}
