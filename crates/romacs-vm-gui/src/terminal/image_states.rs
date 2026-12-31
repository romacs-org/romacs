//! Images against the state of the terminal: the cursor and its modes, the
//! limits, deletion, resizes and what interrupts an upload.

use super::seen::{Seen, cursor_of, paint, picture, plain, terminal};
use super::*;
use crate::terminal::kitty::{MAX_CELLS, MAX_IMAGES, MAX_TERMINAL_IMAGE_BYTES};

pub(super) fn sent(keys: &str, bytes: &[u8]) -> String {
    use base64::{Engine, engine::general_purpose::STANDARD};
    format!("\x1b_G{keys};{}\x1b\\", STANDARD.encode(bytes))
}

/// An image of one colour shown in COLUMNS by ROWS cells, with more KEYS.
pub(super) fn block(columns: usize, rows: usize, value: u8, keys: &str) -> String {
    sent(&format!("q=2,a=T,f=32,s=2,v=2,c={columns},r={rows}{keys}"), &plain(2, 2, value))
}

/// A blank image of so many pixels, small to send.
pub(super) fn blank(keys: &str, width: usize, height: usize) -> String {
    use base64::{Engine, engine::general_purpose::STANDARD};
    use std::io::Write;
    let mut encoder = flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::fast());
    encoder.write_all(&vec![0; width * height * 4]).unwrap();
    let data = STANDARD.encode(encoder.finish().unwrap());
    let mut sent = format!("\x1b_G{keys},f=32,o=z,s={width},v={height},m=1;\x1b\\");
    for chunk in data.as_bytes().chunks(131_072) {
        sent.extend(["\x1b_Gm=1;", std::str::from_utf8(chunk).unwrap(), "\x1b\\"]);
    }
    sent + "\x1b_Gm=0;\x1b\\"
}

fn used(h: &Harness) -> (usize, usize) {
    lock(&h.tap.shared).images.used()
}

/// Each image's cells in the history and on the screen, oldest line first.
fn cells_by_raster(seen: &Seen) -> std::collections::BTreeMap<u64, usize> {
    let first = -isize::try_from(seen.history().len()).unwrap();
    let mut cells = std::collections::BTreeMap::new();
    for slice in (first..24).flat_map(|line| seen.line(line)) {
        *cells.entry(slice.key.0).or_default() += 1;
    }
    cells
}

#[test]
fn the_cursor_and_the_screen_move_as_the_modes_say() {
    let full = "x".repeat(80);
    for (case, before, cells, extent, cursor) in [
        // Text waiting to wrap does so before the image.
        ("pending wrap", full.clone(), "", [0, 1, 3, 2], (2, 3)),
        ("pending wrap, still", full.clone(), ",C=1", [79, 0, 1, 2], (0, 79)),
        ("no autowrap", format!("\x1b[?7l{full}"), "", [79, 0, 1, 2], (2, 0)),
        ("bottom of the screen", "\x1b[24;5H".into(), "", [4, 22, 3, 2], (23, 7)),
        ("bottom of a region", "\x1b[5;10r\x1b[10;5H".into(), "", [4, 8, 3, 2], (9, 7)),
        ("top of a region", "\x1b[5;10r\x1b[5;5H".into(), "", [4, 4, 3, 2], (5, 7)),
        // The last line neither moves nor scrolls, so one row is all there is.
        ("below a region", "\x1b[5;10r\x1b[24;5H".into(), "", [4, 23, 3, 1], (23, 7)),
        ("origin mode", "\x1b[5;10r\x1b[?6h\x1b[2;5H".into(), "", [4, 5, 3, 2], (6, 7)),
        ("linefeed mode", "\x1b[20h\x1b[1;5H".into(), "", [4, 0, 3, 2], (1, 7)),
        ("still at the bottom", "\x1b[24;5H".into(), ",C=1", [4, 23, 3, 1], (23, 4)),
        ("right edge", "\x1b[1;78H".into(), "", [77, 0, 3, 2], (2, 0)),
        ("past the right edge", "\x1b[1;79H".into(), "", [78, 0, 2, 2], (2, 0)),
    ] {
        let mut h = terminal();
        h.send(&format!("{before}{}", block(3, 2, 9, cells)));
        let seen = Seen::of(&mut h);
        assert_eq!((seen.extent(), cursor_of(&h)), (Some(extent), cursor), "{case}");
        // Text goes on from there: one still at the edge has yet to wrap.
        h.send("\x1b[?7hy");
        let next = if case == "pending wrap, still" { (1, 1) } else { (cursor.0, cursor.1 + 1) };
        assert_eq!(cursor_of(&h), next, "{case}, the next character");
    }
}

