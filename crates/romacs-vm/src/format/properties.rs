//! Move text properties from the template and its %s fields to the
//! formatted string, as GNU `styled_format` does in editfns.c.
use crate::{Result, Value, Vm, data::{Object, StringProperties}, lstring, quit::Steps, store_val::StoreVal};
use romacs_store::{PropSet, Runs};
use std::ops::Range;

struct FieldPlacement {
    span: Range<usize>,
    value: Value,
    formatted: bool,
}

pub(super) struct Placement {
    template: Vec<usize>,
    fields: Vec<FieldPlacement>,
}

impl Placement {
    pub(super) fn new(chars: usize, styled: bool) -> Self {
        Self {
            template: if styled { vec![0; chars + 1] } else { Vec::new() },
            fields: Vec::new(),
        }
    }

    pub(super) fn has_properties(&self) -> bool {
        !self.template.is_empty() || !self.fields.is_empty()
    }

    pub(super) fn land(&mut self, range: Range<usize>, at: usize) {
        if !self.template.is_empty() {
            self.template[range].fill(at);
        }
    }

    pub(super) fn field(&mut self, mut span: Range<usize>, padding: usize, value: Value, formatted: bool) {
        // With a styled template, left padding inherits the argument's properties too.
        if self.template.is_empty() { span.start += padding; }
        self.fields.push(FieldPlacement { span, value, formatted });
    }

    /// The two sets of boundaries are independently in output order.
    /// Advance each cursor once, without an offset table for every byte.
    pub(super) fn shifter(&mut self) -> impl FnMut(usize, usize) + '_ {
        let mut template = self.template.iter_mut().peekable();
        let mut fields = self.fields.iter_mut()
            .flat_map(|field| [&mut field.span.start, &mut field.span.end]).peekable();
        move |through, extra| {
            while let Some(at) = template.next_if(|at| **at <= through) {
                *at += extra;
            }
            while let Some(at) = fields.next_if(|at| **at <= through) {
                *at += extra;
            }
        }
    }
}

/// Monotonic forward byte -> char cursor over a string's bytes.
/// O(1) identity for unibyte or ASCII strings.
struct ByteToChar<'a> {
    bytes: &'a [u8],
    identity: bool,
    byte: usize,
    ch: usize,
}

impl<'a> ByteToChar<'a> {
    fn new(bytes: &'a [u8], multibyte: bool, chars: usize) -> Self {
        Self { bytes, identity: !multibyte || bytes.len() == chars, byte: 0, ch: 0 }
    }

    #[inline]
    fn char_of(&mut self, target: usize) -> usize {
        if self.identity { return target; }
        while self.byte < target && self.byte < self.bytes.len() {
            self.byte += lstring::string_char(&self.bytes[self.byte..]).1;
            self.ch += 1;
        }
        self.ch
    }
}

/// Monotonic forward char -> byte cursor over one field slice of `out`.
/// O(1) identity for unibyte output.
struct CharToByte<'a> {
    bytes: &'a [u8],
    multibyte: bool,
    ch: usize,
    byte: usize,
}

impl<'a> CharToByte<'a> {
    fn new(bytes: &'a [u8], multibyte: bool) -> Self {
        Self { bytes, multibyte, ch: 0, byte: 0 }
    }

    #[inline]
    fn byte_of(&mut self, target: usize) -> usize {
        if !self.multibyte { return target.min(self.bytes.len()); }
        while self.ch < target && self.byte < self.bytes.len() {
            self.byte += lstring::string_char(&self.bytes[self.byte..]).1;
            self.ch += 1;
        }
        self.byte
    }
}

type ScratchPairs = Vec<(romacs_store::Key, StoreVal, romacs_store::Typed)>;

fn push_run(runs: &mut Vec<(usize, PropSet<StoreVal>)>, cursor: &mut usize, span: Range<usize>, set: &PropSet<StoreVal>) {
    if span.is_empty() || set.is_empty() { return; }
    if span.start > *cursor {
        runs.push((span.start - *cursor, PropSet::default()));
    }
    runs.push((span.len(), set.clone()));
    *cursor = span.end;
}

fn finish_runs(mut runs: Vec<(usize, PropSet<StoreVal>)>, cursor: usize, total: usize, uninterned: bool) -> StringProperties {
    if runs.is_empty() { return StringProperties::default(); }
    if cursor < total {
        runs.push((total - cursor, PropSet::default()));
    }
    StringProperties::from_runs(Runs::from_runs(runs), uninterned)
}

