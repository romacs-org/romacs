//! What the text animations of one frame leave under them, pass after pass.
use super::*;
use romacs_display_protocol::face::Face;

/// Marks that turn over an unchanged frame look for no anchor and clear
/// nothing again, however many: a pass reads none of its glyphs.
#[test]
fn covers_over_an_unchanged_frame_read_no_glyph_again() {
    let read = || romacs_display_protocol::call_count::of(romacs_display_protocol::display_rows::GLYPHS_READ);
    let mut animations = TextAnimations { dynamic: true, ..Default::default() };
    let beacon = |byte: u32| TextAnimation {
        cols: 1, row_byte: Some(byte), ..overlaid(1, TextAnimationKind::Beacon { epoch: 1, colour: [255; 3] })
    };
    animations.replace((0..7).map(|byte| (u64::from(byte), beacon(byte))).collect());
    let mut source = window_text(1);
    source.layout_identity = 7;
    let mut pass = || {
        let (mut frame, before) = (Arc::new(source.clone()), read());
        animations.paint(&mut frame);
        let read = read() - before;
        assert_eq!((frame.motion_overlays.len(), chars(&frame).trim()), (7, ""));
        (frame.layout_identity, read)
    };
    let (identity, first) = pass();
    assert!(first > 0);
    assert_eq!(pass(), (identity, 0));
}

/// Cells painted between two covers are laid over what the first left and
/// go under the second, as when each is painted in a pass of its own.
#[test]
fn covers_and_cells_are_painted_in_key_order() {
    let beacon = |byte: u32| overlaid(1, TextAnimationKind::Beacon { epoch: byte.into(), colour: [255; 3] });
    let at = |byte: u32| TextAnimation { row_byte: Some(byte), ..beacon(byte) };
    let all = [(1, at(0)), (2, TextAnimation { cols: 7, rows: 1, ..logo(true, 0) }), (3, at(4))];
    let start = observe_platform_now();
    let paint = |shown: &[(u64, TextAnimation)], frame: &mut Arc<FrameGlyphBuffer>| {
        let mut animations = TextAnimations { dynamic: true, ..Default::default() };
        animations.replace(shown.to_vec());
        for tick in 0..100 { animations.advance(sample(start.plus(MS * 40 * tick))); }
        animations.paint(frame);
    };
    let mut source = window_text(1);
    source.faces.insert(FaceId::new(0), Face::new(FaceId::new(0)));
    source.layout_identity = 7;
    let [mut together, mut apart] = [(); 2].map(|()| Arc::new(source.clone()));
    paint(&all, &mut together);
    for one in all.chunks(1) { paint(one, &mut apart); }
    assert_eq!(together.glyph_list(), apart.glyph_list());
    assert_eq!(together.motion_overlays, apart.motion_overlays);
    assert_eq!((together.motion_overlays.len(), together.layout_identity), (2, 0));
}
