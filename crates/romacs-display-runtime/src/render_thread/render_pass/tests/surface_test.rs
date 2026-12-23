use super::*;
use wgpu::CurrentSurfaceTexture::{Lost, Outdated};

/// One window's surface drawing again never answers for another's: the one
/// that fails still ends in a rebuild.
#[test]
fn a_surface_that_never_comes_back_escalates_whatever_the_others_do() {
    let mut device = DeviceLossDetector::new();
    let (mut failing, mut healthy) = (0, 0);
    for _ in 1..CONSECUTIVE_SURFACE_LOST_THRESHOLD {
        assert_eq!(admit(Lost, &mut failing, &mut device, 1).err(), Some(FrameRenderFailure::SurfaceLost));
        assert!(admit(Lost, &mut healthy, &mut device, 2).is_err());
        healthy = 0; // as its next acquisition succeeds
    }
    assert!(!device.take());
    assert!(admit(Lost, &mut failing, &mut device, 1).is_err());
    assert!(device.take());
}

/// An outdated surface is drawn again at once when it was fine before, and
/// then at the timeout's pace until it escalates: never an unbounded spin.
#[test]
fn an_outdated_surface_retries_at_once_then_waits_then_escalates() {
    let mut device = DeviceLossDetector::new();
    let mut failures = 0;
    let results: Vec<_> = (0..CONSECUTIVE_SURFACE_LOST_THRESHOLD)
        .filter_map(|_| admit(Outdated, &mut failures, &mut device, 1).err().map(FrameRenderFailure::submission_result))
        .collect();
    assert_eq!(results.len(), CONSECUTIVE_SURFACE_LOST_THRESHOLD as usize);
    assert_eq!(results[0], SubmissionResult::SurfaceLost, "a resize draws at once");
    assert!(results[1..].iter().all(|result| *result == SubmissionResult::Timeout), "{results:?}");
    assert!(device.take());
    assert_eq!(failures, 0);
}
