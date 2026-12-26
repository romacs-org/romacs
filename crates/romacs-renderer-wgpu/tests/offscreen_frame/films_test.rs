//! Films drawn over time: at every moment a kept picture shows what a frame
//! drawn from nothing shows, and a tick costs one picture's bytes for each
//! film and size, however many characters show it.
use super::*;
use super::row_cache_test::differing;
use std::sync::Arc;
use std::time::Duration;

use romacs_display_protocol::display_rows::{DisplayRow, Look, PlacedRow, RowFilm, RowGlyph, RowInk, RowKind};
use romacs_display_protocol::{Rect, RootSurfaceRect, call_count};
use romacs_font::subpixel::FontconfigSubpixelOrder;
use romacs_motion::{Cell, Change, Film, Frame, Grid, Point, Sketch, Stroke};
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
        -> (Vec<u8>, [u64; 4], Option<Change<Duration>>) {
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
        color: Color::rgb(1.0, 0.6, 0.0), cursor_fg: Color::BLACK, active: true,
        char_cell: Some(romacs_display_protocol::CharCell { x: 3.0 + width, width, byte: Some(1) }),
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
    assert_eq!(next.map(|change| change.next), grid().start(4).checked_sub(TICK * 2), "a pixel of the changing column shows");
    let (resting, next) = wait(&mut h, &last, clipped(15.0), false);
    assert_eq!(next, Some(Change { next: Duration::ZERO, slow: Duration::ZERO }));
    assert!(resting != moved);
}

