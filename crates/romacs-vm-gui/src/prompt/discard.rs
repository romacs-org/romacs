//! During a planned restart what is typed acts on nothing until the live
//! layout is on screen (lisp/session/restart/warm-restart-restore.el,
//! `warm-restart-windows-awaited`): it was aimed at the session that left.
//! A burst still going on when the layout appears is dropped too. A prompt
//! takes what is typed once it shows, C-g always passes, and one notice
//! says that keys were dropped. A cold start has none of this.
use super::Shared;
use crate::quit;
use romacs_display_protocol::frame_time::{EventTime, observe_platform_now};
use romacs_display_runtime::thread_comm::{InputEvent, is_discardable_user_input};
use std::time::Duration;

/// How long the launch screen waits for the layout at most: what shows
/// after it is an empty editor that takes no typing yet.
const SCREEN: Duration = Duration::from_secs(10);
/// A burst ends with this long without a key,
const PAUSE: Duration = Duration::from_millis(300);
/// and is let through past this long after the layout appeared.
const BURST: Duration = Duration::from_secs(2);

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
enum Layout {
    #[default]
    Awaited,
    /// Laid out, or the restore ended without; on screen once a paint
    /// after this one is drawn.
    Ready(u64),
    Shown(EventTime),
    /// A key typed at it was let through: so is every later one.
    Used,
}

/// The prompt a read asks with, by the VM's number for it.
#[derive(Clone, Copy, Default)]
struct Prompt {
    id: Option<u64>,
    painted: bool,
    shown: Option<EventTime>,
}

#[derive(Default)]
pub(crate) struct Discard {
    layout: Layout,
    /// When the command loop began to wait; the launch screen has the
    /// window until `yielded`.
    since: Option<EventTime>,
    yielded: bool,
    /// The command loop knows that it did.
    told: bool,
    /// C-g gave up the wait for the layout.
    given_up: bool,
    prompt: Prompt,
    /// The last key dropped, and how many were.
    last: Option<EventTime>,
    dropped: usize,
}

/// When EVENT was typed; now for one no platform key made.
fn typed_at(event: &InputEvent) -> EventTime {
    match event {
        InputEvent::Tracked { delivery, .. } => delivery.ingress().unwrap_or_else(observe_platform_now),
        _ => observe_platform_now(),
    }
}

impl Discard {
    /// Whether EVENT goes on to whoever reads it, by when it was typed.
    pub(super) fn passes(&mut self, event: &InputEvent) -> bool {
        if !is_discardable_user_input(event) { return true; }
        let at = typed_at(event);
        if quit::is_quit_char(event) {
            // It also gives up on a restore that is slow or hangs.
            self.given_up |= self.prompt.id.is_none();
            return true;
        }
        let key = crate::native::translate(event.clone()).is_some();
        if self.takes(at) {
            if key && matches!(self.layout, Layout::Shown(_)) { self.layout = Layout::Used; }
            return true;
        }
        if key { (self.last, self.dropped) = (Some(at), self.dropped + 1); }
        false
    }

    /// Whether what was typed AT acts.
    fn takes(&self, at: EventTime) -> bool {
        match self.layout {
            _ if self.layout != Layout::Used && self.prompt.id.is_some() => self.prompt.shown.is_some_and(|shown| at >= shown),
            Layout::Awaited | Layout::Ready(_) => false,
            Layout::Shown(shown) => at >= shown && (at.saturating_since(shown) >= BURST
                || self.last.is_none_or(|last| at.saturating_since(last) >= PAUSE)),
            Layout::Used => true,
        }
    }

    /// When a burst at the layout that is on screen is over at the latest.
    fn ends(&self) -> Option<EventTime> {
        let Layout::Shown(shown) = self.layout else { return None };
        Some(self.last.map_or(shown, |last| last.max(shown)).plus(PAUSE).min(shown.plus(BURST)))
    }

    /// Whether the launch screen gives way at NOW, with the layout READY.
    fn yields(&mut self, ready: bool, now: EventTime) -> bool {
        let since = *self.since.get_or_insert(now);
        (ready || now.saturating_since(since) >= SCREEN) && !std::mem::replace(&mut self.yielded, true)
    }

    /// How long from NOW until its state changes without news.
    fn wait(&self, now: EventTime) -> Option<Duration> {
        let screen = || self.since.filter(|_| !self.yielded).map(|since| since.plus(SCREEN));
        self.ends().or_else(screen).map(|at| at.saturating_since(now))
    }
}

impl Shared {
    /// Whether the launch screen keeps the window for the layout.
    pub(crate) fn screen_waits(&self) -> bool { self.discard.as_ref().is_some_and(|discard| !discard.yielded) }

    /// Whether the launch screen gave way, to a prompt too, since the last ask.
    pub(crate) fn screen_gone(&mut self) -> bool {
        self.discard.as_mut().is_some_and(|discard| discard.yielded && !std::mem::replace(&mut discard.told, true))
    }

    pub(crate) fn discards(&self) -> bool { self.discard.is_some() }

    pub(crate) fn discard_wait(&self) -> Option<Duration> { self.discard.as_ref()?.wait(observe_platform_now()) }

    /// PROMPT is what the next read asks with, None for the command loop
    /// and a read that asks nothing. What waits for another is dropped.
    pub(crate) fn asks(&mut self, prompt: Option<u64>) {
        let Some(discard) = self.discard.as_mut().filter(|discard| discard.prompt.id != prompt) else { return };
        discard.prompt = Prompt { id: prompt, ..Prompt::default() };
        self.pending.retain(|event| discard.passes(event));
    }

    /// A prompt gets the window, whatever is still to come back.
    pub(super) fn yield_screen(&mut self) {
        if let Some(discard) = &mut self.discard { discard.yielded = true; }
    }

    pub(super) fn prompt_painted(&mut self) {
        if let Some(discard) = &mut self.discard { discard.prompt.painted = true; }
    }

    /// The last paint is on screen, and with it a painted prompt.
    pub(super) fn prompt_drawn(&mut self) {
        if let Some(Discard { prompt: Prompt { painted: true, shown, .. }, .. }) = &mut self.discard {
            shown.get_or_insert_with(observe_platform_now);
        }
    }

    /// Lisp's word on whether the layout is AWAITED still, which C-g
    /// overrides. Whether the session has something new to show.
    pub(crate) fn layout_awaited(&mut self, awaited: bool, now: EventTime) -> bool {
        let Some(discard) = &mut self.discard else { return false };
        let ended = !awaited || discard.given_up;
        let ready = ended && discard.layout == Layout::Awaited;
        let gave_way = discard.yields(ended, now);
        if gave_way { self.end_loading(); }
        if ready && let Some(discard) = &mut self.discard { discard.layout = Layout::Ready(self.presentation); }
        ready || gave_way
    }

    /// Go on at NOW, the last paint DRAWN and a next one OWED or not: a
    /// ready layout is then on screen. The keys dropped, once a burst at it
    /// is over.
    pub(crate) fn layout_shown(&mut self, (drawn, owed): (bool, bool), now: EventTime) -> Option<usize> {
        let discard = self.discard.as_mut()?;
        if let Layout::Ready(before) = discard.layout && drawn && (!owed || self.presentation > before) {
            discard.layout = Layout::Shown(now);
        }
        let over = discard.layout == Layout::Used || discard.ends().is_some_and(|end| now >= end);
        if over { self.discard.take().map(|discard| discard.dropped) } else { None }
    }
}

#[cfg(test)]
mod tests;
