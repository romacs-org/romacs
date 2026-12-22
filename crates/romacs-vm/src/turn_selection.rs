//! A host turn's selected window across its parks (`park.rs`). A resumed
//! turn runs in the window and frame it parked in, as GNU's command would
//! after its wait; the user's selection comes back once it parks again or
//! ends, unless it selected another window itself after resuming: then its
//! choice stands, as GNU's command result does (`pop-to-buffer` at a
//! command's end). The current buffer is the turn's throughout.
//!
//! A turn's home is the window it began in, the user's then. One that waits
//! in another it selected for a while leaves the user at home, and going
//! back home is no choice of its own: a user who left meanwhile stays put.
//!
//! A turn whose window was deleted while it waited runs in a live window
//! showing its current buffer, one on its frame first, never the user's.
//! With none, it signals at its first quit look, before its continuation
//! goes on (`Vm::take_window_lost`), and unwinds as any error does.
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
    /// It resumed in a minibuffer window.
    prompt: bool,
    /// Input belongs to another buffer for this resumption.
    pub(super) background: bool,
    /// No window still shows this turn's buffer. Signal once at its next quit check.
    window_lost: bool,
}

impl Swapped {
    /// Where the user goes as the turn, NOW in its last window, parks or
    /// ends. One who stayed with it waits at HOME and ends where it does;
    /// one who left stays put, unless it chose a window for its result.
    fn user_goes(&self, now: Selection, home: Option<Selection>, parks: bool) -> Selection {
        let in_own = Some(now.window) == self.own;
        let Some(home) = home else { return if in_own { self.user } else { now } };
        // Its prompt's minibuffer window, where the user was typing, or home.
        let stayed = self.user == home || (self.prompt && Some(self.user.window) == self.own);
        match (parks, stayed) {
            (true, true) => home,
            (false, true) => now,
            (true, false) => self.user,
            (false, false) => if in_own || now == home { self.user } else { now },
        }
    }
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
    /// give back (`swap_out_selection`). False when its window went and no
    /// other shows its buffer: the user's stays selected, and the turn
    /// must not run on in it.
    pub(crate) fn swap_in_selection(&mut self, own: Option<Selection>, background: bool) -> bool {
        let Some(user) = self.selection_now() else { return true };
        let window = own.map(|own| self.own_window(own, user));
        if let Some(Some(window)) = window {
            self.take_writer_s_point(window);
            self.select_quietly(window);
        }
        let window_lost = matches!(window, Some(None));
        let prompt = self.window(self.selected_window_peek()).is_ok_and(|w| w.mini);
        self.owner_turns.swapped = Some(Swapped { user, background, own: self.selected_window_id_peek(), prompt, window_lost });
        !window_lost
    }

    /// WINDOW's point goes to its buffer's while another turn that writes
    /// there waits, for selecting it moves the buffer's: the writer goes on
    /// where it left off, and the turn finds point where a timer that ran
    /// during GNU's wait would leave it.
    fn take_writer_s_point(&mut self, window: Value) {
        let Ok((buffer, marker)) = self.window(window).map(|w| (w.buffer, w.point)) else { return };
        if !buffer.object_index_if().is_some_and(|index| self.write_held(index)) { return; }
        let moved = self.buffer_point_position(buffer).and_then(Value::integer).and_then(|at| self.set_marker_object(marker, at, buffer));
        debug_assert!(moved.is_ok(), "a live window shows a live buffer: {moved:?}");
    }

    /// The running turn selects WINDOW without NORECORD: for the user, but
    /// for a minibuffer window's coming and going, a prompt's.
    pub(crate) fn note_window_choice(&mut self, window: Value) {
        let mini = |window| self.window(window).is_ok_and(|w| w.mini);
        if mini(window) || mini(self.selected_window_peek()) { return; }
        self.mutator.turn_chose = self.window(window).ok().map(|w| w.id);
    }

    /// The window the running turn began in, while it is in another.
    pub(crate) fn window_left(&self) -> Option<Selection> {
        self.mutator.turn_window.filter(|&began| Some(began) != self.selection_now())
    }

    /// Whether the turn that BEGAN in another window selected this one for a
    /// while, with NORECORD as `with-selected-window` does, and the user's
    /// place is still BEGAN: live, and no other chosen for the user since. A
    /// minibuffer window is a prompt's.
    pub(crate) fn selected_for_a_while(&self, began: Selection) -> bool {
        self.window(self.selected_window_peek()).is_ok_and(|w| !w.mini)
            && self.mutator.turn_chose.is_none_or(|chosen| chosen == began.window)
            && self.live_window_with_id(began).is_some()
    }

    pub(crate) fn in_temporary_window(&self) -> bool {
        self.window_left().is_some_and(|began| self.selected_for_a_while(began))
    }

    /// The running turn, which began at HOME, parks (PARKS) or ends: select
    /// the window the user is to be in (`Swapped::user_goes`), or its
    /// frame's selected window if that went.
    pub(crate) fn swap_out_selection(&mut self, home: Option<Selection>, parks: bool) {
        let swapped = self.owner_turns.swapped.take();
        let Some(now) = self.selection_now() else { return };
        let to = match (swapped, home) {
            (Some(swapped), _) => swapped.user_goes(now, home, parks),
            (None, Some(home)) if parks => home,
            _ => return,
        };
        if to == now { return; }
        let window = self.live_window_with_id(to).or_else(|| self.frame_selected_with_id(to.frame));
        if let Some(window) = window { self.select_quietly(window); }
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
