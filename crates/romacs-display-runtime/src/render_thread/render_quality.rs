//! Render-backend facts and product quality policy.
//!
//! Adapter classification is a fact about the active wgpu device.  Quality is
//! a product decision derived from that fact and the exact configuration the
//! user requested.  Keeping those concepts separate prevents render, asset,
//! and scheduling call sites from inventing their own `DeviceType::Cpu`
//! behavior.


use romacs_display_protocol::VisualConfig;

/// Coarse cost class of the active adapter.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum AdapterClass {
    /// No wgpu adapter has been selected yet.
    Pending,
    Hardware,
    /// A software rasterizer reported by wgpu as `DeviceType::Cpu`.
    Software,
}

/// Immutable facts projected from the active renderer backend.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct RenderBackendProfile {
    adapter_class: AdapterClass,
}

impl RenderBackendProfile {
    pub(super) const fn pending() -> Self {
        Self {
            adapter_class: AdapterClass::Pending,
        }
    }

    pub(super) const fn hardware() -> Self {
        Self {
            adapter_class: AdapterClass::Hardware,
        }
    }

    pub(super) const fn software() -> Self {
        Self {
            adapter_class: AdapterClass::Software,
        }
    }

    pub(super) fn from_device_type(device_type: wgpu::DeviceType) -> Self {
        if device_type == wgpu::DeviceType::Cpu {
            Self::software()
        } else {
            Self::hardware()
        }
    }

    pub(super) const fn adapter_class(self) -> AdapterClass {
        self.adapter_class
    }
}

impl Default for RenderBackendProfile {
    fn default() -> Self {
        Self::pending()
    }
}

/// Effective quality mode selected for the active backend.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum QualityMode {
    Full,
    /// Hard compatibility mode for a wgpu software adapter: preserve editor
    /// correctness and static presentation while suppressing the current
    /// GPU/offscreen effect families and their standing demand.
    SoftwareCompatibility,
}

/// One negotiated policy is the source of truth for configuration, frame
/// planning, scheduler eligibility, and asset capability.
#[derive(Debug, Clone, PartialEq)]
pub(super) struct RenderQualityPolicy {
    profile: RenderBackendProfile,
    mode: QualityMode,
    effective_visual_config: VisualConfig,
}

impl RenderQualityPolicy {
    pub(super) fn negotiate(profile: RenderBackendProfile, requested: &VisualConfig) -> Self {
        let mode = if profile.adapter_class() == AdapterClass::Software {
            QualityMode::SoftwareCompatibility
        } else {
            QualityMode::Full
        };
        Self {
            profile,
            mode,
            effective_visual_config: requested.clone(),
        }
    }

    pub(super) const fn profile(&self) -> RenderBackendProfile {
        self.profile
    }

    pub(super) const fn mode(&self) -> QualityMode {
        self.mode
    }

    pub(super) const fn allows_dynamic_effects(&self) -> bool {
        matches!(self.mode, QualityMode::Full)
    }

    pub(super) const fn effective_visual_config(&self) -> &VisualConfig {
        &self.effective_visual_config
    }

    /// How long text that changes face in place takes to settle; None where
    /// it changes at once: motion reduced, 0 ms, or a renderer that draws
    /// no dynamic effects (unless `ROMACS_LAYER_ANIMATION` forces them, as
    /// for layers).
    pub(super) fn face_transition(&self) -> Option<std::time::Duration> {
        let motion = &self.effective_visual_config.motion;
        let dynamic = self.allows_dynamic_effects() || forced_layer_animation();
        (dynamic && !motion.reduced && motion.face_transition_ms > 0)
            .then(|| std::time::Duration::from_millis(u64::from(motion.face_transition_ms)))
    }
}

/// Whether `ROMACS_LAYER_ANIMATION` is 1 or more: motion on a renderer that
/// would otherwise draw none (a software adapter, a headless harness).
fn forced_layer_animation() -> bool {
    static FORCED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *FORCED.get_or_init(|| {
        std::env::var("ROMACS_LAYER_ANIMATION").ok().and_then(|v| v.parse::<f32>().ok()).is_some_and(|n| n >= 1.0)
    })
}

#[cfg(test)]
mod tests;