#[test]
fn an_image_in_a_scroll_region_leaves_the_lines_around_it_alone() {
    let mut h = terminal();
    h.send(&format!("above\x1b[24;1Hbelow\x1b[2;5r\x1b[2;1H{}", block(4, 7, 9, "")));
    let mut seen = Seen::of(&mut h);
    assert_eq!(seen.extent(), Some([0, 1, 4, 4]));
    assert_eq!((seen.text(0), seen.text(23), cursor_of(&h)), ("above".into(), "below".into(), (4, 4)));
    assert!(seen.history().is_empty());

    // On the line below the region only the first row has a place.
    let rows = picture(1, 3, 4, |_, y| [u8::try_from(y).unwrap(), 0, 0, 255]);
    h.send(&format!("\x1b[24;1H{}", sent("q=2,a=T,f=32,s=1,v=3,c=4,r=3", &rows)));
    seen.update(&mut h);
    assert_eq!(seen.pixel(0, 460), Some([0, 0, 0, 255]));
}

#[test]
fn too_many_cells_keep_the_bottom_or_what_is_on_screen() {
    // A gradient down the image tells its rows apart.
    let tall = |still: &str| {
        let image = picture(1, 1000, 4, |_, y| [u8::try_from(y / 4).unwrap(), 0, 0, 255]);
        sent(&format!("q=2,a=T,f=32,s=1,v=1000,c=80,r=1000{still}"), &image)
    };
    let mut h = terminal();
    h.send(&tall(""));
    let seen = Seen::of(&mut h);
    let cells: usize = cells_by_raster(&seen).values().sum();
    assert!(cells <= MAX_CELLS && cells + 80 > MAX_CELLS);
    assert_eq!((seen.line(-977).len(), seen.extent()), (0, Some([0, 0, 80, 23])));
    assert_eq!((seen.pixel(0, 459).unwrap()[0], cursor_of(&h)), (249, (23, 0)));

    let mut h = terminal();
    h.send(&tall(",C=1"));
    let seen = Seen::of(&mut h);
    assert_eq!(seen.extent(), Some([0, 0, 80, 24]));
    assert_eq!((seen.pixel(0, 0).unwrap()[0], cursor_of(&h)), (0, (0, 0)));
}

#[test]
fn the_newest_pictures_win_when_cells_run_out() {
    let mut h = terminal();
    // 1,040 cells each, so 63 fit. The next one leaves 47, three quarters.
    for value in 0..70 {
        h.send(&block(80, 13, value, ""));
    }
    let seen = Seen::of(&mut h);
    let cells = cells_by_raster(&seen);
    assert!(cells.values().all(|&cells| cells == 1040), "an image is whole or gone");
    assert_eq!(cells.len(), 53);
    assert_eq!(seen.pixel(400, 440), Some([69, 69, 69, 255]));
}

/// The lines each of COUNT more pictures makes the terminal send.
fn sent_lines(h: &mut Harness, count: u8, picture: &str) -> Vec<usize> {
    let mut lines = |_| {
        h.send(picture);
        h.capture().unwrap().grids[0].rows.len()
    };
    (0..count).map(&mut lines).collect()
}

#[test]
fn a_full_terminal_sends_its_history_again_for_one_picture_in_many() {
    let mut h = terminal();
    let picture = block(80, 13, 1, "");
    h.send(&picture.repeat(63));
    h.capture();
    let again = sent_lines(&mut h, 48, &picture).into_iter().filter(|&lines| lines > 100).count();
    assert_eq!(again, 3);
}

