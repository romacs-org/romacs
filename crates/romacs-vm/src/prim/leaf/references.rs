//! An explicit reader parks on a read of its own (`job_wait.rs`), so no
//! other reader can fail it or hand it older text. A slot holds what was
//! published, newest request first, and one read for those who only look.
use super::{Fault, Leaf, Out, Value};
use super::job_wait::Parked;
use crate::prim::{Next, Step};
use crate::host;
use crate::text::FrozenText;
use crate::worker_jobs::{JobTickets, Pool, Stop, Ticket};
use romacs_core::bib::{Bibliography, Dialect};
use std::collections::HashMap;
use std::io;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::hash::{DefaultHasher, Hash, Hasher};
use romacs_core::fzf::Corpus;

// A blocked open must leave directory work (including shutdown) runnable.
fn bibliography_pool() -> Option<&'static Pool> {
    static POOL: std::sync::OnceLock<Option<Pool>> = std::sync::OnceLock::new();
    POOL.get_or_init(|| Pool::new("bibliography", 2)).as_ref()
}

#[derive(Default)]
pub(crate) struct References {
    files: HashMap<PathBuf, Slot>,
    // A worker may outlive eviction. Remember the greatest publication
    // lost, without retaining paths or asking readers to pin their files.
    evicted: i64,
    // CELL(Plain): a read returns owned data and never carries Lisp values.
    waits: JobTickets<Answer>,
}

/// What a text was read from: a buffer and its tick, or a file's stamp.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Source {
    Buffer(u64, u64),
    File(i64),
}

fn fixnum(value: &impl Hash) -> i64 {
    let mut hash = DefaultHasher::new();
    value.hash(&mut hash);
    (hash.finish().cast_signed() & Value::MAX_FIXNUM).max(1)
}

