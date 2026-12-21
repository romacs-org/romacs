//! A restart's session keeps its launch screen until its windows are back
//! (lisp/session/restart/warm-restart-restore.el, `warm-restart-windows-awaited`).
//! What is typed meanwhile was aimed at the window the user left. It waits
//! and runs, in order, in that window's buffer once it is back, and in no
//! other: when the restore ends without it, on a C-g, when a prompt asks
//! first or past [`KEYS`], it is dropped and the echo area says so.
//! Past [`SCREEN`] the session shows itself, restored or not.
use super::Shared;
use super::blocked::Readers;
use romacs_display_runtime::thread_comm::InputEvent;
use std::time::{Duration, Instant};

/// How long the launch screen waits for the windows.
const SCREEN: Duration = Duration::from_secs(1);
/// How long what was typed does.
const KEYS: Duration = Duration::from_secs(10);

/// What Lisp says of the windows a restore brings back.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Windows {
    Awaited,
    /// Laid out, the selected one on the buffer it showed.
    Back,
    /// The restore ended, or laid them out with another buffer selected.
    Lost,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Waiting {
    Screen,
    Keys,
}

/// A wait for the windows, begun at SINCE.
pub(crate) struct Restoring {
    since: Instant,
    waiting: Waiting,
}

/// What still waits after ELAPSED, None once nothing does.
fn next(waiting: Waiting, elapsed: Duration, windows: Windows, quit: bool) -> Option<Waiting> {
    if windows != Windows::Awaited || quit || elapsed >= KEYS { return None; }
    if elapsed >= SCREEN { Some(Waiting::Keys) } else { Some(waiting) }
}

/// What the restore says now, read with no Lisp a pending C-g could end;
/// lost where no start restores.
pub(crate) fn said(vm: &mut romacs_vm::Vm) -> Windows {
    if vm.variable_non_nil("warm-restart-windows-awaited") == Some(true) {
        Windows::Awaited
    } else if vm.variable_non_nil("warm-restart-window-back") == Some(true) {
        Windows::Back
    } else {
        Windows::Lost
    }
}

/// Have Lisp say that N keys were dropped.
pub(crate) fn say_dropped(vm: &mut romacs_vm::Vm, n: usize) -> Result<(), String> {
    vm.eval_source(&format!("(warm-restart-typed-dropped {n})")).map(|_| ())
}

/// Whether EVENT is a key's press or release.
pub(super) fn key(event: &InputEvent) -> bool {
    match event {
        InputEvent::Tracked { event, .. } => key(event),
        event => matches!(event, InputEvent::Key { .. }),
    }
}

impl Shared {
    /// Keep the launch screen, and what is typed from now on and was
    /// before, until the windows are back.
    pub(crate) fn await_windows(&mut self, now: Instant) {
        self.restoring = Some(Restoring { since: now, waiting: Waiting::Screen });
        self.reserve(Readers::Windows { quit: false });
    }

    pub(crate) fn awaits_windows(&self) -> bool { self.restoring.is_some() }

    /// Whether the launch screen still has the window.
    pub(super) fn screen_waits(&self) -> bool {
        matches!(self.restoring, Some(Restoring { waiting: Waiting::Screen, .. }))
    }

    /// How long from NOW the wait may last without news.
    pub(crate) fn windows_wait(&self, now: Instant) -> Option<Duration> {
        let Restoring { since, waiting } = self.restoring.as_ref()?;
        let limit = match waiting { Waiting::Screen => SCREEN, Waiting::Keys => KEYS };
        Some((*since + limit).saturating_duration_since(now))
    }

    /// Go on with the wait, WINDOWS being Lisp's word at NOW. Whether the
    /// launch screen gave way.
    pub(crate) fn settle_windows(&mut self, windows: Windows, now: Instant) -> bool {
        let Some(Restoring { since, waiting }) = self.restoring else { return false };
        let quit = self.blocked.as_ref().is_some_and(super::blocked::Blocked::quits);
        let left = next(waiting, now.saturating_duration_since(since), windows, quit);
        self.restoring = left.map(|waiting| Restoring { since, waiting });
        if left.is_none() {
            if windows == Windows::Back && !quit { self.release_input(); } else { self.drop_typed(quit); }
        }
        let gave_way = waiting == Waiting::Screen && left != Some(Waiting::Screen);
        if gave_way { self.end_loading(); }
        gave_way
    }

    /// A prompt asks before the windows are back: it gets the window, and
    /// nothing typed before it answers it.
    pub(super) fn forgo_windows(&mut self) {
        self.settle_windows(Windows::Lost, Instant::now());
    }

    /// Drop what waited; a QUIT says so itself.
    fn drop_typed(&mut self, quit: bool) {
        let held = self.blocked.take().map(super::blocked::Blocked::into_held).unwrap_or_default();
        if !quit { self.typed_dropped += held.into_iter().filter_map(crate::native::translate).count(); }
    }

    /// The keys dropped since the last call.
    pub(crate) fn take_typed_dropped(&mut self) -> usize { std::mem::take(&mut self.typed_dropped) }
}

#[cfg(test)]
mod tests;
