// Glyphs blended over what they stand on, from grayscale and LCD masks.
//
// GNU blends text in encoded RGB and LCD masks cover each channel apart; the
// GPU blends in linear light with one alpha. Each quad so carries the colour
// it stands on, and gives the blend what makes that colour come out as GNU's.

// One glyph quad, drawn instanced: its bounds as (left, top, right,
// bottom), the atlas rect it samples at those corners, and its colors.
struct GlyphInstance {
    @location(0) bounds: vec4<f32>,
    @location(1) uv: vec4<f32>,
    @location(2) fg_color: vec4<f32>,
    @location(3) bg_color: vec4<f32>,
}

struct VertexOutput {
    @builtin(position) clip_position: vec4<f32>,
    @location(0) tex_coords: vec2<f32>,
    @location(1) fg_color: vec4<f32>,
    @location(2) bg_color: vec4<f32>,
}

@group(1) @binding(0)
var glyph_texture: texture_2d<f32>;
@group(1) @binding(1)
var glyph_sampler: sampler;

// Whether triangle-strip vertex VERTEX of a quad takes its far edges,
// right and bottom: it visits top-right, top-left, bottom-right, then
// bottom-left, so both triangles share the top-left to bottom-right
// diagonal six-vertex quads were cut along.
fn far_corner(vertex: u32) -> vec2<bool> {
    return vec2<bool>((vertex & 1u) == 0u, vertex >= 2u);
}

@vertex
fn vs_main(@builtin(vertex_index) vertex: u32, in: GlyphInstance) -> VertexOutput {
    var out: VertexOutput;
    let far = far_corner(vertex);
    out.clip_position = to_clip_space(select(in.bounds.xy, in.bounds.zw, far));
    out.tex_coords = select(in.uv.xy, in.uv.zw, far);
    out.fg_color = in.fg_color;
    out.bg_color = in.bg_color;
    return out;
}

// Text coverage is composited in encoded RGB, as GNU blends text. The surface
// attachment is sRGB, so its fragment input/output must remain linear RGB.
fn linear_to_srgb(rgb: vec3<f32>) -> vec3<f32> {
    return select(1.055 * pow(max(rgb, vec3(0.0)), vec3(1.0 / 2.4)) - 0.055,
                  12.92 * rgb, rgb <= vec3(0.0031308));
}

fn srgb_to_linear(rgb: vec3<f32>) -> vec3<f32> {
    return select(pow((rgb + 0.055) / 1.055, vec3(2.4)),
                  rgb / 12.92, rgb <= vec3(0.04045));
}

// The ink of COVERAGE as premultiplied light, to add to what is there times
// 1 - alpha. Alpha is the largest part of the way from the background to the
// foreground any channel goes, in linear light. What the blend then takes from
// the background each channel gets back, so over the background the quad
// carries the sum is the wanted colour in every channel, and over another
// (a box in motion) it is that colour moved by what still shows of it.
fn ink_over_background(in: VertexOutput, coverage: vec3<f32>) -> vec4<f32> {
    let bg = in.bg_color.rgb;
    let fg = in.fg_color.rgb;
    let wanted = srgb_to_linear(mix(linear_to_srgb(bg), linear_to_srgb(fg), coverage * in.fg_color.a));
    // A channel the two colours share goes no part of the way.
    let span = fg - bg;
    let differs = abs(span) > vec3(0.0001);
    let way = select(vec3(0.0), (wanted - bg) / select(vec3(1.0), span, differs), differs);
    // Up to a step a half float holds: a GPU hands its blend no more, and the
    // ink makes up for just the alpha that is used.
    let alpha = clamp(ceil(max(way.r, max(way.g, way.b)) * 2048.0) / 2048.0, 0.0, 1.0);
    // The pixels a clip's edge crosses are its rim's: ink stays out of them.
    let opacity = uniforms.content_alpha * step(1.0, clip_coverage(in.clip_position.xy));
    return vec4<f32>(wanted - (1.0 - alpha) * bg, alpha) * opacity;
}

@fragment
fn fs_subpixel(in: VertexOutput) -> @location(0) vec4<f32> {
    return ink_over_background(in, textureSample(glyph_texture, glyph_sampler, in.tex_coords).rgb);
}

// Over a see-through background no colour is there to correct for: plain
// grayscale source-over leaves the background's alpha, with fully covered text
// still opaque. A character's ink past its text area blends the same way, over
// a fringe or padding; an LCD mask's coverage there is its strongest
// channel's (a mask atlas samples as r, 0, 0).
@fragment
fn fs_transparent(in: VertexOutput) -> @location(0) vec4<f32> {
    let texel = textureSample(glyph_texture, glyph_sampler, in.tex_coords);
    let coverage = max(texel.r, max(texel.g, texel.b));
    return vec4<f32>(in.fg_color.rgb, coverage * in.fg_color.a * draw_opacity(in.clip_position.xy));
}

@fragment
fn fs_grayscale(in: VertexOutput) -> @location(0) vec4<f32> {
    return ink_over_background(in, vec3(textureSample(glyph_texture, glyph_sampler, in.tex_coords).r));
}
