//! A prefix, or a box that keeps room, outside the lines touched by redisplay
//! has no effect on their rows. Validate the union of those reads with the
//! property index.
use super::{Key, Query, QueryOpts, Range, Reply, Result, Text, Value, Vm, store_key};
use romacs_layout_input::LineWrap;
use std::cell::Cell;

pub(super) enum Scope {
    Buffer,
    Measure(Range<usize>),
    Read,
}

fn present(text: &Text, key: Key) -> bool {
    text.store().props().summary_mask() & romacs_store::props::key_bit(store_key(key)) != 0
}

fn empty(vm: &Vm, value: Value) -> bool {
    value == Value::NIL || vm.str_view(value).is_some_and(|s| s.bytes().is_empty())
}

fn absent(vm: &Vm, text: &Text, key: Key, range: Range<usize>) -> bool {
    text.store().props().prop_unlike_by(romacs_store::Dir::Forward, range, store_key(key),
        |p| p.is_none_or(|p| empty(vm, vm.store_pool.resolve(&p.value)))).is_none()
}

impl Vm {
    /// Whether a query can read BUFFER directly as shown by WINDOW.
    pub(crate) fn is_plain_for_query(&mut self, window: Value, buffer: Value) -> Result<bool> {
        self.plain_view(window, buffer, false, &Scope::Buffer)
    }

    /// Truncated redisplay can validate substitutions in just the bytes
    /// the row walker read. All other queries need a whole-buffer proof.
    pub(crate) fn query_redisplay(&mut self, window: Value, buffer: Value, opts: QueryOpts, q: Query) -> Result<Option<Reply>> {
        let prefixes = self.window_line_wrap(window, buffer)? == romacs_layout_input::LineWrap::Truncate;
        if !self.plain_view(window, buffer, prefixes, &Scope::Read)? { return Ok(None); }
        self.query_buffer(window, buffer, opts, q, Some(prefixes))
    }

    /// Motion can leave its starting line. Validate each step's actual
    /// reads before accepting its position, including a separate goal.
    pub(crate) fn query_motion(&mut self, window: Value, buffer: Value, opts: QueryOpts, q: Query) -> Result<Option<Reply>> {
        self.query_buffer(window, buffer, opts, q, Some(false))
    }

    pub(crate) fn plain_measurement(&mut self, window: Value, buffer: Value, span: Range<usize>) -> Result<bool> {
        let text = self.shown_text(buffer)?;
        let end = if span.is_empty() || (span.end > 0 && text.newline_at(span.end - 1)) {
            span.end.saturating_add(1).min(text.accessible().end.0)
        } else { span.end };
        // An earlier prefix can change which row holds the first byte.
        let head = if present(text, Key::LINE_PREFIX) || present(text, Key::WRAP_PREFIX) {
            crate::window::line_start(text, text.accessible().start.0, span.start)
        } else { span.start };
        self.plain_view(window, buffer, false, &Scope::Measure(head..end))
    }

    pub(super) fn prefixes_clear(&mut self, window: Value, buffer: Value, scope: &Scope) -> Result<bool> {
        let [line, wrap] = self.prefix_defaults(buffer)?;
        if !empty(self, line) { return Ok(false); }
        let text = self.shown_text(buffer)?;
        let clear = |key| !present(text, key) || match scope {
            Scope::Buffer => false,
            Scope::Read => true,
            Scope::Measure(span) => absent(self, text, key, span.clone()),
        };
        if !clear(Key::LINE_PREFIX) { return Ok(false); }
        if empty(self, wrap) && clear(Key::WRAP_PREFIX) { return Ok(true); }
        Ok(self.window_line_wrap(window, buffer)? == LineWrap::Truncate)
    }
}

pub(super) struct Reads {
    // CELL(Plain)
    first: Cell<usize>,
    // CELL(Plain)
    last: Cell<usize>,
    kinds: Kinds,
}

/// What the text has that the reads are kept for: line prefixes, wrap
/// prefixes where lines wrap, and boxes.
#[derive(Clone, Copy)]
struct Kinds { line: bool, wrap: bool, boxes: bool }

impl Reads {
    /// The reads of a view of TEXT whose rows WRAP, when something can make
    /// them differ: PREFIXES on some of its lines, or BOXES.
    pub(super) fn new(text: &Text, wrap: LineWrap, prefixes: bool, boxes: bool) -> Option<Self> {
        let line = prefixes && present(text, Key::LINE_PREFIX);
        let wrap = prefixes && wrap != LineWrap::Truncate && present(text, Key::WRAP_PREFIX);
        (line || wrap || boxes).then(|| Self { first: Cell::new(usize::MAX), last: Cell::new(0), kinds: Kinds { line, wrap, boxes } })
    }

    pub(super) fn include(&self, range: &Range<usize>) {
        self.first.set(self.first.get().min(range.start));
        self.last.set(self.last.get().max(range.end));
    }

    /// The bytes of TEXT's lines read, the newline after them too.
    fn lines(&self, text: &Text) -> Option<Range<usize>> {
        let first = self.first.get();
        let bounds = text.accessible();
        (first != usize::MAX).then(|| crate::window::line_start(text, bounds.start.0, first)..self.last.get().saturating_add(1).min(bounds.end.0))
    }

    /// The lines read, where a box on one may keep room.
    pub(super) fn boxed(&self, text: &Text) -> Option<Range<usize>> { self.kinds.boxes.then(|| self.lines(text)).flatten() }

    /// Whether a line read has a prefix.
    pub(super) fn prefixed(&self, vm: &Vm, text: &Text) -> bool {
        self.lines(text).is_some_and(|lines| self.kinds.line && !absent(vm, text, Key::LINE_PREFIX, lines.clone())
            || self.kinds.wrap && !absent(vm, text, Key::WRAP_PREFIX, lines))
    }
}
