//! The native `yank-handle-*` functions, until subr.el defines its own.
use crate::coordinates::CharOffset;
use crate::data::Object;
use crate::properties::Key;
use crate::store_val::{StoreVal, store_key};
use crate::{Primitive, Result, Value, Vm};

fn offset(v: Value) -> Result<CharOffset> {
    CharOffset::from_position(v.as_integer()?).ok_or_else(|| "index out of range".into())
}

impl Vm {
    pub(super) fn yank_properties(&mut self, op: Primitive, start: usize, n: usize) -> Result<Value> {
        use Primitive::{YankCategory, YankFontLockFace};
        if n != 3 {
            return Err("wrong primitive arity".into());
        }
        let value = self.mutator.stack[start];
        if value == Value::NIL
            || op == YankFontLockFace
                && self.annotation_variable("font-lock-defaults") != Value::NIL
        {
            return Ok(Value::NIL);
        }
        let category = if op == YankCategory {
            let plist = self.list_values(self.symbol_plist(value)?)?;
            if !plist.len().is_multiple_of(2) {
                return Err("property list required".into());
            }
            plist
                .chunks_exact(2)
                .map(|pair| Ok((Key::of(pair[0]).ok_or("symbol required")?, pair[1])))
                .collect::<Result<Vec<_>>>()?
        } else {
            vec![]
        };
        let category_uninterned = category.iter().any(|&(k, _)| self.is_uninterned_key(k));
        let category_sv: Vec<(Key, StoreVal)> = category
            .into_iter()
            .map(|(k, v)| (k, self.intern_store_val(v)))
            .collect();
        let face_sv = (op == YankFontLockFace).then(|| self.intern_store_val(value));
        let index = self.buffer_index()?;
        let Object::Buffer(t) = self.objects.entry_mut(index) else {
            return Err("text buffer required".into());
        };
        let a = t.byte_of_char(offset(self.mutator.stack[start + 1])?)?;
        let b = t.byte_of_char(offset(self.mutator.stack[start + 2])?)?;
        let range = a.min(b)..a.max(b);
        if range.start < t.accessible().start || range.end > t.accessible().end {
            return Err("index out of range".into());
        }
        let changed = if let Some(face) = face_sv {
            t.prop_put(range.start.0..range.end.0, &[(store_key(Key::FACE), face, romacs_store::Typed::None)], false)
        } else {
            t.prop_merge_defaults(range.start.0..range.end.0, &category_sv, category_uninterned)
        };
        if changed { t.state.record_change(false); }
        Ok(Value::NIL)
    }
}