#[test]
fn a_frame_over_the_last_one_takes_no_other_picture() {
    let mut h = terminal();
    let picture = block(80, 13, 1, "");
    h.send(&picture.repeat(63));
    h.capture();
    // The last picture starts here. No more cells are free than one line.
    let frame = format!("\x1b[11;1H{picture}");
    assert_eq!(sent_lines(&mut h, 3, &frame), [13; 3]);
    assert_eq!(used(&h).1, 63);
}

#[test]
fn a_picture_that_scrolls_off_as_it_is_placed_stays() {
    let mut h = terminal();
    h.dimensions(80, 1);
    // The second alone is over three quarters of the cells.
    h.send(&(block(80, 200, 1, "") + &block(80, 700, 2, "")));
    let seen = Seen::of(&mut h);
    let history = seen.history().len();
    let pictured = (0..history).filter(|&line| !seen.line(-1 - isize::try_from(line).unwrap()).is_empty());
    assert_eq!((history, pictured.count(), used(&h).1), (900, 700, 1));
}

#[test]
fn rows_the_other_screen_lost_go_before_a_picture_in_view() {
    let mut h = terminal();
    let page = |id: u32| blank(&format!("q=2,a=T,i={id},c=1,r=1"), 800, 4000);
    let lost: String = (2..13).map(page).collect();
    h.send(&format!("{}\x1b[?1049h{lost}\x1b[24;1H\n\x1b[?1049l{}", page(1), page(13)));
    assert_eq!(Seen::of(&mut h).extent(), Some([0, 0, 2, 1]));
    assert_eq!(used(&h).1, 12);

    // Images only there are free to go.
    let mut h = terminal();
    h.send(&format!("\x1b[?1049h{}\x1b[24;1H\n\x1b[?1049l\x1b_Ga=d,d=I,i=2\x1b\\", page(2)));
    assert_eq!(used(&h), (0, 0));
}

#[test]
fn a_placement_never_evicts_the_image_it_shows() {
    let mut h = terminal();
    h.send(&blank("q=2,a=t,i=1", 5000, 5000));
    let page = blank("q=2,a=T", 800, 4000);
    for _ in 0..4 {
        h.send(&format!("{page}\r\n"));
    }
    assert_eq!(used(&h), (151_200_000, 5));
    for rows in [400, 401] {
        h.send(&format!("\x1b_Ga=p,i=1,p=1,c=80,r={rows}\x1b\\"));
        assert_eq!(h.replies.try_recv().unwrap(), "\x1b_Gi=1,p=1;OK\x1b\\");
        assert!(used(&h).0 <= MAX_TERMINAL_IMAGE_BYTES);
    }
    assert_eq!(Seen::of(&mut h).extent(), Some([0, 0, 80, 23]));
}

#[test]
fn what_cannot_fit_beside_the_image_it_shows_takes_nothing() {
    let mut h = terminal();
    h.send(&format!("{}{}", blank("q=2,a=t,i=1", 5000, 5000), block(4, 2, 9, "")));
    // Cells this large ask for a canvas of 95 MB beside a source of 100 MB.
    lock(&h.tap.shared).cell = [40, 80];
    let before = used(&h);
    h.send("\x1b[H\x1b_Ga=p,i=1,c=80,r=93\x1b\\");
    assert!(h.replies.try_recv().unwrap().contains("E2BIG"));
    assert_eq!((used(&h), Seen::of(&mut h).extent()), (before, Some([0, 0, 4, 2])));
}

#[test]
fn the_other_screen_gives_up_its_pictures_for_the_one_in_use() {
    let mut h = terminal();
    for _ in 0..12 {
        h.send(&blank("q=2,a=T,c=1,r=1", 800, 4000));
    }
    h.send(&format!("\x1b[?1049h{}", blank("a=T,i=2,c=1,r=1", 800, 4000)));
    assert!(h.replies.try_recv().unwrap().contains(";OK"));
    h.send("\x1b[?1049l");
    assert_eq!(Seen::of(&mut h).extent(), Some([1, 0, 11, 1]));
}

