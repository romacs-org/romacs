//! A surface shader owns its uniform storage and animation clock together.
//! Static pixel uploads and rendered textures have neither.

use std::collections::HashMap;
use std::time::{Duration, Instant};

use bytemuck::Zeroable;
use romacs_display_protocol::frame_time::{EventTime, FrameSample};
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
    clock: Clock,
}

#[derive(Default)]
struct Clock {
    elapsed: f32,
    frame_index: u32,
    animate: bool,
    /// Per-surface animation rate cap (`:fps`). `None` re-renders every frame
    /// (display refresh); `Some(n)` re-renders at most n times/sec.
    fps: Option<u32>,
    /// When this surface last actually re-rendered — the `:fps` cap is
    /// measured from here, and `iTime` advances by the time since it, so a
    /// capped cadence still plays at correct speed (just fewer frames).
    /// `None` until the first render.
    ///
    /// An `EventTime` taken from the frame sample, not a clock read: `iTime`
    /// is a visual phase, so it has to be right when the pixels appear.
    last_render: Option<EventTime>,
    /// Needs one render even if not animating (created / uniform changed).
    dirty: bool,
    /// Last time the composite phase drew this surface (plus grace).
    ///
    /// Deliberately a wall-clock `Instant`, unlike `last_render`: this answers
    /// a resource-lifetime question ("is this surface still live enough to
    /// keep animating?"), and it is read by scheduler queries that run outside
    /// any frame, where no frame sample exists.
    active_until: Option<Instant>,
}

#[expect(
    clippy::cast_precision_loss,
    reason = "The shader clock uses f32 for both frame counts and frame-rate arithmetic"
)]
fn shader_frames(frames: u32) -> f32 {
    frames as f32
}

impl Clock {
    fn animating(&self, now: Instant) -> bool {
        self.animate && self.active_until.is_some_and(|until| now < until)
    }

    /// The delta for a pass that is due. Dirty surfaces bypass the cap
    /// even while animation is paused. Time advances only on a live shader.
    fn advance(&mut self, now: EventTime, live_now: Instant) -> Option<f32> {
        let animating = self.animating(live_now);
        if !self.dirty && !animating {
            return None;
        }
        let since = self
            .last_render
            .map_or(Duration::ZERO, |last| now.saturating_since(last));
        if !self.dirty
            && let Some(fps) = self.fps
            && self.last_render.is_some()
            && since < Duration::from_secs_f32(1.0 / shader_frames(fps.max(1)))
        {
            return None;
        }
        let delta = if animating {
            since.as_secs_f32().clamp(0.0, 0.1)
        } else {
            0.0
        };
        self.elapsed += delta;
        self.last_render = Some(now);
        self.frame_index = self.frame_index.wrapping_add(1);
        self.dirty = false;
        Some(delta)
    }
}

impl Program {
    pub(super) fn new(
        device: &wgpu::Device,
        pipeline: wgpu::RenderPipeline,
        channel0: Option<u32>,
        uniforms: &[SurfaceUniformInit],
        animate: bool,
        fps: Option<u32>,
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
            clock: Clock {
                animate,
                fps,
                dirty: true,
                ..Clock::default()
            },
        }
    }

    pub(super) fn invalidate(&mut self) {
        self.clock.dirty = true;
    }

    pub(super) fn activate_until(&mut self, until: Instant) {
        self.clock.active_until = Some(until);
    }

    pub(super) fn set_uniform(&mut self, name: &str, value: [f32; 4]) -> bool {
        let Some(&slot) = self.uniform_slots.get(name) else {
            return false;
        };
        self.custom[slot] = value;
        self.invalidate();
        true
    }

    fn write_uniforms(&self, queue: &wgpu::Queue, delta: f32, resolution: [f32; 4], mouse: [f32; 4]) {
        let mut values = SurfaceUniforms::zeroed();
        values.i_resolution = resolution;
        values.i_mouse = mouse;
        values.i_time = self.clock.elapsed;
        values.i_time_delta = delta;
        values.i_frame = shader_frames(self.clock.frame_index);
        values.custom = self.custom;
        queue.write_buffer(&self.uniform_buffer, 0, bytemuck::bytes_of(&values));
    }
}

/// Dirty passes need a frame but only sustained animation sets the cap.
fn shader_demand<'a>(
    clocks: impl Iterator<Item = &'a Clock>,
    observe: impl FnOnce() -> Instant,
) -> Option<ShaderRate> {
    let mut clocks = clocks.peekable();
    clocks.peek()?;
    let now = observe();
    let mut dirty = false;
    let mut max_cap: Option<u32> = None;
    for clock in clocks {
        if clock.animating(now) {
            let Some(cap) = clock.fps else {
                return Some(ShaderRate::Display);
            };
            max_cap = Some(max_cap.map_or(cap, |m| m.max(cap)));
        } else {
            dirty |= clock.dirty;
        }
    }
    max_cap.map(ShaderRate::Capped).or(dirty.then_some(ShaderRate::Display))
}

impl ShaderSurfaceCache {
    pub(crate) fn shader_demand(&self) -> Option<ShaderRate> {
        let clocks = self.surfaces.values().filter_map(|s| s.program.as_ref().map(|p| &p.clock));
        // LIFETIME, NOT PHASE: mark_drawn's grace can expire during a draw
        // after the loop sampled the wake time.
        shader_demand(clocks, Instant::now)
    }

