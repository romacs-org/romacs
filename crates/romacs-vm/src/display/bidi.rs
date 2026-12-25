//! The VM owns paragraph boundaries. Layout sees only direction and
//! display bytes, whether reading the store or a materialized view.
use super::{ByteOffset, Result, ShownText, Value, Vm};
use crate::{data::Object, known::Known, lstring::OwnedStr, prim::Fault, properties::Key, threaded::Escape};
use romacs_core::bidi::{self, Direction, Paragraphs, Re};
use romacs_layout_input::BidiPolicy;
use std::cell::RefCell;

const _: () = assert!(Re::Start as usize == 0 && Re::Separate as usize == 1 && Re::TrailingBlank as usize == 2);

fn pattern(default: &str) -> OwnedStr {
    OwnedStr { bytes: default.as_bytes().to_vec(), chars: default.len(), multibyte: true }
}

/// Whether text may answer without a search: always, but where a test
/// compares the two.
fn quick() -> bool {
    #[cfg(test)]
    if tests::SEARCH.get() { return false; }
    true
}

impl Vm {
    fn paragraph_pattern(&mut self, name: &str, default: &str) -> std::result::Result<OwnedStr, Fault> {
        let slot = self.slot(name);
        let value = self.variable_value(slot).map_err(Fault::Error)?;
        if let Some(view) = self.str_view(value) {
            let owned = OwnedStr::copy(view);
            self.note_string(value);
            Ok(owned)
        } else {
            Ok(pattern(default))
        }
    }

    /// The current buffer stays installed for regexp syntax and property
    /// aliases. The lookup takes absolute buffer bytes, including BEGV.
    pub(crate) fn with_paragraphs<T>(&mut self, window: Option<Value>,
        run: impl FnOnce(&Self, usize, &dyn Fn(usize) -> bool) -> T,
    ) -> std::result::Result<T, Fault> {
        let patterns = [
            self.paragraph_pattern("bidi-paragraph-start-re", bidi::START_RE)?,
            self.paragraph_pattern("bidi-paragraph-separate-re", bidi::SEPARATE_RE)?,
            pattern(bidi::TRAILING_BLANK_RE),
        ];
        let buffer = self.buffer_cell();
        let text = self.text(buffer).map_err(Fault::Error)?;
        let (bounds, ascii) = (text.accessible(), quick() && text.store_text().is_ascii());
        let (low, high) = (bounds.start.0, bounds.end.0);
        let display = self.known_symbol(Known::Display);
        // Never walk all overlays to decide whether to inspect one
        // character. The owner mask already rules out unrelated overlays.
        let plain = self.keys_overlay_mask(buffer, &[Key::DISPLAY]) == 0
            && self.char_property_absent(buffer, display, low..high);
        // A pattern of the user's own may start a paragraph inside a line,
        // and an object hide the newline that ends one.
        let by_line = quick() && plain && patterns[0].bytes == bidi::START_RE.as_bytes()
            && patterns[1].bytes == bidi::SEPARATE_RE.as_bytes();
        let replacement = |vm: &Self, at| {
            if plain { return None; }
            let (spec, _) = vm.char_property_at_byte(buffer, at, display, window).ok()?;
            if !vm.bidi_object(spec) { return None; }
            Some(vm.next_property_boundary(buffer, ByteOffset(at), ByteOffset(high)).ok()?.0)
        };
        // Layout quits only where a caller raises what a poll leaves; its
        // drawing goes on, as GNU's.
        let quits = window.is_none() || self.mutator.native_quit;
        self.with_buffer_looking_at(quits, &patterns, replacement, |vm, text, point, looks| {
            let mut paragraphs = if by_line { Paragraphs::by_line() } else { Paragraphs::default() };
            let resolve = RefCell::new(|at: usize| {
                if ascii { return false; }
                let byte = at.clamp(low, high) - low;
                let start = if window.is_some() { text.line_start(byte) } else { byte };
                paragraphs.at(text, start, &mut |re, pos| looks(re as usize, pos)) == Direction::RightToLeft
            });
            run(vm, point + low, &|at| resolve.borrow_mut()(at))
        })
    }

    /// Replacements are neutral in the enclosing paragraph. Face metrics
    /// such as (height ...) leave the original strong character in place.
    fn bidi_object(&self, spec: Value) -> bool {
        if spec == Value::NIL { return false; }
        if self.str_view(spec).is_some() { return true; }
        let Some((head, _)) = self.cons_pair_if(spec) else { return false };
        match self.symbol_name_of(head).as_deref() {
            Some("space" | "left-fringe" | "right-fringe") => true,
            Some("image" | "surface" | "tree") => self.ui.window_system_open(),
            _ => false,
        }
    }

