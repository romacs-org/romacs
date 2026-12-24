//! A child frame that repeats its last picture is drawn from what was
//! uploaded then: nothing walked, no text uploaded, its pixels a fresh
//! draw's. Whatever its instances depend on that changed walks it again.
use super::*;
use romacs_display_protocol::{RootSurfaceRect, call_count};
use romacs_display_protocol::frame_glyphs::{RuleStyle, StretchLook, TreeConnector, TreeNodeKind};
use romacs_renderer_wgpu::renderer::PreparedChildFrame;
use romacs_renderer_wgpu::{GlyphPicture, SnapshotSize, cost};

/// How a child is drawn over the root.
#[derive(Clone, Copy)]
struct Look {
    scale: f32,
    x: f32,
    width: f32,
    radius: f32,
    alpha: f32,
    cursor: bool,
}

const PLAIN: Look = Look { scale: 1.0, x: 6.0, width: 60.0, radius: 0.0, alpha: 1.0, cursor: false };

/// A child 60 by 40 of LINES, each ending in a rule and a tree connector, a filled box cursor on its first character
/// and a bar on another window's, with IDENTITY as its layout identity.
fn child(lines: &[&str], identity: u64) -> FrameGlyphBuffer {
    let mut frame = FrameGlyphBuffer::with_size(60.0, 40.0);
    (frame.char_width, frame.char_height, frame.layout_identity) = (8.0, 16.0, identity);
    frame.background = Color::rgb(0.1, 0.3, 0.2);
    frame.set_face_with_font(FaceId::new(0), Color::WHITE, Some(frame.background), "monospace", 400, false, 12.0, 0, None, 0, None, 0, None);
    let mut builder = romacs_display_protocol::FrameGlyphBuilder::new(&mut frame);
    builder.set_draw_context(DisplayWindowId::new(1), GlyphRowRole::Text, None);
    for (y, line) in [2.0, 20.0].into_iter().zip(lines) {
        for (x, char) in [4.0, 12.0, 20.0, 28.0].into_iter().zip(line.chars()) {
            builder.add_char(char, (x, y, builder.slot_row(y)), (8.0, 16.0, 12.0), FaceId::new(0), BoxVerticalEdges::Both);
        }
        let tree = TreeConnector { step_px: 8, rails: 1, node: TreeNodeKind::Ring, rail_color: Color::GREEN, node_color: Color::WHITE, ..TreeConnector::default() };
        let look = StretchLook { tree: Some(Box::new(tree)), rule: Some(RuleStyle::Hairline), ..StretchLook::default() };
        builder.add_stretch((36.0, y, builder.slot_row(y)), (20.0, 16.0), Color::BLACK, FaceId::new(0), look);
    }
    let cursor = |id, x, style, active| WindowCursor {
        window_id: DisplayWindowId::new(id), x, y: 2.0, width: 8.0, height: 16.0, style,
        color: Color::rgb(1.0, 0.6, 0.0), cursor_fg: Color::BLACK, active, char_cell: None,
    };
    frame.window_cursors = vec![cursor(1, 4.0, CursorStyle::FilledBox, true), cursor(2, 44.0, CursorStyle::Bar(2.0), false)];
    frame
}

/// FRAME drawn as LOOK over a plain root, through PICTURE when given; the
/// pixels, whether it was a replay, the glyphs walked and bytes uploaded.
fn draw(h: &mut Harness, picture: Option<&mut GlyphPicture>, frame: &FrameGlyphBuffer, look: Look) -> (Vec<u8>, [u64; 3]) {
    h.renderer.set_scale_factor(look.scale);
    let mut root = FrameGlyphBuffer::with_size(px::of(W) / look.scale, px::of(H) / look.scale);
    root.background = Color::rgb(0.4, 0.1, 0.1);
    h.renderer.render_frame_glyphs(&h.view, &root, &mut h.atlas, mapping_for_scale(&root, W, H, look.scale), false);
    h.atlas.set_current_frame_fonts(frame.font_bindings());
    let size = SnapshotSize::new(W, H).unwrap();
    let lease = h.renderer.acquire_snapshot(size).unwrap();
    let prepared = PreparedChildFrame::new(frame, look.alpha, size, Some(&lease)).unwrap();
    let clip = RootSurfaceRect::new(look.x, 4.0, look.width, 40.0).unwrap();
    let counts = || [cost::CHILD_REPLAYS, cost::GLYPHS_WALKED, cost::BYTES_UPLOADED].map(call_count::of);
    let before = counts();
    h.renderer.render_child_frame_prepared(&h.view, prepared, look.x, 4.0, clip, (&mut h.atlas, picture), look.cursor, look.radius, false, 0, 0.0, 0.0);
    let after = counts();
    drop(lease);
    (read_back(h), [0, 1, 2].map(|at| after[at] - before[at]))
}

/// Draw FRAME as LOOK through PICTURE: whether it replayed, its pixels
/// equal to a fresh draw's either way.
fn replays(h: &mut Harness, picture: &mut GlyphPicture, frame: &FrameGlyphBuffer, look: Look, label: &str) -> bool {
    let (fresh, _) = draw(h, None, frame, look);
    let (drawn, [replayed, walked, _]) = draw(h, Some(picture), frame, look);
    assert!(fresh == drawn, "{label}: a kept picture draws otherwise than a fresh one");
    assert_eq!(walked == 0, replayed == 1, "{label}: only a replay walks nothing");
    replayed == 1
}

