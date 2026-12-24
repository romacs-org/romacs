//! Lisp search boundary. The engine borrows text and returns byte offsets.
use crate::{coordinates::ByteOffset, data::Object, line_events::Registers, lstring::{OwnedStr, StrView}, threaded::Escape, variable_runtime::Places, HashMap, Primitive, Result, Value, Vm, data, prim};
use registers::Offsets;
use search::Subject;
use romacs_regex::{self as regex, EmacsStr, EmacsText};
use std::{ops::Range, sync::Arc};
mod syntax;
pub(crate) use syntax::{parse_syntax_descriptor, VmSyntax};

#[cfg(test)]
mod entry_tests;
mod compile;
mod registers;
pub(crate) use registers::{register_position, register_value};
mod search;
mod matcher;
pub(crate) use matcher::StringMatcher;
mod plain;
mod quit;
pub(crate) use quit::ArmedQuit;
pub(crate) use plain::FileNamePatterns;
mod lines;
pub(crate) use lines::{LineKind, LineScan};
pub(crate) mod chunked;
#[cfg(test)]
mod cache_tests;
#[cfg(test)]
mod plain_tests;
#[cfg(test)]
mod quit_tests;
#[cfg(test)]
mod frame_tests;

#[cfg(test)]
thread_local! {
    /// The buffer positions this thread's searches converted between bytes
    /// and characters, and the strings they copied to read.
    static CONVERTED: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
    /// The matcher's work.
    static WORK: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
    static COPIED: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
    /// The patterns looked for by their text, not by their object
    /// (`regexp_slot`).
    static BY_TEXT: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
    /// The syntax this thread's searches prepared (`regexp_syntax`).
    static PREPARED: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}
#[cfg(test)]
fn note(counter: &'static std::thread::LocalKey<std::cell::Cell<usize>>, n: usize) {
    counter.with(|c| c.set(c.get() + n));
}

#[derive(Default, romacs_snapshot::Snapshot)]
pub(super) struct MatchState {
    // Character positions, string-relative or one-based buffer positions.
    // No heap indices: collection may move every VM object between calls.
    pub(crate) groups: Vec<Option<(usize, usize)>>,
    pub(crate) succeeded: bool,
}

pub(super) fn is_regexp_primitive(p: Primitive) -> bool {
    matches!(
        p,
        Primitive::LookingAt
            | Primitive::StringMatch
            | Primitive::MatchString
            | Primitive::MatchBeginning
            | Primitive::MatchEnd
            | Primitive::MatchData
            | Primitive::ReSearchForward
            | Primitive::ReSearchBackward
            | Primitive::PosixLookingAt
            | Primitive::PosixStringMatch
            | Primitive::PosixSearchForward
            | Primitive::PosixSearchBackward
            | Primitive::SearchForward
            | Primitive::SearchBackward
            | Primitive::SyntaxTable
            | Primitive::StandardSyntaxTable
            | Primitive::CopySyntaxTable
            | Primitive::SetSyntaxTable
            | Primitive::ModifySyntaxEntry
    )
}

/// Bytes on either side of what a buffer search reaches that its window
/// also holds: an assertion reads at most the character before or after
/// a position (`\b', `^', `$', `\_<'), four bytes at most, so a window
/// that does not end at the accessible text's bound gives the engine no
/// false bound there. Edit-and-search loops move the gap about twice this
/// per step.
pub(crate) const SEARCH_MARGIN: usize = 16;

