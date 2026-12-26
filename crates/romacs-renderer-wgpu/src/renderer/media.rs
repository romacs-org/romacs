//! Media methods for `WgpuRenderer`.

use super::WgpuRenderer;
use romacs_display_protocol::ImageId;

impl WgpuRenderer {
    pub fn upload_semantic_image(
        &mut self,
        image: ImageId,
        decoded: &crate::image_cache::SemanticImageDecoded,
    ) {
        self.caches
            .image
            .upload_semantic_image(&self.device, &self.queue, image, decoded);
    }

    /// Check if image is ready for rendering
    pub fn is_image_ready(&self, image: ImageId) -> bool {
        self.caches.image.is_ready(image)
    }

    /// Begin presentation-safe retirement of an image texture.
    pub fn retire_image(&mut self, image: ImageId) {
        self.caches.image.retire(image);
    }

    /// Replace the complete set of image identities retained by render
    /// presentations, releasing any retirement whose last reference vanished.
    pub fn synchronize_retained_images(
        &mut self,
        retained: romacs_display_protocol::RetainedImageSet,
    ) {
        self.caches.image.synchronize_retained_images(retained);
    }

    /// Evict least-recently-used image textures no presentation retains
    /// while the image cache is over its memory limit, returning them.
    pub fn evict_images(&mut self) -> Vec<ImageId> {
        self.caches.image.evict_over_budget()
    }

    // =========== Shader surfaces ===========

    /// Create a shader surface from user WGSL. The composite bind group uses
    /// the image cache's layout/sampler so the inline-media phase can draw it
    /// with the shared image pipeline. Texture is allocated at physical
    /// resolution. Shared surfaces follow the renderer's scale and hold
    /// straight alpha. One with its `own_scale` keeps that until its owner
    /// replaces it, and its shader returns premultiplied colour.
    ///
    /// # Errors
    /// Returns the shader validation, pipeline creation or size error.
    pub fn create_shader_surface(
        &mut self,
        id: u32,
        user_source: &str,
        uniforms: &[crate::shader_surface::SurfaceUniformInit],
        width: u32,
        height: u32,
        channel0: Option<u32>,
        own_scale: Option<f32>,
    ) -> Result<(), String> {
        let layout = self.caches.image.bind_group_layout();
        let sampler = self.caches.image.sampler();
        let (width_px, height_px) = self.caches.surface.create_shader(
            &self.device,
            layout,
            sampler,
            self.surface_format,
            id,
            user_source,
            uniforms,
            width,
            height,
            own_scale.unwrap_or(self.scale_factor),
            channel0,
        )?;
        if own_scale.is_some() {
            self.caches.surface.own(id);
        }
        self.register_surface_bytes(id, width_px, height_px, false);
        Ok(())
    }

    /// Register a created surface's physical bytes and run the eviction
    /// driver: over budget, free least-recently-used *recreatable* surfaces
    /// (declarative specs re-resolve on the next redisplay walk). One victim
    /// per iteration so the shrinking shortfall requeries the candidate
    /// prefix; never the surface just created.
    pub(super) fn register_surface_bytes(
        &mut self,
        id: u32,
        width_px: u32,
        height_px: u32,
        recreatable: bool,
    ) {
        let bytes = width_px as usize * height_px as usize * 4;
        self.caches.surface.charges.charge(id, bytes, recreatable);
        let images = self.caches.image.texture_bytes();
        while let Some(victim) = self.caches.surface.charges.victim(images, self.media_limit, id) {
            self.caches.surface.free(victim);
            tracing::info!("evicting shader surface {victim} (over media budget)");
        }
        let used = images + self.caches.surface.charges.total();
        if used > self.media_limit {
            tracing::debug!(
                "media budget over limit ({used} / {} bytes) with no \
                 recreatable shader surface to evict",
                self.media_limit
            );
        }
    }

    /// Set the media budget limit (bytes).
    pub fn set_media_budget_limit(&mut self, max_bytes: usize) {
        self.media_limit = max_bytes;
    }

    /// Update one named uniform on a shader surface.
    pub fn set_surface_uniform(&mut self, id: u32, name: &str, value: [f32; 4]) {
        self.caches.surface.set_uniform(id, name, value);
    }

    /// Resize shader surface `id` to a logical size, keeping its compiled
    /// pipeline. Whether it had one to resize.
    pub fn resize_shader_surface(&mut self, id: u32, width: u32, height: u32) -> bool {
        let layout = self.caches.image.bind_group_layout();
        let sampler = self.caches.image.sampler();
        let resized = self.caches.surface.resize(
            &self.device,
            layout,
            sampler,
            self.surface_format,
            id,
            width,
            height,
        );
        if let Some((width_px, height_px)) = resized {
            let recreatable = self.caches.surface.charges.is_recreatable(id);
            self.register_surface_bytes(id, width_px, height_px, recreatable);
        }
        resized.is_some()
    }

    /// Whether surface `id` exists (it may have been freed by an eviction
    /// or lost with the device).
    #[must_use]
    pub fn has_surface(&self, id: u32) -> bool {
        self.caches.surface.get(id).is_some()
    }

    /// Whether the renderer holds a surface of any kind.
    #[must_use]
    pub fn has_shader_surfaces(&self) -> bool {
        !self.caches.surface.is_empty()
    }

    /// Surface ID's default fit and texture size in device pixels, which
    /// placement reads (`romacs_display_protocol::surface_fit`): the hit test
    /// asks the very values the draw used. None for a surface not held.
    #[must_use]
    pub fn surface_geometry(&self, id: u32) -> Option<(romacs_display_protocol::SurfaceFit, (u32, u32))> {
        self.caches.surface.get(id).map(crate::shader_surface_cache::CachedShaderSurface::geometry)
    }

    /// The surfaces composited since the last call, or `None` when no
    /// glyph composite ran (a retained frame), so the caller can tell "the
    /// frame lacks it" from "the frame was not recomposited".
    pub fn take_drawn_surfaces(&mut self) -> Option<std::collections::HashSet<u32>> {
        self.caches.surface.take_drawn()
    }

    /// A frame starts: collect the surfaces its glyph passes reach, for
    /// [`Self::take_referenced_surfaces`].
    pub fn collect_referenced_surfaces(&mut self) {
        self.caches.surface.collect_referenced();
    }

    /// The surfaces whose glyphs a composite reached since
    /// [`Self::collect_referenced_surfaces`], drawn or not (a superset of
    /// the drawn ones): what a retained raster depends on, including models
    /// not yet drawable. Ends the collection.
    pub fn take_referenced_surfaces(&mut self) -> std::collections::HashSet<u32> {
        self.caches.surface.take_referenced()
    }

    /// The surfaces installed, written or freed since the last call: the
    /// windows showing them need a frame.
    pub fn take_written_surfaces(&mut self) -> std::collections::HashSet<u32> {
        self.caches.surface.take_written()
    }

    /// Free a shader surface's GPU objects.
    pub fn free_surface(&mut self, id: u32) {
        self.caches.surface.free(id);
    }

    /// Render pending shader-surface passes (call each frame before the main
    /// pass samples the surface textures).
    pub fn process_shader_surfaces(&mut self) {
        self.caches.surface.render_pending(&self.device, &self.queue);
    }

    /// One process-wide shader demand, before applying each monitor's ceiling.
    #[must_use]
    pub fn shader_surface_demand(&self) -> Option<crate::shader_surface_cache::ShaderRate> {
        self.caches.surface.shader_demand()
    }
}