#[test]
fn cells_of_one_screen_take_no_picture_of_the_other() {
    let mut h = terminal();
    h.dimensions(128, 600);
    h.send(&format!("{}\x1b[?1049h", block(4, 2, 1, "")));
    for line in [1, 257, 513] {
        h.send(&format!("\x1b[{line}H{}", block(128, 256, 2, ",C=1")));
    }
    assert_eq!(used(&h).1, 3);
    h.send("\x1b[?1049l");
    assert_eq!(Seen::of(&mut h).extent(), Some([0, 0, 4, 2]));
}

#[test]
fn originals_nobody_shows_go_before_pictures() {
    let mut h = terminal();
    // 32 MB each as sent. No whole number of cells, so what is drawn is a
    // canvas, 6.4 MB as cut by the right edge.
    for id in 1..=8 {
        h.send(&blank(&format!("q=2,a=T,i={id}"), 3995, 2000));
    }
    let seen = Seen::of(&mut h);
    assert_eq!(cells_by_raster(&seen).values().copied().collect::<Vec<_>>(), [8000; 8]);
    assert!(used(&h).0 <= MAX_TERMINAL_IMAGE_BYTES);
    let known = (1..=8).filter(|id| {
        h.send(&format!("\x1b_Ga=p,i={id},c=1,r=1\x1b\\"));
        h.replies.try_recv().unwrap().contains(";OK")
    });
    assert_eq!(known.collect::<Vec<_>>(), [6, 7, 8]);

    // Beside pictures of 154 MB there is room for a canvas, not its original,
    // which then takes no older one either.
    let mut h = terminal();
    for _ in 0..12 {
        h.send(&blank("q=2,a=T,c=1,r=1", 800, 4000));
    }
    h.send(&format!("{}\r\n{}", blank("q=2,a=t,i=8", 500, 500), blank("q=2,a=T,i=9", 3995, 400)));
    let seen = Seen::of(&mut h);
    assert_eq!((seen.line(0).len(), seen.line(1).len(), used(&h).1), (12, 80, 14));
    h.send("\x1b_Ga=p,i=8\x1b\\\x1b_Ga=p,i=9\x1b\\");
    let replies: Vec<_> = h.replies.try_iter().collect();
    assert!(replies[0].contains(";OK") && replies[1].contains("ENOENT"), "{replies:?}");
}

#[test]
fn there_are_never_more_rasters_than_a_session_takes() {
    let mut h = terminal();
    for i in 0..MAX_IMAGES + 5 {
        h.send(&format!("{}\r\n", block(2, 1, u8::try_from(i % 251).unwrap(), "")));
    }
    // The first one too many leaves three quarters, and four more came.
    let left = MAX_IMAGES / 4 * 3 + 4;
    assert_eq!(used(&h).1, left);
    let seen = Seen::of(&mut h);
    let newest = u8::try_from((MAX_IMAGES + 4) % 251).unwrap();
    assert_eq!((seen.rasters.len(), seen.pixel(0, 440)), (left, Some([newest, newest, newest, 255])));
}

#[test]
fn a_repeated_placement_draws_its_canvas_once() {
    let mut h = terminal();
    h.send(&sent("q=2,a=t,i=5,f=32,s=30,v=30", &plain(30, 30, 7)));
    for _ in 0..3 {
        h.send("\x1b[H\x1b_Gq=2,a=p,i=5,p=1,c=8,r=3\x1b\\");
    }
    let mut seen = Seen::of(&mut h);
    assert_eq!((used(&h).1, seen.rasters.len()), (2, 1));
    assert_eq!(*seen.rasters.keys().next().unwrap(), romacs_vm::TerminalImageKey(2));
    // One that is gone has to be drawn again.
    h.send("\x1b_Gq=2,a=d,d=i,i=5,p=1\x1b\\\x1b[H\x1b_Gq=2,a=p,i=5,p=1,c=8,r=3\x1b\\");
    seen.update(&mut h);
    assert_eq!(seen.extent(), Some([0, 0, 8, 3]));
}