fn merge_set(dst: &mut StringProperties, len: usize, span: Range<usize>, set: &PropSet<StoreVal>, uninterned: bool, scratch: &mut ScratchPairs) {
    if span.is_empty() || set.is_empty() { return; }
    let empty_underneath = dst.is_empty()
        || dst.runs().at(span.start).is_some_and(|(cur, r)| cur.is_empty() && r.end >= span.end);
    if empty_underneath {
        dst.set_props(len, span, set.clone(), uninterned);
        return;
    }
    scratch.clear();
    scratch.extend(set.props().iter().map(|p| (p.key, p.value.clone(), p.typed.clone())));
    dst.put_pairs(len, span, scratch, uninterned);
}

impl Vm {
    pub(super) fn format_style(&self, value: Value) -> Option<&StringProperties> {
        let (Object::String(s) | Object::RawString(s)) = self.object_if(value)? else { return None };
        (!s.properties.is_empty()).then_some(&s.properties)
    }

    fn visit_field_runs(
        &self,
        field: &FieldPlacement,
        out: &[u8],
        multibyte: bool,
        check_stop: bool,
        steps: &mut Steps,
        mut emit: impl FnMut(Range<usize>, &PropSet<StoreVal>, bool),
    ) -> Option<()> {
        let (Some(own), Some(view)) = (self.format_style(field.value), self.str_view(field.value)) else {
            return Some(());
        };
        let field_bytes = &out[field.span.clone()];
        if field_bytes.is_empty() { return Some(()); }
        let uninterned = own.has_uninterned_key();
        let src_bytes = view.bytes();
        let direct = !field.formatted && (view.is_multibyte() == multibyte || src_bytes.is_ascii());
        if direct {
            debug_assert_eq!(field.span.len(), src_bytes.len());
            for (range, set) in own.runs().iter(0..src_bytes.len()) {
                if check_stop && steps.tick() && self.native_stop_due() { return None; }
                if set.is_empty() { continue; }
                emit((field.span.start + range.start)..(field.span.start + range.end), set, uninterned);
            }
            return Some(());
        }
        let mut src = ByteToChar::new(src_bytes, view.is_multibyte(), view.len());
        let mut dst = CharToByte::new(field_bytes, multibyte);
        for (range, set) in own.runs().iter(0..src_bytes.len()) {
            if check_stop && steps.tick() && self.native_stop_due() { return None; }
            if set.is_empty() { continue; }
            let begin = src.char_of(range.start);
            let start_off = dst.byte_of(begin);
            if start_off >= field_bytes.len() { break; }
            // A property reaching the argument's end extends over right padding.
            let end_off = if range.end == src_bytes.len() {
                field_bytes.len()
            } else {
                dst.byte_of(src.char_of(range.end))
            };
            emit((field.span.start + start_off)..(field.span.start + end_off), set, uninterned);
        }
        Some(())
    }

    fn template_properties(
        &self,
        format: Value,
        placement: &Placement,
        out_len: usize,
        check_stop: bool,
        steps: &mut Steps,
    ) -> Option<StringProperties> {
        let (Some(own), Some(view)) = (self.format_style(format), self.str_view(format)) else {
            return Some(StringProperties::default());
        };
        let bytes = view.bytes();
        let mut src = ByteToChar::new(bytes, view.is_multibyte(), view.len());
        let mut runs = Vec::new();
        let mut cursor = 0usize;
        for (range, set) in own.runs().iter(0..bytes.len()) {
            if check_stop && steps.tick() && self.native_stop_due() { return None; }
            if set.is_empty() { continue; }
            let span = placement.template[src.char_of(range.start)]..placement.template[src.char_of(range.end)];
            push_run(&mut runs, &mut cursor, span, set);
        }
        Some(finish_runs(runs, cursor, out_len, own.has_uninterned_key()))
    }

    fn fields_only_properties(
        &self,
        placement: &Placement,
        out: &[u8],
        multibyte: bool,
        check_stop: bool,
        steps: &mut Steps,
    ) -> Option<StringProperties> {
        let mut runs = Vec::new();
        let mut cursor = 0usize;
        let mut uninterned = false;
        for field in &placement.fields {
            if check_stop && steps.tick() && self.native_stop_due() { return None; }
            self.visit_field_runs(field, out, multibyte, check_stop, steps, |span, set, has_u| {
                uninterned |= has_u;
                push_run(&mut runs, &mut cursor, span, set);
            })?;
        }
        Some(finish_runs(runs, cursor, out.len(), uninterned))
    }