#[test]
fn an_unchanged_child_is_drawn_again_with_no_walk_and_no_text_uploaded() {
    let Some(mut h) = try_harness() else {
        eprintln!("SKIP: no GPU adapter");
        return;
    };
    for scale in [1.0, 1.25, 1.5] {
        for (radius, alpha, cursor) in [(0.0, 1.0, false), (8.0, 1.0, true), (8.0, 0.5, true)] {
            let look = Look { scale, radius, alpha, cursor, ..PLAIN };
            let (label, frame) = (format!("scale {scale}, radius {radius}, alpha {alpha}"), child(&["Romg", "jqWy"], 7));
            let mut picture = GlyphPicture::default();
            let (bare, _) = draw(&mut h, None, &child(&[], 0), look);
            let (first, [_, walked, uploaded]) = draw(&mut h, Some(&mut picture), &frame, look);
            assert!(walked > 0 && bare != first, "{label}: the child's text shows");
            assert!(replays(&mut h, &mut picture, &frame, look, &label), "{label}: the same child replays");
            let (_, [_, _, replayed]) = draw(&mut h, Some(&mut picture), &frame, look);
            // What is left is its box and cursors, whatever its text.
            let (_, [_, _, boxed]) = draw(&mut h, None, &child(&[], 0), look);
            assert_eq!(replayed, boxed, "{label}: a replay uploads none of its text or marks");
            assert!(replayed < uploaded);
        }
    }
}

#[test]
fn a_child_is_walked_again_when_what_it_draws_changed() {
    let Some(mut h) = try_harness() else {
        eprintln!("SKIP: no GPU adapter");
        return;
    };
    let frame = child(&["Romg", "jqWy"], 7);
    let edited = |edit: &dyn Fn(&mut FrameGlyphBuffer)| { let mut frame = frame.clone(); edit(&mut frame); frame };
    let on = Look { cursor: true, ..PLAIN };
    let cases = [
        ("other text", child(&["Romg", "jqWx"], 8), PLAIN),
        ("no identity", child(&["Romg", "jqWx"], 0), PLAIN),
        ("another background", edited(&|f| f.background = Color::BLUE), PLAIN),
        ("a translucent background", edited(&|f| f.background_alpha = 0.5), PLAIN),
        ("a cursor shown", frame.clone(), on),
        ("a scale", frame.clone(), Look { scale: 1.5, ..PLAIN }),
        ("a place", frame.clone(), Look { x: 9.0, ..PLAIN }),
        ("a clip", frame.clone(), Look { width: 20.0, ..PLAIN }),
    ];
    for (label, changed, look) in &cases {
        let mut picture = GlyphPicture::default();
        replays(&mut h, &mut picture, &frame, PLAIN, label);
        assert!(replays(&mut h, &mut picture, &frame, PLAIN, label), "{label}: kept before the change");
        assert!(!replays(&mut h, &mut picture, changed, *look, label), "{label}: walked again");
    }
    // The filled box on another character; a bar moved is drawn apart.
    let mut picture = GlyphPicture::default();
    replays(&mut h, &mut picture, &frame, on, "a cursor");
    let moved = edited(&|f| f.window_cursors[0].x = 12.0);
    assert!(!replays(&mut h, &mut picture, &moved, on, "a box moved"));
    let bar = edited(&|f| (f.window_cursors[0].x, f.window_cursors[1].x) = (12.0, 40.0));
    assert!(replays(&mut h, &mut picture, &bar, on, "a bar moved"));
    // Neither its opacity nor its corners are in its instances.
    assert!(replays(&mut h, &mut picture, &bar, Look { alpha: 0.4, radius: 8.0, ..on }, "a fade"));
}

#[test]
fn a_child_replayed_and_walked_in_one_submission_draws_each_its_own() {
    let Some(mut h) = try_harness() else {
        eprintln!("SKIP: no GPU adapter");
        return;
    };
    let (one, two) = (child(&["Romg"], 7), child(&["jqWy", "abcd"], 8));
    let mut picture = GlyphPicture::default();
    draw(&mut h, Some(&mut picture), &one, PLAIN);
    let targets = [&one, &two, &one].map(|frame| (frame, make_tex(&h.renderer, "child")));
    h.renderer.begin_frame_submission();
    for (frame, (_, view)) in &targets {
        let clip = RootSurfaceRect::new(0.0, 0.0, 60.0, 40.0).unwrap();
        let prepared = PreparedChildFrame::new(frame, 1.0, SnapshotSize::new(W, H).unwrap(), None).unwrap();
        h.renderer.render_child_frame_prepared(view, prepared, 0.0, 0.0, clip, (&mut h.atlas, Some(&mut picture)), false, 0.0, false, 0, 0.0, 0.0);
    }
    h.renderer.finish_frame_submission();
    for (at, (frame, (texture, _))) in targets.iter().enumerate() {
        let drawn = read_tex(&h.renderer, texture);
        let (alone, view) = make_tex(&h.renderer, "alone");
        let clip = RootSurfaceRect::new(0.0, 0.0, 60.0, 40.0).unwrap();
        h.renderer.render_child_frame(&view, frame, 0.0, 0.0, clip, &mut h.atlas, W, H, false, 0.0, false, 0, 0.0, 0.0, 1.0).unwrap();
        assert!(drawn == read_tex(&h.renderer, &alone), "child {at} of the submission draws its own text");
    }
}
