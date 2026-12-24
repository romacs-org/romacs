//! Films drawn over time: at every moment a kept picture shows what a frame
//! drawn from nothing shows, and a tick costs one picture's bytes for each
//! film and size, however many characters show it.
use super::*;
use super::row_cache_test::differing;
use std::sync::Arc;
use std::time::Duration;

use romacs_display_protocol::display_rows::{DisplayRow, Look, PlacedRow, RowFilm, RowGlyph, RowInk, RowKind};
use romacs_display_protocol::{Rect, RootSurfaceRect, call_count};
use romacs_motion::{Cell, Film, Frame, Grid};
use romacs_renderer_wgpu::renderer::{PlayTime, PreparedChildFrame};
use romacs_renderer_wgpu::{GlyphPicture, RowCache, SnapshotSize, cost};

const TICK: Duration = Duration::from_millis(34);
const FG: Color = Color::WHITE;
const BG: Color = Color::rgb(0.0, 0.0, 0.5);

/// A film of COLUMNS columns, 4 by 8 samples each, its frame N at sample AT
/// of column C inked as INK says, each held two ticks.
fn film(columns: u32, frames: usize, ink: impl Fn(usize, u32, u32) -> u8) -> Arc<Film> {
    let cell = Cell { width: 4, height: 8 };
    let drawn: Vec<_> = (0..frames).map(|frame| {
        let samples = (0..8).flat_map(|y| (0..columns * 4).map(move |x| (x, y))).map(|(x, y)| ink(frame, x / 4, y * 4 + x % 4)).collect();
        Frame { hold: Duration::from_millis(66), samples }
    }).collect();
    Arc::new(Film::new(columns, cell, &drawn, 0).unwrap())
}

/// Ink that goes from column to column, another shade in each frame.
fn wave() -> Arc<Film> {
    film(3, 3, |frame, column, at| if usize::try_from(column).unwrap() == frame { 255 } else { u8::try_from(at * 3).unwrap() })
}

fn blink() -> Arc<Film> { film(1, 2, |frame, _, at| if (at / 8) % 2 == u32::try_from(frame).unwrap() { 200 } else { 0 }) }

/// A row at Y of COUNT cells WIDTH by HEIGHT, all showing FILM, if any.
fn row(y: f32, count: u32, (width, height): (f32, f32), film: Option<&Arc<Film>>) -> PlacedRow {
    let glyphs = (0..count).map(|at| RowGlyph {
        x: px::of(at) * width, y: 0.0, dy: 0.0, width, height, ascent: height * 0.75, ch: 'x' as u32, byte: at, slot: 0,
        kind: RowKind::Char, look: Look::new(BoxVerticalEdges::Both, RowInk::Face),
    }).collect();
    let films = film.map(|film| RowFilm { glyphs: 0..count, film: film.clone(), column: 0 });
    PlacedRow {
        origin: (3.0, y), window: DisplayWindowId::new(1), role: GlyphRowRole::Text, clip: None, ink_clip: None, cell: (width, height),
        palette: Arc::from([FaceId::new(0); 3]), row: Arc::new(DisplayRow::new(glyphs, vec![]).showing(films.into_iter().collect()).lasting()),
    }
}

/// A frame of ROWS for a target at SCALE.
fn frame(rows: Vec<PlacedRow>, scale: f32, identity: u64) -> FrameGlyphBuffer {
    let mut frame = FrameGlyphBuffer::with_size(px::of(W) / scale, px::of(H) / scale);
    (frame.char_width, frame.char_height, frame.layout_identity, frame.background) = (7.0, 12.0, identity, BG);
    frame.set_face_with_font(FaceId::new(0), FG, Some(BG), "monospace", 400, false, 10.0, 0, None, 0, None, 0, None);
    for row in rows { frame.rows.place(row); }
    frame
}

fn grid() -> Grid { Grid::new(60.try_into().unwrap(), 33.try_into().unwrap()) }