    /// Render every surface that needs a new frame (dirty, or animated and
    /// recently composited). One encoder for all passes, submitted before the
    /// main frame pass samples the textures. Returns how many passes ran.
    ///
    /// A missing `iChannel0` source samples the transparent-black fallback.
    ///
    /// Advance each clock and write its uniforms before encoding any passes.
    /// Then resolve `iChannel0` from the cache as each pass is encoded. A
    /// shader sampling a later pass sees that surface's previous frame.
    pub fn render_pending(
        &mut self,
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        sample: FrameSample,
    ) -> usize {
        // Two clocks, two questions. `iTime`, `iTimeDelta` and the `:fps`
        // cadence are a visual phase, so they are dated to when this frame
        // reaches the screen...
        let now = sample.presentation_time();
        // ...while the composite grace window is a resource-lifetime question,
        // stamped by `mark_drawn` off the wall clock and compared against it
        // by the scheduler. Keeping them separate is why neither has to be
        // converted into the other's domain.
        let live_now = Instant::now();

        let mut pending = Vec::new();
        for (id, surface) in &mut self.surfaces {
            let Some(program) = &mut surface.program else {
                continue;
            };
            let Some(delta) = program.clock.advance(now, live_now) else {
                continue;
            };
            let resolution = [
                px::of(surface.width_px),
                px::of(surface.height_px),
                surface.scale,
                0.0,
            ];
            program.write_uniforms(queue, delta, resolution, surface.mouse);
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
        tracing::trace!("shader surface {id} rendered (t={:.3})", program.clock.elapsed);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use romacs_display_protocol::frame_time::observe_platform_now;

    #[test]
    fn shader_lifetime_is_sampled_only_with_programs_and_after_drawing() {
        let wake = observe_platform_now().into_instant();
        let expiry = wake + super::super::ACTIVE_GRACE;
        let after_draw = expiry + Duration::from_millis(1);
        let clocks = [Clock {
            animate: true,
            active_until: Some(expiry),
            ..Clock::default()
        }];
        let mut reads = 0;
        let mut observe = || {
            reads += 1;
            after_draw
        };
        assert_eq!(shader_demand(std::iter::empty(), &mut observe), None);
        assert_eq!(shader_demand(clocks.iter(), || wake), Some(ShaderRate::Display));
        assert_eq!(shader_demand(clocks.iter(), observe), None);
        assert_eq!(reads, 1);
    }

    #[test]
    fn shader_demand_counts_each_clock_once_and_expires_at_the_grace_boundary() {
        let now = observe_platform_now().into_instant();
        let expiry = now + Duration::from_secs(1);
        let live = |fps| Clock {
            animate: true,
            active_until: Some(expiry),
            fps,
            ..Clock::default()
        };
        let dirty = Clock { dirty: true, ..Clock::default() };
        let clocks = [dirty, live(Some(24)), live(Some(12))];
        let mut visits = 0;
        let demand = shader_demand(clocks.iter().inspect(|_| visits += 1), || now);
        assert_eq!(visits, 3);
        assert_eq!(demand, Some(ShaderRate::Capped(24)));
        assert_eq!(shader_demand(clocks.iter().rev(), || now), demand);
        assert_eq!(shader_demand(clocks.iter(), || expiry), Some(ShaderRate::Display));
        assert_eq!(shader_demand(clocks[1..].iter(), || expiry), None);

        let uncapped = live(None);
        let mut visits = 0;
        let mixed = [&clocks[1], &uncapped, &clocks[2]].into_iter().inspect(|_| visits += 1);
        assert_eq!(shader_demand(mixed, || now), Some(ShaderRate::Display));
        assert_eq!(visits, 2);
    }

    #[test]
    fn dirty_frames_bypass_the_rate_cap_and_paused_time_stays_frozen() {
        let start = observe_platform_now();
        let live = start.into_instant();
        let expiry = live + Duration::from_secs(1);
        let mut clock = Clock {
            animate: true,
            fps: Some(20),
            dirty: true,
            active_until: Some(expiry),
            ..Clock::default()
        };
        let at = |ms| start.plus(Duration::from_millis(ms));
        assert_eq!(clock.advance(start, live), Some(0.0));
        assert_eq!(clock.advance(at(10), live), None);
        clock.dirty = true;
        assert_eq!(clock.advance(at(10), live), Some(0.01));
        assert_eq!(clock.advance(at(40), live), None);
        assert_eq!(clock.advance(at(70), live), Some(0.06));
        assert_eq!(clock.advance(at(300), live), Some(0.1));
        assert_eq!(clock.advance(at(1100), expiry), None);
        let paused = clock.elapsed;
        clock.dirty = true;
        assert_eq!(clock.advance(at(1100), expiry), Some(0.0));
        assert!(clock.elapsed.eq(&paused));
        assert_eq!(clock.frame_index, 5);
    }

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
                .create_shader(&device, layout, sampler, format, id, crate::shader_surface::SurfaceShaderLanguage::Wgsl,
                               source, &[], 8, 8, 1.0, false, None, channel)
                .expect("a surface");
        }
        let kept = |cache: &ShaderSurfaceCache, id: u32| {
            cache.surfaces.get(&id).and_then(|s| s.program.as_ref()).and_then(|p| p.unchanneled.clone())
        };
        let group = kept(&cache, 1).expect("made with the surface");
        let frame = || FrameSample::new(observe_platform_now(), Duration::ZERO);
        assert_eq!(cache.render_pending(&device, &queue, frame()), 2);
        for width in [16, 32] {
            cache.resize(&device, layout, sampler, format, 1, width, 8).expect("resized");
            cache.resize(&device, layout, sampler, format, 2, width, 8).expect("resized");
            assert_eq!(cache.render_pending(&device, &queue, frame()), 2);
        }
        assert!(kept(&cache, 1) == Some(group) && kept(&cache, 2).is_none());
        cache.free(1);
        cache.resize(&device, layout, sampler, format, 2, 8, 8).expect("resized");
        assert_eq!(cache.render_pending(&device, &queue, frame()), 1, "the channel's source gone");
    }
}
