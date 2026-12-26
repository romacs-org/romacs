//! Show the evaluator's busy mark after one long command. A key arms the
//! initial check. The evaluator's completion wakes a visible mark. The loop
//! owns the visible seconds, as each asks the evaluator what is busy still,
//! and the window's clock the bursts (`OverlayState::busy_asks`).

use romacs_display_protocol::px;
use super::frame_windows::{GuiFrameWindowState, OverlayState};
use super::motion_clock::Motion;
use romacs_display_protocol::busy_logo::{BusyLogoSample, BusyMark};
use romacs_display_protocol::frame_time::{EventTime, FrameSample};
use romacs_motion::Change;
use romacs_renderer_wgpu::WgpuRenderer;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

/// Give work finishing just past 300 ms time to complete before showing a badge.
const SHOW_AFTER: Duration = Duration::from_millis(350);

#[derive(Debug, Default)]
pub(super) struct BusyToast {
    check: Option<EventTime>,
    shown_since: Option<EventTime>,
    paused: bool,
    marks: Vec<BusyMark>,
    last_arm: Option<EventTime>,
}

impl BusyToast {
    pub(super) fn arm(&mut self, now: EventTime) {
        let at = now.plus(SHOW_AFTER);
        self.last_arm = Some(at);
        self.check = Some(self.check.map_or(at, |due| due.min(at)));
    }

    fn watching(&self) -> bool {
        self.check.is_some() || self.shown_since.is_some() || self.paused
    }

    fn update(
        &mut self,
        now: EventTime,
        presentable: bool,
        finished: bool,
        sample: impl FnOnce() -> Vec<BusyMark>,
    ) {
        if !presentable {
            self.paused = self.watching();
            self.check = None;
            self.shown_since = None;
            self.marks.clear();
            self.last_arm = None;
            return;
        }
        let recheck = std::mem::take(&mut self.paused)
            || (self.shown_since.is_some() && finished);
        if recheck || self.check.is_some_and(|due| now >= due) {
            let marks = sample();
            // If A was still busy at B's show deadline, its completion
            // can be observed just before B starts. Probe once after that
            // handoff, even if an older parked C remains.
            self.check = self.last_arm.filter(|&at| at > now);
            if let Some(at) = self.last_arm.filter(|&at| at <= now) {
                if marks.iter().any(|m| m.since.plus(SHOW_AFTER) >= at) {
                    self.last_arm = None;
                } else if finished || marks.is_empty() {
                    if !self.marks.is_empty() { self.check = Some(now.plus(SHOW_AFTER)); }
                    self.last_arm = None;
                }
            }
            self.marks = marks;
            self.marks.retain(|mark| {
                let ready = mark.since.plus(SHOW_AFTER);
                if ready <= now { return true; }
                self.check = Some(self.check.map_or(ready, |at| at.min(ready)));
                false
            });
            // Animation is shared. The caption clock belongs to each owner.
            self.shown_since = self.marks.iter().map(|mark| mark.since).min().map(|first| {
                self.shown_since.filter(|&start| start >= first).unwrap_or(now)
            });
        }
    }
}

fn next_second(marks: &[BusyMark], now: EventTime) -> Option<EventTime> {
    marks.iter().map(|mark| {
        mark.since.plus(Duration::from_secs(now.saturating_since(mark.since).as_secs() + 1))
    }).min()
}

/// Keep only the owners shown here. A hidden buffer's clock never wakes
/// this window, even while a different badge is showing.
fn update_visible(
    visible: &mut Vec<BusyMark>,
    marks: &[BusyMark],
    fits: impl Fn(&BusyMark) -> bool,
) -> bool {
    let mut changed = false;
    let mut count = 0;
    for &mark in marks.iter().filter(|mark| fits(mark)) {
        if let Some(old) = visible.get_mut(count) {
            changed |= *old != mark;
            *old = mark;
        } else {
            visible.push(mark);
            changed = true;
        }
        count += 1;
    }
    changed |= visible.len() != count;
    visible.truncate(count);
    changed
}

fn drawable(window: &GuiFrameWindowState) -> bool {
    window.lifecycle.native().is_some_and(|native| {
        native.window.is_visible() != Some(false)
            && matches!(
                native.surface_state(),
                romacs_display_protocol::SurfaceState::Drawable(_)
            )
    })
}

