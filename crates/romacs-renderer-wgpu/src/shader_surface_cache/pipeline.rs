//! Compile and validate a shader surface's GPU pipeline.

use crate::shader_surface::{SurfaceContract, SurfaceUniformInit, compose_surface_wgsl};

pub(super) fn compile(
    device: &wgpu::Device,
    uniform_layout: &wgpu::BindGroupLayout,
    target_format: wgpu::TextureFormat,
    user_source: &str,
    uniforms: &[SurfaceUniformInit],
) -> Result<wgpu::RenderPipeline, String> {
    let names: Vec<(String, u8)> = uniforms.iter().map(|u| (u.name.clone(), u.components)).collect();
    let source = compose_surface_wgsl(user_source, &names, SurfaceContract::default());
    let label = "Shader Surface Pipeline";
    let error_scope = device.push_error_scope(wgpu::ErrorFilter::Validation);
    let module = device.create_shader_module(wgpu::ShaderModuleDescriptor {
        label: Some(label),
        source: wgpu::ShaderSource::Wgsl(source.into()),
    });
    let layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
        label: Some(label),
        bind_group_layouts: &[Some(uniform_layout)],
        immediate_size: 0,
    });
    let pipeline = device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
        label: Some(label),
        layout: Some(&layout),
        vertex: wgpu::VertexState {
            module: &module,
            entry_point: Some("romacs_vs_main"),
            compilation_options: wgpu::PipelineCompilationOptions::default(),
            buffers: &[],
        },
        fragment: Some(wgpu::FragmentState {
            module: &module,
            entry_point: Some("romacs_fs_main"),
            compilation_options: wgpu::PipelineCompilationOptions::default(),
            targets: &[Some(wgpu::ColorTargetState {
                format: target_format,
                blend: None,
                write_mask: wgpu::ColorWrites::ALL,
            })],
        }),
        primitive: wgpu::PrimitiveState::default(),
        depth_stencil: None,
        multisample: wgpu::MultisampleState::default(),
        multiview_mask: None,
        cache: None,
    });
    if let Some(error) = pollster::block_on(error_scope.pop()) {
        return Err(format!("{label}: pipeline rejected: {error}"));
    }
    Ok(pipeline)
}
