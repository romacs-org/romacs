//! Document views' events as Lisp reads them (lisp/documents/documents.el):
//! the special event `(romacs-document ID TYPE PLIST)`, which
//! `special-event-map` runs at once, as a model's.
use crate::{Result, Value, Vm, prim::Leaf};
use romacs_display_protocol::document::DocumentEvent;

impl Vm {
    /// The render thread's EVENT about view ID as the special event Lisp
    /// reads: `(romacs-document ID TYPE PLIST)`.
    pub(crate) fn document_event_value(&mut self, id: u32, event: &DocumentEvent) -> Value {
        let kind = self.intern("romacs-document");
        let id = Value::expect_fixnum(id);
        let ty = self.intern(event.kind());
        let mut items = Vec::with_capacity(4);
        match event {
            DocumentEvent::Presented => {}
            DocumentEvent::Staged { revision, pages, place, ticket } => {
                if ticket.current() {
                    items.push((":revision", Value::expect_fixnum(*revision)));
                    items.push((":pages", Value::expect_fixnum(*pages)));
                    items.push((":page", Value::expect_fixnum(place.page)));
                    items.push((":top", self.allocate_float(f64::from(place.top))));
                }
            }
            DocumentEvent::Ready { pages, edition } => {
                items.push((":pages", Value::expect_fixnum(*pages)));
                if let Some(handle) = edition { items.extend(Leaf::new(self).doc_edition(handle.clone())); }
            }
            DocumentEvent::Failed { error, password } => {
                items.push((":error", self.event_text(error)));
                items.push((":password", Value::from_bool(*password)));
            }
            DocumentEvent::Moved(place) => {
                items.push((":page", Value::expect_fixnum(place.page)));
                items.push((":top", self.allocate_float(f64::from(place.top))));
                items.push((":scale", self.allocate_float(f64::from(place.scale))));
                items.push((":goto", place.goto.map_or(Value::NIL, Value::expect_fixnum)));
            }
            DocumentEvent::Link { page, y, uri } => {
                items.push((":page", page.map_or(Value::NIL, Value::expect_fixnum)));
                items.push((":y", self.optional_float(*y)));
                items.push((":uri", uri.as_deref().map_or(Value::NIL, |uri| self.event_text(uri))));
            }
            DocumentEvent::Selected { page, text, rects } => {
                items.push((":page", Value::expect_fixnum(*page)));
                items.push((":text", self.event_text(text)));
                let rects = rects.iter().rev().fold(Value::NIL, |tail, rect| {
                    let numbers = rect.map(|n| self.allocate_float(f64::from(n)));
                    let list = self.list_value(&numbers);
                    self.alloc_cons(list, tail)
                });
                items.push((":rects", rects));
            }
        }
        let plist = Leaf::new(self).plist(&items);
        self.list_value(&[kind, id, ty, plist])
    }

    /// Run the render thread's EVENT about view ID as the special event it
    /// is, between commands, as [`Vm::run_model_event`] does a model's.
    ///
    /// # Errors
    /// What the binding signalled, or a quit.
    pub fn run_document_event(&mut self, id: u32, event: &DocumentEvent) -> Result<()> {
        let value = self.document_event_value(id, event);
        self.dispatch_display_event(value)
    }
}

#[cfg(test)]
mod tests {
    use super::{DocumentEvent, Vm};
    use crate::handle::Local;

    #[test]
    fn moved_distinguishes_layout_jump_and_scroll() {
        use romacs_display_protocol::document::DocumentPlace;

        let mut vm = Vm::new();
        for (goto, expected) in [(Some(0), "0"), (Some(7), "7"), (None, "nil")] {
            let moved = DocumentEvent::Moved(DocumentPlace { page: 1, top: 0.5, scale: 1.5, goto });
            let value = vm.document_event_value(3, &moved);
            assert_eq!(Local::new(&vm, value).display().unwrap(),
                format!("(romacs-document 3 moved (:page 1 :top 0.5 :scale 1.5 :goto {expected}))"));
        }
    }

    #[test]
    fn document_events_preserve_unicode_rectangle_order_and_missing_link_fields() {
        let mut vm = Vm::new();
        let selected = DocumentEvent::Selected { page: 7, text: "Ω".into(), rects: vec![[0.5, 1.5, 2.5, 3.5], [4.5, 5.5, 6.5, 7.5]] };
        let value = vm.document_event_value(3, &selected);
        assert_eq!(Local::new(&vm, value).display().unwrap(),
            r#"(romacs-document 3 selected (:page 7 :text "Ω" :rects ((0.5 1.5 2.5 3.5) (4.5 5.5 6.5 7.5))))"#);
        let link = DocumentEvent::Link { page: None, y: None, uri: None };
        let value = vm.document_event_value(3, &link);
        assert_eq!(Local::new(&vm, value).display().unwrap(), "(romacs-document 3 link (:page nil :y nil :uri nil))");
    }
}
