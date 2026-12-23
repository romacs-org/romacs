use super::*;

/// An outdated surface draws again at once at each new size, and waits while
/// it stays outdated at one, however long.
#[test]
fn an_outdated_surface_retries_at_once_at_a_new_size_and_waits_at_the_same() {
    let mut renewed_at = None;
    assert_eq!(after_renewal(&mut renewed_at, (800, 600)), SubmissionResult::SurfaceLost);
    for _ in 0..100 {
        assert_eq!(after_renewal(&mut renewed_at, (800, 600)), SubmissionResult::Timeout);
    }
    assert_eq!(after_renewal(&mut renewed_at, (900, 600)), SubmissionResult::SurfaceLost, "resized");
    assert_eq!(after_renewal(&mut renewed_at, (900, 600)), SubmissionResult::Timeout);
}

/// A minimised window's surface is suspended: its retry waits too.
#[test]
fn a_suspended_window_never_retries_at_once() {
    assert_eq!(FrameRenderFailure::WindowNotReady.submission_result(), SubmissionResult::Timeout);
}