#[test]
fn placements_without_a_name_stay_and_named_ones_move() {
    let mut h = terminal();
    h.send(&sent("q=2,a=t,i=5,f=32,s=20,v=20", &plain(20, 20, 7)));
    h.send("\x1b_Gq=2,a=p,i=5\x1b\\\x1b[3;1H\x1b_Gq=2,a=p,i=5\x1b\\\x1b_Gq=2,a=p,i=5,p=4\x1b\\\x1b[5;1H\x1b_Gq=2,a=p,i=5,p=4\x1b\\");
    let mut seen = Seen::of(&mut h);
    let widths = |seen: &Seen| [0, 2, 4].map(|line| seen.line(line).len());
    assert_eq!((widths(&seen), cursor_of(&h)), ([2, 2, 2], (4, 2)));
    h.send("\x1b_Gq=2,a=d,d=i,i=5,p=4\x1b\\");
    seen.update(&mut h);
    assert_eq!(widths(&seen), [2, 2, 0]);
    h.send("\x1b_Gq=2,a=d,d=I,i=5\x1b\\");
    seen.update(&mut h);
    assert_eq!((widths(&seen), used(&h)), ([0, 0, 0], (0, 0)));
}

#[test]
fn deleting_what_is_visible_takes_whole_images_with_their_history() {
    let mut h = terminal();
    h.send(&format!("{}{}", block(4, 30, 1, ",i=1"), block(4, 5, 2, ",i=2")));
    let mut seen = Seen::of(&mut h);
    assert!(seen.line(-1).len() == 4);
    // The first image is still partly on screen. Both ids can be placed again
    // after a small letter only.
    h.send("\x1b_Gq=2,a=d,d=a\x1b\\");
    seen.update(&mut h);
    assert!(cells_by_raster(&seen).is_empty() && seen.rasters.is_empty());
    assert_eq!(used(&h).1, 2);
    h.send("\x1b_Gq=2,a=p,i=1,c=4,r=2\x1b\\\x1b_Gq=2,a=d,d=A\x1b\\");
    assert_eq!(used(&h).1, 1);
}

#[test]
fn an_image_over_part_of_another_leaves_the_rest() {
    let mut h = terminal();
    h.send(&format!("{}\x1b[2;2H{}", block(6, 4, 1, ",i=1"), block(2, 2, 2, "")));
    let mut seen = Seen::of(&mut h);
    assert_eq!(seen.extent(), Some([0, 0, 6, 4]));
    assert_eq!([(5, 25), (15, 25), (35, 25)].map(|(x, y)| seen.pixel(x, y).unwrap()[0]), [1, 2, 1]);
    h.send("\x1b_Gq=2,a=d,d=I,i=1\x1b\\");
    seen.update(&mut h);
    assert_eq!(seen.extent(), Some([1, 1, 2, 2]));
    // Covered for good, an image's pixels go.
    h.send(&format!("\x1b[H{}", block(6, 4, 3, "")));
    seen.update(&mut h);
    assert_eq!((seen.rasters.len(), used(&h).1), (1, 1));
}

#[test]
fn a_window_split_and_closed_again_shows_whole_images() {
    let mut h = terminal();
    // One row of the image has text that wraps and joins again.
    let text = "t".repeat(60);
    h.send(&format!("{}\x1b[2;1H{text}\x1b[10;1H", block(60, 4, 9, "")));
    let mut seen = Seen::of(&mut h);
    let whole = cells_by_raster(&seen);
    h.dimensions(40, 24);
    seen.update(&mut h);
    // The wrapped row pushed the first one into the history.
    assert_eq!([-1, 0, 1, 2, 3].map(|line| seen.line(line).len()), [40, 40, 20, 40, 40]);
    h.dimensions(80, 24);
    seen.update(&mut h);
    assert_eq!((cells_by_raster(&seen), seen.extent()), (whole, Some([0, 0, 60, 4])));

    // An image beyond the edge has no texture, and deletion finds it.
    h.send(&format!("\x1b[2J\x1b[1;50H{}\x1b[5;1H", block(5, 1, 8, "")));
    h.dimensions(40, 24);
    let damage = h.capture().unwrap();
    assert!(damage.pixels.uploads.is_empty());
    seen.apply(&h, damage);
    h.send("\x1b_Gq=2,a=d,d=a\x1b\\");
    h.dimensions(80, 24);
    seen.update(&mut h);
    assert_eq!((seen.extent(), used(&h)), (None, (0, 0)));
}