fn stamp(path: &Path, coding: Option<i64>) -> io::Result<i64> {
    let m = host::metadata(path)?;
    if !m.file_type().is_file() { return Err(io::Error::other("Expected a regular bibliography file")); }
    Ok(fixnum(&(m.dev(), m.ino(), m.len(), m.mtime(), m.mtime_nsec(), m.ctime(), m.ctime_nsec(), coding)))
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

pub(crate) struct Answer(io::Result<Read>);

enum Read {
    Same(i64),
    Decode(i64),
    Ready(Source, Edition),
}

/// What a read starts from.
enum Input {
    File { previous: Option<Source>, coding: Option<i64> },
    Text { source: Source, text: FrozenText, fallback: bool },
}

impl Input {
    fn read(self, path: &Path, stop: Stop<'_>) -> Answer {
        Answer(match self {
            Input::File { previous, coding } => read_disk(path, previous, coding, stop),
            Input::Text { source, text, fallback } => buffer_text(&text, fallback, stop)
                .and_then(|(text, damaged)| index(path, source, text, damaged, stop)),
        })
    }
}

impl Answer {
    fn panicked() -> Self { Answer(Err(io::Error::other("Bibliography worker failed"))) }
}

fn disk_bytes(path: &Path, coding: Option<i64>, source: i64, load: impl FnOnce(&Path) -> io::Result<Vec<u8>>) -> io::Result<Vec<u8>> {
    let bytes = load(path)?;
    if source != stamp(path, coding)? { return Err(io::Error::other("Bibliography changed during read")); }
    Ok(bytes)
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

fn read_disk(path: &Path, previous: Option<Source>, coding: Option<i64>, stop: Stop<'_>) -> io::Result<Read> {
    let stamp = stamp(path, coding)?;
    let source = Source::File(stamp);
    if previous == Some(source) { return Ok(Read::Same(stamp)); }
    let bytes = disk_bytes(path, coding, stamp, |p| host::read_file(p))?;
    if coding.is_some() { return Ok(Read::Decode(stamp)); }
    let bytes = match String::from_utf8(bytes) {
        Ok(text) if !text.contains('\0') => return index(path, source, text, vec![], stop),
        Ok(text) => text.into_bytes(),
        Err(e) if e.as_bytes().contains(&27) || coding_cookie(e.as_bytes()) => return Ok(Read::Decode(stamp)),
        Err(e) => e.into_bytes(),
    };
    match repair_utf8(&bytes, stop)? {
        Some((text, damaged)) => index(path, source, text, damaged, stop),
        None => Ok(Read::Decode(stamp)),
    }
}

fn index(path: &Path, source: Source, text: String, damaged: Vec<usize>, stop: Stop<'_>) -> io::Result<Read> {
    if stop() { return Err(cancelled()); }
    let revision = fixnum(&text);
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

// A buffer can disappear before its next poll, or quit while building
// the completion index. Keep the answer for other readers, never its fd.
// CELL(Generic)
enum CachedJob<T> {
    Running(Ticket<T>),
    Ready(T),
}

impl<T> CachedJob<T> {
    fn reap(&mut self) {
        if let Self::Running(ticket) = self && let Some(answer) = ticket.take() {
            *self = Self::Ready(answer);
        }
    }
}

type BuiltIndex = Option<Arc<Corpus>>;

struct Failure {
    asked: i64,
    text: String,
    lines: Vec<usize>,
}

struct Background {
    asked: i64,
    wanted: Option<Source>,
    // CELL(Plain)
    job: CachedJob<Answer>,
}

#[derive(Default)]
struct Slot {
    touched: Option<std::time::Instant>,
    /// What GOOD, or the malformed text that failed after it, was read from.
    source: Option<Source>,
    good: Option<Edition>,
    /// When GOOD was asked for. Text asked for earlier never replaces it.
    asked: i64,
    // CELL(Plain): the completion worker returns only native character buffers.
    index: Option<CachedJob<BuiltIndex>>,
    failure: Option<Failure>,
    background: Option<Background>,
}

/// What a reader does with its answer.
#[derive(Debug, PartialEq)]
enum Outcome {
    /// The slot holds text no older than its request, unless it failed.
    Done(Option<String>),
    /// Lisp must decode the file with this stamp.
    Decode(i64, i64),
    /// The text it was compared with is gone.
    Again,
}

impl Slot {
    fn reap(&mut self) {
        if let Some(read) = &mut self.background { read.job.reap(); }
        if let Some(index) = &mut self.index { index.reap(); }
    }

    fn bytes(&self) -> usize {
        let pending = match self.background.as_ref().map(|read| &read.job) {
            Some(CachedJob::Ready(Answer(Ok(Read::Ready(_, edition))))) => edition.bytes,
            _ => 0,
        };
        let errors = self.failure.as_ref().map_or(0, |f| f.text.len() + size_of_val(f.lines.as_slice()));
        self.good.as_ref().map_or(size_of::<Self>(), |e| e.bytes.max(1)) + pending + errors
    }

    fn accept(&mut self, asked: i64, wanted: Option<Source>, answer: Answer) -> Outcome {
        match answer.0 {
            _ if self.asked > asked => Outcome::Done(None),
            Ok(Read::Same(stamp) | Read::Decode(stamp)) if self.source == Some(Source::File(stamp)) =>
                self.reuse(asked),
            Ok(Read::Same(_)) => Outcome::Again,
            Ok(Read::Decode(stamp)) => Outcome::Decode(asked, stamp),
            Ok(Read::Ready(source, edition)) => self.publish(asked, source, edition),
            Err(error) => self.fail(asked, wanted, error.to_string(), vec![]),
        }
    }

    // A hit on an unchanged stamp is a successful check too. An older
    // worker must not be able to publish over it when it finishes.
    fn reuse(&mut self, asked: i64) -> Outcome {
        if let Some(failure) = &mut self.failure {
            failure.asked = failure.asked.max(asked);
        } else {
            self.asked = self.asked.max(asked);
        }
        Outcome::Done(self.error())
    }

    fn publish(&mut self, asked: i64, source: Source, edition: Edition) -> Outcome {
        if let Content::Bib(book) = edition.content.as_ref()
            && book.entries.is_empty() && !book.problems.is_empty() && self.good.is_some() {
            return self.fail(asked, Some(source), "Malformed bibliography".into(), book.problems.clone());
        }
        if self.revision() != edition.revision { self.index = None; }
        self.good = Some(edition);
        self.asked = asked;
        if self.failure.as_ref().is_none_or(|f| f.asked < asked) {
            self.failure = None;
            self.source = Some(source);
        }
        Outcome::Done(None)
    }

    fn fail(&mut self, asked: i64, source: Option<Source>, text: String, lines: Vec<usize>) -> Outcome {
        if self.failure.as_ref().is_none_or(|f| f.asked < asked) {
            self.source = source;
            self.failure = Some(Failure { asked, text: text.clone(), lines });
        }
        Outcome::Done(Some(text))
    }

    fn error(&self) -> Option<String> { self.failure.as_ref().map(|f| f.text.clone()) }

    fn revision(&self) -> i64 { self.good.as_ref().map_or(0, |e| e.revision) }

    fn current(&self, wanted: Option<Source>) -> bool {
        match self.source {
            None => self.failure.is_some() && wanted.is_none(),
            Some(Source::Buffer(..)) => self.source == wanted,
            Some(Source::File(_)) => wanted.is_none(),
        }
    }

    /// None means start a job. Leave a matching, unfinished ticket alone.
    fn poll(&mut self, wanted: Option<Source>, refresh: bool) -> Option<Outcome> {
        if let Some(mut read) = self.background.take().filter(|read| read.wanted == wanted) {
            read.job.reap();
            let CachedJob::Ready(answer) = read.job else {
                self.background = Some(read);
                return Some(Outcome::Done(None));
            };
            match self.accept(read.asked, wanted, answer) {
                decode @ Outcome::Decode(..) => return Some(decode),
                Outcome::Again => return None,
                Outcome::Done(_) => {}
            }
        }
        (self.current(wanted) && !(refresh && wanted.is_none())).then_some(Outcome::Done(None))
    }
}

impl Leaf<'_> {
    pub(crate) fn reference_trim(&mut self, bytes: usize, idle: u64) -> Out {
        let files = &mut self.vm.references.files;
        let mut total = 0;
        for slot in files.values_mut() {
            slot.reap();
            total += slot.bytes();
        }
        if total <= bytes { return Ok(Value::NIL); }
        let now = host::monotonic();
        let mut oldest: Vec<_> = files.iter().filter_map(|(file, slot)| {
            let time = slot.touched?;
            (now.duration_since(time).as_secs() >= idle)
                .then(|| (time, file.clone(), slot.bytes()))
        }).collect();
        oldest.sort_unstable();
        let mut removed = vec![];
        for (_, path, size) in oldest {
            if total <= bytes { break; }
            let refs = &mut self.vm.references;
            if let Some(slot) = refs.files.remove(&path) {
                refs.evicted = refs.evicted.max(slot.failure.map_or(slot.asked, |f| f.asked));
            }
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

    fn reference_slot(&mut self, file: Value) -> Result<&mut Slot, Fault> {
        let path = self.file_name_path(file)?;
        let slot = self.vm.references.files.entry(path).or_default();
        slot.touched = Some(host::monotonic());
        Ok(slot)
    }

    fn reference_start(&mut self, file: Value, asked: i64, input: Input, passive: bool) -> Next {
        let path = self.file_name_path(file)?;
        if !passive {
            let id = Value::integer(asked).map_err(Fault::Error)?;
            return self.file_job(bibliography_pool(), move |stop| input.read(&path, stop), Answer::panicked, &[file, id]);
        }
        if asked <= self.vm.references.evicted { return Ok(Step::Done(Value::NIL)); }
        let slot = self.reference_slot(file)?;
        if slot.background.as_ref().is_some_and(|job| job.asked > asked) { return Ok(Step::Done(Value::NIL)); }
        let wanted = match input {
            Input::Text { source: source @ Source::Buffer(..), .. } => Some(source),
            _ => None,
        };
        let pool = bibliography_pool().ok_or_else(|| Fault::Error("File workers unavailable".into()))?;
        let ticket = pool.start(move |stop| input.read(&path, stop), Answer::panicked).map_err(|e| Fault::Error(e.to_string()))?;
        slot.background = Some(Background { asked, wanted, job: CachedJob::Running(ticket) });
        Ok(Step::Done(Value::NIL))
    }

    /// Observe only. The caller collects all files after its last wait.
    pub(crate) fn reference_state(&mut self, file: Value, buffer: Value) -> Out {
        let wanted = self.reference_buffer(buffer)?;
        let slot = self.reference_slot(file)?;
        let changed = !slot.current(wanted);
        let pending = Value::from_bool(slot.background.is_some() || changed);
        let damaged = Value::from_bool(slot.good.as_ref().is_some_and(|e| !e.damaged.is_empty()));
        let (revision, error) = (slot.revision(), slot.error());
        let revision = Value::integer(revision).map_err(Fault::Error)?;
        let error = error.map_or(Value::NIL, |s| self.string(&s));
        Ok(self.plist(&[(":revision", revision), (":pending", pending), (":error", error),
                        (":changed", Value::from_bool(changed)), (":damaged", damaged)]))
    }

    /// Explicit reads park on a private job. Only passive reads poll.
    pub(crate) fn reference_read(&mut self, file: Value, asked: i64, buffer: Value, coding: Value, stamp: Value, mode: Value) -> Next {
        let wanted = self.reference_buffer(buffer)?;
        let refresh = mode == self.intern("refresh");
        let slot = self.reference_slot(file)?;
        if mode != Value::NIL && let Some(outcome) = slot.poll(wanted, refresh) {
            return self.reference_outcome(outcome);
        }
        let previous = slot.source;
        let input = match (wanted, stamp.integer_value()) {
            (Some(_), _) if previous == wanted => {
                let outcome = slot.reuse(asked);
                return self.reference_outcome(outcome);
            }
            (Some(source), _) => Input::Text { source, text: self.frozen_buffer_text(buffer)?, fallback: false },
            (None, Some(stamp)) => {
                let outcome = slot.accept(asked, None, Answer(Ok(Read::Decode(stamp))));
                return self.reference_outcome(outcome);
            }
            (None, None) => Input::File { previous, coding: coding.integer_value() },
        };
        self.reference_start(file, asked, input, mode != Value::NIL)
    }

    /// Finish REQUEST with the buffer or the failure message in TEXT. A
    /// reader that only looks leaves the indexing in the BACKGROUND.
    pub(crate) fn reference_decoded(&mut self, file: Value, asked: i64, stamp: Value, text: Value, fallback: bool, background: bool) -> Next {
        let Some(stamp) = stamp.integer_value().filter(|_| !self.is_string(text)) else {
            let error = io::Error::other(self.string_text(text)?);
            return self.reference_finish(file, asked, Answer(Err(error)));
        };
        let input = Input::Text { source: Source::File(stamp), text: self.frozen_buffer_text(text)?, fallback };
        self.reference_start(file, asked, input, background)
    }

    fn reference_finish(&mut self, file: Value, asked: i64, answer: Answer) -> Next {
        let evicted = self.vm.references.evicted;
        let slot = self.reference_slot(file)?;
        // An empty slot can no longer prove that this answer is current.
        if slot.asked == 0 && asked <= evicted {
            return self.reference_outcome(Outcome::Again);
        }
        let outcome = slot.accept(asked, None, answer);
        self.reference_outcome(outcome)
    }

    fn reference_outcome(&mut self, outcome: Outcome) -> Next {
        match outcome {
            Outcome::Done(error) => Ok(Step::Done(error.map_or(Value::NIL, |s| self.string(&s)))),
            Outcome::Decode(asked, stamp) => {
                let id = Value::integer(asked).map_err(Fault::Error)?;
                Ok(Step::Done(self.cons(id, Value::integer(stamp).map_err(Fault::Error)?)))
            }
            Outcome::Again => Ok(Step::Done(Value::TRUE)),
        }
    }

    pub(crate) fn reference_index(&mut self, file: Value, content: Arc<Content>,
        build: fn(&Content, Stop<'_>) -> Option<Corpus>) -> Result<BuiltIndex, Fault> {
        let path = self.file_name_path(file)?;
        let slot = self.vm.references.files.get_mut(&path).ok_or_else(|| Fault::Error("Stale bibliography".into()))?;
        if let Some(index) = &mut slot.index {
            index.reap();
            return match index {
                CachedJob::Running(_) => Ok(None),
                CachedJob::Ready(Some(corpus)) => Ok(Some(corpus.clone())),
                CachedJob::Ready(None) => {
                    slot.index = None;
                    Err(Fault::Error("Indexing bibliography failed".into()))
                }
            };
        }
        let pool = bibliography_pool().ok_or_else(|| Fault::Error("File workers unavailable".into()))?;
        let ticket = pool.start(move |stop| build(&content, stop).map(Arc::new), || None)
            .map_err(|e| Fault::Error(e.to_string()))?;
        slot.index = Some(CachedJob::Running(ticket));
        Ok(None)
    }

    pub(crate) fn reference_problems(&self, file: Value, damaged: bool) -> Result<&[usize], Fault> {
        let path = self.file_name_path(file)?;
        let Some(slot) = self.vm.references.files.get(&path) else { return Ok(&[]) };
        if !damaged { return Ok(slot.failure.as_ref().map_or(&[], |f| f.lines.as_slice())); }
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

impl Parked for Answer {
    const SITE: &'static str = "bibliography";
    const WAITING: &'static str = "Reading bibliography";
    fn waits(vm: &mut crate::Vm) -> &mut JobTickets<Self> { &mut vm.references.waits }
    fn finish(self, cx: &mut Leaf<'_>, args: &[Value]) -> Next {
        let asked = args[1].integer_value().unwrap_or_default();
        cx.reference_finish(args[0], asked, self)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    fn text(slot: &Slot) -> String {
        let Some(Content::Json(text)) = slot.good.as_ref().map(|e| e.content.as_ref()) else { return String::new() };
        text.clone()
    }

    fn ready(stamp: i64, text: &str) -> Answer { Answer(index(Path::new("a.json"), Source::File(stamp), text.into(), vec![], &|| false)) }

    #[test]
    fn trim_reaps_abandoned_jobs_and_preserves_a_shared_read() -> io::Result<()> {
        let mut vm = crate::Vm::new();
        let now = host::monotonic();
        let deadline = now + std::time::Duration::from_mins(1);
        let (ticket, answer) = Ticket::promised(deadline, Answer::panicked, Answer::panicked)?;
        let (index, built) = Ticket::promised(deadline, || None, || None)?;
        let files = &mut vm.references.files;
        let slot = files.entry("shared".into()).or_default();
        slot.touched = Some(now);
        slot.background = Some(Background { asked: 1, wanted: None, job: CachedJob::Running(ticket) });
        let slot = files.entry("indexed".into()).or_default();
        slot.touched = Some(now);
        slot.accept(2, None, ready(2, "text"));
        slot.index = Some(CachedJob::Running(index));
        let slot = files.entry("failed".into()).or_default();
        slot.touched = Some(now);
        slot.accept(3, None, Answer::panicked());
        files.entry("empty".into()).or_default().touched = Some(now);
        let tickets = |vm: &crate::Vm| vm.references.files.values()
            .filter(|s| matches!(s.background, Some(Background { job: CachedJob::Running(_), .. }))
                || matches!(s.index, Some(CachedJob::Running(_)))).count();
        assert!(Leaf::new(&mut vm).reference_trim(usize::MAX, 0).is_ok());
        assert_eq!(tickets(&vm), 2);
        answer.keep(ready(1, "shared text"));
        built.keep(Some(Arc::new(Corpus::default())));
        assert!(Leaf::new(&mut vm).reference_trim(usize::MAX, 0).is_ok());
        assert_eq!(tickets(&vm), 0);
        let files = &mut vm.references.files;
        assert!(matches!(files[Path::new("indexed")].index, Some(CachedJob::Ready(Some(_)))));
        let slot = files.get_mut(Path::new("shared")).ok_or_else(|| io::Error::other("lost shared read"))?;
        assert_eq!(slot.poll(None, false), Some(Outcome::Done(None)));
        assert_eq!(text(slot), "shared text");
        assert!(Leaf::new(&mut vm).reference_trim(0, 0).is_ok());
        assert_eq!(vm.references.files.len(), 0);
        Ok(())
    }

    #[test]
    fn a_save_during_the_read_rejects_the_bytes() -> io::Result<()> {
        let mut file = tempfile::NamedTempFile::new()?;
        file.write_all(b"@book{k,title={old}}")?;
        let path = file.path().to_owned();
        let result = disk_bytes(&path, None, stamp(&path, None)?, |path| {
            let bytes = host::read_file(path)?;
            file.write_all(b"\n@book{second}")?;
            Ok(bytes)
        });
        assert!(result.is_err());
        Ok(())
    }

    #[test]
    fn unchanged_check_blocks_a_late_read() {
        let mut slot = Slot::default();
        slot.accept(1, None, ready(1, "current"));
        slot.accept(3, None, Answer(Ok(Read::Same(1))));
        slot.accept(2, None, ready(2, "late"));
        assert_eq!(text(&slot), "current");
    }

    // Every order in which three overlapping reads can end, each a success
    // or a failure: a reader sees text as new as its request or its own
    // failure, and a failure never outlives a later success.
    #[test]
    fn overlapping_reads_end_in_any_order() {
        for order in [[1, 2, 3], [1, 3, 2], [2, 1, 3], [2, 3, 1], [3, 1, 2], [3, 2, 1]] {
            for failing in 0..8 {
                let fails = |asked: i64| failing & (1 << (asked - 1)) != 0;
                let mut slot = Slot::default();
                for asked in order {
                    let answer = if fails(asked) { Answer(Err(io::Error::other(asked.to_string()))) }
                        else { ready(asked, &asked.to_string()) };
                    match slot.accept(asked, None, answer) {
                        Outcome::Done(None) => assert!(text(&slot).parse::<i64>().is_ok_and(|n| n >= asked), "{order:?} {failing} {asked}"),
                        other => assert!(fails(asked) && other == Outcome::Done(Some(asked.to_string()))),
                    }
                }
                let good = (1..=3).rev().find(|n| !fails(*n)).unwrap_or(0);
                let bad = (1..=3).rev().find(|n| fails(*n)).filter(|n| *n > good);
                assert_eq!((slot.asked, slot.error()), (good, bad.map(|n| n.to_string())), "{order:?} {failing}");
                assert!(slot.source == bad.is_none().then(|| Source::File(good)));
            }
        }
    }
}
