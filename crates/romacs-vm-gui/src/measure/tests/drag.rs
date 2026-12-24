//! A line between windows follows the pointer that drags it (mouse.el's
//! `mouse-drag-line`, which reads where the pointer is at each motion).
use super::*;
use romacs_vm::{HostEvent, HostFrame, HostInput, WindowEnd};
use std::cell::Cell;

/// A display whose pointer stands where a test puts it.
struct Pointing(Rc<Cell<(i32, i32)>>);
impl HostInput for Pointing {
    fn input_pending(&mut self) -> bool { false }
    fn redisplay(&mut self, _: HostFrame) -> Result<Vec<WindowEnd>, String> { Ok(vec![]) }
    fn next_event(&mut self, _: Option<std::time::Duration>) -> Result<HostEvent, String> { Err("no events".into()) }
    fn pointer(&mut self) -> Option<(i32, i32)> { Some(self.0.get()) }
}

#[test]
fn a_dragged_divider_follows_the_pointer() {
    let mut h = hosted_with(Some((1213, 800)));
    h.vm.set_display_host(Some(Box::new(crate::fonts::Display::new().unwrap())));
    assert!(h.vm.open_display());
    let at = Rc::new(Cell::new((600, 40)));
    h.vm.set_host_input(Some(Box::new(Pointing(Rc::clone(&at)))));
    h.eval("(progn (modify-frame-parameters nil '((right-divider-width . 5))) (setq window-resize-pixelwise t before (window-pixel-width))
      (mouse-drag-line (list 'down-mouse-1 (posn-at-x-y (- before 2) 30 (selected-window) t)) 'vertical))");
    let widths: Vec<String> = [637, 611, 540].map(|x| {
        at.set((x, 45));
        h.eval("(progn (funcall (lookup-key overriding-terminal-local-map [mouse-movement]) (list 'mouse-movement (posn-at-x-y 40 30 (next-window)))) (- (window-pixel-width) before))")
    }).into();
    assert_eq!(widths, ["37", "11", "-60"]);
}
