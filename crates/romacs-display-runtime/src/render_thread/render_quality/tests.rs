use super::*;

#[test]
fn backend_profile_projects_wgpu_device_cost_class_once() {
    assert_eq!(
        RenderBackendProfile::from_device_type(wgpu::DeviceType::Cpu).adapter_class(),
        AdapterClass::Software
    );
    for device_type in [
        wgpu::DeviceType::Other,
        wgpu::DeviceType::IntegratedGpu,
        wgpu::DeviceType::DiscreteGpu,
        wgpu::DeviceType::VirtualGpu,
    ] {
        assert_eq!(
            RenderBackendProfile::from_device_type(device_type).adapter_class(),
            AdapterClass::Hardware
        );
    }
}

#[test]
fn software_compat_policy_preserves_request_and_owns_every_feature_decision() {
    let requested = VisualConfig::default();

    let policy = RenderQualityPolicy::negotiate(RenderBackendProfile::software(), &requested);

    assert_eq!(policy.mode(), QualityMode::SoftwareCompatibility);
    assert_eq!(policy.effective_visual_config(), &requested, "the request stands as made");
    assert!(!policy.allows_dynamic_effects());
}

#[test]
fn full_policy_preserves_requested_features() {
    let requested = VisualConfig::default();
    let policy = RenderQualityPolicy::negotiate(RenderBackendProfile::hardware(), &requested);

    assert_eq!(policy.mode(), QualityMode::Full);
    assert_eq!(policy.effective_visual_config(), &requested);
    assert!(policy.allows_dynamic_effects());
}


#[test]
fn face_transitions_run_only_with_motion_on_a_gpu() {
    let ms = |profile, reduced, face_transition_ms| {
        let requested = VisualConfig {
            motion: romacs_display_protocol::MotionConfig { reduced, face_transition_ms },
            ..VisualConfig::default()
        };
        RenderQualityPolicy::negotiate(profile, &requested).face_transition().map(|d| d.as_millis())
    };
    assert_eq!(ms(RenderBackendProfile::hardware(), false, 90), Some(90));
    assert_eq!(ms(RenderBackendProfile::hardware(), true, 90), None, "reduced motion");
    assert_eq!(ms(RenderBackendProfile::hardware(), false, 0), None, "0 ms");
    if !forced_layer_animation() {
        assert_eq!(ms(RenderBackendProfile::software(), false, 90), None, "a software adapter");
    }
}