enum Fault {
    /// What a quit poll raises: a quit, or `throw-on-input`'s throw.
    Escape(Escape),
    Signal(&'static str, Vec<Value>),
    Text(&'static str, String),
    Wrong(&'static str, Value),
    Internal(String),
}
impl From<regex::Stop> for Fault {
    fn from(stop: regex::Stop) -> Self {
        match stop {
            regex::Stop::Quit => Self::Signal("quit", Vec::new()),
            regex::Stop::GaveUp(why) => Self::Text("error", why.into()),
            regex::Stop::More(_) => Self::Internal("a search left its text unread".into()),
        }
    }
}
fn fixnum(v: Value) -> SearchResult<i64> {
    v.integer_value().ok_or_else(|| Fault::Wrong("fixnump", v))
}
impl From<String> for Fault {
    fn from(s: String) -> Self {
        Self::Internal(s)
    }
}
type SearchResult<T> = std::result::Result<T, Fault>;

/// What a cached pattern folds case with: nothing, the standard table,
/// or the completion translation over a buffer's case-canon table.
#[derive(Clone, Copy, PartialEq, romacs_snapshot::Snapshot)]
pub(crate) enum Translation { None, Standard, Completion(Value) }

/// search.c's searchbufs: compiled patterns by source, so a pattern
/// searched again is not compiled again (`compile_pattern`). GNU keeps
/// 20; one major mode's font-lock keywords and cc-mode's scanners use a
/// few hundred, so this keeps enough for a session's working set and drops
/// the least recently used beyond it.
/// The cache owns its patterns, and a search borrows one where it lies
/// (`PatternId`), so nothing shares them and nothing locks them: the cache
/// moves with its VM.
#[derive(Default)]
pub(crate) struct PatternCache {
    /// The cached patterns by slot; a slot eviction freed is None until reused.
    entries: Vec<Option<CachedPattern>>,
    /// Each source's slots.
    index: HashMap<Arc<[u8]>, Vec<usize>>,
    /// The string objects searched for last and their slots, each where its
    /// own bits say. An object may have changed or moved since, so what
    /// counts is whether the slot holds its text (`CachedPattern::is`).
    recent: [Option<(Value, usize)>; RECENT],
    /// The slots eviction freed.
    free: Vec<usize>,
    len: usize,
    /// Uses so far: the clock `CachedPattern::used` and `serial` read.
    clock: u64,
    /// The variables every search or syntax scan reads, found by name at
    /// the first and kept: each reads the variable itself, as GNU's reads
    /// its C variable, whatever its name is interned as later.
    slots: Option<SearchSlots>,
    /// The last literal search's string, quoted: its bytes are kept for
    /// the next.
    quoted: Vec<u8>,
}
struct SearchSlots {
    match_buffer: usize,
    standard_syntax: usize,
    /// `inhibit-changing-match-data`, whose value cell every search reads.
    preserve_match_data: usize,
    /// `case-fold-search`, often buffer-local.
    case_fold: Places<1>,
    /// `search-spaces-regexp` (`compile.rs`).
    spaces: Places<1>,
    /// `parse-sexp-lookup-properties`, which `syntax-propertize` sets
    /// buffer-locally.
    lookup_properties: Places<1>,
    scan: Places<{ SCAN_VARIABLES.len() }>,
    /// `forward-comment-function`, which replaces `forward-comment`.
    forward_comment: Places<1>,
    /// `romacs-inhibit-syntax-summaries` and `romacs-syntax-summaries-check`.
    summaries: Places<2>,
}
/// The variables a syntax scan obeys, in the order [`Vm::scan_variables`]
/// gives their values: six flags, then how far `syntax-propertize` has
/// gone.
pub(crate) const SCAN_VARIABLES: [&str; 7] = ["parse-sexp-lookup-properties", "parse-sexp-ignore-comments",
    "comment-end-can-be-escaped", "multibyte-syntax-as-symbol", "open-paren-in-column-0-is-defun-start",
    "comment-use-syntax-ppss", "syntax-propertize--done"];
impl PatternCache {
    pub(crate) fn is_empty(&self) -> bool {
        self.len == 0
    }
    fn retain(&mut self, keep: impl Fn(&CachedPattern) -> bool) {
        let (entries, free) = (&mut self.entries, &mut self.free);
        self.index.retain(|_, slots| {
            slots.retain(|&slot| {
                let kept = entries[slot].as_ref().is_some_and(&keep);
                if !kept { entries[slot] = None; free.push(slot); }
                kept
            });
            !slots.is_empty()
        });
        self.len = self.index.values().map(Vec::len).sum();
    }
    /// Drop the least recently used pattern.
    fn evict(&mut self) {
        let entries = &self.entries;
        let oldest = self.index.iter()
            .flat_map(|(source, slots)| slots.iter().enumerate()
                .filter_map(move |(i, &slot)| Some((entries[slot].as_ref()?.used, source, i))))
            .min_by_key(|&(used, ..)| used)
            .map(|(_, source, i)| (source.clone(), i));
        let Some((source, i)) = oldest else { return };
        let Some(slots) = self.index.get_mut(&source) else { return };
        let slot = slots.swap_remove(i);
        if slots.is_empty() { self.index.remove(&source); }
        self.entries[slot] = None;
        self.free.push(slot);
        self.len -= 1;
    }
    /// The slot of PATTERN's compilation.
    #[inline]
    fn find(&self, pattern: EmacsStr<'_>, posix: bool, key: Translation) -> Option<usize> {
        self.index.get(pattern.emacs_bytes())?.iter().copied().find(|&slot| {
            self.entries[slot].as_ref().is_some_and(|e| e.reads(pattern.is_multibyte(), posix, key))
        })
    }
    /// The slot kept for the string object PATTERN, whatever it holds now.
    #[inline]
    fn recent(&self, pattern: Value) -> Option<(usize, &CachedPattern)> {
        let (_, slot) = self.recent[pattern.payload() % RECENT].filter(|&(object, _)| object == pattern)?;
        Some((slot, self.entries.get(slot)?.as_ref()?))
    }
    /// SLOT has the compilation of the string object PATTERN.
    fn keep_recent(&mut self, pattern: Value, slot: usize) {
        self.recent[pattern.payload() % RECENT] = Some((pattern, slot));
    }
    /// `find`, if the pattern reads no syntax or category table.
    #[inline]
    fn find_plain(&self, pattern: EmacsStr<'_>, posix: bool, key: Translation) -> Option<usize> {
        self.find(pattern, posix, key).filter(|&slot| self.entries[slot].as_ref().is_some_and(|e| !e.compiled.reads_lookup()))
    }
    /// The pattern in SLOT (`find`), its use counted, and set for a search
    /// of MULTIBYTE text when given; and whether it reads a syntax or
    /// category table.
    #[inline]
    fn touch(&mut self, slot: usize, multibyte: Option<bool>) -> Option<(PatternId, bool)> {
        self.clock += 1;
        let entry = self.entries.get_mut(slot)?.as_mut()?;
        entry.used = self.clock;
        if let Some(multibyte) = multibyte { entry.compiled.set_target_multibyte(multibyte); }
        Some((PatternId { slot, serial: entry.serial }, entry.compiled.reads_lookup()))
    }
    /// ENTRY cached for its source, in place of the least recently used at the bound.
    fn insert(&mut self, mut entry: CachedPattern) -> PatternId {
        let source = entry.source.clone();
        if self.len >= PATTERN_CACHE_SIZE {
            self.evict();
        }
        self.clock += 1;
        (entry.used, entry.serial) = (self.clock, self.clock);
        let id = PatternId { slot: self.free.pop().unwrap_or(self.entries.len()), serial: self.clock };
        if id.slot == self.entries.len() { self.entries.push(None); }
        self.entries[id.slot] = Some(entry);
        self.index.entry(source).or_default().push(id.slot);
        self.len += 1;
        id
    }
    /// The pattern ID names, unless it left the cache.
    #[inline]
    fn pattern(&self, id: PatternId) -> SearchResult<&regex::CompiledPattern> {
        self.entries.get(id.slot).and_then(Option::as_ref).filter(|e| e.serial == id.serial)
            .map(|e| &*e.compiled).ok_or_else(|| Fault::Internal(STALE.into()))
    }

    /// Set a cached pattern for the subject's representation.
    #[inline]
    fn aim(&mut self, id: PatternId, multibyte: bool) -> SearchResult<()> {
        let entry = self.entries.get_mut(id.slot).and_then(Option::as_mut)
            .filter(|e| e.serial == id.serial).ok_or_else(|| Fault::Internal(STALE.into()))?;
        entry.compiled.set_target_multibyte(multibyte);
        Ok(())
    }
}

/// A cached pattern: its slot, and the clock it was cached at, which a
/// pattern cached later in the same slot does not share.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) struct PatternId {
    slot: usize,
    serial: u64,
}

/// `Send`, as a `Vm` moving to another thread needs its pattern cache, and a
/// matcher built from it, to be.
const _: fn() = || { fn send<T: Send>() {} send::<PatternCache>(); send::<StringMatcher>(); };

struct CachedPattern {
    source: Arc<[u8]>,
    /// Whether it has a space that `search-spaces-regexp` may replace.
    spaced: bool,
    multibyte: bool,
    /// Compiled for the longest match (search.c `posix`).
    posix: bool,
    translation: Translation,
    compiled: Box<regex::CompiledPattern>,
    /// The cache's clock at the last use.
    used: u64,
    /// The cache's clock when it was cached (`PatternId`).
    serial: u64,
}

impl CachedPattern {
    /// Whether it is PATTERN's compilation.
    #[inline]
    fn is(&self, pattern: EmacsStr<'_>, posix: bool, key: Translation) -> bool {
        self.reads(pattern.is_multibyte(), posix, key) && *self.source == *pattern.emacs_bytes()
    }
    /// Whether its source was read so.
    #[inline]
    fn reads(&self, multibyte: bool, posix: bool, key: Translation) -> bool {
        self.multibyte == multibyte && self.posix == posix && self.translation == key
    }
}

/// The string objects [`PatternCache`] finds without their text's hash.
const RECENT: usize = 32;
/// The patterns [`PatternCache`] keeps.
const PATTERN_CACHE_SIZE: usize = 1024;

/// A cached pattern dropped between its lookup and its search: no path
/// collects or compiles there, so this is a bug.
const STALE: &str = "a cached regexp left the cache before its search";

impl Vm {
    fn regexp_fault(&mut self, fault: Fault) -> prim::Fault {
        match fault {
            Fault::Escape(escape) => self.quit_as_fault(escape),
            Fault::Wrong(predicate, value) => prim::Fault::Wrong(predicate, value),
            Fault::Internal(text) => prim::Fault::Error(text),
            Fault::Text(name, text) => {
                let condition = self.intern(name);
                let text = self.allocate_object(Object::String(Box::new(data::LispString::new(&text))));
                let data = self.list_value(&[text]);
                prim::Fault::Signal(condition, data)
            }
            Fault::Signal(name, values) => {
                let condition = self.intern(name);
                let data = self.list_value(&values);
                prim::Fault::Signal(condition, data)
            }
        }
    }

    /// Only a pattern that must outlive a borrow of the VM needs copying.
    fn regexp_input(&self, v: Value) -> SearchResult<OwnedStr> {
        #[cfg(test)]
        note(&COPIED, 1);
        Ok(OwnedStr::copy(self.regexp_subject(v)?))
    }
    fn regexp_subject(&self, v: Value) -> SearchResult<StrView<'_>> {
        self.str_view(v).ok_or_else(|| Fault::Wrong("stringp", v))
    }

    /// Stream a region in order. Unlike `accessible_span`, a reversed
    /// region must be declined.
    pub(crate) fn with_region_chunks<R>(&mut self, start: i64, end: i64, scan: impl FnOnce(&romacs_store::Text, Range<usize>, bool) -> R) -> Result<Option<R>> {
        let unavailable = |_| String::from("buffer text unavailable");
        let text = self.current_text().map_err(unavailable)?;
        let (begv, zv) = text.bounds().map_err(unavailable)?;
        if start < begv || end > zv || start > end { return Ok(None); }
        let bytes = text.byte_of_position(start)?.0..text.byte_of_position(end)?.0;
        Ok(Some(scan(text.store_text(), bytes, text.multibyte())))
    }
    #[inline]
    fn search_slots(&mut self) -> &mut SearchSlots {
        if self.mutator_rest.regexp_cache.slots.is_none() { self.find_search_slots(); }
        self.mutator_rest.regexp_cache.slots.as_mut().expect("found above")
    }
    #[cold]
    fn find_search_slots(&mut self) {
        self.mutator_rest.regexp_cache.slots = Some(SearchSlots {
            match_buffer: self.slot("#:vm2-match-buffer"),
            standard_syntax: self.slot("#:vm2-standard-syntax"),
            preserve_match_data: self.slot("inhibit-changing-match-data"),
            case_fold: Places::new([self.slot("case-fold-search")]),
            spaces: Places::new([self.slot("search-spaces-regexp")]),
            lookup_properties: Places::new([self.slot("parse-sexp-lookup-properties")]),
            scan: Places::new(SCAN_VARIABLES.map(|name| self.slot(name))),
            forward_comment: Places::new([self.slot("forward-comment-function")]),
            summaries: Places::new([self.slot("romacs-inhibit-syntax-summaries"), self.slot("romacs-syntax-summaries-check")]),
        });
    }
    /// The values in the current buffer of the variables AT names among
    /// the search slots, read where they were last found while that holds.
    fn search_values<const N: usize>(&mut self, at: fn(&mut SearchSlots) -> &mut Places<N>) -> Result<[Value; N]> {
        let mut places = *at(self.search_slots());
        if let Some(values) = self.read_places(&places) {
            return Ok(values);
        }
        let values = self.find_places(&mut places)?;
        *at(self.search_slots()) = places;
        Ok(values)
    }
    /// The values `search_values` found, read in place while that holds.
    #[inline]
    fn kept_values<const N: usize>(&self, at: impl FnOnce(&SearchSlots) -> &Places<N>) -> Option<[Value; N]> {
        self.read_places(at(self.mutator_rest.regexp_cache.slots.as_ref()?))
    }
    /// The values in the current buffer of [`SCAN_VARIABLES`], in order.
    pub(crate) fn scan_variables(&mut self) -> Result<[Value; SCAN_VARIABLES.len()]> {
        self.search_values(|slots| &mut slots.scan)
    }
    /// `forward-comment-function` in the current buffer.
    pub(crate) fn forward_comment_function(&mut self) -> Result<Value> {
        self.search_values(|slots| &mut slots.forward_comment).map(|[function]| function)
    }
    /// Whether the current buffer's syntax scans leave the summaries
    /// alone (`romacs-inhibit-syntax-summaries`), and whether they check
    /// them against the scanner (`romacs-syntax-summaries-check`).
    pub(crate) fn summary_variables(&mut self) -> Result<[bool; 2]> {
        let set = |value: Value| value != Value::NIL && value != Value::UNBOUND;
        self.search_values(|slots| &mut slots.summaries).map(|values| values.map(set))
    }
    /// The symbol `syntax-table`, as the VM started with it.
    pub(crate) fn syntax_table_symbol(&self) -> Value {
        Value::reference(self.known_captured(crate::known::Known::SyntaxTable) + 1, 7)
    }
    /// Whether a search of the current buffer folds case, and whether it
    /// keeps the match data as it is.
    #[inline]
    fn regexp_obeys(&mut self) -> SearchResult<[bool; 2]> {
        let [fold] = match self.kept_values(|slots| &slots.case_fold) {
            Some(values) => values,
            None => self.search_values(|slots| &mut slots.case_fold)?,
        };
        let preserve = self.search_slots().preserve_match_data;
        Ok([fold != Value::NIL, self.var(preserve) != Value::NIL])
    }
    /// STRING and where in it a search starts. An error in PATTERN's type,
    /// which compiling it finds, comes before theirs.
    #[inline]
    fn string_subject(&self, pattern: Value, string: Value, start: Value) -> SearchResult<(StrView<'_>, usize)> {
        let subject = self.regexp_subject(string).and_then(|view| Ok((view, search::string_start(string, start, view.chars)?)));
        if subject.is_err() { self.regexp_subject(pattern)?; }
        subject
    }
    fn regexp_string_match(&mut self, [pattern, string, start, inhibit]: [Value; 4], posix: bool) -> SearchResult<Value> {
        let (view, from) = self.string_subject(pattern, string, start)?;
        let subject = Subject::String(string);
        let prepared = self.prepare_search(pattern, subject, posix, view.multibyte)?;
        let view = self.regexp_subject(string)?;
        // Use the string's cursor so increasing starts never reread a prefix.
        let byte = if from == 0 || search::bytes_are_chars(view) { from } else {
            view.bytes.len() - self.str_view_from(string, from).map_or(0, |tail| tail.bytes.len())
        };
        let compiled = self.mutator_rest.regexp_cache.pattern(prepared.id)?;
        let syntax = prepared.source.map(|source| VmSyntax::new(self, source));
        let mut search = regex::Search::default();
        let armed = self.arm_regexp_quit();
        let found = search.find(compiled, search::whole(view.bytes, syntax::lookup(syntax.as_ref()), &|| armed.due()), byte, view.bytes.len());
        let due = armed.end();
        let start = found.map(|found| found.map(|found| (found.start, search::string_positions(view, (byte, from))(found.start))));
        let plain = search::bytes_are_chars(view);
        self.regexp_quit(due)?;
        let Some(start) = start? else { return Ok(Value::NIL) };
        let offsets = if plain { Offsets::Bytes(0) } else { Offsets::String(string, start) };
        if inhibit == Value::NIL && !prepared.preserve { self.regexp_publish(Value::NIL, offsets, search.groups())?; }
        Ok(Value::integer(start.1)?)
    }

    /// `looking-at`: one match, at point. Most fail at their first byte, and
    /// the others end in the chunk that byte is in.
    fn regexp_looking_at(&mut self, pattern: Value, inhibit: Value, posix: bool) -> SearchResult<Value> {
        let index = self.buffer_index()?;
        let subject = Subject::Buffer(index);
        let prepared = self.prepare_search(pattern, subject, posix, self.text_at(index)?.multibyte())?;
        let compiled = self.mutator_rest.regexp_cache.pattern(prepared.id)?;
        let text = self.text_at(index)?;
        let Some(here) = chunked::Here::new(text, compiled) else { return Ok(Value::NIL) };
        let mut search = chunked::Asked::default();
        let armed = self.arm_regexp_quit();
        let syntax = prepared.source.map(|source| VmSyntax::new(self, source));
        let rebase = |base| { if let Some(s) = &syntax { s.set_base(base); } };
        let query = chunked::Query { pat: compiled, syntax: syntax::lookup(syntax.as_ref()), rebase: &rebase, quit: &|| armed.due() };
        let found = here.look(&mut search, query);
        let offsets = Offsets::of_buffer(index, text);
        let due = armed.end();
        self.regexp_quit(due)?;
        let found = found?.is_some();
        if found && inhibit == Value::NIL && !prepared.preserve { self.regexp_publish(self.buffer_cell(), offsets, search.groups())?; }
        Ok(Value::from_bool(found))
    }

    /// The searches of the current buffer, which move point as NOERROR says.
    fn regexp_buffer_search(&mut self, p: Primitive, posix: bool, [pattern, bound, noerror, repeat]: [Value; 4]) -> SearchResult<Value> {
        let count = search::repeat_count(p, repeat)?;
        self.regexp_subject(pattern)?;
        let index = self.buffer_index()?;
        let text = self.text_at(index)?;
        let limit = if bound == Value::NIL {
            None
        } else if let Some(Object::Marker(m)) = self.object_if(bound) {
            Some(self.attached_position(m)?.ok_or_else(|| Fault::Text("error", "Marker does not point anywhere".into()))?)
        } else {
            Some(bound.integer_value().ok_or_else(|| Fault::Wrong("integer-or-marker-p", bound))?)
        };
        let limit = search::search_limit(text, count, limit)?;
        if count == 0 { return Ok(Value::integer(text.pt()?)?); }
        let subject = if matches!(p, Primitive::SearchForward | Primitive::SearchBackward) {
            Subject::Literal(index)
        } else { Subject::Buffer(index) };
        let prepared = self.prepare_search(pattern, subject, posix, text.multibyte())?;
        let compiled = self.mutator_rest.regexp_cache.pattern(prepared.id)?;
        let text = self.text_at(index)?;
        let mut search = chunked::ChunkSearch::new(text);
        let mut before = Registers::new();
        let armed = self.arm_regexp_quit();
        let syntax = prepared.source.map(|source| VmSyntax::new(self, source));
        let rebase = |base| { if let Some(s) = &syntax { s.set_base(base); } };
        let query = chunked::Query { pat: compiled, syntax: syntax::lookup(syntax.as_ref()), rebase: &rebase, quit: &|| armed.due() };
        let found = search.run_repeat(query, count, limit, &mut before);
        let mut search = search.asked();
        let offsets = Offsets::of_buffer(index, text);
        let due = armed.end();
        self.regexp_quit(due)?;
        let Ok(Some(point)) = found else {
            // Even a failed repetition, or a search given up, publishes its last match.
            if !before.is_empty() && !prepared.preserve { self.regexp_publish(self.buffer_cell(), offsets, before.into_iter())?; }
            found?;
            if noerror == Value::NIL { return Err(Fault::Signal("search-failed", vec![pattern])); }
            if noerror != Value::TRUE { self.regexp_put_point(index, limit)?; }
            return Ok(Value::NIL);
        };
        let at = if prepared.preserve { search::buffer_position(self.text_at(index)?, point)? } else {
            self.regexp_publish(self.buffer_cell(), offsets, search.groups())?;
            let (start, end) = self.mutator.regexp.group(0).expect("just published");
            if count > 0 { end } else { start }
        };
        self.regexp_put_point(index, point)?;
        Ok(Value::integer(at)?)
    }

    fn regexp_put_point(&mut self, index: usize, byte: usize) -> SearchResult<()> {
        // A legacy primitive entered with no park holds its claim.
        self.put_point(index, ByteOffset(byte)).map(|_| ()).map_err(|_| Fault::Internal("point".into()))
    }

    fn regexp_primitive(&mut self, primitive: Primitive, start: usize, n: usize) -> SearchResult<Value> {
        use Primitive as Op;
        // search.c: each posix- primitive is its plain search compiled for
        // the longest match.
        let (p, posix) = match primitive {
            Op::PosixLookingAt => (Op::LookingAt, true),
            Op::PosixStringMatch => (Op::StringMatch, true),
            Op::PosixSearchForward => (Op::ReSearchForward, true),
            Op::PosixSearchBackward => (Op::ReSearchBackward, true),
            p => (p, false),
        };
        let (min, max) = primitive.arity();
        if n < min || max.is_some_and(|max| n > max) {
            return Err(Fault::Signal(
                "wrong-number-of-arguments",
                vec![primitive.value(), Value::integer(n)?],
            ));
        }
        let arg = |i| {
            if i < n {
                self.mutator.stack[start + i]
            } else {
                Value::NIL
            }
        };
        let args = [arg(0), arg(1), arg(2), arg(3)];
        match p {
            Op::SyntaxTable | Op::StandardSyntaxTable | Op::CopySyntaxTable | Op::SetSyntaxTable | Op::ModifySyntaxEntry => {
                self.regexp_syntax_primitive(p, &args)
            }
            Op::MatchBeginning | Op::MatchEnd => self.mutator.regexp.checked_group(args[0])?
                .map_or(Ok(Value::NIL), |(a, b)| register_value(if p == Op::MatchBeginning { a } else { b }))
                .map_err(Into::into),
            Op::MatchString => self.regexp_match_string(args[0], args[1]),
            Op::MatchData => self.regexp_match_data(args[0], args[1], args[2]),
            Op::StringMatch => self.regexp_string_match(args, posix),
            Op::LookingAt => self.regexp_looking_at(args[0], args[1], posix),
            _ => self.regexp_buffer_search(p, posix, args),
        }
    }
    pub(super) fn regexp_call(
        &mut self,
        p: Primitive,
        start: usize,
        n: usize,
        error: &mut Option<String>,
        escape: &mut Option<Escape>,
    ) -> Option<Value> {
        let fault = match self.regexp_primitive(p, start, n) {
            Ok(v) => return Some(v),
            Err(e) => e,
        };
        let (name, values) = match fault {
            Fault::Escape(raised) => {
                *error = Some(crate::quit::ESCAPED.into());
                *escape = Some(raised);
                return None;
            }
            Fault::Signal(name, values) => (name, values),
            Fault::Wrong(predicate, value) => {
                ("wrong-type-argument", vec![self.intern(predicate), value])
            }
            Fault::Text(name, text) => {
                let text =
                    self.allocate_object(Object::String(Box::new(data::LispString::new(&text))));
                (name, vec![text])
            }
            Fault::Internal(text) => {
                *error = Some(text);
                return None;
            }
        };
        *error = Some(name.into());
        let condition = self.intern(name);
        let data = self.list_value(&values);
        *escape = Some(Escape::Signal(condition, data));
        None
    }
    pub(super) fn regexp_primitive_result(
        &mut self,
        p: Primitive,
        start: usize,
        n: usize,
    ) -> Result<Value> {
        let (mut error, mut escape) = (None, None);
        if let Some(value) = self.regexp_call(p, start, n, &mut error, &mut escape) { return Ok(value); }
        let error = error.unwrap_or_else(|| "regexp error".into());
        if error == crate::quit::ESCAPED && let Some(escape) = escape { self.leave_escape(escape); }
        Err(error)
    }
}
