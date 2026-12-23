use super::*;

#[test]
fn setter_under_temporary_limit_only_reapplies_its_target() {
    let mut state = FrameOpacityState::default();
    state.accept(1, [0.3; 2], 0.0);
    state.accept(2, [0.5; 2], 0.0);
    state.focus(1, true);
    state.accept(2, [0.5; 2], 0.8);
    assert_eq!(state.applied(1), Some(0.3));
    assert_eq!(state.applied(2), Some(0.8));
}

#[test]
fn only_a_changed_focus_reapplies_policy() {
    let mut state = FrameOpacityState::default();
    for frame in [1, 2] {
        state.accept(frame, [0.8, 0.4], 0.2);
    }
    state.focus(1, true);
    assert_eq!((state.applied(1), state.applied(2)), (Some(0.8), Some(0.4)));
    state.focus(2, false);
    assert_eq!((state.applied(1), state.applied(2)), (Some(0.8), Some(0.4)));
    state.focus(2, true);
    state.focus(1, false); // a late leave
    assert_eq!((state.applied(1), state.applied(2)), (Some(0.4), Some(0.8)));
}

#[test]
fn accepted_numeric_then_nil_survives_absent_and_replaced_scenes() {
    let mut state = FrameOpacityState::default();
    state.focus(1, true);
    for frame in [1, 2] {
        state.accept(frame, [0.5; 2], 0.2);
        state.accept(frame, [-1.0; 2], 0.2);
        assert_eq!(state.applied(frame), Some(0.5));
    }
    state.focus(1, false);
    state.focus(2, true);
    assert_eq!(state.applied(1), Some(0.5));
    assert_eq!(state.applied(2), Some(0.5));
}

#[test]
fn nil_component_retains_last_scalar_not_previous_policy_component() {
    let mut state = FrameOpacityState::default();
    state.focus(1, true);
    state.accept(1, [0.8, 0.4], 0.2);
    state.focus(1, false);
    state.accept(1, [-1.0, 0.6], 0.2);
    state.focus(1, true);
    assert_eq!(state.applied(1), Some(0.6));
    state.accept(1, [-1.0; 2], 0.2);
    state.focus(1, false);
    assert_eq!(state.applied(1), Some(0.6));
}

#[test]
fn opacity_updates_preserve_signed_zero_and_detect_single_step_changes() {
    let mut state = FrameOpacityState::default();
    let mut applied = -0.0_f32;
    assert!(!state.update(1, &mut applied));
    state.accept(1, [0.0; 2], 0.0);
    assert!(!state.update(1, &mut applied));
    assert!(applied.is_sign_negative());
    state.accept(1, [1.0; 2], 0.0);
    assert!(state.update(1, &mut applied));
    state.accept(1, [1.0_f32.next_down(); 2], 0.0);
    assert!(state.update(1, &mut applied));
    assert_eq!(applied.to_bits(), 1.0_f32.next_down().to_bits());
}
