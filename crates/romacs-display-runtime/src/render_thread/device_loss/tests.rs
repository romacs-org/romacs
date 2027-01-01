use super::{
    CONSECUTIVE_SURFACE_LOST_THRESHOLD, DeviceLossDetector, Fault, MAX_FAILED_RECOVERIES,
    SurfaceLostStreak, fault,
};
use crate::render_thread::render_pass::surface::{FrameRenderFailure, classify_acquisition};
use wgpu::CurrentSurfaceTexture;

#[test]
fn take_drains_the_latch_once() {
    let mut detector = DeviceLossDetector::new();
    assert!(!detector.take());

    detector.mark_lost_now();
    assert!(detector.take());
    assert!(!detector.take());
}

#[test]
fn shared_flag_feeds_take() {
    let mut detector = DeviceLossDetector::new();
    let lost = detector.lost_callback();
    lost(wgpu::DeviceLostReason::Destroyed, "intentional teardown".into());
    assert!(!detector.take());
    lost(wgpu::DeviceLostReason::Unknown, "driver reset".into());
    assert!(detector.take());
    assert!(!detector.take());
}

/// One acquisition of STREAK's window that got no texture.
fn refused(
    detector: &DeviceLossDetector,
    streak: &mut SurfaceLostStreak,
    answer: CurrentSurfaceTexture,
) -> Option<FrameRenderFailure> {
    classify_acquisition(answer, streak, detector, 1).err()
}

#[test]
fn streak_escalates_exactly_at_the_threshold() {
    let mut detector = DeviceLossDetector::new();
    let mut streak = SurfaceLostStreak::default();
    for _ in 0..CONSECUTIVE_SURFACE_LOST_THRESHOLD - 1 {
        assert!(!detector.record_surface_lost(&mut streak));
    }
    assert!(!detector.take(), "no latch below the threshold");

    assert!(
        detector.record_surface_lost(&mut streak),
        "the Nth consecutive Lost escalates"
    );
    assert!(detector.take());

    // The streak restarted after escalation.
    assert!(!detector.record_surface_lost(&mut streak));
    assert!(!detector.take());
}

/// A window whose surface keeps answering Lost escalates while a healthy
/// peer window goes on drawing.
#[test]
fn a_healthy_peer_window_does_not_hide_a_lost_surface() {
    let mut detector = DeviceLossDetector::new();
    let (mut lost, mut healthy) = (SurfaceLostStreak::default(), SurfaceLostStreak::default());
    for _ in 0..CONSECUTIVE_SURFACE_LOST_THRESHOLD {
        assert!(!detector.take(), "no latch below the threshold");
        detector.record_surface_lost(&mut lost);
        healthy.end();
    }
    assert!(detector.take(), "window A lost its surface every time");
}

#[test]
fn a_window_that_draws_ends_only_its_own_streak() {
    let mut detector = DeviceLossDetector::new();
    let (mut a, mut b) = (SurfaceLostStreak::default(), SurfaceLostStreak::default());
    for _ in 0..CONSECUTIVE_SURFACE_LOST_THRESHOLD - 1 {
        assert!(!detector.record_surface_lost(&mut a));
        assert!(!detector.record_surface_lost(&mut b));
    }
    assert!(!detector.take(), "two windows below the threshold make no device loss");
    a.end();
    assert!(!detector.record_surface_lost(&mut a), "its own streak starts again");
    assert!(!detector.take());
    assert!(detector.record_surface_lost(&mut b), "its peer's goes on");
    assert!(detector.take());
}

#[test]
fn windows_lost_together_ask_for_one_rebuild() {
    use super::Recovery;
    let now = romacs_display_protocol::frame_time::observe_platform_now();
    let mut detector = DeviceLossDetector::new();
    let (mut a, mut b) = (SurfaceLostStreak::default(), SurfaceLostStreak::default());
    for _ in 0..CONSECUTIVE_SURFACE_LOST_THRESHOLD {
        detector.record_surface_lost(&mut a);
        detector.record_surface_lost(&mut b);
    }
    assert_eq!(detector.recovery(false, now), Recovery::Rebuild);
    assert_eq!(detector.recovery(false, now), Recovery::Continue);
}

/// An outdated surface is configured anew: it neither counts as a loss nor
/// ends a streak of them.
#[test]
fn an_outdated_surface_leaves_the_streak_as_it_is() {
    let mut detector = DeviceLossDetector::new();
    let mut streak = SurfaceLostStreak::default();
    for _ in 0..CONSECUTIVE_SURFACE_LOST_THRESHOLD - 1 {
        let failure = refused(&detector, &mut streak, CurrentSurfaceTexture::Lost);
        assert_eq!(failure, Some(FrameRenderFailure::SurfaceLost));
    }
    for _ in 0..CONSECUTIVE_SURFACE_LOST_THRESHOLD {
        let failure = refused(&detector, &mut streak, CurrentSurfaceTexture::Outdated);
        assert_eq!(failure, Some(FrameRenderFailure::SurfaceOutdated));
    }
    assert!(!detector.take(), "outdated is no loss");
    refused(&detector, &mut streak, CurrentSurfaceTexture::Lost);
    assert!(detector.take(), "the losses still count in a row");
}

