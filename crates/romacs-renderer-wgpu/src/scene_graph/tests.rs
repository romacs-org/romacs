use super::draw::{Color, DrawList, Fill, FillRule, Item, PathPaint, RectPaint};
use super::*;
use kurbo::{Affine, Rect, Shape, Size};

const LEFT: Rect = Rect::new(0.0, 0.0, 4.0, 8.0);
const RIGHT: Rect = Rect::new(4.0, 0.0, 8.0, 8.0);
const CORNERS: [usize; 2] = [0, 7];

/// A target drawing a rectangle of one colour and a path of another.
fn target(id: u32, rect: (Rect, Color), path: (Rect, Color)) -> Target {
    let item = |node, paint| Item { node, transform: Affine::IDENTITY, opacity: 1.0, clip: None, paint };
    let fill = Some(Fill { color: path.1, rule: FillRule::NonZero });
    let rect = RectPaint { rect: rect.0, radius: 0.0, fill: Some(rect.1), stroke: None, shadow: None, glow: None };
    let path = PathPaint { path: path.0.to_path(0.1).into(), revision: 0, fill, stroke: None };
    Target {
        id: TargetId(id),
        size: Size::new(8.0, 8.0),
        clear: Color::TRANSPARENT,
        items: vec![item(10 * id, Paint::Rect(rect)), item(10 * id + 1, Paint::Path(path))],
    }
}

/// Every target of a render draws its own geometry from the buffers the
/// pass shares among them, and the renders after the first make none.
#[test]
fn targets_share_buffers_that_later_renders_reuse() {
    let Ok(renderer) = crate::gpu_policy::test_gpu::renderer(8, 8) else {
        eprintln!("SKIP: no GPU adapter");
        return;
    };
    let (device, queue) = (renderer.device(), renderer.queue());
    let [red, green, blue] = [Color::rgb8(255, 0, 0), Color::rgb8(0, 255, 0), Color::rgb8(0, 0, 255)];
    let list = DrawList { targets: vec![target(1, (LEFT, red), (RIGHT, green)), target(0, (RIGHT, blue), (LEFT, red))] };
    let atlas = crate::WgpuGlyphAtlas::new(device);
    let mut pass = ScenePass::new(device, queue, atlas.bind_group_layout());
    let mut created = Vec::new();
    for _ in 0..5 {
        let mut encoder = device.create_command_encoder(&wgpu::CommandEncoderDescriptor::default());
        pass.render(device, queue, &mut encoder, &list, 1.0, &()).expect("drawn");
        queue.submit([encoder.finish()]);
        pass.submitted();
        created.push(pass.arenas.buffers_created());
    }
    assert_eq!(created, [3; 5], "a buffer each for rectangles, path vertices and their indices");
    let ends = |id| {
        let texture = pass.texture(TargetId(id)).expect("a target");
        let bytes = crate::gpu_policy::test_gpu::read_texture(device, queue, texture, std::time::Duration::from_secs(10));
        CORNERS.map(|x| [bytes[4 * x], bytes[4 * x + 1], bytes[4 * x + 2]])
    };
    assert_eq!(ends(1), [[255, 0, 0], [0, 255, 0]]);
    assert_eq!(ends(0), [[255, 0, 0], [0, 0, 255]]);
}
