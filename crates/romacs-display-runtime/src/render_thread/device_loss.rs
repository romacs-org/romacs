//! GPU device-loss detection for the render thread.
//!
//! A pass that never ends hangs the GPU: the driver then resets (TDR) and
//! the wgpu device is lost. Two signals feed one recovery decision:
//!
//! 1. wgpu's device-lost callback (`Device::set_device_lost_callback`),
//!    which may fire on any thread from inside wgpu's maintain paths, and
//! 2. one window's streak of consecutive `CurrentSurfaceTexture::Lost`
//!    acquisitions ([`SurfaceLostStreak`]): some backends only report a
//!    reset through the swapchain.
//!
//! Both set one shared flag; `handle_about_to_wait` drains it and runs
//! `RenderApp::recover_from_device_loss`.
//!
//! wgpu's uncaptured-error handler panics by default, ending the session on
//! any validation error. [`DeviceLossDetector::uncaptured_errors`] replaces
//! it: an out-of-memory or internal error is a loss, recovered the same
//! way; a validation error is told once and repaints every window, whose
//! frame it may have spoiled. Only recovery failing
//! [`MAX_FAILED_RECOVERIES`] times in a row ends the session.

use romacs_display_protocol::frame_time::EventTime;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

/// Consecutive `CurrentSurfaceTexture::Lost` results escalated to a device
/// loss. A one-off Lost is a normal swapchain hiccup and is merely skipped;
/// a device that keeps answering Lost never presents again without a
/// rebuild.
pub(super) const CONSECUTIVE_SURFACE_LOST_THRESHOLD: u32 = 30;

/// Consecutive failed GPU rebuilds, a second apart, before the device is
/// called unrecoverable and the session ends saying so.
pub(super) const MAX_FAILED_RECOVERIES: u32 = 10;

/// What an uncaptured wgpu error asks of the render thread.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Fault {
    /// The device may be unusable: rebuild it.
    Lost,
    /// A command was rejected: repaint, once per distinct error.
    Rejected(String),
}

pub(super) fn fault(error: &wgpu::Error) -> Fault {
    match error {
        wgpu::Error::OutOfMemory { .. } | wgpu::Error::Internal { .. } => Fault::Lost,
        wgpu::Error::Validation { description, .. } => Fault::Rejected(description.clone()),
    }
}

/// Whether DESCRIPTION is new to SEEN, which keeps a bounded few.
fn first_seen(seen: &std::sync::Mutex<Vec<String>>, description: &str) -> bool {
    let mut seen = seen.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    if seen.len() >= 32 || seen.iter().any(|known| known == description) { return false; }
    seen.push(description.to_owned());
    true
}

#[derive(Debug, PartialEq, Eq)]
pub(super) enum Recovery {
    Continue,
    Wait(EventTime),
    Rebuild,
}

/// Acquisitions in a row that answered `CurrentSurfaceTexture::Lost` for
/// one window's surface. Each native window keeps its own, so a healthy
/// peer neither ends nor feeds it, and a rebuilt window starts afresh.
#[derive(Debug, Default)]
pub(super) struct SurfaceLostStreak(u32);

impl SurfaceLostStreak {
    /// The surface was acquired: the streak is over.
    pub(super) fn end(&mut self) {
        self.0 = 0;
    }
}

/// Shared device-lost latch and the recovery it asks for.
pub(super) struct DeviceLossDetector {
    /// Set by the wgpu device-lost callback (any thread) or by the streak
    /// escalation; drained once per event-loop pass by [`Self::take`].
    flag: Arc<AtomicBool>,
    /// Set by a newly seen validation error; drained by [`Self::take_repaint`].
    repaint: Arc<AtomicBool>,
    failed_recoveries: u32,
    /// The device was lost and none installed since: the evaluator has yet
    /// to hear that its images went with it.
    reset_owed: bool,
    /// After a failed rebuild, none before this: other wakes come sooner.
    retry_at: Option<romacs_display_protocol::frame_time::EventTime>,
}

impl DeviceLossDetector {
    pub(super) fn new() -> Self {
        Self {
            flag: Arc::new(AtomicBool::new(false)),
            repaint: Arc::new(AtomicBool::new(false)),
            failed_recoveries: 0,
            reset_owed: false,
            retry_at: None,
        }
    }