fn mark_fits(window: &GuiFrameWindowState, mark: &BusyMark) -> bool {
    window
        .render
        .compositor
        .current_frame
        .as_ref()
        .is_some_and(|frame| {
            WgpuRenderer::busy_logo_fits(frame, window.content_size(), px::narrow(window.scale_factor()), mark.owner.as_slice())
        })
}

impl OverlayState {
    /// Show MARKS at NOW as a mark that began at SINCE, none for none, its
    /// bursts where it MOVES; whether the picture on the screen is then
    /// another: a second passed, or a burst was cut short.
    pub(super) fn show_busy(&mut self, since: Option<EventTime>, marks: Vec<BusyMark>, moves: bool, now: EventTime) -> bool {
        let tick = since.is_some() && self.busy_second.is_some_and(|at| now >= at);
        self.busy_second = next_second(&marks, now);
        self.busy_marks = marks;
        self.busy_motion = moves;
        let changed = std::mem::replace(&mut self.busy_since, since) != since;
        if changed { (self.busy_change, self.busy_glitched) = (None, false); }
        let cut = !moves && std::mem::take(&mut self.busy_glitched);
        changed || tick || cut
    }

    /// The burst step of the mark that began at SINCE in SAMPLE's frame, none
    /// where it is still, and when that changes, for `busy_asks`.
    pub(super) fn draw_step(&mut self, since: EventTime, sample: FrameSample) -> Option<u64> {
        let phase = BusyLogoSample::at(sample.since_at_presentation(since));
        let step = phase.glitch.filter(|_| self.busy_motion);
        self.busy_glitched = step.is_some();
        self.busy_change = Some(sample.frame_time().plus(phase.next));
        step
    }

    /// What the mark's bursts ask of the window's clock. It is told by what
    /// the last frame drew, so a burst's end is asked for however late.
    pub(super) fn busy_asks(&self) -> Motion {
        let change = self.busy_change.filter(|_| self.busy_motion && self.busy_since.is_some());
        change.map_or_else(Motion::default, |next| Motion::changing(Change { next, slow: next }))
    }
}

/// Bring WINDOW's mark to TOAST at NOW, its bursts where MOTION is allowed.
fn reconcile_window(eligible: bool, window: &mut GuiFrameWindowState, toast: &BusyToast, now: EventTime, motion: bool) {
    let drawable = eligible && drawable(window);
    let mut visible = std::mem::take(&mut window.render.overlays.busy_marks);
    let moved = update_visible(&mut visible, &toast.marks, |mark| drawable && mark_fits(window, mark));
    let since = toast.shown_since.filter(|_| !visible.is_empty());
    let bursts = window.render.compositor.plays(motion);
    if (window.render.overlays.show_busy(since, visible, bursts, now) || moved) && drawable {
        window.render.mark_dirty();
    }
}

fn watch_busy<T>(watch: &AtomicBool, sample: impl FnOnce() -> T) -> T {
    // The evaluator publishes idle before looking at WATCH. Both sides
    // order their store before their load so they cannot both miss it.
    watch.store(true, Ordering::SeqCst);
    sample()
}

impl super::RenderApp {
    pub(super) fn update_busy_toast(&mut self, now: EventTime) {
        if !self.busy_toast.watching()
            || (!self.busy_toast.paused
                && self.busy_toast.shown_since.is_none()
                && self.busy_toast.check.is_some_and(|at| now < at))
        {
            return;
        }
        let presentable = self.renderer.is_some()
            && self.frame_windows.windows.iter().any(|(key, window)| {
                self.frame_coordinator.is_eligible(key.native_id()) && drawable(window)
            });
        let watch = &self.comms.busy_completion_watch;
        let finished = !watch.load(Ordering::SeqCst);
        let tick = self.busy_second().is_some_and(|at| now >= at);
        if tick { self.busy_toast.check = Some(now); }
        self.busy_toast.update(now, presentable, finished, || {
            watch_busy(watch, || self.comms.busy_marks(now))
        });
        if self.busy_toast.shown_since.is_none() {
            watch.store(false, Ordering::SeqCst);
        }
        let motion = self.render_policy.allows_dynamic_effects()
            && !self.requested_visual_config.motion.reduced;
        for (key, window) in &mut self.frame_windows.windows {
            reconcile_window(self.frame_coordinator.is_eligible(key.native_id()), window, &self.busy_toast, now, motion);
        }
    }

    fn busy_second(&self) -> Option<EventTime> {
        self.busy_toast.shown_since?;
        self.frame_windows.windows.values().filter_map(|window| window.render.overlays.busy_second).min()
    }