#[test]
fn an_image_past_the_edge_comes_back_when_the_window_is_wide_again() {
    let mut h = terminal();
    h.send(&format!("\x1b[1;61H{}\x1b[H", block(10, 2, 1, ",C=1")));
    let mut seen = Seen::of(&mut h);
    h.dimensions(40, 24);
    h.send(&block(4, 2, 2, ",C=1"));
    seen.update(&mut h);
    assert_eq!((seen.extent(), seen.rasters.len()), (Some([0, 0, 4, 2]), 1));
    h.dimensions(80, 24);
    seen.update(&mut h);
    assert_eq!([5, 605].map(|x| seen.pixel(x, 5).map(|pixel| pixel[0])), [Some(2), Some(1)]);
}

/// An image after a long line, in a window made half as wide and then a little
/// wider: the second row of the line starts later in it, so what the edge hid
/// has no place beside that row.
#[test]
fn a_line_that_starts_elsewhere_loses_the_hidden_part_of_its_image() {
    let mut h = terminal();
    h.send(&format!("{}{}\r\n", "x".repeat(110), block(40, 1, 7, "")));
    h.dimensions(40, 24);
    h.dimensions(50, 24);
    // The first row of the text went into the history.
    assert_eq!(Seen::of(&mut h).extent(), Some([10, 1, 10, 1]));
}

#[test]
fn a_line_that_wrapped_shows_its_image_once() {
    let mut h = terminal();
    h.send(&format!("\x1b[5;60H{}\x1b[5;76Hwraps\x1b[10;1H", block(4, 1, 9, "")));
    h.dimensions(40, 24);
    let mut seen = Seen::of(&mut h);
    assert_eq!([3, 4].map(|line| seen.line(line).len()), [0, 4]);
    // Erasing the first of its two lines parts them for good.
    h.send("\x1b[4;1H\x1b[2K\x1b[10;1H");
    h.dimensions(80, 24);
    seen.update(&mut h);
    assert_eq!(seen.extent(), Some([19, 4, 4, 1]));
}

#[test]
fn text_that_grew_into_the_hidden_part_of_an_image_drops_it() {
    let mut h = terminal();
    h.send(&format!("{}{}\x1b[1;1H", block(60, 1, 9, ""), block(5, 1, 8, "")));
    h.dimensions(40, 24);
    h.send(&"t".repeat(50));
    h.dimensions(80, 24);
    let seen = Seen::of(&mut h);
    assert_eq!((seen.line(0).len(), seen.text(0).trim_start().len()), (40, 10));
    // The second image was hidden as a whole.
    assert_eq!(used(&h).1, 1);
}

#[test]
fn a_cell_changing_size_during_an_upload_counts_for_the_image() {
    let mut h = terminal();
    let pixels = plain(40, 40, 7);
    h.send(&sent("q=2,a=T,f=32,s=40,v=40,m=1", &pixels[..3000]));
    let size = TermSize::new(80, 24);
    let lineage = lock(&h.tap.shared).resize(&mut h.term, size, [20, 40]);
    assert!(lineage.primary.is_empty());
    h.send(&sent("m=0", &pixels[3000..]));
    assert_eq!(Seen::of(&mut h).extent(), Some([0, 0, 2, 1]));
}

