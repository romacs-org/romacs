//! Every render pipeline the renderer draws with, each built on its first
//! use. The pipelines differ in a few things only (shader entry points,
//! vertex layout, blend, stencil), and a [`Spec`] names just those.

use super::deferred_resource::DeferredResource;
use super::resources::Pipelines;
use crate::vertex::{CoverageGlyphInstance, GlyphVertex, RectInstance, RectVertex, RoundedRectVertex};
use std::sync::Arc;

type Pipeline = DeferredResource<wgpu::RenderPipeline>;

#[derive(Clone, Copy)]
enum GlyphCoverageMask {
    Grayscale,
    Subpixel,
}

impl GlyphCoverageMask {
    fn fragment_entry_point(self) -> &'static str {
        match self {
            Self::Grayscale => "fs_grayscale",
            Self::Subpixel => "fs_subpixel",
        }
    }
}

/// What one pipeline is built from, beyond the device and target format.
struct Spec<'a> {
    label: &'static str,
    layout: &'a wgpu::PipelineLayout,
    shader: &'a wgpu::ShaderModule,
    vertex: (&'static str, wgpu::VertexBufferLayout<'static>),
    fragment: &'static str,
    blend: Option<wgpu::BlendState>,
    write_mask: wgpu::ColorWrites,
    /// A triangle list of vertices, or a strip per instanced quad.
    topology: wgpu::PrimitiveTopology,
    depth_stencil: Option<wgpu::DepthStencilState>,
}

