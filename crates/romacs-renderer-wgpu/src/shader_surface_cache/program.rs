//! A surface shader: its pipeline, its uniforms and whether it must render.
//! Rendered textures have none.

use std::collections::HashMap;

use bytemuck::Zeroable;
use romacs_display_protocol::px;

use super::{ShaderRate, ShaderSurfaceCache};
use crate::shader_surface::{
    SURFACE_UNIFORM_BYTES, SURFACE_USER_UNIFORM_SLOTS, SurfaceUniformInit, SurfaceUniforms,
};

pub(super) struct Program {
    pipeline: wgpu::RenderPipeline,
    uniform_buffer: wgpu::Buffer,
    /// Resolve the channel at draw time so a source created later is picked up.
    channel0: Option<u32>,
    /// What every pass binds when there is no channel. A channel's view may
    /// be replaced or freed at any time, so its group is made at each pass.
    unchanneled: Option<wgpu::BindGroup>,
    uniform_slots: HashMap<String, usize>,
    custom: [[f32; 4]; SURFACE_USER_UNIFORM_SLOTS],
    /// Needs a render: just created, resized, or a uniform changed.
    dirty: bool,
}

impl Program {
    pub(super) fn new(
        device: &wgpu::Device,
        pipeline: wgpu::RenderPipeline,
        channel0: Option<u32>,
        uniforms: &[SurfaceUniformInit],
    ) -> Self {
        let uniform_buffer = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("Shader Surface Uniform Buffer"),
            size: SURFACE_UNIFORM_BYTES,
            usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });

        let mut uniform_slots = HashMap::new();
        let mut custom = [[0.0f32; 4]; SURFACE_USER_UNIFORM_SLOTS];
        for (slot, init) in uniforms.iter().enumerate().take(SURFACE_USER_UNIFORM_SLOTS) {
            uniform_slots.insert(init.name.clone(), slot);
            custom[slot] = init.value;
        }

        Self {
            pipeline,
            uniform_buffer,
            channel0,
            unchanneled: None,
            uniform_slots,
            custom,
            dirty: true,
        }
    }

    pub(super) fn invalidate(&mut self) {
        self.dirty = true;
    }

    pub(super) fn set_uniform(&mut self, name: &str, value: [f32; 4]) -> bool {
        let Some(&slot) = self.uniform_slots.get(name) else {
            return false;
        };
        self.custom[slot] = value;
        self.invalidate();
        true
    }

    fn write_uniforms(&self, queue: &wgpu::Queue, resolution: [f32; 4]) {
        let mut values = SurfaceUniforms::zeroed();
        values.i_resolution = resolution;
        values.custom = self.custom;
        queue.write_buffer(&self.uniform_buffer, 0, bytemuck::bytes_of(&values));
    }
}

impl ShaderSurfaceCache {
    /// A dirty shader needs a frame to render in.
    pub(crate) fn shader_demand(&self) -> Option<ShaderRate> {
        let dirty = self.surfaces.values().filter_map(|s| s.program.as_ref()).any(|p| p.dirty);
        dirty.then_some(ShaderRate::Display)
    }

    /// Render every dirty surface. One encoder for all passes, submitted
    /// before the main frame pass samples the textures. Returns how many
    /// passes ran.
    ///
    /// Write every pass's uniforms before encoding any. Then resolve
    /// `iChannel0` from the cache as each pass is encoded: a missing source
    /// samples the transparent-black fallback, and a shader sampling a later
    /// pass sees that surface's previous frame.
    pub fn render_pending(&mut self, device: &wgpu::Device, queue: &wgpu::Queue) -> usize {
        let mut pending = Vec::new();
        for (id, surface) in &mut self.surfaces {
            let Some(program) = surface.program.as_mut().filter(|p| p.dirty) else {
                continue;
            };
            let resolution = [
                px::of(surface.width_px),
                px::of(surface.height_px),
                surface.scale,
                0.0,
            ];
            program.write_uniforms(queue, resolution);
            program.dirty = false;
            pending.push(*id);
        }
        if pending.is_empty() {
            return 0;
        }

        let mut encoder = device.create_command_encoder(&wgpu::CommandEncoderDescriptor {
            label: Some("Shader Surface Passes"),
        });
        for &id in &pending {
            self.encode(device, &mut encoder, id);
        }
        queue.submit(std::iter::once(encoder.finish()));
        pending.len()
    }