/// FRAME drawn AT then, moving or still, through ROWS, or whole from an
/// empty atlas. The pixels; pictures written, bytes uploaded, glyphs walked
/// and replays; and how long until its films change.
fn draw(h: &mut Harness, rows: Option<&mut RowCache>, frame: &FrameGlyphBuffer, scale: f32, (at, moving): (Duration, bool))
        -> (Vec<u8>, [u64; 4], Option<Duration>) {
    let counts = || [cost::FILM_WRITES, cost::BYTES_UPLOADED, cost::GLYPHS_WALKED, cost::ROOT_REPLAYS].map(call_count::of);
    let (mapping, (texture, view)) = (mapping_for_scale(frame, W, H, scale), make_tex(&h.renderer, "films"));
    h.renderer.set_play_time(PlayTime { grid: grid(), at, moving });
    h.renderer.set_scale_factor(scale);
    h.atlas.set_scale_factor(scale);
    h.atlas.set_current_frame_fonts(frame.font_bindings());
    let before = counts();
    if let Some(rows) = rows {
        h.renderer.render_frame_rows(&view, frame, &mut h.atlas, rows, mapping, true);
    } else {
        let mut atlas = WgpuGlyphAtlas::new_with_scale(h.renderer.device(), scale);
        atlas.set_current_frame_fonts(frame.font_bindings());
        h.renderer.render_frame_glyphs(&view, frame, &mut atlas, mapping, true);
    }
    let after = counts();
    (read_tex(&h.renderer, &texture), std::array::from_fn(|at| after[at] - before[at]), h.renderer.take_play_wait())
}

fn cursor(frame: &mut FrameGlyphBuffer, width: f32) {
    frame.window_cursors.push(WindowCursor {
        window_id: DisplayWindowId::new(1), x: 3.0 + width, y: 2.0, width, height: 12.0, style: CursorStyle::FilledBox,
        color: Color::rgb(1.0, 0.6, 0.0), cursor_fg: Color::BLACK, active: true, char_cell: None,
    });
}

/// Two films, one at two sizes, a cursor on one, at whole and fractional
/// widths, opaque or not: every tick for two loops equals a frame drawn from
/// nothing, and asks the glyphs nothing.
#[test]
fn each_tick_shows_what_a_fresh_frame_shows() {
    let mut h = try_harness().expect("films need a GPU adapter");
    let (wave, blink) = (wave(), blink());
    for (scale, width, alpha) in [(1.0, 7.0, 1.0), (1.25, 7.0, 1.0), (1.25, 9.0, 0.6), (1.5, 7.0, 1.0)] {
        let rows = vec![row(2.0, 5, (width, 12.0), Some(&wave)), row(14.0, 4, (width, 12.0), None),
                        row(26.0, 6, (5.0, 9.0), Some(&wave)), row(35.0, 2, (width, 12.0), Some(&blink))];
        let mut frame = frame(rows, scale, 7);
        frame.background_alpha = alpha;
        cursor(&mut frame, width);
        h.atlas.clear();
        let (mut kept, mut shown) = (RowCache::default(), Vec::new());
        for tick in 0..14 {
            let time = (TICK * tick, true);
            let (pixels, [writes, _, walked, replayed], _) = draw(&mut h, Some(&mut kept), &frame, scale, time);
            let (fresh, ..) = draw(&mut h, None, &frame, scale, time);
            let off = differing(&pixels, &fresh);
            assert!(off.is_empty(), "tick {tick} at {scale}, {width} wide: {off:?}");
            if tick > 0 { assert_eq!((walked, replayed), (0, 1), "tick {tick}: drawn from the kept picture"); }
            assert_eq!(writes, if tick % 2 == 0 { 3 } else { 0 }, "tick {tick}: a picture for each film and size, when it changes");
            shown.push(pixels);
        }
        assert!(shown[0] != shown[2] && shown[2] != shown[4], "the films move");
        assert!(shown[0] == shown[12], "and go round");
    }
}

/// A film drawn at one scale, then at another, then at the first again: its
/// old place in the atlas went with the pages.
#[test]
fn a_film_is_drawn_anew_when_a_scale_comes_back() {
    let mut h = try_harness().expect("films need a GPU adapter");
    let (wave, blink) = (wave(), blink());
    let mut kept = RowCache::default();
    for (at, scale) in [1.0, 1.5, 1.0].into_iter().enumerate() {
        // Another film first, for the pages to fill in another order.
        let mut rows = vec![row(14.0, 5, (7.0, 12.0), Some(&wave))];
        if at == 2 { rows.insert(0, row(2.0, 5, (7.0, 12.0), Some(&blink))); }
        let frame = frame(rows, scale, 7 + u64::try_from(at).unwrap());
        let (pixels, ..) = draw(&mut h, Some(&mut kept), &frame, scale, (TICK, true));
        assert!(pixels == draw(&mut h, None, &frame, scale, (TICK, true)).0, "showing {at}, at {scale}");
    }
}