impl<'a> Spec<'a> {
    /// A pipeline drawing through SHADER's `vs_main` and FRAGMENT into every channel.
    fn new(
        (label, layout, shader): (&'static str, &'a wgpu::PipelineLayout, &'a wgpu::ShaderModule),
        vertex: wgpu::VertexBufferLayout<'static>,
        (fragment, blend): (&'static str, Option<wgpu::BlendState>),
        depth_stencil: Option<wgpu::DepthStencilState>,
    ) -> Self {
        Self { label, layout, shader, vertex: ("vs_main", vertex), fragment, blend, write_mask: wgpu::ColorWrites::ALL, topology: wgpu::PrimitiveTopology::TriangleList, depth_stencil }
    }
}

/// The shader modules the pipelines are built from.
struct Shaders {
    rect: wgpu::ShaderModule,
    rounded: wgpu::ShaderModule,
    glyph: wgpu::ShaderModule,
    coverage: wgpu::ShaderModule,
    image: wgpu::ShaderModule,
}

impl Shaders {
    fn new(device: &wgpu::Device) -> Self {
        let module = |label, source: &'static str| {
            device.create_shader_module(wgpu::ShaderModuleDescriptor {
                label: Some(label),
                source: wgpu::ShaderSource::Wgsl(source.into()),
            })
        };
        Self {
            rect: module("Rect Shader", include_str!("../shaders/rect.wgsl")),
            rounded: module("Rounded Rect Shader", include_str!("../shaders/rounded_rect.wgsl")),
            glyph: module("Glyph Shader", include_str!("../shaders/glyph.wgsl")),
            coverage: module("Coverage Glyph Shader", include_str!("../shaders/glyph_coverage.wgsl")),
            image: module("Image Shader", include_str!("../shaders/image.wgsl")),
        }
    }
}

/// The device, target format, layouts and shaders every pipeline shares.
pub(super) struct PipelineKit {
    device: Arc<wgpu::Device>,
    format: wgpu::TextureFormat,
    /// Group 0 only: the draw parameters.
    plain: wgpu::PipelineLayout,
    /// Group 0 and a glyph atlas page.
    glyph: wgpu::PipelineLayout,
    /// Group 0 and an image texture.
    image: wgpu::PipelineLayout,
    shaders: Shaders,
}

impl PipelineKit {
    /// The kit drawing into FORMAT on DEVICE, its draws' parameters bound
    /// by UNIFORMS and their images by IMAGES.
    pub(super) fn new(
        device: &Arc<wgpu::Device>,
        format: wgpu::TextureFormat,
        uniforms: &wgpu::BindGroupLayout,
        images: &wgpu::BindGroupLayout,
    ) -> Self {
        let layout = |label, groups: &[Option<&wgpu::BindGroupLayout>]| {
            device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
                label: Some(label),
                bind_group_layouts: groups,
                immediate_size: 0,
            })
        };
        let atlas = glyph_bind_group_layout(device);
        Self {
            device: Arc::clone(device),
            format,
            plain: layout("Rect Pipeline Layout", &[Some(uniforms)]),
            glyph: layout("Glyph Pipeline Layout", &[Some(uniforms), Some(&atlas)]),
            image: layout("Image Pipeline Layout", &[Some(uniforms), Some(images)]),
            shaders: Shaders::new(device),
        }
    }

    /// Every pipeline, none built yet.
    pub(super) fn pipelines(&self) -> Pipelines {
        let (alpha, premultiplied) =
            (wgpu::BlendState::ALPHA_BLENDING, wgpu::BlendState::PREMULTIPLIED_ALPHA_BLENDING);
        let clip = Some(stencil_read_state());
        let srgb_native = if self.format.is_srgb() { "fs_native" } else { "fs_copy" };
        Pipelines {
            rect: self.rect("rect", alpha, None),
            quad: self.quad("quad", alpha, None),
            background_quad: self.quad("background_quad", background_blend(false), None),
            background_rounded_rect: self.rounded("background_rounded_rect", background_blend(true), None),
            transparent_glyph: self.coverage(GlyphCoverageMask::Grayscale, true, None),
            rounded_rect: self.rounded("rounded_rect", alpha, None),
            // SDF fills emit premultiplied RGB; border blending is straight.
            rounded_fill: self.rounded("rounded_fill", premultiplied, None),
            glyph: self.glyph(),
            grayscale_glyph: self.coverage(GlyphCoverageMask::Grayscale, false, None),
            subpixel_glyph: self.coverage(GlyphCoverageMask::Subpixel, false, None),
            image: self.image(Some(alpha), "fs_main", None),
            surface_copy: self.image(None, "fs_copy", None),
            native_copy: self.image(None, srgb_native, None),
            composition: self.image(Some(premultiplied), "fs_copy", None),
            // XRGB/BGRX DMA-BUF textures carry alpha 0: the vertex alpha stands in.
            opaque_image: self.image(Some(alpha), "fs_main_opaque", None),
            stencil_background_quad: self.quad("Stencil background_quad", background_blend(false), clip.clone()),
            stencil_background_rounded_rect: self.rounded("Stencil background_rounded_rect", background_blend(true), clip.clone()),
            stencil_transparent_glyph: self.coverage(GlyphCoverageMask::Grayscale, true, clip.clone()),
            stencil_rect: self.rect("Stencil rect", alpha, clip.clone()),
            stencil_quad: self.quad("Stencil quad", alpha, clip.clone()),
            stencil_rounded_rect: self.rounded("Stencil rounded_rect", alpha, clip.clone()),
            stencil_rounded_fill: self.rounded("Stencil rounded_fill", premultiplied, clip.clone()),
            stencil_grayscale_glyph: self.coverage(GlyphCoverageMask::Grayscale, false, clip.clone()),
            stencil_subpixel_glyph: self.coverage(GlyphCoverageMask::Subpixel, false, clip.clone()),
            stencil_image: self.image(Some(alpha), "fs_main", clip.clone()),
            stencil_composition: self.image(Some(premultiplied), "fs_copy", clip),
            stencil_write: self.stencil_write(),
        }
    }

    /// SPEC's pipeline, built on its first use.
    fn build(&self, spec: Spec<'_>) -> Pipeline {
        let (device, format) = (Arc::clone(&self.device), self.format);
        let (layout, shader) = (spec.layout.clone(), spec.shader.clone());
        let Spec { label, vertex: (vertex_entry, buffer), fragment, blend, write_mask, topology, depth_stencil, .. } = spec;
        DeferredResource::new(move || {
            device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
                label: Some(label),
                layout: Some(&layout),
                vertex: wgpu::VertexState {
                    module: &shader,
                    entry_point: Some(vertex_entry),
                    buffers: &[Some(buffer)],
                    compilation_options: wgpu::PipelineCompilationOptions::default(),
                },
                fragment: Some(wgpu::FragmentState {
                    module: &shader,
                    entry_point: Some(fragment),
                    targets: &[Some(wgpu::ColorTargetState { format, blend, write_mask })],
                    compilation_options: wgpu::PipelineCompilationOptions::default(),
                }),
                primitive: wgpu::PrimitiveState { topology, ..wgpu::PrimitiveState::default() },
                depth_stencil,
                multisample: wgpu::MultisampleState::default(),
                cache: None,
                multiview_mask: None,
            })
        })
    }


    fn rect(&self, label: &'static str, blend: wgpu::BlendState, stencil: Option<wgpu::DepthStencilState>) -> Pipeline {
        self.build(Spec::new((label, &self.plain, &self.shaders.rect), RectVertex::desc(), ("fs_main", Some(blend)), stencil))
    }

    /// Solid rectangles drawn as instanced quads.
    fn quad(&self, label: &'static str, blend: wgpu::BlendState, stencil: Option<wgpu::DepthStencilState>) -> Pipeline {
        let spec = Spec::new((label, &self.plain, &self.shaders.rect), RectInstance::desc(), ("fs_main", Some(blend)), stencil);
        self.build(Spec { vertex: ("vs_instance", RectInstance::desc()), topology: wgpu::PrimitiveTopology::TriangleStrip, ..spec })
    }

    fn rounded(&self, label: &'static str, blend: wgpu::BlendState, stencil: Option<wgpu::DepthStencilState>) -> Pipeline {
        let shader = &self.shaders.rounded;
        self.build(Spec::new((label, &self.plain, shader), RoundedRectVertex::desc(), ("fs_main", Some(blend)), stencil))
    }

    fn glyph(&self) -> Pipeline {
        let shader = &self.shaders.glyph;
        let blend = Some(wgpu::BlendState::ALPHA_BLENDING);
        self.build(Spec::new(("Glyph Pipeline", &self.glyph, shader), GlyphVertex::desc(), ("fs_main", blend), None))
    }

    /// Coverage glyphs in MASK's composite, or blended over what is there when TRANSPARENT.
    fn coverage(&self, mask: GlyphCoverageMask, transparent: bool, stencil: Option<wgpu::DepthStencilState>) -> Pipeline {
        let fragment = if transparent { "fs_transparent" } else { mask.fragment_entry_point() };
        let blend = transparent.then_some(wgpu::BlendState::ALPHA_BLENDING);
        let shader = &self.shaders.coverage;
        let label = "Coverage Glyph Pipeline";
        let spec = Spec::new((label, &self.glyph, shader), CoverageGlyphInstance::desc(), (fragment, blend), stencil);
        self.build(Spec { topology: wgpu::PrimitiveTopology::TriangleStrip, ..spec })
    }

    /// Textured quads in the glyph vertex format: images and copies of pictures.
    fn image(&self, blend: Option<wgpu::BlendState>, fragment: &'static str, stencil: Option<wgpu::DepthStencilState>) -> Pipeline {
        let shader = &self.shaders.image;
        self.build(Spec::new(("Image Pipeline", &self.image, shader), GlyphVertex::desc(), (fragment, blend), stencil))
    }

    /// Rounded shapes written to the stencil, and no colour.
    fn stencil_write(&self) -> Pipeline {
        let shader = &self.shaders.rounded;
        let label = "Stencil Write Pipeline";
        let blend = Some(wgpu::BlendState::ALPHA_BLENDING);
        let spec = Spec::new((label, &self.plain, shader), RoundedRectVertex::desc(), ("fs_stencil", blend), Some(stencil_write_state()));
        self.build(Spec { write_mask: wgpu::ColorWrites::empty(), ..spec })
    }
}

