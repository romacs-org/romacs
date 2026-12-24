// Boxes behind text (`TextBlock`), an instance each: its fill, its one
// device pixel edge and its rail, each drawn apart, as boxes that nest as
// deep draw all their fills, then their edges, then their rails.

struct BoxInstance {
    // Each rect as (left, top, right, bottom), in logical pixels.
    @location(0) bounds: vec4<f32>,
    // The text area that cuts it, with no round corner there.
    @location(1) clip: vec4<f32>,
    // The inside of the round box its fill is kept to.
    @location(2) within: vec4<f32>,
    // Its corners' radius, and WITHIN's: negative when it lies in none.
    @location(3) radii: vec2<f32>,
    // sRGB, straight alpha.
    @location(4) fill: vec4<f32>,
    @location(5) edge: vec4<f32>,
    @location(6) rail: vec4<f32>,
}

struct VertexOutput {
    @builtin(position) clip_position: vec4<f32>,
    @location(0) at: vec2<f32>,
    @location(1) @interpolate(flat) bounds: vec4<f32>,
    @location(2) @interpolate(flat) within: vec4<f32>,
    @location(3) @interpolate(flat) radii: vec2<f32>,
    @location(4) @interpolate(flat) fill: vec4<f32>,
    @location(5) @interpolate(flat) edge: vec4<f32>,
    @location(6) @interpolate(flat) rail: vec4<f32>,
}

// How wide a rail is, in logical pixels: `blocks.rs`'s RAIL.
const RAIL: f32 = 3.0;

fn linear(color: vec4<f32>) -> vec4<f32> {
    let rgb = select(pow((color.rgb + 0.055) / 1.055, vec3(2.4)), color.rgb / 12.92, color.rgb <= vec3(0.04045));
    return vec4<f32>(rgb, color.a);
}

@vertex
fn vs_main(@builtin(vertex_index) vertex: u32, in: BoxInstance) -> VertexOutput {
    let near = max(in.bounds.xy, in.clip.xy);
    let far = max(min(in.bounds.zw, in.clip.zw), near);
    var out: VertexOutput;
    out.at = select(near, far, vec2<bool>((vertex & 1u) == 0u, vertex >= 2u));
    out.clip_position = to_clip_space(out.at);
    out.bounds = in.bounds;
    out.within = in.within;
    out.radii = in.radii;
    out.fill = linear(in.fill);
    out.edge = linear(in.edge);
    out.rail = linear(in.rail);
    return out;
}

// How much of the device pixel at AT, UNIT logical pixels wide, RECT with
// corners of RADIUS covers.
fn covered(at: vec2<f32>, rect: vec4<f32>, radius: f32, unit: f32) -> f32 {
    return edge_coverage(sd_rounded_box(at - (rect.xy + rect.zw) * 0.5, (rect.zw - rect.xy) * 0.5, radius) / unit);
}

// A device pixel in logical ones, there.
fn pixel(at: vec2<f32>) -> f32 {
    let size = fwidth(at);
    return max(max(size.x, size.y), 1e-6);
}

fn premultiplied(color: vec4<f32>, coverage: f32, in: VertexOutput) -> vec4<f32> {
    let alpha = color.a * coverage * draw_opacity(in.clip_position.xy);
    return vec4<f32>(color.rgb * alpha, alpha);
}

@fragment
fn fs_fill(in: VertexOutput) -> @location(0) vec4<f32> {
    let unit = pixel(in.at);
    if in.radii.y >= 0.0 {
        return premultiplied(in.fill, covered(in.at, in.within, in.radii.y, unit), in);
    }
    return premultiplied(in.fill, covered(in.at, in.bounds, in.radii.x, unit), in);
}

@fragment
fn fs_edge(in: VertexOutput) -> @location(0) vec4<f32> {
    let unit = pixel(in.at);
    let inside = vec4<f32>(in.bounds.xy + unit, in.bounds.zw - unit);
    let hole = covered(in.at, inside, max(in.radii.x - unit, 0.0), unit);
    return premultiplied(in.edge, covered(in.at, in.bounds, in.radii.x, unit) - hole, in);
}

@fragment
fn fs_rail(in: VertexOutput) -> @location(0) vec4<f32> {
    let unit = pixel(in.at);
    // A pixel whose middle lies on its side is not its, however that rounds.
    let shown = in.at.x < in.bounds.x + RAIL - 0.01 * unit;
    return premultiplied(in.rail, select(0.0, covered(in.at, in.bounds, in.radii.x, unit), shown), in);
}