/// Of three columns the middle is inked: its cells are full to their edges
/// and the others bare, where a cell is 8.75 or 11.25 pixels wide and
/// whichever column the row starts with.
#[test]
fn no_column_shows_in_another_cell() {
    let mut h = try_harness().expect("films need a GPU adapter");
    let bar = film(3, 1, |_, column, _| if column == 1 { 255 } else { 0 });
    for (width, starts) in [(7.0, 0), (9.0, 0), (9.0, 2)] {
        let mut placed = row(2.0, 6, (width, 12.0), Some(&bar));
        Arc::make_mut(&mut placed.row).films[0].column = starts;
        let (pixels, ..) = draw(&mut h, None, &frame(vec![placed], 1.25, 7), 1.25, (TICK, true));
        let edge = |at: u32| ((3.0 + width * px::of(at)) * 1.25 + 0.5).floor();
        for x in 0..W {
            let cell = (0..6).find(|&at| px::of(x) >= edge(at) && px::of(x) < edge(at + 1));
            let expected = if cell.is_some_and(|at| (at + starts) % 3 == 1) { [255; 4] } else { px(&pixels, 0, 0) };
            assert_eq!(px(&pixels, x, 10), expected, "pixel {x}, cell {cell:?} of {width}, from column {starts}");
        }
    }
}

/// One, 40 or 400 showings of a film: one write of the same bytes, nothing
/// else uploaded, nothing walked.
#[test]
fn a_tick_costs_the_same_however_many_show_the_film() {
    let mut h = try_harness().expect("films need a GPU adapter");
    let wave = wave();
    for (rows, columns) in [(1, 3), (4, 30), (20, 60)] {
        let placed = (0..rows).map(|at| row(px::signed(at) * 3.0, columns, (1.5, 3.0), Some(&wave))).collect();
        let (frame, mut kept) = (frame(placed, 1.0, 7), RowCache::default());
        draw(&mut h, Some(&mut kept), &frame, 1.0, (Duration::ZERO, true));
        let (_, still, _) = draw(&mut h, Some(&mut kept), &frame, 1.0, (TICK, true));
        assert_eq!(still, [0, 0, 0, 1], "no change, nothing written");
        let (_, tick, _) = draw(&mut h, Some(&mut kept), &frame, 1.0, (TICK * 2, true));
        assert_eq!(tick, [1, 3 * 2 * 3, 0, 1], "{} showings", rows * i64::from(columns) / 3);
    }
}

/// What asks for no wake: a film clipped to columns that never change, one
/// clipped away and a still. Where films may not move the still shows, and
/// they would go on at once.
#[test]
fn only_a_change_in_sight_asks_for_a_frame() {
    let mut h = try_harness().expect("films need a GPU adapter");
    let last = film(3, 2, |frame, column, _| if column == 2 && frame == 1 { 255 } else { 9 });
    let still = film(1, 1, |_, _, _| 99);
    let clipped = |width: f32| Some(Rect::new(0.0, 0.0, 3.0 + width, 60.0));
    let wait = |h: &mut Harness, film: &Arc<Film>, clip, moving| {
        let placed = PlacedRow { clip, ink_clip: clip, ..row(2.0, 3, (7.0, 12.0), Some(film)) };
        let frame = frame(vec![placed], 1.0, 7);
        let (pixels, _, wait) = draw(h, Some(&mut RowCache::default()), &frame, 1.0, (TICK * 2, moving));
        (pixels, wait)
    };
    assert_eq!(wait(&mut h, &last, clipped(14.0), true).1, None, "the changing column is clipped away");
    assert_eq!(wait(&mut h, &last, clipped(-3.0), true).1, None, "all of it is");
    assert_eq!(wait(&mut h, &still, None, true).1, None, "nothing changes");
    assert_eq!(wait(&mut h, &still, None, false).1, None);
    let (moved, next) = wait(&mut h, &last, clipped(15.0), true);
    assert_eq!(next, grid().start(4).checked_sub(TICK * 2), "a pixel of the changing column shows");
    let (resting, next) = wait(&mut h, &last, clipped(15.0), false);
    assert_eq!(next, Some(Duration::ZERO));
    assert!(resting != moved);
}

