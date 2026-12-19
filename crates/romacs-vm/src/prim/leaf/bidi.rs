//! xdisp.c `Fcurrent_bidi_paragraph_direction` over `romacs_core::bidi`'s search.
use super::{Fault, Leaf, Value};
use crate::data::Object;

impl Leaf<'_> {
    /// `current-bidi-paragraph-direction`: BUFFER's (default the current
    /// buffer's) `bidi-paragraph-direction` when set, else the direction of
    /// the paragraph at or before its point; left to right when
    /// `bidi-display-reordering` is nil or the buffer is unibyte.
    pub(crate) fn current_bidi_paragraph_direction(&mut self, buffer: Value) -> super::super::Out {
        let buffer = if buffer == Value::NIL { self.current_buffer()? } else { buffer };
        if !matches!(self.vm.object_if(buffer), Some(Object::Buffer(_) | Object::ByteBuffer(_))) {
            return Err(Fault::Wrong("bufferp", buffer));
        }
        let slot = self.vm.known_captured(crate::known::Known::CurrentBuffer);
        let saved = self.vm.var(slot);
        self.vm.set_var(slot, buffer);
        let answer = self.paragraph_direction_here(buffer);
        self.vm.set_var(slot, saved);
        answer
    }

    fn paragraph_direction_here(&mut self, buffer: Value) -> super::super::Out {
        let var = |leaf: &mut Self, name: &str| -> std::result::Result<Value, Fault> {
            let symbol = leaf.intern(name);
            Ok(leaf.variable_value(symbol)?.unwrap_or(Value::NIL))
        };
        let left = self.intern("left-to-right");
        if var(self, "bidi-display-reordering")? == Value::NIL || matches!(self.vm.object_if(buffer), Some(Object::ByteBuffer(_))) {
            return Ok(left);
        }
        let given = var(self, "bidi-paragraph-direction")?;
        if given != Value::NIL { return Ok(given); }
        let rtl = self.vm.with_paragraphs(None, |_, point, base| base(point))?;
        Ok(if rtl { self.intern("right-to-left") } else { left })
    }
}
