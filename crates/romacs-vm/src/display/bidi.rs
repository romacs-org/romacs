//! The VM owns paragraph boundaries. Layout sees only direction and
//! display bytes, whether reading the store or a materialized view.
use super::{ByteOffset, Result, ShownText, Value, Vm};
use crate::{data::Object, known::Known, lstring::OwnedStr, prim::Fault, properties::Key, regexp::ArmedQuit, threaded::Escape};
use romacs_core::bidi::{self, Direction, Paragraphs, Re};
use romacs_layout_input::BidiPolicy;
use std::cell::RefCell;

const _: () = assert!(Re::Start as usize == 0 && Re::Separate as usize == 1 && Re::TrailingBlank as usize == 2);

fn pattern(default: &str) -> OwnedStr {
    OwnedStr { bytes: default.as_bytes().to_vec(), chars: default.len(), multibyte: true }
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
        let bounds = self.text(buffer).map_err(Fault::Error)?.accessible();
        let (low, high) = (bounds.start.0, bounds.end.0);
        let display = self.known_symbol(Known::Display);
        // Never walk all overlays to decide whether to inspect one
        // character. The owner mask already rules out unrelated overlays.
        let plain = self.keys_overlay_mask(buffer, &[Key::DISPLAY]) == 0
            && self.char_property_absent(buffer, display, low..high);
        let replacement = |vm: &Self, at| {
            if plain { return None; }
            let (spec, _) = vm.char_property_at_byte(buffer, at, display, window).ok()?;
            if !vm.bidi_object(spec) { return None; }
            Some(vm.next_property_boundary(buffer, ByteOffset(at), ByteOffset(high)).ok()?.0)
        };
        // Layout quits only where a caller raises what a poll leaves; its
        // drawing goes on, as GNU's.
        let quits = window.is_none() || self.mutator.native_quit;
        let armed = if quits { self.arm_regexp_quit() } else { ArmedQuit::held() };
        self.with_buffer_looking_at(armed, &patterns, replacement, |vm, text, point, looks| {
            let mut paragraphs = Paragraphs::default();
            let resolve = RefCell::new(|at: usize| {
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
        } else if self.shown_text(buffer)?.is_ascii() {
            BidiPolicy::fixed(false)
        } else {
            BidiPolicy::default()
        };
        let inhibit = self.buffer_variable(buffer, "bidi-inhibit-bpa")?;
        Ok(policy.with_inhibit_bpa(!matches!(inhibit, Value::NIL | Value::UNBOUND)))
    }

    /// Only automatic, non-ASCII buffers need to consult the paragraph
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
mod tests {
    use super::*;
    use crate::layout_view::BufferView;
    use romacs_layout_input::TextView;

    fn setup(source: &str) -> (Vm, Value, Value) {
        let mut vm = Vm::new();
        vm.set_frame_geometry(800, 600, 20, 10).unwrap();
        vm.eval_source_raw(source).unwrap();
        let window = vm.selected_window_value().unwrap();
        let buffer = vm.window(window).unwrap().buffer;
        (vm, window, buffer)
    }

    #[test]
    fn neutral_lines_in_different_paragraphs_and_offscreen_edits() {
        let (mut vm, window, buffer) = setup(r#"(progn (insert "שלום\n123\n\nabc\n123") (goto-char 6))"#);
        let all = vm.display_snapshot(800, 600).unwrap();
        let first = "שלום\n".len();
        let last = "שלום\n123\n\nabc\n".len();
        assert_eq!(all.bidi.at(first), Some(true));
        assert_eq!(all.bidi.at(last), Some(false));
        let shown = vm.window_text_kept(window, 0, Some(first..first + 3), false, None).unwrap();
        assert_eq!(shown.text.utf8, "123");
        assert_eq!(vm.shown_bidi(window, buffer, &shown).unwrap().at(0), Some(true));
        assert_eq!(vm.shown_text(buffer).unwrap().point.0, first);
        vm.eval_source_raw("(narrow-to-region 6 9)").unwrap();
        assert_eq!(vm.shown_bidi(window, buffer, &shown).unwrap().at(0), Some(false));
        vm.eval_source_raw(r#"(progn (widen) (goto-char 1) (delete-region 1 5) (insert "abcdefgh"))"#).unwrap();
        assert_eq!(vm.shown_bidi(window, buffer, &shown).unwrap().at(0), Some(false));
    }

    #[test]
    fn direct_views_and_publication_agree_across_narrowing_and_unibyte() {
        let (mut vm, window, buffer) = setup(r#"(progn (insert "abc\n\u2067abc\u2069 שלום\n123")
            (narrow-to-region 5 (point-max)) (goto-char 5))"#);
        let shown = vm.display_snapshot(800, 600).unwrap();
        vm.with_layout_bidi(window, buffer, |vm, policy, base| {
            let text = vm.shown_text(buffer)?;
            let view = BufferView::new(text).with_paragraph(base);
            for at in [0, shown.text.utf8.len() - 3] {
                assert_eq!(shown.bidi.at(at), Some(true));
                assert_eq!(policy.base(&view, at + 4), shown.bidi.at(at));
            }
            Ok(())
        }).unwrap();
        vm.eval_source_raw("(progn (widen) (set-buffer-multibyte nil))").unwrap();
        assert!(!vm.display_snapshot(800, 600).unwrap().bidi.enabled());
    }

    #[test]
    fn a_warm_snapshot_depends_on_direction_regexp_reordering_and_brackets() {
        let (mut vm, _, _) = setup(r#"(progn (insert "abc\n--\nمرحبا") (goto-char 1))"#);
        let initial = vm.display_snapshot(800, 600).unwrap();
        let at = "abc\n--\n".len();
        assert_eq!(initial.bidi.at(at), Some(false));
        vm.eval_source_raw(r#"(setq bidi-paragraph-start-re "^--$")"#).unwrap();
        let split = vm.display_snapshot(800, 600).unwrap();
        assert_eq!(split.bidi.at(at), Some(true));
        assert!(!initial.lays_out_like(&split));
        vm.eval_source_raw("(setq bidi-inhibit-bpa t)").unwrap();
        let inhibited = vm.display_snapshot(800, 600).unwrap();
        assert!(inhibited.bidi.inhibit_bpa());
        assert!(!inhibited.paints_like(&split));
        vm.eval_source_raw("(setq bidi-paragraph-direction 'left-to-right)").unwrap();
        let forced = vm.display_snapshot(800, 600).unwrap();
        assert!(forced.bidi.enabled());
        assert_eq!(forced.bidi.at(at), Some(false));
        vm.eval_source_raw("(setq bidi-paragraph-direction 'right-to-left)").unwrap();
        assert_eq!(vm.display_snapshot(800, 600).unwrap().bidi.at(0), Some(true));
        vm.eval_source_raw("(setq redisplay--inhibit-bidi t)").unwrap();
        assert!(!vm.display_snapshot(800, 600).unwrap().bidi.enabled());
        vm.eval_source_raw("(setq redisplay--inhibit-bidi nil bidi-display-reordering nil)").unwrap();
        assert!(!vm.display_snapshot(800, 600).unwrap().bidi.enabled());
    }

    #[test]
    fn replacement_is_neutral_for_commands_and_layout() {
        let (mut vm, _, _) = setup(r#"(progn (insert "abc שלום")
            (put-text-property 1 4 'display "xyz") (goto-char 1))"#);
        assert_eq!(vm.eval_source("(current-bidi-paragraph-direction)").unwrap().display().unwrap(), "right-to-left");
        assert_eq!(vm.display_snapshot(800, 600).unwrap().bidi.at(0), Some(true));
    }

    #[test]
    fn replacement_offsets_are_logical_even_with_unmatched_controls() {
        let (mut vm, window, buffer) = setup(r#"(progn (insert "x#abc")
            (put-text-property 2 3 'display "\u2069\u202eא") (goto-char 3))"#);
        let shown = vm.shown_query_span(window, buffer, 2..5, None).unwrap();
        let text = "x\u{2069}\u{202e}אabc";
        let suffix = text.len() - 3;
        assert_eq!(shown.text.utf8, text);
        assert_eq!(shown.display_byte(2), suffix);
        assert_eq!(shown.buffer_byte(suffix - 2), 1);
        assert_eq!(shown.buffer_byte(suffix), 2);
        let policy = vm.shown_bidi(window, buffer, &shown).unwrap();
        assert_eq!(policy.objects(), std::slice::from_ref(&(1..suffix)));
        let snapshot = vm.display_snapshot(800, 600).unwrap();
        assert_eq!(snapshot.text.utf8, text);
        assert_eq!(snapshot.bidi, policy);
    }

    #[test]
    fn an_ascii_source_can_display_a_non_ascii_prefix() {
        let (mut vm, window, buffer) = setup(r#"(progn (insert "x 123")
            (put-text-property 1 2 'display "שלום") (goto-char 3))"#);
        let shown = vm.shown_query_span(window, buffer, 2..5, None).unwrap();
        assert_eq!(shown.text.utf8, "שלום 123");
        assert_eq!(shown.display_byte(2), "שלום ".len());
    }

    #[test]
    fn a_partial_span_keeps_isolates_and_the_following_text() {
        let (mut vm, window, buffer) = setup(r#"(progn (insert "a\u2067שלום 123\u2069z\nplain") (goto-char 1))"#);
        let start = "a\u{2067}שלום ".len();
        let shown = vm.shown_query_span(window, buffer, start..start + 2, None).unwrap();
        assert_eq!(shown.text.utf8, "a\u{2067}שלום 123\u{2069}z\n");
        assert_eq!(shown.display_byte(start), start);
        let view = BufferView::new(vm.shown_text(buffer).unwrap());
        assert!(!view.simple_ltr(start));
        assert!(view.simple_ltr(shown.range.end));
    }
}
