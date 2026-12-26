//! GPU cache for surfaces. Each entry owns a texture and the bind group the
//! inline-media composite phase samples. A shader's texture gets one
//! offscreen pass when its uniforms or size changed; the others are rendered
//! or imported elsewhere. `charges` holds what each costs the media budget.

use romacs_display_protocol::{SurfaceFit, px};
use std::collections::HashMap;

use crate::shader_surface::{SurfaceUniformInit, uniform_accessor_name};
use program::Program;

/// Largest allowed surface edge in physical pixels (matches
/// `ImageCache::MAX_TEXTURE_SIZE`).
pub(crate) const MAX_SURFACE_SIZE: u32 = 4096;

/// SCALE when it is a usable display scale (finite and positive), else 1.
fn usable_scale(scale: f32) -> f32 {
    if scale.is_finite() && scale > 0.0 { scale } else { 1.0 }
}

/// The cadence a pending shader or model pass asks frames at.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ShaderRate {
    Display,
    Capped(u32),
}

pub struct CachedShaderSurface {
    pub texture: wgpu::Texture,
    pub view: wgpu::TextureView,
    /// Bind group for the inline-media composite phase (image pipeline
    /// layout: texture + sampler).
    pub composite_bind_group: wgpu::BindGroup,
    /// Only shaders have a pipeline and a uniform buffer.
    program: Option<Program>,
    /// Logical (scale-independent) size the surface was created with. Physical
    /// `width_px`/`height_px` are derived from it via `clamp_size`; kept so a
    /// DPI change can recompute the physical size EXACTLY as create would,
    /// with no accumulating round-trip drift across repeated rescales.
    width: u32,
    height: u32,
    width_px: u32,
    height_px: u32,
    scale: f32,
    /// Its scale is its owner's window's, not the renderer's.
    owned: bool,
    /// The texture holds premultiplied colour, as an owned surface's shader
    /// returns and a compositor's buffer has it; every other surface holds
    /// straight alpha.
    pub premultiplied: bool,
    /// How a glyph whose `:fit` is the default fits the texture
    /// (`present.rs`): native for another process's pictures, else fill.
    default_fit: SurfaceFit,
    /// `composite_bind_group` sampling nearest, made for the first glyph
    /// that asks (`:filter nearest`), gone with the view it samples.
    nearest_bind_group: Option<wgpu::BindGroup>,
}

impl CachedShaderSurface {
    fn new(
        texture: wgpu::Texture,
        view: wgpu::TextureView,
        composite_bind_group: wgpu::BindGroup,
        (width, height): (u32, u32),
        (width_px, height_px): (u32, u32),
    ) -> Self {
        Self {
            texture,
            view,
            composite_bind_group,
            program: None,
            width,
            height,
            width_px,
            height_px,
            scale: 1.0,
            owned: false,
            premultiplied: false,
            default_fit: SurfaceFit::Fill,
            nearest_bind_group: None,
        }
    }

    fn invalidate(&mut self) {
        if let Some(program) = &mut self.program {
            program.invalidate();
        }
    }
}

/// A rendered-texture surface entry built by
/// [`ShaderSurfaceCache::prepare_rendered`] and not yet installed.
pub(crate) struct PreparedSurface(CachedShaderSurface);

impl PreparedSurface {
    /// The same entry, marked as holding premultiplied colour, so the
    /// composite paths blend it premultiplied.
    pub fn premultiplied(mut self) -> Self {
        self.0.premultiplied = true;
        self
    }
}

/// The surfaces whose texture is installed or written outside the glyph
/// pass, and those of them installed, written or freed since the last
/// `take_written`.
#[derive(Default)]
struct WrittenSurfaces {
    tracked: std::collections::HashSet<u32>,
    pending: std::collections::HashSet<u32>,
}

impl WrittenSurfaces {
    fn note(&mut self, id: u32) {
        self.tracked.insert(id);
        self.pending.insert(id);
    }

    fn free(&mut self, id: u32) {
        if self.tracked.remove(&id) {
            self.pending.insert(id);
        }
    }
}

pub struct ShaderSurfaceCache {
    surfaces: HashMap<u32, CachedShaderSurface>,
    uniform_bind_group_layout: wgpu::BindGroupLayout,
    /// Filtering sampler for `iChannel0`.
    channel_sampler: wgpu::Sampler,
    /// 1x1 texture bound when a channel is unbound or missing. Never written:
    /// wgpu zero-initializes textures, so it samples transparent black.
    fallback_channel_view: wgpu::TextureView,
    /// Surfaces composited since the last `take_drawn`, and whether a glyph
    /// composite ran at all (native model showing sets, design §6.2).
    drawn: std::collections::HashSet<u32>,
    composited: bool,
    /// Surfaces a glyph composite reached since `collect_referenced`, drawn
    /// or not: a glyph naming a surface the cache
    /// does not hold yet (a model still loading) is referenced but not
    /// drawn. A retained raster depends on these (design §6.2).
    referenced: std::collections::HashSet<u32>,
    /// Whether references are collected: only between a frame's
    /// `collect_referenced` and its `take_referenced`, so no reference
    /// history outlives the frame (SOL-REVIEW-3 SHOULD 1).
    collecting_referenced: bool,
    written: WrittenSurfaces,
    pub(crate) charges: charges::SurfaceCharges,
}

