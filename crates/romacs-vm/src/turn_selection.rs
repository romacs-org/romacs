//! A host turn's selected window across its parks (`park.rs`). A resumed
//! turn runs in the window and frame it parked in, as GNU's command would
//! after its wait; the user's selection comes back once it parks again or
//! ends, unless it selected another window itself after resuming: then its
//! choice stands, as GNU's command result does (`pop-to-buffer` at a
//! command's end). The current buffer is the turn's throughout.
//!
//! A turn whose window was deleted while it waited runs in a live window
//! showing its current buffer, one on its frame first, never the user's.
//! With none, a command signals at its first quit look, before its
//! continuation goes on (`Vm::take_window_lost`), and unwinds as any error
//! does. A timer, a filter or a hook had no window of its own, only the
//! user's when it began: it goes on in the one the user has now.
use crate::{Known, Value, Vm, data::{LispString, Object}, threaded::Escape};

/// A window and its frame, by their stable ids: no heap reference to trace.
#[derive(Clone, Copy, Debug, PartialEq, Eq, romacs_snapshot::Snapshot)]
pub(crate) struct Selection {
    window: u64,
    frame: u64,
}

/// The selection a resumed turn's own replaced, and the window it then ran
/// in.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Swapped {
    user: Selection,
    own: Option<u64>,
    /// Input belongs to another buffer for this resumption.
    pub(super) background: bool,
    /// No window still shows this turn's buffer. Signal once at its next quit check.
    window_lost: bool,
    /// Where the turn that writes the own window's buffer left point.
    writer: Option<HeldPoint>,
}

/// The point of the buffer at INDEX, whose id is ID.
#[derive(Clone, Copy, Debug)]
struct HeldPoint {
    index: usize,
    id: u64,
    position: i64,
}

impl Vm {
    /// The selected window and frame now, once the windows exist.
    pub(crate) fn selection_now(&self) -> Option<Selection> {
        let window = self.window(self.selected_window_peek()).ok()?;
        Some(Selection { window: window.id, frame: self.frame(window.frame).ok()?.id })
    }

    /// Select WINDOW, live: no hook, no use time, no `buffer-list` change,
    /// and the current buffer kept.
    fn select_quietly(&mut self, window: Value) {
        let current = self.buffer_cell();
        let selected = self.select_window_value(window, false);
        debug_assert!(selected.is_ok(), "a live window selects: {selected:?}");
        self.set_buffer_cell(current);
    }

    /// The window a resuming turn runs in: its OWN, live, or else one
    /// showing its current buffer, on its frame first, other than the
    /// USER's.
    fn own_window(&self, own: Selection, user: Selection) -> Option<Value> {
        if let Some(window) = self.live_window_with_id(own) { return Some(window); }
        let buffer = self.buffer_cell();
        self.frames_from(own.frame).into_iter().find_map(|frame| {
            self.frame_windows(frame, false).into_iter()
                .find(|&w| self.window(w).is_ok_and(|w| w.buffer == buffer && w.id != user.window))
        })
    }

    /// The live frames, the one with id FIRST before the rest.
    fn frames_from(&self, first: u64) -> Vec<Value> {
        let mut frames: Vec<Value> = self.frame_list().collect();
        frames.sort_by_key(|&frame| self.frame(frame).map_or(true, |f| f.id != first));
        frames
    }

    /// FRAME's live windows, with its minibuffer window when MINI.
    fn frame_windows(&self, frame: Value, mini: bool) -> Vec<Value> {
        let Ok(f) = self.frame(frame) else { return Vec::new() };
        let mut windows = Vec::new();
        if self.window_leaves(f.root, &mut windows).is_err() { return Vec::new(); }
        if mini { windows.push(f.minibuffer); }
        windows.retain(|&w| self.window(w).is_ok_and(super::window::Window::live));
        windows
    }

    /// The live window with TO's id, among its frame's windows first.
    pub(crate) fn live_window_with_id(&self, to: Selection) -> Option<Value> {
        self.frames_from(to.frame).into_iter().find_map(|frame| {
            self.frame_windows(frame, true).into_iter().find(|&w| self.window(w).is_ok_and(|w| w.id == to.window))
        })
    }

    /// The selected window of the live frame with id FRAME.
    fn frame_selected_with_id(&self, frame: u64) -> Option<Value> {
        self.frame_list().find_map(|f| self.frame(f).ok().filter(|f| f.id == frame).map(|f| f.selected))
    }

    /// The resuming turn's OWN selection in place of the user's, noted to
    /// give back (`swap_out_selection`). False when the window of a COMMAND
    /// went and no other shows its buffer: the user's stays selected, and
    /// the command must not run on in it.
    pub(crate) fn swap_in_selection(&mut self, own: Option<Selection>, background: bool, command: bool) -> bool {
        let Some(user) = self.selection_now() else { return true };
        let window = own.map(|own| self.own_window(own, user));
        let writer = window.flatten().and_then(|window| self.writer_s_point(window));
        if let Some(Some(window)) = window { self.select_quietly(window); }
        let window_lost = command && matches!(window, Some(None));
        self.owner_turns.swapped = Some(Swapped { user, background, own: self.selected_window_id_peek(), window_lost, writer });
        !window_lost
    }

    /// The point of WINDOW's buffer while another turn that writes there
    /// waits. Selecting WINDOW moves it to the window's own, which the
    /// running turn is to see; it only changes either once it holds the
    /// buffer.
    fn writer_s_point(&mut self, window: Value) -> Option<HeldPoint> {
        let buffer = self.window(window).ok()?.buffer;
        let index = buffer.object_index_if()?;
        if !self.write_held(index) { return None; }
        Some(HeldPoint { index, id: self.buffer_id_at(index)?, position: self.buffer_point_position(buffer).ok()? })
    }

    /// The running turn parks or ends: the user's selection back, or its
    /// frame's selected window if the user's went, unless the turn selected
    /// another window since it resumed. A writer finds its point again.
    pub(crate) fn swap_out_selection(&mut self) {
        let Some(swapped) = self.owner_turns.swapped.take() else { return };
        if self.selected_window_id_peek() == swapped.own {
            let user = self.live_window_with_id(swapped.user).or_else(|| self.frame_selected_with_id(swapped.user.frame));
            if let Some(window) = user { self.select_quietly(window); }
        }
        if let Some(held) = swapped.writer { self.put_writer_s_point(held); }
    }

    fn put_writer_s_point(&mut self, held: HeldPoint) {
        if self.buffer_id_at(held.index) != Some(held.id) { return; }
        let at = self.text_at(held.index).and_then(|text|
            text.byte_of_char(crate::coordinates::CharOffset::clipped(held.position, text.len_chars())));
        if let (Ok(at), Ok(mut text)) = (at, self.text_at_mut(held.index)) { text.set_point(at); }
    }

    /// The running turn's window went with no stand-in (`swap_in_selection`):
    /// the error its quit look signals, once.
    pub(crate) fn take_window_lost(&mut self) -> Option<Escape> {
        if !std::mem::take(&mut self.owner_turns.swapped.as_mut()?.window_lost) { return None; }
        let error = self.known_symbol(Known::Error);
        let message = self.allocate_object(Object::String(Box::new(LispString::new("Window of a waiting command was deleted"))));
        let data = self.list_value(&[message]);
        Some(Escape::Signal(error, data))
    }
}
