// Vertex shader for solid color rectangles

struct VertexInput {
    @location(0) position: vec2<f32>,
    @location(1) color: vec4<f32>,
}

// One rectangle, drawn instanced: its bounds as (left, top, right, bottom).
struct RectInstance {
    @location(0) bounds: vec4<f32>,
    @location(1) color: vec4<f32>,
}

struct VertexOutput {
    @builtin(position) clip_position: vec4<f32>,
    @location(0) color: vec4<f32>,
}

struct Uniforms {
    screen_size: vec2<f32>,
    time: f32,
    content_alpha: f32,
}

@group(0) @binding(0)
var<uniform> uniforms: Uniforms;

@vertex
fn vs_main(in: VertexInput) -> VertexOutput {
    var out: VertexOutput;
    // Convert pixel coordinates to clip space (-1 to 1)
    let p = in.position;
    let x = (p.x / uniforms.screen_size.x) * 2.0 - 1.0;
    let y = 1.0 - (p.y / uniforms.screen_size.y) * 2.0;
    out.clip_position = vec4<f32>(x, y, 0.0, 1.0);
    out.color = in.color;
    return out;
}

// Whether triangle-strip vertex VERTEX of a quad takes its far edges,
// right and bottom: it visits top-right, top-left, bottom-right, then
// bottom-left.
fn far_corner(vertex: u32) -> vec2<bool> {
    return vec2<bool>((vertex & 1u) == 0u, vertex >= 2u);
}

@vertex
fn vs_instance(@builtin(vertex_index) vertex: u32, in: RectInstance) -> VertexOutput {
    var out: VertexOutput;
    let p = select(in.bounds.xy, in.bounds.zw, far_corner(vertex));
    let x = (p.x / uniforms.screen_size.x) * 2.0 - 1.0;
    let y = 1.0 - (p.y / uniforms.screen_size.y) * 2.0;
    out.clip_position = vec4<f32>(x, y, 0.0, 1.0);
    out.color = in.color;
    return out;
}

@fragment
fn fs_main(in: VertexOutput) -> @location(0) vec4<f32> {
    return vec4<f32>(in.color.rgb, in.color.a * uniforms.content_alpha);
}
