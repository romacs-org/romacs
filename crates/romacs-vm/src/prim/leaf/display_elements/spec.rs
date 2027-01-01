//! The display replacement shared by the iterator and point adjustment.
use super::{Fault, R, Replacement, Syms, View};
use crate::Value;
use crate::fringe::Indicator;
use crate::prim::Leaf;

#[derive(Default)]
pub(super) struct DisplaySpec {
    pub(super) replacement: Option<Replacement>,
    pub(super) skipped_condition: bool,
}

impl Leaf<'_> {
    /// Whether SPEC shows a replacement over invisible text. Unsupported
    /// specifications do not override invisibility during point motion.
    pub(crate) fn display_replaces(&mut self, spec: Value) -> bool {
        if spec == Value::NIL { return false; }
        if self.vm.str_view(spec).is_some() { return true; }
        let syms = Syms::new(self);
        self.display_spec(&syms, spec, None).is_ok_and(|r| r.replacement.is_some())
    }

    pub(super) fn display_spec(&mut self, s: &Syms, spec: Value, overlay: Option<&View>) -> R<DisplaySpec> {
        let mut spec = spec;
        let mut conditions = true;
        if let Some((head, tail)) = self.pair(spec) && head == s.disable_eval {
            conditions = false;
            spec = self.pair(tail).map_or(Value::NIL, |(first, _)| first);
        }
        let simple = |leaf: &Leaf<'_>, head: Value| {
            head != Value::NIL && ![s.image, s.surface, s.tree, s.space, s.when, s.slice, s.space_width, s.height, s.raise, s.left_fringe, s.right_fringe, s.min_width]
                .contains(&head) && !leaf.pair(head).is_some_and(|(h, _)| h == s.margin)
        };
        let items: Vec<Value> = match self.pair(spec) {
            Some((head, _)) if simple(self, head) => self.vm.list_values(spec).unwrap_or_default(),
            _ => self.vector_values(spec).unwrap_or_else(|_| vec![spec]),
        };
        let mut found = DisplaySpec::default();
        // `(slice X Y WIDTH HEIGHT)' beside an image picks its part (it->slice).
        let mut slice = Value::NIL;
        for item in items {
            if let Some((head, tail)) = self.pair(item) && head == s.slice { slice = tail; }
            let single = self.single_display_spec(s, item, conditions, overlay.is_some())?;
            found.skipped_condition |= single.skipped_condition;
            let Some(r) = single.replacement else { continue };
            if let Some(view) = overlay {
                // Keep the placeholder out of the text even when the
                // requested side has no room and no alternative follows.
                if let Replacement::Indicator(indicator) = r && !self.indicator_fits(view, indicator)? {
                    found.replacement.get_or_insert(r);
                    continue;
                }
                found.replacement = Some(r);
                break;
            }
            found.replacement.get_or_insert(r);
        }
        if let Some(Replacement::Image(_, _, part)) = &mut found.replacement { *part = slice; }
        Ok(found)
    }

    fn indicator_fits(&self, view: &View, indicator: Indicator) -> R<bool> {
        Ok(match indicator {
            Indicator::Fringe { right, .. } => self.vm.window_fringe_widths(view.window).map_err(Fault::Error)?[usize::from(right)] > 0,
            Indicator::Margin { right, .. } => [view.left_margin, view.right_margin][usize::from(right)] > 0,
        })
    }

    /// A leaf cannot invoke Lisp. For unknown conditions only accept a
    /// side indicator on an overlay string. Never hide buffer text or
    /// choose an inline replacement on the strength of an unevaluated form.
    fn single_display_spec(&mut self, s: &Syms, spec: Value, conditions: bool, overlay: bool) -> R<DisplaySpec> {
        let mut spec = spec;
        let mut conditional = false;
        if let Some((head, rest)) = self.pair(spec) && head == s.when {
            let Some((form, value)) = self.pair(rest) else { return Ok(DisplaySpec::default()) };
            if !conditions || form == Value::NIL || value == Value::NIL { return Ok(DisplaySpec::default()); }
            conditional = form != Value::TRUE;
            spec = value;
        }
        let replacement = if conditional && !overlay { None } else { self.display_body(s, spec, conditional)? };
        Ok(DisplaySpec { replacement, skipped_condition: conditional && replacement.is_none() })
    }

    fn display_body(&mut self, s: &Syms, spec: Value, side_only: bool) -> R<Option<Replacement>> {
        if let Some((head, rest)) = self.pair(spec) {
            let has_arg = self.pair(rest).is_some();
            if has_arg && [s.height, s.space_width, s.raise].contains(&head) { return Ok(None); }
            if head == s.slice || head == s.min_width { return Ok(None); }
            if (head == s.left_fringe || head == s.right_fringe) && let Some((bitmap, tail)) = self.pair(rest) {
                let face = self.pair(tail).map_or(Value::NIL, |p| p.0);
                return Ok(Some(Replacement::Indicator(Indicator::Fringe { right: head == s.right_fringe, bitmap, face })));
            }
        }
        self.display_replacement(s, spec, side_only)
    }

    fn display_replacement(&mut self, s: &Syms, spec: Value, side_only: bool) -> R<Option<Replacement>> {
        // `(margin LOCATION)': a nil or absent LOCATION is the text area.
        let (value, location) = match self.pair(spec) {
            Some((head, rest)) if let Some((h, tail)) = self.pair(head) && h == s.margin => {
                let location = self.pair(tail).map_or(Value::NIL, |(l, _)| l);
                if location == Value::NIL || location == s.left_margin || location == s.right_margin {
                    (self.pair(rest).map_or(rest, |(v, _)| v), location)
                } else { (spec, Value::NIL) }
            }
            _ => (spec, Value::NIL),
        };
        let text_area = location == Value::NIL;
        if !text_area && self.vm.str_view(value).is_some() {
            return Ok(Some(Replacement::Indicator(Indicator::Margin { right: location == s.right_margin, string: value })));
        }
        if side_only { return Ok(None); }
        Ok(if self.vm.str_view(value).is_some() { Some(Replacement::String(value)) }
            else if self.pair(value).is_some_and(|(h, _)| h == s.space) { Some(Replacement::Space(value, text_area)) }
            // valid_image_p, on a window-system frame only: elsewhere the text shows.
            // A live native surface (a model) shows as an image does.
            else if self.vm.ui.window_system_open()
                && match self.pair(value) {
                    Some((h, _)) if h == s.image => self.image_spec(value)?.is_some(),
                    Some((h, _)) if h == s.surface => self.surface_glyph(value).is_some(),
                    _ => false,
                } { Some(Replacement::Image(value, text_area, Value::NIL)) }
            else if self.vm.ui.window_system_open() && self.pair(value).is_some_and(|(h, _)| h == s.tree) { Some(Replacement::Tree(value, text_area)) }
            else { None })
    }
}
