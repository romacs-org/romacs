//! One outstanding read per file. A replacement drops its predecessor's
//! ticket before taking an answer, even when the previous job has finished.
use super::{Fault, Leaf, Out, Value};
use crate::host;
use crate::text::FrozenText;
use crate::worker_jobs::Ticket;
use romacs_core::bib::{Bibliography, Dialect};
use std::collections::HashMap;
use std::io;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::SystemTime;

#[derive(Default)]
pub(crate) struct References {
    files: HashMap<PathBuf, Slot>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Source {
    Buffer(u64, u64),
    Disk { device: u64, inode: u64, size: u64, modified: SystemTime },
}

fn stamp(path: &Path) -> io::Result<Source> {
    let m = host::metadata(path)?;
    if !m.is_file() { return Err(io::Error::other("Expected a regular bibliography file")); }
    Ok(Source::Disk { device: m.dev(), inode: m.ino(), size: m.len(), modified: m.modified()? })
}

pub(crate) enum Content {
    Bib(Bibliography),
    Json(String),
}

type Answer = io::Result<Option<(Source, Content)>>;

fn read(path: &Path, previous: Option<Source>, buffer: Option<(Source, FrozenText)>) -> Answer {
    let (source, bytes) = if let Some((source, text)) = buffer {
        let mut bytes = Vec::with_capacity(text.store_text().len_bytes());
        for block in text.internal_blocks() { bytes.extend_from_slice(&block); }
        (source, bytes)
    } else {
        let source = stamp(path)?;
        if Some(source) == previous { return Ok(None); }
        let bytes = host::read_file(path)?;
        if source != stamp(path)? { return Err(io::Error::other("Bibliography changed during read")); }
        (source, bytes)
    };
    let content = match path.extension().and_then(|s| s.to_str()) {
        Some("json") => Content::Json(String::from_utf8(bytes).map_err(io::Error::other)?),
        Some("bib") => Content::Bib(Bibliography::parse(bytes, Dialect::BibLatex)),
        Some("bibtex") => Content::Bib(Bibliography::parse(bytes, Dialect::BibTex)),
        _ => return Err(io::Error::other("Expected .bib, .bibtex or .json")),
    };
    Ok(Some((source, content)))
}

#[derive(Default)]
struct Slot {
    revision: i64,
    source: Option<Source>,
    good: Option<Arc<Content>>,
    error: Option<(Option<Source>, String)>,
    broken: Vec<usize>,
    // CELL(Plain)
    pending: Option<(Option<Source>, Ticket<Answer>)>,
}

impl Slot {
    fn accept(&mut self, answer: Answer) {
        let wanted = self.pending.take().and_then(|(source, _)| source);
        self.error = None;
        self.broken.clear();
        match answer {
            Ok(Some((source, content))) => {
                if let Content::Bib(book) = &content
                    && book.entries.is_empty() && !book.problems.is_empty() && self.good.is_some() {
                    self.broken.clone_from(&book.problems);
                    self.error = Some((wanted, "Malformed bibliography".into()));
                    return;
                }
                self.revision = (self.revision + 1).max(host::clock().duration_since(SystemTime::UNIX_EPOCH)
                    .ok().and_then(|time| i64::try_from(time.as_micros()).ok()).unwrap_or_default());
                self.source = Some(source);
                self.good = Some(Arc::new(content));
            }
            Ok(None) => {}
            Err(error) => self.error = Some((wanted, error.to_string())),
        }
    }

    fn current(&self, buffer: Option<Source>) -> bool {
        if let Some((wanted, _)) = &self.error { return *wanted == buffer; }
        match (self.source, buffer) {
            (Some(Source::Disk { .. }), None) => true,
            (Some(source), Some(wanted)) => source == wanted,
            _ => false,
        }
    }
}

impl Leaf<'_> {
    fn reference_buffer(&mut self, buffer: Value) -> Result<Option<Source>, Fault> {
        if buffer == Value::NIL { return Ok(None); }
        let state = self.buffer_modification(buffer)?;
        if state.save_modiff >= state.modiff { return Ok(None); }
        let id = self.vm.assign_busy_buffer_id(buffer).ok_or(Fault::Wrong("bufferp", buffer))?;
        Ok(Some(Source::Buffer(id, state.chars_modiff)))
    }

    pub(crate) fn reference_sync(&mut self, file: Value, buffer: Value, mode: Value) -> Out {
        let path = self.file_name_path(file)?;
        let wanted = self.reference_buffer(buffer)?;
        let refresh = mode == self.intern("refresh");
        let slot = self.vm.references.files.entry(path.clone()).or_default();
        if mode != Value::NIL {
            if slot.pending.as_ref().is_some_and(|(source, _)| *source != wanted) {
                slot.pending = None;
            }
            if let Some(answer) = slot.pending.as_ref().and_then(|(_, ticket)| ticket.take()) {
                slot.accept(answer);
            } else if slot.pending.is_none() && (!slot.current(wanted) || (refresh && wanted.is_none())) {
                let previous = slot.source;
                let text = wanted.map(|s| self.frozen_buffer_text(buffer).map(|t| (s, t))).transpose()?;
                let pool = Self::directory_pool().ok_or_else(|| Fault::Error("File workers unavailable".into()))?;
                let name = path.clone();
                let ticket = pool.start(move |_| read(&name, previous, text),
                    || Err(io::Error::other("Bibliography worker failed"))).map_err(|e| Fault::Error(e.to_string()))?;
                self.vm.references.files.entry(path.clone()).or_default().pending = Some((wanted, ticket));
            }
        }
        let slot = &self.vm.references.files[&path];
        let pending = slot.pending.is_some() || !slot.current(wanted);
        let revision = Value::integer(slot.revision).map_err(Fault::Error)?;
        let error = slot.error.clone().map_or(Value::NIL, |(_, s)| self.string(&s));
        Ok(self.plist(&[(":revision", revision), (":pending", Value::from_bool(pending)), (":error", error)]))
    }

    pub(crate) fn reference_broken(&self, file: Value) -> Result<&[usize], Fault> {
        let path = self.file_name_path(file)?;
        Ok(self.vm.references.files.get(&path).map_or(&[], |slot| slot.broken.as_slice()))
    }

    pub(crate) fn reference_content(&self, file: Value, revision: Value) -> Result<Option<Arc<Content>>, Fault> {
        let path = self.file_name_path(file)?;
        let slot = self.vm.references.files.get(&path)
            .filter(|s| Some(s.revision) == revision.integer_value())
            .ok_or_else(|| Fault::Error("Stale bibliography revision".into()))?;
        Ok(slot.good.clone())
    }
}