    /// Make PROGRAM's one bind group now, if no channel can change it.
    pub(super) fn bind_unchanneled(&self, device: &wgpu::Device, program: &mut Program) {
        if program.channel0.is_none() {
            program.unchanneled = Some(self.bind_uniforms(device, program));
        }
    }

    fn bind_uniforms(&self, device: &wgpu::Device, program: &Program) -> wgpu::BindGroup {
        let channel_view = program
            .channel0
            .and_then(|id| self.surfaces.get(&id))
            .map_or(&self.fallback_channel_view, |source| &source.view);
        device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("Shader Surface Uniform Bind Group"),
            layout: &self.uniform_bind_group_layout,
            entries: &[
                wgpu::BindGroupEntry {
                    binding: 0,
                    resource: program.uniform_buffer.as_entire_binding(),
                },
                wgpu::BindGroupEntry {
                    binding: 1,
                    resource: wgpu::BindingResource::TextureView(channel_view),
                },
                wgpu::BindGroupEntry {
                    binding: 2,
                    resource: wgpu::BindingResource::Sampler(&self.channel_sampler),
                },
            ],
        })
    }

    fn encode(&self, device: &wgpu::Device, encoder: &mut wgpu::CommandEncoder, id: u32) {
        let Some(surface) = self.surfaces.get(&id) else {
            return;
        };
        let Some(program) = &surface.program else { return };
        let channeled;
        let bind_group = if let Some(group) = &program.unchanneled { group } else {
            channeled = self.bind_uniforms(device, program);
            &channeled
        };
        {
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("Shader Surface Pass"),
                multiview_mask: None,
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: &surface.view,
                    depth_slice: None,
                    resolve_target: None,
                    ops: wgpu::Operations {
                        load: wgpu::LoadOp::Clear(wgpu::Color::TRANSPARENT),
                        store: wgpu::StoreOp::Store,
                    },
                })],
                depth_stencil_attachment: None,
                timestamp_writes: None,
                occlusion_query_set: None,
            });
            pass.set_pipeline(&program.pipeline);
            pass.set_bind_group(0, bind_group, &[]);
            pass.draw(0..3, 0..1);
        }
        tracing::trace!("shader surface {id} rendered");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A shader without a channel binds one group for life; a channel's
    /// view can change under its program, so each pass binds the one there.
    #[test]
    fn only_a_shader_without_a_channel_keeps_its_bind_group() {
        let Some((device, queue)) = crate::gpu_policy::test_gpu::device(&wgpu::DeviceDescriptor::default()) else {
            eprintln!("skipping: no headless wgpu adapter");
            return;
        };
        let image = crate::image_cache::ImageCache::new(&device);
        let (layout, sampler) = (image.bind_group_layout(), image.sampler());
        let format = wgpu::TextureFormat::Rgba8UnormSrgb;
        let mut cache = ShaderSurfaceCache::new(&device);
        let source = "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> { return vec4<f32>(1.0); }";
        for (id, channel) in [(1, None), (2, Some(1))] {
            cache
                .create_shader(&device, layout, sampler, format, id, source, &[], 8, 8, 1.0, channel)
                .expect("a surface");
        }
        let kept = |cache: &ShaderSurfaceCache, id: u32| {
            cache.surfaces.get(&id).and_then(|s| s.program.as_ref()).and_then(|p| p.unchanneled.clone())
        };
        let group = kept(&cache, 1).expect("made with the surface");
        assert_eq!(cache.shader_demand(), Some(ShaderRate::Display));
        assert_eq!(cache.render_pending(&device, &queue), 2);
        assert_eq!(cache.shader_demand(), None, "a clean surface asks for no frame");
        assert_eq!(cache.render_pending(&device, &queue), 0, "and renders no pass");
        for width in [16, 32] {
            cache.resize(&device, layout, sampler, format, 1, width, 8).expect("resized");
            cache.resize(&device, layout, sampler, format, 2, width, 8).expect("resized");
            assert_eq!(cache.render_pending(&device, &queue), 2);
        }
        assert!(kept(&cache, 1) == Some(group) && kept(&cache, 2).is_none());
        cache.free(1);
        cache.resize(&device, layout, sampler, format, 2, 8, 8).expect("resized");
        assert_eq!(cache.render_pending(&device, &queue), 1, "the channel's source gone");
    }
}