/// A child frame shows its root's film and one of its own: a tick writes
/// each once, and both frames draw from what they kept.
#[test]
fn a_child_frame_ticks_with_its_root() {
    let mut h = try_harness().expect("films need a GPU adapter");
    let (wave, blink) = (wave(), blink());
    let root = frame(vec![row(2.0, 5, (7.0, 12.0), Some(&wave))], 1.0, 7);
    let mut child = frame(vec![row(2.0, 3, (7.0, 12.0), Some(&wave)), row(14.0, 3, (7.0, 6.0), Some(&blink))], 1.0, 8);
    (child.width, child.height, child.background) = (40.0, 20.0, Color::BLACK);
    let (mut kept, mut picture) = (RowCache::default(), GlyphPicture::default());
    let both = |h: &mut Harness, kept: Option<(&mut RowCache, &mut GlyphPicture)>, at: u32| {
        let (texture, view) = make_tex(&h.renderer, "both");
        h.renderer.set_play_time(PlayTime { grid: grid(), at: TICK * at, moving: true });
        h.atlas.set_current_frame_fonts(root.font_bindings());
        let counts = || [cost::FILM_WRITES, cost::GLYPHS_WALKED, cost::CHILD_REPLAYS].map(call_count::of);
        let before = counts();
        h.renderer.begin_frame_submission();
        let mapping = mapping_for(&root, W, H);
        let (mut fresh, mut none) = (RowCache::default(), GlyphPicture::default());
        let (rows, picture) = kept.unwrap_or((&mut fresh, &mut none));
        h.renderer.render_frame_rows(&view, &root, &mut h.atlas, rows, mapping, false);
        let size = SnapshotSize::new(W, H).unwrap();
        let clip = RootSurfaceRect::new(40.0, 30.0, 40.0, 20.0).unwrap();
        let prepared = PreparedChildFrame::new(&child, 1.0, size, None).unwrap();
        h.renderer.render_child_frame_prepared(&view, prepared, 40.0, 30.0, clip, (&mut h.atlas, Some(picture)), false, 0.0, false, 0, 0.0, 0.0);
        h.renderer.finish_frame_submission();
        let after = counts();
        (read_tex(&h.renderer, &texture), [0, 1, 2].map(|at| after[at] - before[at]))
    };
    both(&mut h, Some((&mut kept, &mut picture)), 0);
    for tick in 1..8 {
        let (pixels, cost) = both(&mut h, Some((&mut kept, &mut picture)), tick);
        assert_eq!(cost, [if tick % 2 == 0 { 2 } else { 0 }, 0, 1], "tick {tick}");
        h.atlas.clear();
        let (fresh, _) = both(&mut h, None, tick);
        assert!(pixels == fresh, "tick {tick}");
        // Both are drawn anew after the clear, to be kept for the next.
        both(&mut h, Some((&mut kept, &mut picture)), tick);
    }
}

/// The same characters given another film, in rows of ids that last and in
/// rows of none, show it at once; a film too large to draw leaves the text.
#[test]
fn another_film_shows_at_once_and_a_huge_one_shows_its_text() {
    let mut h = try_harness().expect("films need a GPU adapter");
    let (wave, blink) = (wave(), blink());
    let shows = |h: &mut Harness, kept: &mut RowCache, film: Option<&Arc<Film>>, lasts: bool, identity| {
        let mut placed = row(2.0, 3, (7.0, 12.0), film);
        if !lasts { Arc::make_mut(&mut placed.row).id = romacs_display_protocol::display_rows::RowId::NONE; }
        draw(h, Some(kept), &frame(vec![placed], 1.0, identity), 1.0, (TICK, true)).0
    };
    for lasts in [true, false] {
        let mut kept = RowCache::default();
        let pixels = [Some(&wave), Some(&blink), None].map(|film| {
            let identity = film.map_or(1, |film| film.id());
            let kept = shows(&mut h, &mut kept, film, lasts, identity);
            assert!(kept == shows(&mut h, &mut RowCache::default(), film, lasts, identity), "lasting ids: {lasts}");
            kept
        });
        assert!(pixels[0] != pixels[1] && pixels[1] != pixels[2] && pixels[0] != pixels[2]);
    }
    let wide = film(16, 1, |_, _, _| 255);
    let huge = |film| frame(vec![row(2.0, 1, (140.0, 12.0), film)], 1.0, 9);
    let mut text = RowCache::default();
    assert!(draw(&mut h, Some(&mut text), &huge(Some(&wide)), 1.0, (TICK, true)).0 == draw(&mut h, None, &huge(None), 1.0, (TICK, true)).0);
}
