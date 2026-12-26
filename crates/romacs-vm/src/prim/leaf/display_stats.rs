//! Redisplay's counts from Lisp (`crate::display_stats`).
use super::{Fault, Leaf};
use crate::Value;

impl Leaf<'_> {
    /// `Vm::display_stats`.
    pub(crate) fn display_stats(&mut self, reset: bool) -> std::result::Result<Value, Fault> {
        self.vm.display_stats(reset).map_err(Fault::Error)
    }

    /// `romacs--moved-frames`: the display's counts.
    pub(crate) fn moved_frames(&mut self) -> std::result::Result<Value, Fault> {
        let counts = self.vm.ui.with_window_system(|host| host.moved_frames()).unwrap_or_default();
        let mut rows = Vec::with_capacity(counts.len());
        for (mover, frames) in counts {
            let (mover, frames) = (self.intern(mover), Value::integer(frames).map_err(Fault::Error)?);
            rows.push(self.cons(mover, frames));
        }
        Ok(self.list(&rows))
    }
}