impl ShaderSurfaceCache {
    /// The layout of a surface's bind group: its uniforms, a channel
    /// texture and the channel sampler.
    fn uniform_layout(device: &wgpu::Device) -> wgpu::BindGroupLayout {
        let [channel, sampler] = crate::sampled_texture::bindings(1);
        device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("Shader Surface Uniforms"),
            entries: &[
                wgpu::BindGroupLayoutEntry {
                    binding: 0,
                    visibility: wgpu::ShaderStages::VERTEX_FRAGMENT,
                    ty: wgpu::BindingType::Buffer {
                        ty: wgpu::BufferBindingType::Uniform,
                        has_dynamic_offset: false,
                        min_binding_size: None,
                    },
                    count: None,
                },
                channel,
                sampler,
            ],
        })
    }

    #[must_use]
    pub fn new(device: &wgpu::Device) -> Self {
        let uniform_bind_group_layout = Self::uniform_layout(device);
        let channel_sampler = device.create_sampler(&wgpu::SamplerDescriptor {
            label: Some("Shader Surface Channel Sampler"),
            address_mode_u: wgpu::AddressMode::ClampToEdge,
            address_mode_v: wgpu::AddressMode::ClampToEdge,
            mag_filter: wgpu::FilterMode::Linear,
            min_filter: wgpu::FilterMode::Linear,
            ..Default::default()
        });
        let (_, fallback_channel_view) =
            Self::make_texture(device, 1, 1, wgpu::TextureFormat::Rgba8UnormSrgb, false);
        Self {
            surfaces: HashMap::new(),
            uniform_bind_group_layout,
            channel_sampler,
            fallback_channel_view,
            drawn: std::collections::HashSet::new(),
            referenced: std::collections::HashSet::new(),
            collecting_referenced: false,
            composited: false,
            written: WrittenSurfaces::default(),
            charges: charges::SurfaceCharges::default(),
        }
    }

    #[must_use]
    pub fn get(&self, id: u32) -> Option<&CachedShaderSurface> {
        self.surfaces.get(&id)
    }

    /// Logical and physical size of surface `id` (tests).
    #[cfg(test)]
    pub(crate) fn sizes(&self, id: u32) -> Option<((u32, u32), (u32, u32))> {
        self.surfaces
            .get(&id)
            .map(|s| ((s.width, s.height), (s.width_px, s.height_px)))
    }

    /// How many surface references the collector holds (tests).
    #[cfg(test)]
    pub(crate) fn referenced_len(&self) -> usize {
        self.referenced.len()
    }

    /// Whether the cache holds no surface of any kind.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.surfaces.is_empty()
    }

    fn clamp_size(width: u32, height: u32, scale: f32) -> (u32, u32) {
        let scale = usable_scale(scale);
        let edge = |v| px::extent((px::of(v) * scale).round()).clamp(1, MAX_SURFACE_SIZE);
        (edge(width), edge(height))
    }

    fn make_texture(
        device: &wgpu::Device,
        width_px: u32,
        height_px: u32,
        format: wgpu::TextureFormat,
        render_target: bool,
    ) -> (wgpu::Texture, wgpu::TextureView) {
        let mut usage = wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST;
        if render_target {
            usage |= wgpu::TextureUsages::RENDER_ATTACHMENT;
        }
        let texture = device.create_texture(&wgpu::TextureDescriptor {
            label: Some("Shader Surface"),
            size: wgpu::Extent3d {
                width: width_px,
                height: height_px,
                depth_or_array_layers: 1,
            },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format,
            usage,
            view_formats: &[],
        });
        let view = texture.create_view(&wgpu::TextureViewDescriptor::default());
        (texture, view)
    }

    fn composite_bind_group(
        device: &wgpu::Device,
        layout: &wgpu::BindGroupLayout,
        sampler: &wgpu::Sampler,
        view: &wgpu::TextureView,
    ) -> wgpu::BindGroup {
        device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("Shader Surface Composite"),
            layout,
            entries: &[
                wgpu::BindGroupEntry {
                    binding: 0,
                    resource: wgpu::BindingResource::TextureView(view),
                },
                wgpu::BindGroupEntry {
                    binding: 1,
                    resource: wgpu::BindingResource::Sampler(sampler),
                },
            ],
        })
    }

    /// Compile and install a WGSL surface with the generated prelude.
    ///
    /// # Errors
    ///
    /// Device validation can reject a pipeline even after naga accepted its
    /// source. The error names the surface and leaves any existing entry intact.
    pub fn create_shader(
        &mut self,
        device: &wgpu::Device,
        composite_layout: &wgpu::BindGroupLayout,
        composite_sampler: &wgpu::Sampler,
        target_format: wgpu::TextureFormat,
        id: u32,
        user_source: &str,
        uniforms: &[SurfaceUniformInit],
        width: u32,
        height: u32,
        scale: f32,
        channel0: Option<u32>,
    ) -> Result<(u32, u32), String> {
        let (width_px, height_px) = Self::clamp_size(width, height, scale);
        let pipeline = pipeline::compile(
            device, &self.uniform_bind_group_layout, target_format, user_source, uniforms,
        )
        .map_err(|err| format!("shader surface {id}: {err}"))?;

        let (texture, view) = Self::make_texture(device, width_px, height_px, target_format, true);
        let composite_bind_group = Self::composite_bind_group(device, composite_layout, composite_sampler, &view);

        // Sampling the texture a pass renders into is a wgpu validation error;
        // treat self-reference as unbound (transparent black).
        let channel0 = match channel0 {
            Some(channel) if channel == id => {
                tracing::warn!("shader surface {id}: iChannel0 cannot be the surface itself; ignored");
                None
            }
            other => other,
        };

        let mut surface = CachedShaderSurface::new(
            texture, view, composite_bind_group, (width, height), (width_px, height_px),
        );
        surface.scale = usable_scale(scale);
        let mut program = Program::new(device, pipeline, channel0, uniforms);
        self.bind_unchanneled(device, &mut program);
        surface.program = Some(program);
        self.surfaces.insert(id, surface);
        tracing::info!("shader surface {id} created: {width_px}x{height_px}px channel0={channel0:?}");
        Ok((width_px, height_px))
    }

    /// Build the surface entry (its composite bind group) for a rendered
    /// texture without touching the cache. This is the fallible step, so a
    /// caller can stage it with other resources and commit all or nothing.
    pub(crate) fn prepare_rendered(
        device: &wgpu::Device,
        composite_layout: &wgpu::BindGroupLayout,
        composite_sampler: &wgpu::Sampler,
        texture: wgpu::Texture,
        view: wgpu::TextureView,
        (width, height): (u32, u32),
        (width_px, height_px): (u32, u32),
    ) -> Result<PreparedSurface, String> {
        let oom = device.push_error_scope(wgpu::ErrorFilter::OutOfMemory);
        let validation = device.push_error_scope(wgpu::ErrorFilter::Validation);
        let composite_bind_group =
            Self::composite_bind_group(device, composite_layout, composite_sampler, &view);
        let rejected = pollster::block_on(validation.pop());
        let exhausted = pollster::block_on(oom.pop());
        if let Some(error) = rejected.or(exhausted) {
            return Err(format!("composite bind group rejected: {error}"));
        }
        Ok(PreparedSurface(CachedShaderSurface::new(
            texture, view, composite_bind_group, (width, height), (width_px, height_px),
        )))
    }

    /// Install (or replace) surface `id` from [`Self::prepare_rendered`],
    /// the infallible step.
    pub(crate) fn install_prepared(&mut self, id: u32, prepared: PreparedSurface) {
        self.surfaces.insert(id, prepared.0);
        self.note_written(id);
    }

    /// Surface `id`'s texture was written outside the glyph pass (a page
    /// painted, a document drawn): the windows showing it need a frame.
    pub(crate) fn note_written(&mut self, id: u32) {
        self.written.note(id);
    }

    /// The surfaces installed, written or freed since the last call.
    pub(crate) fn take_written(&mut self) -> std::collections::HashSet<u32> {
        std::mem::take(&mut self.written.pending)
    }

    /// Leave surface `id`'s scale to its owner and blend it premultiplied:
    /// between two pixels a soft edge then keeps its colour.
    pub(crate) fn own(&mut self, id: u32) {
        if let Some(surface) = self.surfaces.get_mut(&id) {
            (surface.owned, surface.premultiplied) = (true, true);
        }
    }

    /// Resample every shared shader surface's render target to a new scale factor
    /// (DPI change / monitor move). Physical size is recomputed from the
    /// retained logical size EXACTLY as `create_shader` would at the new
    /// scale — no round-trip drift across repeated rescales — and the uniforms
    /// are preserved (the next `render_pending` rewrites `iResolution` from
    /// the updated fields, and re-renders because `dirty` is set). Surfaces
    /// without a shader are left untouched. Surface-to-surface `iChannel0` wiring self-heals:
    /// the internal channel lookup reads `surface.view`, which is replaced in
    /// place. Returns `(id, new_width_px, new_height_px)` for each surface
    /// whose physical size actually changed, so the caller can re-charge
    /// the new byte cost.
    pub fn rescale(
        &mut self,
        device: &wgpu::Device,
        composite_layout: &wgpu::BindGroupLayout,
        composite_sampler: &wgpu::Sampler,
        target_format: wgpu::TextureFormat,
        new_scale: f32,
    ) -> Vec<(u32, u32, u32)> {
        let new_scale = usable_scale(new_scale);
        let mut rescaled = Vec::new();
        for (id, surface) in &mut self.surfaces {
            if surface.program.is_none() || surface.owned {
                continue;
            }
            let (new_w, new_h) = Self::clamp_size(surface.width, surface.height, new_scale);
            surface.scale = new_scale;
            if new_w == surface.width_px && new_h == surface.height_px {
                continue;
            }
            let (texture, view) = Self::make_texture(device, new_w, new_h, target_format, true);
            let group = Self::composite_bind_group(device, composite_layout, composite_sampler, &view);
            surface.retarget(texture, view, group);
            surface.invalidate();
            rescaled.push((*id, new_w, new_h));
        }
        rescaled
    }

    /// Give shader surface `id` a new logical size, keeping its pipeline
    /// and uniforms (a resize must not recompile the shader); it
    /// renders again on the next pass. The new physical size, or `None` for
    /// an unknown or pipeline-less surface.
    pub fn resize(
        &mut self,
        device: &wgpu::Device,
        composite_layout: &wgpu::BindGroupLayout,
        composite_sampler: &wgpu::Sampler,
        target_format: wgpu::TextureFormat,
        id: u32,
        width: u32,
        height: u32,
    ) -> Option<(u32, u32)> {
        let surface = self.surfaces.get_mut(&id).filter(|s| s.program.is_some())?;
        let (width_px, height_px) = Self::clamp_size(width, height, surface.scale);
        surface.width = width;
        surface.height = height;
        if (width_px, height_px) != (surface.width_px, surface.height_px) {
            let (texture, view) = Self::make_texture(device, width_px, height_px, target_format, true);
            let group = Self::composite_bind_group(device, composite_layout, composite_sampler, &view);
            surface.retarget(texture, view, group);
        }
        surface.invalidate();
        Some((width_px, height_px))
    }

    /// Update one named uniform; unknown names are ignored with a warning
    /// (the accessor set is fixed at create time).
    pub fn set_uniform(&mut self, id: u32, name: &str, value: [f32; 4]) {
        let Some(surface) = self.surfaces.get_mut(&id) else {
            tracing::warn!("set_uniform: no shader surface {id}");
            return;
        };
        if let Some(program) = &mut surface.program
            && program.set_uniform(name, value)
        {
            return;
        }
        tracing::warn!(
            "set_uniform: surface {id} has no uniform {name:?} (accessor {})",
            uniform_accessor_name(name)
        );
    }

    pub fn free(&mut self, id: u32) {
        if self.surfaces.remove(&id).is_some() {
            tracing::info!("shader surface {id} freed");
        }
        self.charges.uncharge(id);
        self.written.free(id);
    }

    /// Note that surface `id` was composited this frame.
    pub(crate) fn mark_drawn(&mut self, id: u32) {
        self.composited = true;
        self.drawn.insert(id);
    }

    /// A glyph composite pass reached a visible surface glyph for `id`,
    /// whether or not the cache holds a texture for it. Recorded only while
    /// a frame collects ([`Self::collect_referenced`]).
    pub(crate) fn note_referenced(&mut self, id: u32) {
        if self.collecting_referenced {
            self.referenced.insert(id);
        }
    }

    /// A frame starts: collect the references its passes make, until
    /// [`Self::take_referenced`].
    pub(crate) fn collect_referenced(&mut self) {
        self.referenced.clear();
        self.collecting_referenced = true;
    }

    /// The surfaces referenced since [`Self::collect_referenced`]; ends the
    /// collection.
    pub(crate) fn take_referenced(&mut self) -> std::collections::HashSet<u32> {
        self.collecting_referenced = false;
        std::mem::take(&mut self.referenced)
    }

    /// A glyph composite pass ran (even one drawing no surface).
    pub(crate) fn note_composite(&mut self) {
        self.composited = true;
    }

    /// The surfaces composited since the last call; `None` when no glyph
    /// composite ran.
    pub(crate) fn take_drawn(&mut self) -> Option<std::collections::HashSet<u32>> {
        let drawn = std::mem::take(&mut self.drawn);
        std::mem::replace(&mut self.composited, false).then_some(drawn)
    }

}

mod pipeline;
mod program;
pub(crate) mod charges;
mod present;

#[cfg(test)]
mod tests;