    /// Intentional teardown during shutdown or recovery isn't a new loss.
    pub(super) fn lost_callback(&self) -> impl Fn(wgpu::DeviceLostReason, String) + Send + 'static {
        let flag = self.flag.clone();
        move |reason, message| {
            if matches!(reason, wgpu::DeviceLostReason::Destroyed) {
                return;
            }
            tracing::error!(?reason, message, "wgpu device lost");
            flag.store(true, Ordering::SeqCst);
        }
    }

    /// wgpu's uncaptured-error handler for this detector's device. It may
    /// run on any thread, so it only logs and latches.
    pub(super) fn uncaptured_errors(&self) -> impl Fn(wgpu::Error) + Send + Sync + 'static {
        let (lost, repaint) = (self.flag.clone(), self.repaint.clone());
        let seen = std::sync::Mutex::new(Vec::new());
        move |error| match fault(&error) {
            Fault::Lost => {
                tracing::error!(%error, "wgpu error: rebuilding the GPU device");
                lost.store(true, Ordering::SeqCst);
            }
            Fault::Rejected(description) => {
                if first_seen(&seen, &description) {
                    tracing::error!(%error, "wgpu validation error: repainting (told once)");
                    repaint.store(true, Ordering::SeqCst);
                }
            }
        }
    }

    /// Drain the repaint latch a new validation error set.
    pub(super) fn take_repaint(&self) -> bool {
        self.repaint.swap(false, Ordering::SeqCst)
    }

    /// Count a rebuild's outcome at NOW; true once rebuilds failed
    /// [`MAX_FAILED_RECOVERIES`] times in a row. The next waits a second.
    pub(super) fn record_recovery(
        &mut self,
        recovered: bool,
        now: romacs_display_protocol::frame_time::EventTime,
    ) -> bool {
        self.failed_recoveries = if recovered { 0 } else { self.failed_recoveries + 1 };
        self.retry_at = (!recovered).then(|| now.plus(std::time::Duration::from_secs(1)));
        self.failed_recoveries >= MAX_FAILED_RECOVERIES
    }

    pub(super) fn recovery(&mut self, starting: bool, now: EventTime) -> Recovery {
        // A pending startup owns the next device. Neither back off its
        // polling nor consume the loss until startup succeeds or ends.
        if starting {
            Recovery::Continue
        } else if let Some(at) = self.retry_wait(now) {
            Recovery::Wait(at)
        } else if self.take() {
            Recovery::Rebuild
        } else {
            Recovery::Continue
        }
    }

    /// When a latched loss may next be rebuilt, if not yet at NOW.
    pub(super) fn retry_wait(
        &self,
        now: romacs_display_protocol::frame_time::EventTime,
    ) -> Option<romacs_display_protocol::frame_time::EventTime> {
        self.retry_at.filter(|at| *at > now && self.flag.load(Ordering::SeqCst))
    }

    /// Latch a loss from the render thread itself (debug simulation, or a
    /// failed recovery that must be retried on the next pass).
    pub(super) fn mark_lost_now(&self) {
        self.flag.store(true, Ordering::SeqCst);
    }

    /// Drain the latch; true means a recovery pass must run now.
    pub(super) fn take(&mut self) -> bool {
        let lost = self.flag.swap(false, Ordering::SeqCst);
        self.reset_owed |= lost;
        lost
    }

    /// A new device is up, whichever way it came: no rebuild has failed
    /// since. True, once, when it replaces a lost one.
    pub(super) fn installed(&mut self, next: Self) -> bool {
        // Retire the old callbacks with their latch. A loss already
        // reported by the new device during installation still counts.
        std::mem::replace(self, next).reset_owed
    }

    /// Record one `CurrentSurfaceTexture::Lost` acquisition in its window's
    /// STREAK. Returns true when the streak reaches the threshold, at which
    /// point the shared flag has been latched and the streak ended.
    pub(super) fn record_surface_lost(&self, streak: &mut SurfaceLostStreak) -> bool {
        streak.0 += 1;
        let escalates = streak.0 >= CONSECUTIVE_SURFACE_LOST_THRESHOLD;
        if escalates {
            streak.end();
            self.mark_lost_now();
        }
        escalates
    }
}

#[cfg(test)]
mod tests;