/// Background fills replace alpha rather than accumulating it over the clear
/// and over one another. Constant alpha supplies the frame opacity; source
/// alpha still carries geometry coverage (including rounded corners).
fn background_blend(premultiplied: bool) -> wgpu::BlendState {
    let src_factor = if premultiplied { wgpu::BlendFactor::One } else { wgpu::BlendFactor::SrcAlpha };
    wgpu::BlendState {
        color: wgpu::BlendComponent { src_factor, dst_factor: wgpu::BlendFactor::OneMinusSrcAlpha, operation: wgpu::BlendOperation::Add },
        alpha: wgpu::BlendComponent {
            src_factor: wgpu::BlendFactor::Constant,
            dst_factor: wgpu::BlendFactor::OneMinusSrcAlpha,
            operation: wgpu::BlendOperation::Add,
        },
    }
}

/// A stencil test every pixel passes where it compares to the reference as
/// COMPARE says, keeping or replacing it on a pass as `pass_op` says,
/// through `write_mask`.
fn stencil_state(compare: wgpu::CompareFunction, pass_op: wgpu::StencilOperation, write_mask: u32) -> wgpu::DepthStencilState {
    let face = wgpu::StencilFaceState {
        compare,
        fail_op: wgpu::StencilOperation::Keep,
        depth_fail_op: wgpu::StencilOperation::Keep,
        pass_op,
    };
    wgpu::DepthStencilState {
        format: wgpu::TextureFormat::Stencil8,
        depth_write_enabled: Some(false),
        depth_compare: Some(wgpu::CompareFunction::Always),
        stencil: wgpu::StencilState { front: face, back: face, read_mask: 0xFF, write_mask },
        bias: wgpu::DepthBiasState::default(),
    }
}

/// Content pipelines draw only where the stencil equals the reference.
fn stencil_read_state() -> wgpu::DepthStencilState {
    stencil_state(wgpu::CompareFunction::Equal, wgpu::StencilOperation::Keep, 0x00)
}

/// The stencil writer replaces the reference wherever its shape covers.
fn stencil_write_state() -> wgpu::DepthStencilState {
    stencil_state(wgpu::CompareFunction::Always, wgpu::StencilOperation::Replace, 0xFF)
}

/// A glyph atlas page: its texture and filtering sampler, read by fragments.
fn glyph_bind_group_layout(device: &wgpu::Device) -> wgpu::BindGroupLayout {
    device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
        label: Some("Glyph Bind Group Layout"),
        entries: &[
            wgpu::BindGroupLayoutEntry {
                binding: 0,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Texture {
                    sample_type: wgpu::TextureSampleType::Float { filterable: true },
                    view_dimension: wgpu::TextureViewDimension::D2,
                    multisampled: false,
                },
                count: None,
            },
            wgpu::BindGroupLayoutEntry {
                binding: 1,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Sampler(wgpu::SamplerBindingType::Filtering),
                count: None,
            },
        ],
    })
}