#[test]
fn an_upload_ends_at_its_last_chunk() {
    let whole = plain(1, 2, 7);
    // viu leaves an image without an id open. Any other has a last chunk.
    for (keys, first) in [("a=T,i=3", 8), ("a=T", 6)] {
        let mut h = terminal();
        h.send(&sent(&format!("{keys},f=32,s=1,v=2,m=1"), &whole[..first]));
        h.send(&sent("m=1", &whole[first..]));
        let mut seen = Seen::of(&mut h);
        assert_eq!(seen.extent(), None, "{keys}");
        h.send(&sent("m=0", &[]));
        seen.update(&mut h);
        assert_eq!(seen.extent(), Some([0, 0, 1, 1]), "{keys}");
    }
    let mut h = terminal();
    h.send("\x1b_Ga=t,i=3,f=24,s=1,v=1,m=1;AQI=\x1b\\\x1b_Gm=0;Aw==\x1b\\");
    assert!(h.replies.try_recv().unwrap().contains("EINVAL"));
}

#[test]
fn a_refused_command_keeps_its_own_silence() {
    let mut h = terminal();
    for (quiet, answers) in [(",q=2", 0), ("", 1)] {
        h.send("\x1b_Ga=t,i=3,f=32,s=1,v=1,m=1;\x1b\\");
        h.send(&format!("\x1b_Ga=T,U=1,f=32,s=1,v=1{quiet};AAAAAA==\x1b\\"));
        assert_eq!(h.replies.try_iter().count(), answers, "{quiet:?}");
        assert!(h.tap.deadline().is_none());
    }
}

#[test]
fn a_query_is_about_a_small_image() {
    use std::io::Write;
    let zlib = |bytes: &[u8]| {
        let mut encoder = flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::fast());
        encoder.write_all(bytes).unwrap();
        encoder.finish().unwrap()
    };
    let png = |width, height| {
        let mut bytes = Vec::new();
        let mut encoder = png::Encoder::new(&mut bytes, width, height);
        encoder.set_color(png::ColorType::Grayscale);
        let pixels = vec![0; (width * height) as usize];
        encoder.write_header().unwrap().write_image_data(&pixels).unwrap();
        bytes
    };
    let mut h = terminal();
    for (height, status) in [(1000, ";OK"), (1001, "E2BIG")] {
        let raw = zlib(&vec![0; 1000 * 4 * height as usize]);
        h.send(&sent(&format!("a=q,i=1,f=32,o=z,s=1000,v={height}"), &raw));
        h.send(&sent("a=q,i=1,f=100", &png(1000, height)));
        let replies: Vec<_> = h.replies.try_iter().collect();
        assert!(replies.len() == 2 && replies.iter().all(|reply| reply.contains(status)), "{replies:?}");
    }
    // What is no PNG has no size to be too large.
    h.send(&sent("a=q,i=1,f=100", &[b'A'; 32]));
    assert!(h.replies.try_recv().unwrap().contains("EINVAL"));
}

#[test]
fn an_upload_ends_with_its_screen_or_a_reset() {
    let pixels = plain(20, 20, 7);
    let halves = [sent("a=T,i=3,f=32,s=20,v=20,m=1", &pixels[..600]), sent("m=0", &pixels[600..])];
    for (between, shown) in [("text", true), ("\x1b[?1049h", false), ("\x1b[?1049h\x1b[?1049l", false), ("\x1bc", false)] {
        let mut h = terminal();
        h.send(&format!("{}{between}", halves[0]));
        assert_eq!(h.tap.deadline().is_some(), shown, "{between:?}");
        h.send(&halves[1]);
        assert_eq!(Seen::of(&mut h).extent().is_some(), shown, "{between:?}");
        assert_eq!(h.replies.try_iter().count(), usize::from(shown), "{between:?}");
        assert!(h.tap.deadline().is_none());
    }
}

/// Up to 64 MB would wait for chunks that nobody sends.
#[test]
fn a_command_that_is_cut_off_ends_its_upload() {
    let mut h = terminal();
    h.send(&sent("a=T,f=32,s=20,v=20,m=1", &[7; 600]));
    assert!(h.tap.deadline().is_some());
    h.send("\x1b_Gm=1;BwcH^C\r\n\x1b[32m$ ");
    assert!(h.tap.deadline().is_none());
}