    fn format_properties(
        &self,
        format: Value,
        placement: &Placement,
        out: &[u8],
        multibyte: bool,
        check_stop: bool,
    ) -> Option<StringProperties> {
        let mut steps = Steps::default();
        if placement.template.is_empty() {
            return self.fields_only_properties(placement, out, multibyte, check_stop, &mut steps);
        }
        let mut properties = self.template_properties(format, placement, out.len(), check_stop, &mut steps)?;
        if placement.fields.is_empty() { return Some(properties); }
        let mut scratch = ScratchPairs::new();
        for field in &placement.fields {
            if check_stop && steps.tick() && self.native_stop_due() { return None; }
            self.visit_field_runs(field, out, multibyte, check_stop, &mut steps, |span, set, has_u| {
                merge_set(&mut properties, out.len(), span, set, has_u, &mut scratch);
            })?;
        }
        Some(properties)
    }

    pub(super) fn formatted_string(&mut self, template: Value, bytes: Vec<u8>, multibyte: bool, placement: &Placement) -> Result<Value> {
        if !placement.has_properties() {
            return Ok(self.make_lisp_string(bytes, multibyte));
        }
        let mut check_stop = true;
        let properties = loop {
            if let Some(props) = self.format_properties(template, placement, &bytes, multibyte, check_stop) {
                break props;
            }
            self.native_poll_text()?;
            check_stop = false;
        };
        if properties.is_empty() { return Ok(self.make_lisp_string(bytes, multibyte)); }
        let mut string = crate::data::LispString::from_bytes(bytes, multibyte);
        let len = string.bytes().len();
        string.properties = properties.into_for_len(len);
        let object = self.string_object(string);
        Ok(self.allocate_object(object))
    }
}

#[cfg(test)]
mod tests {
    use crate::Vm;
    use std::sync::Arc;

