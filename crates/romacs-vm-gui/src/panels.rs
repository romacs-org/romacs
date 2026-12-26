//! Since when each floating panel shows the text it does, where it does. A
//! press names the presentation it was made on: read after a slow command, it
//! may be on rows that are gone.
use romacs_layout_input::{ChildFrameSnapshot, FrameSnapshot, PlacedWindowSnapshot};
use romacs_vm::{CommandEvent, HostEvent};
use romacs_display_runtime::thread_comm::{InputEvent, PointerTarget};

/// The panels of the frames on screen, each last painted text's first
/// presentation.
#[derive(Default)]
pub struct Panels(Vec<Panel>);

struct Panel {
    root: u64,
    frame: u64,
    since: u64,
    windows: Vec<PlacedWindowSnapshot>,
}

impl Panels {
    /// FRAME is painted as PRESENTATION.
    pub fn painted(&mut self, frame: &FrameSnapshot, presentation: u64) {
        let before = std::mem::take(&mut self.0);
        let of_frame = |child: &ChildFrameSnapshot| {
            let since = before.iter().find(|panel| panel.frame == child.id && same_text(&panel.windows, &child.windows))
                .map_or(presentation, |panel| panel.since);
            Panel { root: frame.id, frame: child.id, since, windows: child.windows.clone() }
        };
        self.0 = frame.children.iter().map(of_frame).collect();
        self.0.extend(before.into_iter().filter(|panel| panel.root != frame.id));
    }

    /// READ, what EVENT stands for, told whether the panel it is on has
    /// shown other text since the presentation it was made on.
    pub fn dated(&self, event: &InputEvent, mut read: HostEvent) -> HostEvent {
        if let HostEvent::Key(CommandEvent::Pointer(pointer)) | HostEvent::NativeKey(CommandEvent::Pointer(pointer), _) = &mut read
            && let Some(panel) = &mut pointer.panel
            && let Some(made) = presentation(event)
        {
            panel.replaced = self.0.iter().any(|shown| shown.frame == panel.frame && made < shown.since);
        }
        read
    }
}

/// The presentation a pointer EVENT was made on.
fn presentation(event: &InputEvent) -> Option<u64> {
    match event {
        InputEvent::Tracked { event, .. } => presentation(event),
        InputEvent::PositionedPointer(input) => match input.target {
            PointerTarget::Presented { presentation } => Some(presentation),
            PointerTarget::Unpresented => None,
        },
        _ => None,
    }
}

/// Where in its panel a window's text begins, and with which.
fn place(window: &PlacedWindowSnapshot) -> (u32, u32, bool, u32, usize) {
    (window.x, window.y, window.snapshot.header_line.is_some(), window.snapshot.vscroll_px, window.snapshot.start_byte)
}

/// Whether windows A and B show the same text of the same buffers in the same
/// place: a prompt that wraps moves the rows below it. The minibuffer's is no
/// row of a panel.
fn same_text(a: &[PlacedWindowSnapshot], b: &[PlacedWindowSnapshot]) -> bool {
    let rows = |windows: &[PlacedWindowSnapshot]| windows.iter().filter(|window| window.buffer_id.is_some()).count();
    rows(a) == rows(b) && a.iter().zip(b).filter(|(a, _)| a.buffer_id.is_some()).all(|(a, b)| {
        a.buffer_id == b.buffer_id && place(a) == place(b)
            && (std::sync::Arc::ptr_eq(&a.snapshot, &b.snapshot) || a.snapshot.text.utf8 == b.snapshot.text.utf8)
    })
}

#[cfg(test)]
mod tests {
    use super::Panels;
    use romacs_display_runtime::thread_comm::{InputEvent, PointerAction, PointerPosition, PointerTarget, PositionedPointerInput};
    use romacs_vm::{CommandEvent, HostEvent, PointerEvent, PointerPanel};

    /// Whether a press on panel FRAME made on PRESENTATION is on rows since replaced.
    fn replaced(panels: &Panels, frame: u64, presentation: u64) -> bool {
        let event = InputEvent::PositionedPointer(PositionedPointerInput {
            position: PointerPosition { x: 1.0, y: 1.0, target_frame_id: frame, root_frame_id: 1 },
            target: PointerTarget::Presented { presentation },
            action: PointerAction::Button { button: 1, pressed: true, travel: 0, modifiers: 0 },
        });
        let press = PointerEvent { panel: Some(PointerPanel { frame, replaced: false }), x: 1, y: 1, modifiers: String::new(), action: romacs_vm::PointerAction::Press(1) };
        let HostEvent::Key(CommandEvent::Pointer(read)) = panels.dated(&event, HostEvent::Key(CommandEvent::Pointer(press))) else { unreachable!() };
        read.panel.unwrap().replaced
    }

    /// A panel's rows are replaced when its text is, not at each paint: a
    /// selection moving, the frame below changing and another panel leave a
    /// press made before them on the rows it was made on.
    #[test]
    fn a_press_is_on_the_rows_its_presentation_showed() {
        let mut vm = romacs_vm::Vm::new();
        vm.install_lisp_prelude().unwrap();
        vm.set_frame_geometry(800, 600, 20, 10).unwrap();
        vm.eval_source("(progn (setq resize-mini-windows t truncate-partial-width-windows nil rows (get-buffer-create \"rows\")) (with-current-buffer rows (insert \"one\ntwo\")) \
                        (setq panel (romacs--create-frame `((parent-frame . ,(selected-frame)) (minibuffer . ,(minibuffer-window)) (width . 10) (height . 4)))) \
                        (set-window-buffer (frame-root-window panel) rows) (romacs--host-minibuffer panel))").unwrap();
        let mut panels = Panels::default();
        let mut paint = |vm: &mut romacs_vm::Vm, change: &str, presentation| {
            vm.eval_source(change).unwrap();
            let frame = vm.frame_snapshot(800, 600).unwrap();
            panels.painted(&frame, presentation);
            [1, 2, 3, 4].map(|made| replaced(&panels, frame.children[0].id, made))
        };
        assert_eq!(paint(&mut vm, "nil", 1), [false; 4]);
        assert_eq!(paint(&mut vm, "(progn (insert \"below\") (set-window-point (frame-root-window panel) 5))", 2), [false; 4]);
        assert_eq!(paint(&mut vm, "(with-current-buffer rows (goto-char 1) (insert \"new\n\"))", 3), [true, true, false, false]);
        assert_eq!(paint(&mut vm, "(insert \"again\")", 4), [true, true, false, false]);
        // A longer prompt above them moves the same rows down.
        let longer = "(with-current-buffer (window-buffer (minibuffer-window)) (insert (make-string 25 ?x)))";
        assert_eq!(paint(&mut vm, longer, 5), [true; 4]);
    }
}