/// A film of a child frame that its clip leaves nothing of asks for no
/// frame, at any scale; one with a column of pixels left does.
#[test]
fn a_film_clipped_away_in_a_child_frame_asks_for_no_frame() {
    let mut h = try_harness().expect("films need a GPU adapter");
    let blink = film(1, 2, |frame, _, _| if frame == 0 { 255 } else { 0 });
    for scale in [1.0, 1.05, 1.3, 1.5] {
        h.renderer.set_scale_factor(scale);
        h.atlas.set_scale_factor(scale);
        let root = frame(vec![], scale, 7);
        let mut child = frame(vec![row(2.0, 1, (7.0, 12.0), Some(&blink))], scale, 8);
        (child.width, child.height, child.background) = (40.0, 20.0, Color::BLACK);
        // The cell is from 23 to 30 of the root.
        let end = (30.0_f32 * scale + 0.5).floor() / scale;
        let wait = |h: &mut Harness, left: f32| {
            let (_, view) = make_tex(&h.renderer, "clipped");
            h.renderer.set_play_time(PlayTime { grid: grid(), at: TICK, moving: true });
            h.atlas.set_current_frame_fonts(root.font_bindings());
            h.renderer.begin_frame_submission();
            h.renderer.render_frame_rows(&view, &root, &mut h.atlas, &mut RowCache::default(), mapping_for_scale(&root, W, H, scale), false);
            let clip = RootSurfaceRect::new(left, 10.0, 3.0, 20.0).unwrap();
            let prepared = PreparedChildFrame::new(&child, scale, SnapshotSize::new(W, H).unwrap(), None).unwrap();
            h.renderer.render_child_frame_prepared(&view, prepared, 20.0, 10.0, clip, (&mut h.atlas, Some(&mut GlyphPicture::default())), false, 0.0, false, 0, 0.0, 0.0);
            h.renderer.finish_frame_submission();
            h.renderer.take_play_wait()
        };
        assert_eq!(wait(&mut h, end), None, "wholly clipped at {scale}");
        assert!(wait(&mut h, end - 1.0 / scale).is_some(), "a pixel shows at {scale}");
    }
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

/// What a film costs to draw is asked once for a size, whatever number of
/// characters show it in whatever number of frames.
#[test]
fn a_film_too_dear_to_draw_is_asked_once() {
    let mut h = try_harness().expect("films need a GPU adapter");
    let to_and_fro = (0..4000).map(|at| Point::new([f64::from(at % 2), 0.0, 2.0, 1.0]).unwrap()).collect();
    let sketch = Sketch { hold: Duration::from_millis(66), strokes: vec![Stroke::new(1.0, to_and_fro).unwrap()] };
    let dear = Arc::new(Film::sketched(2, vec![sketch], 0).unwrap());
    let readied = call_count::of(cost::FILMS_READIED);
    for identity in 1..4 {
        let rows = [2.0, 16.0].map(|y| row(y, 3, (7.0, 12.0), Some(&dear))).into();
        draw(&mut h, Some(&mut RowCache::default()), &frame(rows, 1.0, identity), 1.0, (TICK, true));
    }
    assert_eq!(call_count::of(cost::FILMS_READIED) - readied, 1);
}

/// Two rows full of ink, one under the other, scrolled about: at every
/// scale they are drawn as from nothing, and no line of the ground shows
/// between them or between their cells.
#[test]
fn films_of_rows_that_scrolled_stand_where_drawn_whole_at_any_scale() {
    let mut h = try_harness().expect("films need a GPU adapter");
    let (solid, wave) = (film(1, 1, |_, _, _| 255), wave());
    for scale in [1.05, 131.0 / 120.0, 1.2, 1.25, 1.3, 1.7] {
        // Sides that cover as many device pixels as they can: 11 at 131/120 and 10
        // at 1.3 from an x of 5, 20 at 1.05 from a y of 30.
        for (width, height) in [(11.0, 15.0), (10.0, 20.0)] {
            let mut kept = [RowCache::default(), RowCache::default()];
            for (nth, top) in [10.0, 30.0, 25.0, 45.0, 5.0, -10.0].into_iter().enumerate() {
                let identity = 100 + u64::try_from(nth).unwrap();
                for (film, kept) in [&solid, &wave].into_iter().zip(&mut kept) {
                    let mut rows = [top, top + height].map(|y| row(y, 5, (width, height), Some(film)));
                    for row in &mut rows { row.origin.0 = 5.0; }
                    let frame = frame(rows.to_vec(), scale, identity);
                    let time = (TICK * u32::try_from(nth).unwrap(), true);
                    let pixels = draw(&mut h, Some(kept), &frame, scale, time).0;
                    let off = differing(&pixels, &draw(&mut h, None, &frame, scale, time).0);
                    assert!(off.is_empty(), "at {scale}, {width} by {height}, scrolled to {top}: {off:?}");
                    if !Arc::ptr_eq(film, &solid) { continue; }
                    let edge = |at: f32| px::extent((at * scale + 0.5).floor().max(0.0));
                    let bare = (edge(top)..edge(top + 2.0 * height).min(H)).flat_map(|y| (edge(5.0)..edge(5.0 + 5.0 * width).min(W)).map(move |x| (x, y)))
                        .find(|&(x, y)| px(&pixels, x, y) != [255; 4]);
                    assert_eq!(bare, None, "at {scale}, {width} by {height}, scrolled to {top}");
                }
            }
        }
    }
}

/// A row some of whose glyphs changed is read glyph by glyph: what is left of
/// its films shows and moves as it did, whether a character beside them
/// changed its colour, or an overlay took the first cell or blanked it.
#[test]
fn a_row_changed_beside_its_films_still_plays_them() {
    let mut h = try_harness().expect("films need a GPU adapter");
    let wave = wave();
    let mut placed = row(2.0, 6, (7.0, 12.0), Some(&wave));
    let filmed = |glyphs, column| vec![RowFilm { glyphs, film: wave.clone(), column }];
    let content = Arc::make_mut(&mut placed.row);
    content.films = filmed(1..6, 0).into();
    content.glyphs[0].ch = u32::from(' ');
    let green = |frame: &mut FrameGlyphBuffer| frame.set_face_with_font(FaceId::new(1), Color::GREEN, Some(BG), "monospace", 400, false, 10.0, 0, None, 0, None, 0, None);
    let whole = {
        let mut whole = frame(vec![placed], 1.0, 0);
        green(&mut whole);
        whole
    };
    let left_of = |x: f32| move |glyph: &FrameGlyph| matches!(glyph, FrameGlyph::Char { x: at, .. } if *at < x);
    let mut recoloured = whole.clone();
    recoloured.rows.update_rows(|_| true, |at, glyph| if at == 0 && let FrameGlyph::Char { face_id, .. } = glyph { *face_id = FaceId::new(1); });
    let mut shorter = whole.clone();
    let taken = left_of(12.0);
    shorter.rows.retain_rows(|_| true, |glyph| !taken(glyph));
    let mut blanked = whole.clone();
    blanked.blank_glyphs(left_of(12.0));
    for at in [0, 2, 4] {
        let (expected, _, wait) = draw(&mut h, None, &whole, 1.0, (TICK * at, true));
        assert!(wait.is_some());
        for (changed, from) in [(&recoloured, 0), (&shorter, 17), (&blanked, 17)] {
            let (pixels, _, next) = draw(&mut h, Some(&mut RowCache::default()), changed, 1.0, (TICK * at, true));
            let off: Vec<_> = differing(&pixels, &expected).into_iter().filter(|&(x, _)| x >= from).collect();
            assert!(off.is_empty() && next == wait, "tick {at}, from {from}: {off:?}, {next:?} for {wait:?}");
            assert_eq!(pixels, draw(&mut h, None, changed, 1.0, (TICK * at, true)).0);
        }
        let gone = draw(&mut h, None, &blanked, 1.0, (TICK * at, true)).0;
        assert_eq!(px(&gone, 12, 8), px(&gone, 60, 40), "a blanked cell shows no film");
    }
}

/// A film of half ink over a box that ends in its row, the box scrolled with
/// it and the window's clip over the row: each cell is mixed with the colour
/// behind it, the cursor's with the cursor's, and nothing of the film is past
/// the clip, whether its row was kept or not.
#[test]
fn a_film_mixes_with_what_is_behind_it_and_keeps_to_its_window() {
    use romacs_display_protocol::frame_glyphs::TextBlock;
    let mut h = try_harness().expect("films need a GPU adapter");
    let half = film(1, 1, |_, _, _| 128);
    let clip = Rect::new(0.0, 6.0, 60.0, 30.0);
    let mut kept = RowCache::default();
    for (nth, top) in [16.0_f32, 2.0, 30.0, 16.0].into_iter().enumerate() {
        let placed = PlacedRow { clip: Some(clip), ink_clip: Some(clip), ..row(top, 4, (7.0, 12.0), Some(&half)) };
        let mut frame = frame(vec![placed], 1.0, 100 + u64::try_from(nth).unwrap());
        Arc::make_mut(&mut frame.blocks).push(TextBlock {
            window: DisplayWindowId::new(1), depth: 0, bounds: Rect::new(3.0, top - 20.0, 50.0, 26.0), clip, radius: 0.0,
            fill: Some(Color::rgb(0.0, 1.0, 0.0)), edge: None, rail: None, base: BG, within: None, selected: None,
        });
        cursor(&mut frame, 7.0);
        for at in &mut frame.window_cursors { at.y = top; }
        let (pixels, ..) = draw(&mut h, Some(&mut kept), &frame, 1.0, (TICK, true));
        assert!(pixels == draw(&mut h, None, &frame, 1.0, (TICK, true)).0, "row at {top}");
        for down in [3.0, 9.0] {
            let y = top + down;
            let [bare, first, last] = [50, 6, 26].map(|x| px(&pixels, x, px::extent(y)));
            assert_eq!(first, last);
            if !(6.0..36.0).contains(&y) { assert_eq!(first, bare, "row at {top}, {down} down is past the window"); continue; }
            // White over it: what it has whole stays so, and the rest grows.
            assert!((0..3).all(|c| if bare[c] == 255 { first[c] == 255 } else { first[c] > bare[c] && first[c] < 255 }), "row at {top}, {down} down: {first:?} on {bare:?}");
            let covered = px(&pixels, 14, px::extent(y));
            assert!(covered[0] < 255 && covered[0] > covered[1] && covered[2] == 0, "black on the cursor's orange: {covered:?}");
        }
    }
}

/// Rows alike in two windows, each over a box of its own window, are one kept
/// row: the film of each is mixed with the box behind it.
#[test]
fn alike_rows_of_two_windows_have_each_its_own_box_behind_their_films() {
    use romacs_display_protocol::frame_glyphs::TextBlock;
    let mut h = try_harness().expect("films need a GPU adapter");
    let half = film(1, 1, |_, _, _| 128);
    for lasts in [true, false] {
        let (mut frame, alike) = (frame(vec![], 1.0, 0), row(0.0, 3, (7.0, 12.0), Some(&half)));
        for (id, y) in [(1, 4.0), (2, 36.0)] {
            let (window, clip) = (DisplayWindowId::new(id), Rect::new(0.0, y - 4.0, 90.0, 32.0));
            frame.rows.place(PlacedRow { origin: (3.0, y), window, clip: Some(clip), ink_clip: Some(clip), ..alike.clone() });
            Arc::make_mut(&mut frame.blocks).push(TextBlock { window, depth: 0, bounds: Rect::new(3.0, y, 60.0, 16.0), clip, radius: 0.0, fill: Some(Color::GREEN),
                                          edge: None, rail: None, base: BG, within: None, selected: None });
        }
        if !lasts { frame.blank_glyphs(|glyph| matches!(glyph, FrameGlyph::Char { x, .. } if *x < 8.0)); }
        let (pixels, ..) = draw(&mut h, Some(&mut RowCache::default()), &frame, 1.0, (TICK, true));
        assert_eq!(px(&pixels, 13, 9), px(&pixels, 13, 41), "lasting ids: {lasts}");
        assert!(px(&pixels, 13, 9)[1] == 255, "on the box");
        assert!(pixels == draw(&mut h, None, &frame, 1.0, (TICK, true)).0, "lasting ids: {lasts}");
    }
}

/// A line one sample wide goes over a film, to the right and then down, in
/// cells as wide as the film's drawing or a pixel narrower: it shows in every
/// cell at every step, from edge to edge, with nearly the same ink.
#[test]
fn a_thin_line_shows_at_every_step_in_every_cell() {
    let mut h = try_harness().expect("films need a GPU adapter");
    for (wide, scale, (width, height)) in [(14_u32, 1.3, (10.0, 20.0)), (13, 1.3, (10.0, 20.0)), (8, 1.05, (7.0, 12.0)), (11, 1.0, (10.0, 20.0))] {
        for down in [false, true] {
            let steps: Vec<_> = (0..wide).map(|step| Frame {
                hold: Duration::from_millis(66), samples: (0..wide).map(|at| if at == step { 255 } else { 0 }).collect(),
            }).collect();
            let cell = if down { Cell { width: 1, height: wide } } else { Cell { width: wide, height: 1 } };
            let line = Arc::new(Film::new(1, cell, &steps, 0).unwrap());
            let rows: Vec<_> = (0..2_u8).map(|at| row(2.0 + f32::from(at) * height, 5, (width, height), Some(&line))).collect();
            let (frame, mut kept) = (frame(rows, scale, 7), RowCache::default());
            let edge = |at: f32| px::extent((at * scale + 0.5).floor());
            for step in 0..wide {
                let (pixels, _, wait) = draw(&mut h, Some(&mut kept), &frame, scale, (TICK * 2 * step, true));
                assert!(wait.is_some());
                for cell in 0..5_u8 {
                    let (left, right) = (edge(3.0 + f32::from(cell) * width), edge(3.0 + f32::from(cell + 1) * width));
                    let (top, bottom) = (edge(2.0), edge(2.0 + height));
                    let ink = |x, y| f32::from(px(&pixels, x, y)[0]) / 255.0;
                    let found: f32 = if down { (top..bottom).map(|y| ink(left, y)).sum() } else { (left..right).map(|x| ink(x, top)).sum() };
                    let whole = px::of(if down { bottom - top } else { right - left }) / px::of(wide);
                    assert!((0.8..1.2).contains(&(found / whole)), "{wide} at {scale}, step {step}, cell {cell}, down {down}: {found} of {whole}");
                }
            }
        }
    }
}

/// A letter that leans into the cell of a film before it keeps all its ink
/// there, over what the film draws, in grayscale too: its masks and the
/// film's are drawn as one there.
#[test]
fn a_film_leaves_the_ink_that_leans_into_its_cell() {
    let mut h = try_harness().expect("films need a GPU adapter");
    h.atlas.set_subpixel_order(FontconfigSubpixelOrder::None);
    let faint = film(1, 1, |_, _, _| 17);
    let mut leaning = 0;
    for (family, letter) in [("monospace", 'j'), ("monospace", 'p'), ("serif", 'j'), ("serif", 'y')] {
        let pixels = [Some(&faint), None].map(|film| {
            let mut placed = row(2.0, 2, (12.0, 26.0), film);
            let content = Arc::make_mut(&mut placed.row);
            if film.is_some() { content.films = vec![RowFilm { glyphs: 0..1, film: faint.clone(), column: 0 }].into(); }
            (content.glyphs[0].ch, content.glyphs[1].ch, content.glyphs[1].slot) = (u32::from(' '), u32::from(letter), 1);
            placed.palette = Arc::from([0, 0, 0, 1, 1, 1].map(FaceId::new));
            let mut frame = frame(vec![placed], 1.0, 0);
            frame.set_face_with_font(FaceId::new(1), Color::GREEN, Some(BG), family, 400, true, 20.0, 0, None, 0, None, 0, None);
            draw(&mut h, Some(&mut RowCache::default()), &frame, 1.0, (TICK, true)).0
        });
        for (x, y) in (2..28).flat_map(|y| (3..15).map(move |x| (x, y))) {
            let [with, without] = [0, 1].map(|at| px(&pixels[at], x, y)[1]);
            leaning += u32::from(without > 40);
            assert!(with.saturating_add(2) >= without, "{family} {letter} at {x}, {y}: {with} of {without}");
        }
    }
    assert!(!h.atlas.subpixel_enabled(), "the letters were drawn in grayscale");
    assert!(leaning > 0, "no letter leans into the cell before it");
}

/// Films of half ink over a box, a filled cursor on the first or the second,
/// at scales where a cell ends between device pixels and the film's column,
/// on whole ones, does not end where the cursor does: each pixel of a film is
/// mixed with the colour that is there, the cursor's ink on the cursor alone.
#[test]
fn a_film_takes_the_cursors_ink_where_the_cursor_is() {
    use romacs_display_protocol::frame_glyphs::TextBlock;
    let mut h = try_harness().expect("films need a GPU adapter");
    let [bare, half] = [0, 128].map(|ink| film(1, 1, move |_, _, _| ink));
    let (mut on, mut off) = (0, 0);
    for order in [FontconfigSubpixelOrder::None, FontconfigSubpixelOrder::Rgb, FontconfigSubpixelOrder::Bgr] {
        h.atlas.set_subpixel_order(order);
        for (scale, at) in [1.0_f32, 1.05, 1.25, 1.3, 1.5].into_iter().flat_map(|scale| [0.0, 9.0].map(|at| (scale, at))) {
            let [behind, inked] = [&bare, &half].map(|film| {
                let mut frame = frame(vec![row(3.0, 2, (9.0, 22.0), Some(film))], scale, 0);
                let clip = Rect::new(0.0, 0.0, 30.0, 30.0);
                Arc::make_mut(&mut frame.blocks).push(TextBlock {
                    window: DisplayWindowId::new(1), depth: 0, bounds: clip, clip, radius: 0.0,
                    fill: Some(Color::BLUE), edge: None, rail: None, base: BG, within: None, selected: None,
                });
                frame.window_cursors.push(WindowCursor {
                    window_id: DisplayWindowId::new(1), x: 3.0 + at, y: 3.0, width: 9.0, height: 22.0, style: CursorStyle::FilledBox,
                    color: Color::WHITE, cursor_fg: Color::BLACK, active: true,
                    char_cell: Some(romacs_display_protocol::CharCell { x: 3.0 + at, width: 9.0, byte: Some(u32::from(at > 0.0)) }),
                });
                let pixels = draw(&mut h, Some(&mut RowCache::default()), &frame, scale, (TICK, true)).0;
                assert!(pixels == draw(&mut h, None, &frame, scale, (TICK, true)).0, "at {scale}: kept rows or none");
                pixels
            });
            let edge = |at: f32| px::extent((at * scale + 0.5).floor());
            for (x, y) in (0..px::extent(28.0 * scale)).flat_map(|y| (0..px::extent(28.0 * scale)).map(move |x| (x, y))) {
                let (under, shown) = (px(&behind, x, y), px(&inked, x, y));
                let film = (edge(3.0)..edge(21.0)).contains(&x) && (edge(3.0)..edge(25.0)).contains(&y);
                let wanted = match under {
                    [255, 255, 255, _] if film => [127, 127, 127],
                    [_, _, 255, _] if film => [128, 128, 255],
                    [r, g, b, _] => [r, g, b],
                };
                (on, off) = (on + u32::from(film && under[0] == 255), off + u32::from(!film && under[0] == 255));
                assert!((0..3).all(|c| shown[c].abs_diff(wanted[c]) <= 1), "at {scale}, cursor at {at}, {x}, {y}: {shown:?} on {under:?}");
            }
        }
    }
    assert!(on > 0 && off > 0, "the cursor and the film end apart: {on}, {off}");
}

/// A film under a filled cursor shows in a child frame what it shows in the
/// root: the cursor is looked for where the frame is.
#[test]
fn a_cursor_on_a_film_of_a_child_frame_is_as_in_the_root() {
    let mut h = try_harness().expect("films need a GPU adapter");
    let half = film(1, 1, |_, _, _| 128);
    let mut child = frame(vec![row(2.0, 3, (7.0, 12.0), Some(&half))], 1.0, 8);
    (child.width, child.height) = (40.0, 20.0);
    cursor(&mut child, 7.0);
    let alone = draw(&mut h, None, &child, 1.0, (TICK, true)).0;
    let root = frame(vec![], 1.0, 7);
    let (texture, view) = make_tex(&h.renderer, "child");
    h.atlas.set_current_frame_fonts(root.font_bindings());
    h.renderer.begin_frame_submission();
    h.renderer.render_frame_rows(&view, &root, &mut h.atlas, &mut RowCache::default(), mapping_for(&root, W, H), false);
    let prepared = PreparedChildFrame::new(&child, 1.0, SnapshotSize::new(W, H).unwrap(), None).unwrap();
    let clip = RootSurfaceRect::new(40.0, 30.0, 40.0, 20.0).unwrap();
    h.renderer.render_child_frame_prepared(&view, prepared, 40.0, 30.0, clip, (&mut h.atlas, None), true, 0.0, false, 0, 0.0, 0.0);
    h.renderer.finish_frame_submission();
    let pixels = read_tex(&h.renderer, &texture);
    let other = (0..20).flat_map(|y| (0..40).map(move |x| (x, y))).find(|&(x, y)| px(&pixels, x + 40, y + 30) != px(&alone, x, y));
    assert_eq!(other, None);
}

/// A film as dark as ink goes on the row above a filled cursor, some of it
/// left of the window: its whole pixels may reach the first of the cursor's,
/// and there it is in the cursor's text colour, whether its row was kept from
/// before the cursor came or is drawn anew. They meet where the edge between
/// the rows is in the middle of a pixel.
#[test]
fn a_film_that_reaches_the_cursor_of_the_row_below_has_its_ink_there() {
    let mut h = try_harness().expect("films need a GPU adapter");
    let [bare, full] = [0, 255].map(|ink| film(1, 1, move |_, _, _| ink));
    for scale in [1.05_f32, 1.25, 1.3, 1.5] {
        let mut reached = 0;
        for (left, middle) in [-5.0_f32, 3.0].into_iter().flat_map(|left| [30.5_f32, 31.5, 40.5].map(|middle| (left, middle))) {
            let top = middle / scale - 21.0;
            let edge = |at: f32| px::extent((at * scale + 0.5).floor().max(0.0));
            let [behind, inked] = [&bare, &full].map(|film| {
                let mut above = row(top, 2, (9.0, 21.0), Some(film));
                above.origin.0 = left;
                let mut frame = frame(vec![above], scale, 0);
                let mut kept = RowCache::default();
                draw(&mut h, Some(&mut kept), &frame, scale, (TICK, true));
                // Another window has one too, elsewhere.
                for (window, x) in [(2, left + 40.0), (1, left)] {
                    frame.window_cursors.push(WindowCursor {
                        window_id: DisplayWindowId::new(window), x, y: top + 21.0, width: 9.0, height: 21.0, style: CursorStyle::FilledBox,
                        color: Color::WHITE, cursor_fg: Color::BLACK, active: true,
                        char_cell: Some(romacs_display_protocol::CharCell { x, width: 9.0, byte: Some(40) }),
                    });
                }
                let pixels = draw(&mut h, Some(&mut kept), &frame, scale, (TICK, true)).0;
                assert!(pixels == draw(&mut h, None, &frame, scale, (TICK, true)).0, "at {scale}, {left}, {top}: kept rows or none");
                pixels
            });
            for (x, y) in (edge(top)..edge(top + 21.0)).flat_map(|y| (edge(left)..edge(left + 18.0)).map(move |x| (x, y))) {
                let on = px(&behind, x, y)[0] == 255;
                reached += u32::from(on);
                assert_eq!(px(&inked, x, y)[0], if on { 0 } else { 255 }, "at {scale}, {left}, {top}: {x}, {y}");
            }
        }
        assert!(reached > 0, "at {scale} no film reaches the cursor");
    }
}
