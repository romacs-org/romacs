use super::{Fault, Leaf, Value};
use crate::prim::Out;

impl Leaf<'_> {
    fn with_clipboard<T>(
        &mut self,
        call: impl FnOnce(&mut (dyn crate::host_input::HostInput + 'static)) -> std::result::Result<T, String>,
    ) -> std::result::Result<T, Fault> {
        self.quittable(|cx| {
            cx.native_poll()?;
            // No Lisp callback or GC occurs during the host's bounded wait. End the
            // host borrow before allocating any Lisp value.
            let result = cx.vm.ui.with_input(call);
            cx.native_poll()?;
            result
                .ok_or_else(|| Fault::Error("native clipboard is unavailable".into()))?
                .map_err(Fault::Error)
        })
    }

    pub(crate) fn clipboard_text(&mut self) -> Out {
        let text = self.with_clipboard(crate::host_input::HostInput::clipboard_text)?;
        Ok(match text {
            Some(text) => self.string(&text),
            None => Value::NIL,
        })
    }

    pub(crate) fn clipboard_set(&mut self, text: Value) -> Out {
        // Copy before entering the host: only owned Rust bytes can cross the
        // display transport, never a Value or a borrow into the VM heap.
        let text = self.string_text(text)?;
        self.with_clipboard(|host| host.set_clipboard_text(&text))?;
        Ok(Value::NIL)
    }

    pub(crate) fn clipboard_offers(&mut self) -> Out {
        let offers = self.with_clipboard(crate::host_input::HostInput::clipboard_offers)?;
        self.quittable(|cx| {
            let mut steps = super::quit_poll::Steps::default();
            let mut list = Value::NIL;
            for offer in offers.into_iter().rev() {
                if steps.tick() { cx.native_poll()?; }
                let item = cx.string(&offer);
                list = cx.cons(item, list);
            }
            Ok(list)
        })
    }

    pub(crate) fn clipboard_image(&mut self, mime: Value) -> Out {
        // Copy before entering the host: only owned Rust text can cross the
        // display transport, never a Value or a borrow into the VM heap.
        let mime = self.string_text(mime)?;
        let bytes = self.with_clipboard(|host| host.clipboard_image(&mime))?;
        Ok(match bytes {
            Some(bytes) => self.make_string(bytes, false),
            None => Value::NIL,
        })
    }
}