    pub(crate) fn bidi_options(&mut self, buffer: Value) -> Result<BidiPolicy> {
        if matches!(self.object_if(buffer), Some(Object::ByteBuffer(_)))
            || self.terminal_binding_for_buffer(buffer).is_some()
            || self.buffer_variable(buffer, "bidi-display-reordering")? == Value::NIL
            || !matches!(self.buffer_variable(buffer, "redisplay--inhibit-bidi")?, Value::NIL | Value::UNBOUND)
        {
            return Ok(BidiPolicy::disabled());
        }
        let given = self.buffer_variable(buffer, "bidi-paragraph-direction")?;
        let policy = if given != Value::NIL {
            BidiPolicy::fixed(given == self.intern("right-to-left"))
        } else if self.free_of_rtl(buffer)? {
            BidiPolicy::fixed(false)
        } else {
            BidiPolicy::default()
        };
        let inhibit = self.buffer_variable(buffer, "bidi-inhibit-bpa")?;
        Ok(policy.with_inhibit_bpa(!matches!(inhibit, Value::NIL | Value::UNBOUND)))
    }

    /// Whether BUFFER's accessible text cannot run right to left, so that no
    /// paragraph of it does. Kept per chunk of text, so an edit costs the
    /// chunk it touches. Raw bytes leave it unanswered.
    fn free_of_rtl(&self, buffer: Value) -> Result<bool> {
        let text = self.shown_text(buffer)?;
        let accessible = text.accessible();
        Ok(text.is_ascii() || quick() && text.store_text()
            .free_of_rtl(accessible.start.0..accessible.end.0, |_| !self.native_stop().due()))
    }

    /// Only automatic buffers with right-to-left text consult the paragraph
    /// matcher. A direct query borrows it for the duration of one walk.
    pub(crate) fn with_layout_bidi<T>(&mut self, window: Value, buffer: Value,
        run: impl FnOnce(&Self, BidiPolicy, Option<&dyn Fn(usize) -> bool>) -> Result<T>,
    ) -> Result<T> {
        let policy = self.bidi_options(buffer)?;
        if !policy.enabled() || policy.at(0).is_some() { return run(self, policy, None); }
        let saved = self.replace_buffer_cell(buffer);
        let result = self.with_paragraphs(Some(window), |vm, _, base| run(vm, policy, Some(base)));
        self.set_buffer_cell(saved);
        result.map_err(|fault| match fault {
            Fault::Error(message) => message,
            Fault::Signal(condition, data) if self.mutator.native_quit && condition == self.intern("quit") => {
                self.leave_escape(Escape::Signal(condition, data));
                crate::quit::ESCAPED.into()
            }
            Fault::Escape if self.mutator.native_quit => crate::quit::ESCAPED.into(),
            _ => "invalid bidi paragraph regexp".into(),
        })?
    }

    /// Materialized motion and measurement queries can start on a
    /// continuation or end inside an isolate. Give the layout host both
    /// ends of the hard line, retaining the requested display offsets.
    pub(crate) fn shown_query_span(&mut self, window: Value, buffer: Value,
        span: std::ops::Range<usize>, point: Option<usize>,
    ) -> Result<ShownText> {
        self.shown_query_width(window, buffer, span, point, None)
    }

    pub(crate) fn shown_query_width(&mut self, window: Value, buffer: Value,
        span: std::ops::Range<usize>, point: Option<usize>, width: Option<u32>,
    ) -> Result<ShownText> {
        let b = self.shown_text(buffer)?;
        // An ASCII source can show RTL text through display properties
        // or overlay strings. Only shortcut text without substitutions.
        // A continuation needs its hard-line head even for pure ASCII.
        let simple = matches!(self.object_if(buffer), Some(Object::ByteBuffer(_))) || b.is_ascii();
        if simple && self.text(buffer)?.prop_store().props_is_empty() && b.overlay_values.is_empty()
            && self.textget_variables_in(buffer).1 == Value::NIL
            && self.prefix_defaults(buffer)? == [Value::NIL; 2]
        {
            return self.window_text_for_query(window, span, point, width);
        }
        let b = self.shown_text(buffer)?;
        let zv = b.accessible().end.0;
        let end = if span.end > 0 && b.newline_at(span.end - 1) {
            span.end
        } else {
            b.newline_after(span.end, zv).map_or(zv, |nl| nl + 1)
        };
        let from = self.visible_line_start(window, buffer, span.start)?;
        let to = self.visible_line_end(window, buffer, end, zv)?;
        self.window_text_for_query(window, from..to, point, width)
    }

    pub(crate) fn shown_bidi(&mut self, window: Value, buffer: Value, shown: &ShownText) -> Result<BidiPolicy> {
        self.with_layout_bidi(window, buffer, |_, policy, base| Ok(shown.bidi(policy, base)))
    }
}

impl ShownText {
    pub(crate) fn bidi(&self, policy: BidiPolicy, base: Option<&dyn Fn(usize) -> bool>) -> BidiPolicy {
        if !policy.enabled() { return policy; }
        let policy = if let Some(base) = base {
            let starts = std::iter::once(0).chain(memchr::memchr_iter(b'\n', self.text.utf8.as_bytes()).map(|nl| nl + 1));
            BidiPolicy::for_lines(starts.map(|at| (at, base(self.buffer_byte(at))))).with_inhibit_bpa(policy.inhibit_bpa())
        } else { policy };
        let Some(segments) = &self.segments else { return policy };
        policy.with_objects(segments.iter().filter(|s| s.string && s.len != 0).map(|s| s.display..s.display + s.len))
    }
}

#[cfg(test)]
pub(crate) mod tests;
