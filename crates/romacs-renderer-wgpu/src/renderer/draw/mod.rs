//! Drawing parameters are immutable resources, never renderer-global GPU state.

mod parameters;
pub(super) use parameters::{DrawParameterCache, DrawParameters};

use super::WgpuRenderer;

impl WgpuRenderer {
    /// Copy an already-validated composition into the native content viewport;
    /// whole-frame opacity is applied once, after composition and postprocessing.
    ///
    /// # Panics
    /// Panics if the target format differs from the renderer's pipeline format.
    pub fn place_native_content(
        &mut self,
        placement: super::NativeContentPlacement<'_>,
        mut background: romacs_display_protocol::Color,
        opacity: f32,
    ) {
        let target = placement.target;
        assert_eq!(
            target.view.texture().format(),
            self.surface_format,
            "draw target must match the renderer's pipeline format"
        );
        background.a *= opacity;
        let size = target.surface.logical_size();
        let parameters = self.parameters_with_alpha([size.width(), size.height()], opacity);
        self.paint_blit(target, &parameters, placement.source.bind_group(), background);
    }
}