fn validation(description: &str) -> wgpu::Error {
    wgpu::Error::Validation { source: description.into(), description: description.into() }
}

#[test]
fn a_validation_error_repaints_once_and_never_loses_the_device() {
    let mut detector = DeviceLossDetector::new();
    let handler = detector.uncaptured_errors();
    assert_eq!(fault(&validation("bad bind group")), Fault::Rejected("bad bind group".into()));
    handler(validation("bad bind group"));
    assert!(detector.take_repaint(), "a new error repaints");
    handler(validation("bad bind group"));
    assert!(!detector.take_repaint(), "the same error again is not told or repainted");
    handler(validation("bad buffer size"));
    assert!(detector.take_repaint(), "a different one is");
    assert!(!detector.take(), "no validation error is a device loss");
}

#[test]
fn out_of_memory_and_internal_errors_rebuild_the_device() {
    let mut detector = DeviceLossDetector::new();
    let handler = detector.uncaptured_errors();
    handler(wgpu::Error::OutOfMemory { source: "oom".into() });
    assert!(detector.take());
    handler(wgpu::Error::Internal { source: "internal".into(), description: "internal".into() });
    assert!(detector.take());
    assert!(!detector.take_repaint());
}

#[test]
fn only_consecutive_failed_rebuilds_give_up() {
    let mut detector = DeviceLossDetector::new();
    let now = romacs_display_protocol::frame_time::observe_platform_now();
    for _ in 0..MAX_FAILED_RECOVERIES - 1 {
        assert!(!detector.record_recovery(false, now));
    }
    assert!(!detector.record_recovery(true, now), "a rebuild that works resets the count");
    for _ in 0..MAX_FAILED_RECOVERIES - 1 {
        assert!(!detector.record_recovery(false, now));
    }
    assert!(detector.record_recovery(false, now), "the last failure in a row gives up");
}

/// Another wake (input, a resize) is no retry: a failed rebuild holds the
/// latched loss a second, so wakes cannot spend every attempt at once.
#[test]
fn a_failed_rebuild_holds_the_next_a_second() {
    let mut detector = DeviceLossDetector::new();
    let now = romacs_display_protocol::frame_time::observe_platform_now();
    detector.mark_lost_now();
    assert!(detector.take());
    detector.record_recovery(false, now);
    detector.mark_lost_now(); // what a failed recover_from_device_loss leaves
    let second = std::time::Duration::from_secs(1);
    assert_eq!(detector.retry_wait(now), Some(now.plus(second)));
    assert_eq!(detector.retry_wait(now.plus(second)), None, "due a second later");
    detector.record_recovery(true, now.plus(second));
    assert_eq!(detector.retry_wait(now), None, "a rebuild that works clears it");
}

/// A server's device can go with no window open: that rebuild cannot
/// start, and the next client's window starts the GPU. The evaluator still
/// hears of the loss, once, and the start counts as a recovery.
#[test]
fn a_device_after_a_windowless_loss_owes_one_reset() {
    let mut detector = DeviceLossDetector::new();
    let now = romacs_display_protocol::frame_time::observe_platform_now();
    assert!(!detector.installed(DeviceLossDetector::new()), "the first device replaces none");
    for _ in 0..MAX_FAILED_RECOVERIES {
        detector.mark_lost_now();
        assert!(detector.take());
        assert!(!detector.record_recovery(false, now), "a loss without a window alone never ends the session");
        assert!(detector.installed(DeviceLossDetector::new()), "the evaluator's images went with the lost device");
        assert!(!detector.installed(DeviceLossDetector::new()), "it is told once");
    }
}

#[test]
fn validation_errors_past_the_bound_are_not_told() {
    let detector = DeviceLossDetector::new();
    let handler = detector.uncaptured_errors();
    for n in 0..32 {
        handler(validation(&format!("error {n}")));
    }
    assert!(detector.take_repaint());
    handler(validation("error 33"));
    assert!(!detector.take_repaint(), "a full set stops telling and repainting");
}

#[test]
fn pending_startup_preserves_a_failed_rebuild_until_the_new_device_takes_over() {
    use super::Recovery;
    let now = romacs_display_protocol::frame_time::observe_platform_now();
    let due = now.plus(std::time::Duration::from_secs(1));
    let mut detector = DeviceLossDetector::new();
    let old_loss = detector.lost_callback();
    detector.mark_lost_now();
    assert!(detector.take());
    detector.record_recovery(false, now);
    detector.mark_lost_now();

    assert_eq!(detector.recovery(true, now), Recovery::Continue);
    assert_eq!(detector.recovery(true, due), Recovery::Continue);
    assert_eq!(detector.retry_wait(now), Some(due), "the loss still waits");
    let next = DeviceLossDetector::new();
    let new_loss = next.lost_callback();
    assert!(detector.installed(next));
    assert_eq!(detector.recovery(false, due), Recovery::Continue);
    old_loss(wgpu::DeviceLostReason::Unknown, "late callback".into());
    assert_eq!(detector.recovery(false, due), Recovery::Continue);
    new_loss(wgpu::DeviceLostReason::Unknown, "new device".into());
    assert_eq!(detector.recovery(false, due), Recovery::Rebuild);
}