    #[test]
    fn styled_template_and_field_overlap_preserves_merge_semantics() -> crate::Result<()> {
        let mut vm = Vm::new();
        vm.install_lisp_prelude()?;
        // Field overrides 'face while preserving template's 'help-echo; unpropertized
        // suffix of the field retains template's 'face and 'help-echo; unpropertized
        // slot inside a partially styled template takes the field's properties cleanly.
        let ok = vm.eval_source(r#"
            (let* ((tpl (propertize "A%sB" 'face 'italic 'help-echo "tpl"))
                   (arg (concat (propertize "X" 'face 'bold 'mouse-face 'highlight) "Y"))
                   (out (format tpl arg))
                   (partial-tpl (concat (propertize "P" 'a 1) "%s" (propertize "Q" 'b 2)))
                   (partial-out (format partial-tpl (propertize "λZ" 'c 3))))
              (and (string= out "AXYB")
                   (eq (get-text-property 0 'face out) 'italic)
                   (equal (get-text-property 0 'help-echo out) "tpl")
                   (eq (get-text-property 1 'face out) 'bold)
                   (eq (get-text-property 1 'mouse-face out) 'highlight)
                   (equal (get-text-property 1 'help-echo out) "tpl")
                   (eq (get-text-property 2 'face out) 'italic)
                   (equal (get-text-property 2 'help-echo out) "tpl")
                   (null (get-text-property 2 'mouse-face out))
                   (eq (get-text-property 3 'face out) 'italic)
                   (eq (get-text-property 0 'a partial-out) 1)
                   (eq (get-text-property 1 'c partial-out) 3)
                   (eq (get-text-property 2 'c partial-out) 3)
                   (null (get-text-property 1 'a partial-out))
                   (eq (get-text-property 3 'b partial-out) 2)))"#)?;
        assert!(ok.is_t());
        Ok(())
    }

    #[test]
    fn raw_byte_promotion_shifts_template_and_field_spans() -> crate::Result<()> {
        let mut vm = Vm::new();
        vm.install_lisp_prelude()?;
        // 1) Raw-byte template promoted by multibyte %s shifts template & field spans.
        // 2) Styled unibyte %s with raw high bytes promoted by multibyte template maps
        //    each unibyte run onto its 2-byte internal raw-char span.
        let ok = vm.eval_source(r#"
            (let* ((raw-tpl (concat (propertize (unibyte-string 200) 'tprop 'raw) "%s"
                                    (propertize (unibyte-string 201) 'tprop 'tail)))
                   (out1 (format raw-tpl (propertize "λ" 'fprop 'greek)))
                   (raw-arg (concat (propertize (unibyte-string 128) 'r 'first)
                                    (propertize (unibyte-string 255) 'r 'second)))
                   (out2 (format "λ%s!" raw-arg)))
              (and (multibyte-string-p out1)
                   (= (length out1) 3)
                   (eq (get-text-property 0 'tprop out1) 'raw)
                   (eq (get-text-property 1 'fprop out1) 'greek)
                   (eq (get-text-property 2 'tprop out1) 'tail)
                   (multibyte-string-p out2)
                   (= (length out2) 4)
                   (null (get-text-property 0 'r out2))
                   (eq (get-text-property 1 'r out2) 'first)
                   (eq (get-text-property 2 'r out2) 'second)
                   (null (get-text-property 3 'r out2))))"#)?;
        assert!(ok.is_t());
        Ok(())
    }

    #[test]
    fn padding_inheritance_and_precision_truncation() -> crate::Result<()> {
        let mut vm = Vm::new();
        vm.install_lisp_prelude()?;
        let ok = vm.eval_source(r#"
            (let* ((arg (concat (propertize "a" 'p 'one) (propertize "b" 'p 'two)))
                   (unstyled-left (format "%4s" arg))
                   (styled-left (format (propertize "%4s" 'tpl 'yes) arg))
                   (right-pad (format "%-4s" arg))
                   (trunc (format "%.1s" arg)))
              (and (string= unstyled-left "  ab")
                   (null (get-text-property 0 'p unstyled-left))
                   (null (get-text-property 1 'p unstyled-left))
                   (eq (get-text-property 2 'p unstyled-left) 'one)
                   (eq (get-text-property 3 'p unstyled-left) 'two)
                   (string= styled-left "  ab")
                   (eq (get-text-property 0 'tpl styled-left) 'yes)
                   (eq (get-text-property 0 'p styled-left) 'one)
                   (eq (get-text-property 1 'p styled-left) 'two)
                   (eq (get-text-property 3 'p styled-left) 'two)
                   (string= right-pad "ab  ")
                   (eq (get-text-property 0 'p right-pad) 'one)
                   (eq (get-text-property 1 'p right-pad) 'two)
                   (eq (get-text-property 3 'p right-pad) 'two)
                   (string= trunc "a")
                   (eq (get-text-property 0 'p trunc) 'one)))"#)?;
        assert!(ok.is_t());
        Ok(())
    }

    #[test]
    fn large_styled_format_polls_quit() -> crate::Result<()> {
        let mut vm = Vm::new();
        vm.install_lisp_prelude()?;
        let styled = vm.eval_source_raw(r#"
            (let (parts)
              (dotimes (i 2500)
                (push (propertize "ab" 'face (if (= (% i 2) 0) 'bold 'italic)) parts))
              (apply #'concat parts))"#)?;
        let field_tpl = vm.eval_source_raw("\"%s\"")?;
        let signal = Arc::new(crate::quit::QuitSignal::new());
        vm.share_quit_signal(signal.clone());
        vm.enter_busy();
        // Template-run poll site.
        assert!(signal.interrupt(), "busy evaluator takes the press");
        let err = vm.inside_quit_scope(|vm| vm.format_values(&[styled], None)).unwrap_err();
        assert_eq!(err, crate::quit::ESCAPED, "styled template must poll and quit");
        vm.mutator.propagated_escape = None;
        vm.mutator.quit_ends();
        // Direct field-run poll site (visit_field_runs) + outside_quit_scope safety.
        assert!(signal.interrupt(), "busy evaluator takes the second press");
        let err = vm.inside_quit_scope(|vm| vm.format_values(&[field_tpl, styled], None)).unwrap_err();
        assert_eq!(err, crate::quit::ESCAPED, "styled field must poll and quit");
        vm.mutator.propagated_escape = None;
        vm.mutator.quit_ends();
        assert!(signal.interrupt(), "outside_quit_scope leaves press pending");
        let out = vm.outside_quit_scope(|vm| vm.format_values(&[field_tpl, styled], None))?;
        assert!(out != crate::Value::NIL && signal.due());
        Ok(())
    }
}