    pub(super) fn busy_toast_deadline(&self) -> Option<EventTime> {
        self.busy_toast.check.into_iter().chain(self.busy_second()).min()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mark(owner: u64, since: EventTime) -> BusyMark {
        BusyMark { owner: Some(owner), since, computing: true }
    }

    #[test]
    fn a_young_command_never_inherits_a_parked_neighbors_age() {
        let start = romacs_display_protocol::frame_time::observe_platform_now();
        let mut toast = BusyToast::default();
        let old = mark(1, start);
        let young = mark(2, start.plus(ms(900)));
        toast.arm(start);
        toast.update(start.plus(ms(950)), true, false, || vec![old, young]);
        assert_eq!(toast.marks, [old]);
        assert_eq!(next_second(&toast.marks, start.plus(ms(950))), Some(start.plus(ms(1000))));
        assert_eq!(toast.check, Some(start.plus(ms(1250))));
        toast.update(start.plus(ms(1250)), true, false, || vec![old, young]);
        assert_eq!(toast.marks, [old, young]);
        assert_eq!(next_second(&toast.marks, start.plus(ms(1400))), Some(start.plus(ms(1900))));
        toast.update(start.plus(ms(1400)), true, true, || vec![young]);
        assert_eq!(toast.marks, [young]);
        assert_eq!(next_second(&toast.marks, start.plus(ms(1400))), Some(start.plus(ms(1900))));
    }

    #[test]
    fn completion_does_not_consume_the_deadline_of_a_queued_command() {
        let start = romacs_display_protocol::frame_time::observe_platform_now();
        let mut toast = BusyToast::default();
        toast.arm(start);
        toast.update(start.plus(SHOW_AFTER), true, false, || vec![mark(1, start)]);
        toast.arm(start.plus(ms(950)));
        toast.update(start.plus(ms(1000)), true, true, Vec::new);
        assert_eq!(toast.check, Some(start.plus(ms(1300))));
        let next = mark(2, start.plus(ms(1030)));
        toast.update(start.plus(ms(1300)), true, true, || vec![next]);
        assert_eq!(toast.check, Some(start.plus(ms(1380))));
        toast.update(start.plus(ms(1380)), true, true, || vec![next]);
        assert_eq!(toast.marks, [next]);
    }

    #[test]
    fn input_queued_longer_than_the_show_delay_survives_the_idle_handoff() {
        let start = romacs_display_protocol::frame_time::observe_platform_now();
        let mut toast = BusyToast::default();
        toast.arm(start);
        toast.update(start.plus(SHOW_AFTER), true, false, || vec![mark(1, start)]);
        toast.arm(start.plus(ms(500)));
        toast.update(start.plus(ms(850)), true, false, || vec![mark(1, start)]);
        assert_eq!(toast.check, None, "completion wakes the renderer");
        toast.update(start.plus(ms(2000)), true, true, Vec::new);
        assert_eq!(toast.check, Some(start.plus(ms(2350))));
        let next = mark(2, start.plus(ms(2002)));
        toast.update(start.plus(ms(2350)), true, false, || vec![next]);
        toast.update(start.plus(ms(2352)), true, false, || vec![next]);
        assert_eq!(toast.marks, [next]);
        toast.update(start.plus(ms(2600)), true, true, Vec::new);
        assert!(!toast.watching());
    }

    #[test]
    fn a_hidden_waiter_does_not_consume_the_handoff() {
        let start = romacs_display_protocol::frame_time::observe_platform_now();
        let mut toast = BusyToast::default();
        let hidden = mark(3, start);
        let first = mark(1, start);
        toast.arm(start);
        toast.update(start.plus(SHOW_AFTER), true, false, || vec![first, hidden]);
        toast.arm(start.plus(ms(500)));
        toast.update(start.plus(ms(850)), true, false, || vec![first, hidden]);
        toast.update(start.plus(ms(2000)), true, true, || vec![hidden]);
        assert_eq!(toast.check, Some(start.plus(ms(2350))));
        let next = mark(2, start.plus(ms(2000)));
        toast.update(start.plus(ms(2350)), true, false, || vec![next, hidden]);
        assert_eq!(toast.marks, [next, hidden]);
        assert_eq!(toast.check, None);
    }

    #[test]
    fn only_a_visible_badge_schedules_seconds_until_revealed() {
        let start = romacs_display_protocol::frame_time::observe_platform_now();
        let now = start.plus(ms(1510));
        let marks = [mark(1, start), mark(2, start.plus(ms(600)))];
        let mut visible = Vec::new();
        let first = |m: &BusyMark| m.owner == Some(1);
        assert!(update_visible(&mut visible, &marks, first));
        assert_eq!(next_second(&visible, now), Some(start.plus(ms(2000))));
        assert!(!update_visible(&mut visible, &marks[..1], first));
        assert!(update_visible(&mut visible, &marks, |_| true));
        assert_eq!(next_second(&visible, now), Some(start.plus(ms(1600))));
        assert!(update_visible(&mut visible, &marks, |_| false));
        assert_eq!(next_second(&visible, now), None);
    }

    fn ms(n: u64) -> Duration {
        Duration::from_millis(n)
    }

    #[test]
    fn busy_logo_waits_for_one_long_command_and_clears_on_completion() {
        let start = romacs_display_protocol::frame_time::observe_platform_now();
        let mut toast = BusyToast::default();
        toast.arm(start);
        let due = start.plus(SHOW_AFTER);
        assert_eq!(toast.check, Some(due));
        toast.update(start.plus(ms(100)), true, false, || panic!("not due"));
        toast.update(due, true, false, || vec![mark(1, start.plus(ms(330)))]);
        assert_eq!(toast.shown_since, None);
        let due = start.plus(ms(330)).plus(SHOW_AFTER);
        assert_eq!(toast.check, Some(due));
        toast.update(due, true, false, || vec![mark(1, start.plus(ms(330)))]);
        assert_eq!(toast.shown_since, Some(due));
        assert_eq!(toast.check, None, "completion wakes the renderer");
        toast.update(due.plus(ms(50)), true, false, || panic!("holding"));
        toast.update(due.plus(ms(100)), true, true, Vec::new);
        assert!(!toast.watching());
    }

    #[test]
    fn busy_logo_does_not_flash_for_a_command_ending_just_past_300_ms() {
        let start = romacs_display_protocol::frame_time::observe_platform_now();
        let mut toast = BusyToast::default();
        toast.arm(start);
        toast.update(start.plus(ms(301)), true, false, || panic!("still in the show delay"));
        assert!(toast.shown_since.is_none());
        toast.update(start.plus(SHOW_AFTER), true, true, Vec::new);
        assert!(!toast.watching());
    }

    #[test]
    fn busy_logo_completion_at_the_show_deadline_is_seen_or_wakes_the_renderer() {
        use crate::paint_host::take_busy_completion_watch;
        use std::sync::{Barrier, atomic::Ordering::SeqCst};
        const ROUNDS: usize = 4096;
        let busy = AtomicBool::new(true);
        let watch = AtomicBool::new(false);
        let wake = AtomicBool::new(false);
        let start = Barrier::new(2);
        let end = Barrier::new(2);
        let at = romacs_display_protocol::frame_time::observe_platform_now();
        std::thread::scope(|scope| {
            scope.spawn(|| {
                for _ in 0..ROUNDS {
                    start.wait();
                    busy.store(false, SeqCst);
                    wake.store(take_busy_completion_watch(&watch), SeqCst);
                    end.wait();
                }
            });
            let mut missed = 0;
            for _ in 0..ROUNDS {
                watch.store(false, SeqCst);
                busy.store(true, SeqCst);
                let mut toast = BusyToast::default();
                toast.arm(at);
                start.wait();
                let due = at.plus(SHOW_AFTER);
                toast.update(due, true, false, || watch_busy(&watch, || busy.load(SeqCst).then_some(mark(1, at)).into_iter().collect()));
                end.wait();
                if wake.load(SeqCst) {
                    toast.update(due, true, true, Vec::new);
                }
                missed += usize::from(toast.shown_since.is_some());
            }
            assert_eq!(missed, 0, "a completed evaluation left a visible badge");
        });
    }

    #[test]
    fn busy_logo_pauses_without_a_visible_fitting_window_and_rechecks_after_exposure() {
        let start = romacs_display_protocol::frame_time::observe_platform_now();
        let mut toast = BusyToast::default();
        toast.arm(start);
        toast.update(start.plus(SHOW_AFTER), false, false, || {
            panic!("nowhere to draw")
        });
        assert_eq!((toast.shown_since, toast.check), (None, None));
        let exposed = start.plus(ms(1000));
        toast.update(exposed, true, false, || vec![mark(1, start)]);
        assert_eq!(toast.shown_since, Some(exposed));
        toast.update(exposed, false, false, || panic!("occluded"));
        assert_eq!((toast.shown_since, toast.check), (None, None));
    }
}
