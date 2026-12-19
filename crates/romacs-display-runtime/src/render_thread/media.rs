use super::RenderApp;

impl RenderApp {
    /// Render pending shader-surface passes (call each frame before the main
    /// pass samples the surface textures).
    pub(super) fn process_shader_surfaces(&mut self) {
        if let Some(ref mut renderer) = self.renderer {
            renderer.process_shader_surfaces();
        }
    }

    /// Evict image textures over the cache budget (call each frame, after
    /// the presentation fence is published).
    pub(super) fn evict_images(&mut self) {
        let evicted = self
            .renderer
            .as_mut()
            .map(romacs_renderer_wgpu::WgpuRenderer::evict_images)
            .unwrap_or_default();
        for image in evicted {
            self.comms.tell(crate::thread_comm::Fact::ImageEvicted(image.get()));
        }
    }

    /// Publish the complete set of image identities which can still be drawn:
    /// those of the accepted presentations.
    pub(super) fn synchronize_image_residency(&mut self) {
        let retained = self.frame_windows.retained_images();
        if let Some(renderer) = self.renderer.as_mut() {
            renderer.synchronize_retained_images(retained);
        }
    }
}
