//! Getting hold of the swapchain texture one frame draws into, and naming the
//! ways that can fail.
//!
//! Owns: the call to `wgpu::Surface::get_current_texture`, the mapping from
//! every `CurrentSurfaceTexture` variant to a [`FrameRenderFailure`], and
//! counting a `Lost` in its window's streak, which may escalate to a device
//! loss. The pass ends the streak once the surface is acquired.
//!
//! Must not: draw, sample motion, touch the compositor, or advance any
//! retained state. Everything here runs *before* the frame is composed, and
//! every outcome but success abandons the frame — so work placed here is work
//! thrown away outright on a lost, outdated or occluded surface. The pass
//! keeps that work strictly below the acquisition for that reason.

use crate::render_thread::device_loss::{
    CONSECUTIVE_SURFACE_LOST_THRESHOLD, DeviceLossDetector, SurfaceLostStreak,
};
use crate::render_thread::frame_sched::SubmissionResult;

/// Failures before a frame reaches `present`, kept distinct until the frame
/// coordinator consumes them.  In particular, missing editor content is not a
/// GPU timeout and must not manufacture an expose-retry loop.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum FrameRenderFailure {
    AwaitingContent,
    WindowNotReady,
    SurfaceLost,
    /// The window changed under its swapchain, which must be configured
    /// anew (`RenderApp::renew_surface`).
    SurfaceOutdated,
    SurfaceTimeout,
    SurfaceOccluded,
}

impl FrameRenderFailure {
    pub(super) const fn submission_result(self) -> SubmissionResult {
        match self {
            Self::AwaitingContent => SubmissionResult::AwaitingContent,
            Self::WindowNotReady | Self::SurfaceTimeout => SubmissionResult::Timeout,
            Self::SurfaceLost | Self::SurfaceOutdated => SubmissionResult::SurfaceLost,
            Self::SurfaceOccluded => SubmissionResult::Occluded,
        }
    }
}

/// What follows an outdated surface configured anew at `size`, `renewed_at` being
/// the size it was last so configured at since it drew. At a new size it draws
/// at once; outdated again at the same one, it waits as after a timeout, for
/// as long as that lasts.
pub(super) fn after_renewal(renewed_at: &mut Option<(u32, u32)>, size: (u32, u32)) -> SubmissionResult {
    if renewed_at.replace(size) == Some(size) { SubmissionResult::Timeout } else { SubmissionResult::SurfaceLost }
}

/// Acquire the swapchain texture for `surface`, classifying every non-success
/// outcome into the failure the frame coordinator acts on.
///
/// `emacs_frame_id` is only ever logged; nothing here consults frame state.
/// Proof that this frame's surface was acquired.
///
/// Acquisition is where a frame stops being hypothetical. Everything above it
/// can still return — a lost, outdated or occluded surface, or a validation
/// error — and work done above those returns is either thrown away or, worse,
/// leaves state describing a frame that nobody ever composed.
///
/// Materializing the frame may therefore run only below acquisition: it
/// takes one of these, and this type has no public constructor and a private
/// field, so [`acquire_current_texture`] is the only thing that can produce
/// one. Moving that call above acquisition is a compile error rather than a
/// comment somebody has to notice.
#[derive(Debug)]
pub(in crate::render_thread) struct SurfaceAcquired(());

/// A frame's surface, and the proof that acquiring it succeeded.
pub(in crate::render_thread) struct AcquiredSurface {
    pub(in crate::render_thread) output: wgpu::SurfaceTexture,
    pub(in crate::render_thread) acquired: SurfaceAcquired,
}

pub(super) fn acquire_current_texture(
    surface: &wgpu::Surface<'static>,
    streak: &mut SurfaceLostStreak,
    device_lost: &DeviceLossDetector,
    emacs_frame_id: u64,
) -> Result<AcquiredSurface, FrameRenderFailure> {
    classify_acquisition(surface.get_current_texture(), streak, device_lost, emacs_frame_id)
}

/// What the answer TEXTURE means for the frame. Only a `Lost` counts in
/// STREAK: an outdated surface is configured anew, and waiting is no loss.
fn classify_acquisition(
    texture: wgpu::CurrentSurfaceTexture,
    streak: &mut SurfaceLostStreak,
    device_lost: &DeviceLossDetector,
    emacs_frame_id: u64,
) -> Result<AcquiredSurface, FrameRenderFailure> {
    match texture {
        wgpu::CurrentSurfaceTexture::Success(output)
        | wgpu::CurrentSurfaceTexture::Suboptimal(output) => {
            Ok(AcquiredSurface {
                output,
                acquired: SurfaceAcquired(()),
            })
        }
        wgpu::CurrentSurfaceTexture::Lost => {
            // A one-off Lost is a swapchain hiccup; an unbroken
            // streak means the device itself is gone (TDR) and only
            // a full GPU rebuild brings frames back.
            if device_lost.record_surface_lost(streak) {
                tracing::error!(
                    "Surface for frame 0x{:x} lost {} times in a row: treating the wgpu device as lost",
                    emacs_frame_id,
                    CONSECUTIVE_SURFACE_LOST_THRESHOLD
                );
            } else {
                tracing::info!(
                    "Skipping redraw for frame 0x{:x}: surface lost",
                    emacs_frame_id
                );
            }
            Err(FrameRenderFailure::SurfaceLost)
        }
        wgpu::CurrentSurfaceTexture::Outdated => {
            tracing::info!(
                "Skipping redraw for frame 0x{:x}: surface outdated",
                emacs_frame_id
            );
            Err(FrameRenderFailure::SurfaceOutdated)
        }
        wgpu::CurrentSurfaceTexture::Timeout => Err(FrameRenderFailure::SurfaceTimeout),
        wgpu::CurrentSurfaceTexture::Occluded => Err(FrameRenderFailure::SurfaceOccluded),
        wgpu::CurrentSurfaceTexture::Validation => {
            tracing::warn!("Surface validation error for frame 0x{:x}", emacs_frame_id);
            Err(FrameRenderFailure::SurfaceTimeout)
        }
    }
}

#[cfg(test)]
#[path = "tests/surface_test.rs"]
mod tests;

#[cfg(test)]
mod streak_tests {
    use super::*;
    use wgpu::CurrentSurfaceTexture::{Lost, Outdated};

    /// An outdated surface is configured anew: it neither counts as a loss
    /// nor ends a streak of them.
    #[test]
    fn an_outdated_surface_leaves_the_streak_as_it_is() {
        let mut detector = DeviceLossDetector::new();
        let mut streak = SurfaceLostStreak::default();
        for _ in 0..CONSECUTIVE_SURFACE_LOST_THRESHOLD - 1 {
            let failure = classify_acquisition(Lost, &mut streak, &detector, 1).err();
            assert_eq!(failure, Some(FrameRenderFailure::SurfaceLost));
        }
        for _ in 0..CONSECUTIVE_SURFACE_LOST_THRESHOLD {
            let failure = classify_acquisition(Outdated, &mut streak, &detector, 1).err();
            assert_eq!(failure, Some(FrameRenderFailure::SurfaceOutdated));
        }
        assert!(!detector.take(), "outdated is no loss");
        let failure = classify_acquisition(Lost, &mut streak, &detector, 1).err();
        assert_eq!(failure, Some(FrameRenderFailure::SurfaceLost));
        assert!(detector.take(), "the losses still count in a row");
    }
}