#[test]
fn a_program_interrupted_inside_a_command_leaves_nothing_behind() {
    let pixels = plain(20, 20, 7);
    let keys = "a=T,i=3,f=32,s=20,v=20,m=1";
    let (first, second) = (sent(keys, &pixels[..600]), sent("m=1", &pixels[600..900]));
    let cuts = (1..first.len()).map(|cut| first[..cut].to_owned());
    let cuts = cuts.chain((1..second.len()).map(|cut| first.clone() + &second[..cut]));
    let whole = first.clone() + &sent("m=0", &pixels[600..]);
    // The echo of the key and the colours of a prompt, or at once what the
    // shell has to say, and then the same command again.
    let (directory, prompt) = ("\x1b]7;file:///tmp\x07", "\x1b]133;A\x07");
    let nexts = [
        (format!("^C\r\n\x1b[32m$ \x1b[0m{directory}{prompt}"), 2),
        (format!("{directory}{prompt}"), 0),
        (format!("{prompt}{directory}"), 0),
        (format!("^C{prompt}{directory}"), 0),
    ];
    for cut in cuts {
        for (next, column) in &nexts {
            let mut h = terminal();
            h.send(&format!("{cut}{next}{whole}"));
            let place = format!("{} bytes, then {next:?}", cut.len());
            let side = lock(&h.tap.shared);
            assert_eq!((side.commands.len(), &side.reported_cwd), (1, &Some(("/tmp".into(), None))), "{place}");
            drop(side);
            assert_eq!(Seen::of(&mut h).extent(), Some([*column, 0, 2, 1]), "{place}");
            // Nobody reads an answer to what was cut off, but the shell.
            assert_eq!(h.replies.try_iter().collect::<Vec<_>>(), ["\x1b_Gi=3;OK\x1b\\"], "{place}");
        }
    }
}

#[test]
fn a_clear_takes_only_the_rows_it_clears() {
    let mut h = terminal();
    h.send(&format!("{}\x1b[2J", block(4, 30, 1, "")));
    let seen = Seen::of(&mut h);
    let cells: usize = cells_by_raster(&seen).values().sum();
    assert_eq!((seen.extent(), cells), (None, 24));
}

#[test]
fn natural_size_is_exact_when_an_image_is_placed_again() {
    let mut h = terminal();
    h.send(&sent("q=2,a=t,i=1,f=32,s=35,v=30", &picture(35, 30, 4, paint)));
    h.send("\x1b[2;3H\x1b_Gq=2,a=p,i=1,x=5,y=10,w=25,h=15,X=4,Y=6\x1b\\");
    let seen = Seen::of(&mut h);
    // 29 by 21 pixels with the offset.
    assert_eq!((seen.extent(), cursor_of(&h)), (Some([2, 1, 3, 2]), (2, 5)));
    assert_eq!(seen.pixel(24, 26), Some(paint(5, 10)));
    assert_eq!(seen.pixel(48, 40), Some(paint(29, 24)));
    assert_eq!([seen.pixel(23, 26), seen.pixel(24, 25), seen.pixel(49, 40)].map(|pixel| pixel.unwrap()[3]), [0; 3]);
}

#[test]
fn an_upload_stops_at_the_bytes_an_encoding_may_take() {
    let mut h = terminal();
    h.send("\x1b_Ga=T,i=2,f=100,m=1;\x1b\\");
    let chunk = sent("m=1", &vec![0; 98_304]);
    for _ in 0..64_000_000 / 98_304 {
        h.send(&chunk);
    }
    assert!(h.replies.try_recv().is_err() && h.tap.deadline().is_some());
    h.send(&chunk);
    assert!(h.replies.try_recv().unwrap().contains("EINVAL") && h.tap.deadline().is_none());
}

#[test]
fn empty_chunks_do_not_keep_an_upload_open() {
    let h = terminal();
    let mut side = lock(&h.tap.shared);
    let at = Instant::now();
    for (offset, piece) in [(0, &b"a=t,i=7,f=24,s=1,v=1,m=1;"[..]), (20, b"m=1;"), (31, b"m=0;AQID")] {
        let outcome = side.images.execute(piece, view_of(&h.term, [10, 20]), at + Duration::from_secs(offset), &mut true);
        assert!(outcome.reply.is_none(), "after {offset} seconds");
    }
    assert!(side.images.deadline().is_none());
}
