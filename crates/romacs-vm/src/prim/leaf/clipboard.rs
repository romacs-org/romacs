use super::job_wait::Parked;
use super::{Fault, Leaf, Value};
use crate::prim::{Next, Out, Step};
use crate::worker_jobs::{JobTickets, Ticket};
use romacs_display_protocol::Selection;
use std::time::Duration;

/// How long another program has to hand its text over.
const READ_LIMIT: Duration = Duration::from_secs(1);

/// The desktop's text as its owner gave it: None for no text.
pub(crate) type Read = Result<Option<String>, String>;

/// A read of another program's text. The turn parks: C-g ends its wait at
/// once, and an answer that comes later is dropped.
impl Parked for Read {
    const SITE: &'static str = "clipboard";
    const WAITING: &'static str = "Reading the clipboard";
    fn waits(vm: &mut crate::Vm) -> &mut JobTickets<Self> {
        &mut vm.owner_turns.clipboard
    }
    fn finish(self, cx: &mut Leaf<'_>, _: &[Value]) -> Next {
        let text = self.map_err(Fault::Error)?;
        Ok(Step::Done(text.map_or(Value::NIL, |text| cx.string(&text))))
    }
}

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

    pub(crate) fn clipboard_text(&mut self, primary: Value) -> Next {
        let selection = if primary == Value::NIL { Selection::Clipboard } else { Selection::Primary };
        // CLOCK: the owner's time to answer, which the host's read ends at too.
        let deadline = crate::host::monotonic() + READ_LIMIT;
        let (ticket, promise) = Ticket::promised(
            deadline,
            || Err("The program that owns the selection did not answer".into()),
            || Err("The display closed while reading the selection".into()),
        ).map_err(|error| Fault::Error(format!("{}: {error}", Read::WAITING)))?;
        self.with_clipboard(|host| host.read_selection_text(selection, deadline, Box::new(move |text| promise.keep(text))))?;
        self.job_park(ticket, &[])
    }

    pub(crate) fn clipboard_set(&mut self, text: Value) -> Out {
        // Copy before entering the host: only owned Rust bytes can cross the
        // display transport, never a Value or a borrow into the VM heap.
        let text = self.string_text(text)?;
        self.with_clipboard(|host| host.set_clipboard_text(&text))?;
        Ok(Value::NIL)
    }

    pub(crate) fn primary_offer(&mut self, text: Value) -> Out {
        let text = self.string_text(text)?;
        self.with_clipboard(|host| host.offer_primary(&text))?;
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
