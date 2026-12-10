use super::RenderApp;


/// Publish one renderer image event to the shared state, returning the event
/// the evaluator reconciles against.
fn publish_image_cache_event(
    shared: &super::SharedImageRenderState,
    event: romacs_renderer_wgpu::ImageCacheEvent,
) -> crate::thread_comm::ImageStateEvent {
    let (event, terminal) = match event {
        romacs_renderer_wgpu::ImageCacheEvent::Ready { load, metadata } => {
            let metadata = crate::host_types::ResolvedImageMetadata {
                layout: metadata.layout,
                reported: metadata.reported,
                background: metadata.background,
                background_transparent: metadata.background_transparent,
                mask: metadata.mask,
                embedded: metadata.embedded,
            };
            (
                crate::thread_comm::ImageStateEvent::DecodeCompleted(load),
                Some(super::ImageDecodeTerminal::Ready(metadata)),
            )
        }
        romacs_renderer_wgpu::ImageCacheEvent::Failed { load, error } => (
            crate::thread_comm::ImageStateEvent::DecodeCompleted(load),
            Some(super::ImageDecodeTerminal::Failed(error)),
        ),
        romacs_renderer_wgpu::ImageCacheEvent::Evicted { image } => {
            (crate::thread_comm::ImageStateEvent::Evicted(image), None)
        }
    };

    if let Some(terminal) = terminal {
        let crate::thread_comm::ImageStateEvent::DecodeCompleted(load) = event else {
            unreachable!("only decode completion publishes terminal metadata")
        };
        shared.publish_terminal(load, terminal);
    } else {
        shared.clear_image_terminals(event.image());
    }
    event
}

impl RenderApp {
    pub(super) fn publish_image_cache_usage(&self) {
        let usage = self
            .renderer
            .as_ref()
            .map(romacs_renderer_wgpu::WgpuRenderer::image_cache_usage)
            .unwrap_or_default();
        self.image_metadata.publish_cache_usage(usage);
    }

    /// Render pending shader-surface passes (call each frame before the main
    /// pass samples the surface textures).
    pub(super) fn process_shader_surfaces(&mut self) {
        if let Some(ref mut renderer) = self.renderer {
            renderer.process_shader_surfaces();
        }
    }

    /// Check if any animated shader surface was composited recently (needs
    /// continuous rendering while visible).
    pub(super) fn has_active_shader_surfaces(&self) -> bool {
        self.renderer
            .as_ref()
            .is_some_and(|r| r.has_active_shader_surfaces())
            // A dirty model redraws once (no continuous cadence).
            || self.models.has_dirty()
    }

    /// The cadence the shader-surface demand should run at (max of active
    /// `:fps` caps, else the display rate); see
    /// `WgpuRenderer::shader_surface_demand_rate`.
    pub(super) fn shader_surface_demand_rate(&self, display_rate: u32) -> u32 {
        self.renderer
            .as_ref()
            .map_or(display_rate, |r| r.shader_surface_demand_rate(display_rate))
    }

    /// Evict image textures over the cache budget (call each frame, after
    /// the presentation fence is published).
    pub(super) fn evict_images(&mut self) {
        let events = self
            .renderer
            .as_mut()
            .map(romacs_renderer_wgpu::WgpuRenderer::evict_images)
            .unwrap_or_default();
        // Publish residency before wakeups: an evaluator reacting to the
        // eviction must already observe the corresponding exact cache size,
        // never the previous presentation's snapshot.
        self.publish_image_cache_usage();
        for event in events {
            self.handle_image_event(event);
        }
    }

    pub(super) fn handle_image_event(&mut self, event: romacs_renderer_wgpu::ImageCacheEvent) {
        match publish_image_cache_event(&self.image_metadata, event) {
            crate::thread_comm::ImageStateEvent::Evicted(image) => self.comms.tell(crate::thread_comm::Fact::ImageEvicted(image.get())),
            event => self.comms.send_input(crate::thread_comm::InputEvent::ImageStateChanged { event }),
        }
    }

    /// Publish the complete set of image identities which can still be drawn:
    /// those of the accepted presentations.
    pub(super) fn synchronize_image_residency(&mut self) {
        let retained = self.frame_windows.retained_images();
        if let Some(renderer) = self.renderer.as_mut() {
            renderer.synchronize_retained_images(retained);
        }
        self.publish_image_cache_usage();
    }
}

#[cfg(test)]
#[path = "media/tests/image_cache_event_test.rs"]
mod image_cache_event_tests;
