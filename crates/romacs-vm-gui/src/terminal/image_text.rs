//! Images that text shows: what ratatui-image, icat and tmux write, rebuilt
//! from recordings, and that text against the state of the terminal.

use super::seen::{Seen, cursor_of, paint, picture, terminal};
use super::states::{block, sent};
use super::*;
use crate::terminal::kitty::MAX_CELLS;
use crate::terminal::placeholders::{PLACEHOLDER, mark};

/// The text colour that names the image ID, but for its high byte.
pub(super) fn colour(id: u32) -> String {
    let [_, red, green, blue] = id.to_be_bytes();
    format!("\x1b[38;2;{red};{green};{blue}m")
}

/// A placeholder with all of its marks, as icat writes it.
fn marked(id: u32, row: u32, column: u32) -> String {
    [PLACEHOLDER, mark(row), mark(column), mark(id >> 24)].iter().collect()
}

/// Row ROW of the image ID, all of its COLUMNS marked.
pub(super) fn line(id: u32, row: u32, columns: u32) -> String {
    let cells: String = (0..columns).map(|column| marked(id, row, column)).collect();
    format!("{}{cells}\x1b[39m", colour(id))
}

/// The text of a whole image, each row on a line of its own.
pub(super) fn text(id: u32, columns: u32, rows: u32) -> String {
    (0..rows).map(|row| line(id, row, columns) + "\r\n").collect()
}

/// An image of one colour that fills COLUMNS by ROWS cells of text.
pub(super) fn image(id: u32, columns: u32, rows: u32, value: u8) -> String {
    let whole = if columns.is_multiple_of(2) { 2 } else { 1 };
    let (width, height) = ((columns / whole) as usize, (2 * rows / whole) as usize);
    let pixels = super::seen::plain(width, height, value);
    sent(&format!("q=2,a=T,U=1,f=32,s={width},v={height},c={columns},r={rows},i={id}"), &pixels)
}

/// A picture with these KEYS, in chunks as programs send them.
fn painted(keys: &str) -> String {
    let pixels = picture(300, 200, 4, paint);
    let (first, rest) = pixels.split_at(90_000);
    let (second, last) = rest.split_at(90_000);
    let start = sent(&format!("{keys},a=T,U=1,f=32,t=d,s=300,v=200,c=30,r=10,m=1"), first);
    [start, sent("q=2,m=1", second), sent("q=2,m=0", last)].concat()
}

/// The value of each cell of LINE that an image of one colour covers.
pub(super) fn values(seen: &Seen, line: isize) -> Vec<(usize, u8)> {
    let value = |slice: &crate::terminal::proto::Slice| seen.rasters[&slice.key].rgba[0];
    seen.line(line).iter().map(|slice| (slice.column, value(slice))).collect()
}

fn run(columns: std::ops::Range<usize>, value: u8) -> Vec<(usize, u8)> {
    columns.map(|column| (column, value)).collect()
}

fn assert_painted(seen: &Seen, left: usize, top: usize, width: usize, height: usize) {
    for (x, y) in [(0, 0), (width - 1, 0), (0, height - 1), (width - 1, height - 1), (17, 23), (150, 60)] {
        assert_eq!(seen.pixel(left + x, top + y), Some(paint(x, y)), "at {x}, {y}");
    }
}

#[test]
fn ratatui_marks_one_cell_a_row_and_the_rest_continue_it() {
    let mut h = terminal();
    let id = 842_475_928;
    let upload = painted("q=2,i=842475928");
    let row = |row| {
        let first: String = [PLACEHOLDER, mark(row), mark(0), mark(id >> 24)].iter().collect();
        let rest = PLACEHOLDER.to_string().repeat(29);
        format!("\x1b[{};6H{}{first}{rest}\x1b[{0};80H\x1b[39;49m", row + 3, colour(id))
    };
    h.send(&format!("\x1b[?1049h\x1b[H{upload}"));
    assert_eq!(cursor_of(&h), (0, 0), "an image for text moves nothing");
    let mut seen = Seen::of(&mut h);
    assert_eq!((seen.extent(), seen.rasters.len()), (None, 0));
    h.send(&(0..10).map(row).collect::<String>());
    seen.update(&mut h);
    assert_eq!(seen.extent(), Some([5, 2, 30, 10]));
    assert_painted(&seen, 50, 40, 300, 200);
    assert!(h.replies.try_recv().is_err());
    // A frame that moves the image leaves nothing of it behind.
    h.send(&format!("\x1b[2J{}", (5..10).map(row).collect::<String>()));
    seen.update(&mut h);
    assert_eq!(seen.extent(), Some([5, 7, 30, 5]));
}

#[test]
fn icat_writes_an_image_as_text_that_scrolls_like_any_other() {
    let mut h = terminal();
    let id = 1_068_867_473;
    let upload = painted("q=2,i=1068867473");
    let rows: Vec<_> = (0..10).map(|row| format!("{}{}", " ".repeat(25), line(id, row, 30))).collect();
    h.send(&format!("\r{upload}{}\r\n$ ", rows.join("\r\n\r")));
    let mut seen = Seen::of(&mut h);
    assert_eq!((seen.extent(), cursor_of(&h)), (Some([25, 0, 30, 10]), (10, 2)));
    assert_painted(&seen, 250, 0, 300, 200);
    assert_eq!((seen.text(3), seen.text(10)), (String::new(), "$".into()));
    h.send(&"line\r\n".repeat(18));
    seen.update(&mut h);
    assert_eq!((seen.history().len(), seen.extent()), (5, Some([25, 0, 30, 5])));
    assert_eq!(seen.line(-5).len(), 30);
    // Clearing the screen moves its text to the history, pictures and all.
    h.send("\x1b[H\x1b[2J");
    seen.update(&mut h);
    assert_eq!(seen.extent(), None);
    let first = -isize::try_from(seen.history().len()).unwrap();
    assert_eq!((first..0).filter(|&line| seen.line(line).len() == 30).count(), 10);
    h.send("\x1b[3J");
    seen.update(&mut h);
    assert!(seen.rasters.is_empty(), "nothing shows it");
}

#[test]
fn tmux_draws_the_text_again_when_it_attaches() {
    let mut h = terminal();
    let id = 923_842_708;
    let attach = "\x1b[?1049h\x1b[H\x1b[2J";
    h.send(&format!("{attach}{}", image(id, 30, 3, 9)));
    // It writes a cell again for each mark it reads.
    let cell = |row, column| {
        let whole: Vec<char> = marked(id, row, column).chars().collect();
        (1..=4).map(|n| whole[..n].iter().collect::<String>()).collect::<Vec<_>>().join("\x08")
    };
    let draw: String = (0..3).map(|row| (0..30).map(|column| cell(row, column)).collect::<String>() + "\r\n").collect();
    h.send(&format!("\x1b[H{}{draw}", colour(id)));
    let mut seen = Seen::of(&mut h);
    assert_eq!(seen.extent(), Some([0, 0, 30, 3]));
    h.send("\x1b[H\x1b[2J\x1b[?1049l[detached]\r\n");
    seen.update(&mut h);
    assert_eq!((seen.extent(), seen.rasters.len()), (None, 0));
    // The image is not sent a second time.
    h.send(&format!("{attach}{}", text(id, 30, 3)));
    seen.update(&mut h);
    assert_eq!(seen.extent(), Some([0, 0, 30, 3]));
    h.send("\x1b[2J");
    seen.update(&mut h);
    assert_eq!(seen.rasters.len(), 0, "a clear leaves no texture");
}

#[test]
fn a_gallery_shows_its_newest_pictures_and_never_too_many_cells() {
    let mut h = terminal();
    h.dimensions(200, 60);
    let mut seen = Seen::default();
    // 9,600 cells each, so the seventh is one too many.
    for id in 1..=7 {
        h.send(&format!("{}{}", image(id, 160, 60, u8::try_from(id).unwrap()), text(id, 160, 60)));
        seen.update(&mut h);
    }
    let shown = |seen: &Seen| {
        let first = -isize::try_from(seen.history().len()).unwrap();
        (first..60).map(|line| values(seen, line)).filter(|cells| !cells.is_empty()).collect::<Vec<_>>()
    };
    let rows = shown(&seen);
    assert!(rows.iter().all(|cells| cells.len() == 160));
    // The 50th row from below is one too many. The others go down to 307, three
    // quarters, and it follows with the ten above it.
    assert_eq!(rows.len(), 318);
    assert!(rows[18..].chunks(60).zip(3..).all(|(rows, value)| rows.iter().all(|cells| cells[0].1 == value)));
    // A session that attaches now gets no more either.
    h.publisher = Publisher::default();
    let again = Seen::of(&mut h);
    let rows = shown(&again);
    let cells: usize = rows.iter().map(Vec::len).sum();
    assert!(cells <= MAX_CELLS && rows.len() >= 318);
    assert_eq!((rows.last().unwrap()[0].1, again.line(0).len()), (7, 160));
}

#[test]
fn text_waits_for_its_image_and_stays_blank() {
    let mut h = terminal();
    // The marks, colours and lines of a placeholder are not text. What stays
    // is the background, and that the line goes on below.
    let cells = marked(5, 0, 0).repeat(80);
    h.send(&format!("\x1b[41;4;9;38;5;5m{cells}\x1b[0mnext\x1b[10;1H"));
    let mut projection = Projection::default();
    let first = h.capture().unwrap();
    let (delta, _) = projection.apply(roundtrip(first)).unwrap();
    assert!(projection.text(false).starts_with(&format!("{}next\n", " ".repeat(80))));
    assert_eq!(delta[0].styles.len(), 1);
    let style = delta[0].styles[0].style;
    assert_eq!(style, romacs_vm::TerminalStyle { background: style.background, ..romacs_vm::TerminalStyle::default() });
    assert_ne!(style, romacs_vm::TerminalStyle::default());

    // Without a colour of its own, a row that shows nothing ends early.
    h.send(&format!("{}\x1b[H", line(6, 0, 40)));
    projection.apply(roundtrip(h.capture().unwrap())).unwrap();
    assert!(projection.text(false).ends_with(&"\n".repeat(14)));
    assert_eq!(projection.text(false).lines().nth(9), Some(""));

    // An image that shows on none of these rows is no reason to send them
    // again, though the last one names another placement of it.
    h.send(&format!("\x1b[12;1H\x1b[58;5;2m{}\x1b[59m\x1b[H", line(9, 0, 4)));
    projection.apply(roundtrip(h.capture().unwrap())).unwrap();
    h.send(&image(9, 4, 2, 1));
    assert!(h.capture().is_none());
    h.publisher = Publisher::default();
    let mut seen = Seen::of(&mut h);
    h.send(&image(6, 40, 1, 66));
    seen.update(&mut h);
    assert_eq!((values(&seen, 0), values(&seen, 9)), (vec![], run(0..40, 66)));
}

/// Written and then taken back, such a row had the whole history sent again.
#[test]
fn an_image_whose_text_has_no_room_sends_nothing() {
    let mut h = terminal();
    // 819 lines below the one that waits leave room for 16 cells, not for 40.
    h.send(&format!("{}\r\n{}", line(6, 0, 40), image(5, 80, 200, 5)));
    h.send(&(0..819).map(|n| line(5, n % 200, 80) + "\r\n").collect::<String>());
    h.capture();
    assert!(h.capture().is_none());
    h.send(&image(6, 40, 1, 66));
    assert_eq!(h.capture().map(|damage| damage.grids[0].rows.len()), None);
}

#[test]
fn text_shows_its_image_after_thousands_of_others_came_at_once() {
    let mut h = terminal();
    h.send(&line(4200, 0, 2));
    let mut seen = Seen::of(&mut h);
    h.send(&(1..=4200).map(|id| image(id, 2, 1, 7)).collect::<String>());
    seen.update(&mut h);
    assert_eq!(values(&seen, 0), run(0..2, 7));
}

#[test]
fn an_image_placed_over_text_hides_it_until_it_goes() {
    let mut h = terminal();
    let mut seen = Seen::default();
    let over = format!("\x1b[1;3H{}", block(2, 1, 200, ",i=9,C=1"));
    for stream in [
        [image(1, 8, 1, 1), line(1, 0, 8), over.clone()].concat(),
        // Text written after it does not show through either.
        ["\x1bc".into(), over, image(1, 8, 1, 1), "\r".into(), line(1, 0, 8)].concat(),
    ] {
        h.send(&stream);
        seen.update(&mut h);
        assert_eq!(values(&seen, 0), [run(0..2, 1), run(2..4, 200), run(4..8, 1)].concat());
        h.send("\x1b_Gq=2,a=d,d=i,i=9\x1b\\");
        seen.update(&mut h);
        assert_eq!(values(&seen, 0), run(0..8, 1));
    }
}

/// The picture takes the cells of the text, not more of them.
#[test]
fn an_image_placed_over_text_needs_no_room_of_its_own() {
    let mut h = terminal();
    h.send(&(image(5, 80, 200, 1) + &text(5, 80, 200).repeat(4) + "\x1b[H"));
    h.capture();
    h.send(&super::states::block(80, 23, 2, ""));
    assert_eq!(lock(&h.tap.shared).images.cells(), 64_000);
}

#[test]
fn text_may_name_a_placement_or_take_the_newest() {
    let mut h = terminal();
    let place = |keys: &str| format!("\x1b_Gq=2,a=p,U=1,i=7,{keys}\x1b\\");
    let half = [vec![1; 4 * 8], vec![2; 4 * 8]].concat();
    h.send(&sent("q=2,a=t,i=7,f=32,s=8,v=2", &half));
    // Two placements, one of the upper and one of the lower half.
    h.send(&format!("{}{}", place("p=1,c=4,r=1,h=1"), place("p=2,c=4,r=1,y=1")));
    let named = |name| format!("\x1b[58;5;{name}m{}\x1b[59m\r\n", line(7, 0, 4));
    h.send(&format!("{}{}{}{}", named(1), named(2), named(0), named(3)));
    let mut seen = Seen::of(&mut h);
    let shown = |seen: &Seen| -> Vec<Option<u8>> {
        (0..4).map(|line| seen.pixel(15, line * 20 + 10).map(|pixel| pixel[0])).collect()
    };
    assert_eq!(shown(&seen), [Some(1), Some(2), Some(2), None]);
    // A newer one takes the cells that name none, and its own name.
    h.send(&place("p=3,c=4,r=1,h=1"));
    let damage = h.capture().unwrap();
    assert_eq!(damage.grids[0].rows.len(), 2, "only these are sent");
    seen.apply(&h, damage);
    assert_eq!(shown(&seen), [Some(1), Some(2), Some(1), Some(1)]);
    h.send("\x1b_Gq=2,a=d,d=i,i=7,p=3\x1b\\");
    seen.update(&mut h);
    assert_eq!(shown(&seen), [Some(1), Some(2), Some(2), None]);
    // One of the same name replaces it, on the cursor or in text.
    h.send(&format!("{}\x1b[9;1H\x1b_Gq=2,a=p,i=7,p=2,c=4,r=1\x1b\\", place("p=1,c=4,r=1,y=1")));
    seen.update(&mut h);
    assert_eq!(shown(&seen), [Some(2), None, Some(2), None]);
}

#[test]
fn text_beyond_an_image_or_of_a_direct_one_shows_nothing() {
    let mut h = terminal();
    h.send(&format!("{}{}\r\n{}\r\n", image(3, 2, 1, 3), line(3, 0, 4), line(3, 1, 4)));
    h.send(&format!("{}\x1b[5;1H{}", block(4, 1, 8, ",i=4"), line(4, 0, 4)));
    let mut seen = Seen::of(&mut h);
    let rows = |seen: &Seen| (0..5).map(|line| values(seen, line)).collect::<Vec<_>>();
    assert_eq!(rows(&seen), [run(0..2, 3), vec![], run(0..4, 8), vec![], vec![]]);
    // The same text is right for a larger image that comes later.
    h.send(&image(3, 4, 2, 9));
    seen.update(&mut h);
    assert_eq!(rows(&seen), [run(0..4, 9), run(0..4, 9), run(0..4, 8), vec![], vec![]]);
    // So it is once a smaller placement that hid some of it is gone.
    h.send("\x1b_Gq=2,a=p,U=1,i=3,p=1,c=4,r=1\x1b\\");
    seen.update(&mut h);
    assert_eq!([seen.line(0).len(), seen.line(1).len()], [4, 0]);
    h.send("\x1b_Gq=2,a=d,d=i,i=3,p=1\x1b\\");
    seen.update(&mut h);
    assert_eq!(rows(&seen)[..2], [run(0..4, 9), run(0..4, 9)]);
}

#[test]
fn an_image_for_text_ends_only_by_its_id_or_a_reset() {
    let place = "\x1b_Ga=p,i=5,c=1,r=1,C=1\x1b\\";
    for (case, end, shows, known) in [
        ("visible ones", "\x1b_Ga=d\x1b\\", true, true),
        ("visible ones and their pixels", "\x1b_Ga=d,d=A\x1b\\", true, true),
        ("the screen", "\x1b[2J", true, true),
        ("another screen", "\x1b[?1049h\x1b[?1049l", true, true),
        ("another placement", "\x1b_Ga=d,d=i,i=5,p=3\x1b\\", true, true),
        ("the image's", "\x1b_Ga=d,d=i,i=5\x1b\\", false, true),
        ("the image", "\x1b_Ga=d,d=I,i=5\x1b\\", false, false),
        ("a reset", "\x1bc", false, true),
        ("a new image", "\x1b_Gq=2,a=t,i=5,f=24,s=1,v=1;AQID\x1b\\", false, true),
    ] {
        let mut h = terminal();
        h.send(&format!("{}{}", image(5, 4, 1, 5), line(5, 0, 4)));
        let mut seen = Seen::of(&mut h);
        h.send(end);
        seen.update(&mut h);
        h.send(&format!("\x1b[9;1H{}", line(5, 0, 4)));
        seen.update(&mut h);
        assert_eq!(!values(&seen, 8).is_empty(), shows, "after deleting {case}");
        h.send(place);
        assert_eq!(h.replies.try_recv().unwrap().contains(";OK"), known, "{case}, placed again");
    }
}

/// Deleting what the cursor placed, with its pixels, spares those that text
/// still shows.
#[test]
fn an_image_that_text_shows_can_be_placed_again_after_its_other_one_went() {
    let mut h = terminal();
    let place = "\x1b_Ga=p,i=5,c=1,r=1\x1b\\";
    h.send(&format!("{}{}\r\n", image(5, 4, 1, 5), line(5, 0, 4)));
    assert_eq!(values(&Seen::of(&mut h), 0).len(), 4);
    h.send(&format!("{place}\x1b_Ga=d,d=A\x1b\\{place}"));
    assert_eq!(h.replies.try_iter().collect::<Vec<_>>(), ["\x1b_Gi=5;OK\x1b\\"; 2]);
}

#[test]
fn a_reset_ends_images_that_only_text_could_show() {
    let mut h = terminal();
    h.send(&format!("{}{}\x1bc", image(5, 4, 1, 5), line(6, 0, 4)));
    assert!(!h.term.has_placeholders(), "no text is left to read");
    h.send(&line(5, 0, 4));
    assert_eq!(values(&Seen::of(&mut h), 0), []);
}

#[test]
fn text_takes_the_room_of_whole_pictures_above_it() {
    let mut h = terminal();
    h.dimensions(80, 60);
    h.send(&image(8, 4, 1, 108));
    // 62 pictures of 1,040 cells leave room for 1,056.
    for value in 0..62 {
        h.send(&block(80, 13, value, ""));
    }
    h.send(&format!("{}{}", image(5, 80, 20, 105), text(5, 80, 20)));
    let mut seen = Seen::of(&mut h);
    let first = -isize::try_from(seen.history().len()).unwrap();
    let shown = |seen: &Seen, value| (first..60).filter(|&line| values(seen, line) == run(0..80, value)).count();
    assert_eq!(shown(&seen, 105), 20);
    let whole: Vec<_> = (0..62).map(|value| shown(&seen, value)).collect();
    // The 14th row is one too many. Beside the 13 below it, 46 pictures are
    // the most under three quarters.
    assert_eq!(whole, [vec![0; 16], vec![13; 46]].concat());
    // The oldest image has no cells to give, so it stays for its text.
    h.send(&line(8, 0, 4));
    seen.update(&mut h);
    assert_eq!(values(&seen, 59), run(0..4, 108));

    // Text above all pictures gets what room is left and takes nothing.
    let mut h = terminal();
    h.dimensions(80, 830);
    h.send(&format!("\x1b[2;1H{}\x1b[H{}", block(80, 13, 1, "").repeat(63), image(5, 80, 20, 105)));
    for (columns, shown) in [(17, 0), (16, 16), (17, 0)] {
        h.send(&format!("\x1b[H\x1b[K{}", line(5, 0, columns)));
        let seen = Seen::of(&mut h);
        assert_eq!((seen.line(0).len(), (1..820).filter(|&line| seen.line(line).len() == 80).count()), (shown, 819));
        h.publisher = Publisher::default();
    }
}

#[test]
fn a_region_that_scrolls_down_keeps_the_lowest_text() {
    let mut h = terminal();
    h.dimensions(1000, 70);
    // 66 rows of 1,000 are one too many. The upper ones were written last.
    h.send(&format!("{}\x1b[1;66r\x1b[H", image(5, 250, 66, 5)));
    let row = |row| line(5, row, 250).repeat(4);
    for at in (0..66).rev() {
        h.send(&format!("\x1b[H\x1bM\r{}", row(at)));
    }
    let seen = Seen::of(&mut h);
    let shown: Vec<_> = (0..66).filter(|&line| seen.line(line).len() == 1000).collect();
    assert_eq!(shown, (1..66).collect::<Vec<_>>());
}

#[test]
fn a_frame_of_new_images_does_not_push_out_its_own() {
    let mut h = terminal();
    // 12.8 MB each, so 12 fit. Text names a cell of each once all have come.
    let page = |id: u32| super::states::blank(&format!("q=2,a=T,U=1,c=80,r=200,i={id}"), 800, 4000);
    let frame = |ids: std::ops::Range<u32>| {
        let text: String = ids.clone().map(|id| line(id, 0, 1)).collect();
        [ids.map(page).collect(), "\x1b[H".into(), text].concat()
    };
    let mut seen = Seen::default();
    for ids in [1..9, 9..17, 17..25] {
        h.send(&frame(ids));
        seen.update(&mut h);
        assert_eq!(seen.line(0).len(), 8);
    }
}

#[test]
fn lines_that_are_gone_need_no_room() {
    let mut h = Harness::new();
    let config = Config { scrolling_history: 170, ..Config::default() };
    h.term = Term::new(config, &TermSize::new(200, 50), h.tap.listener.clone());
    // All 220 lines take 44,000 cells, and then those that replace them do.
    let page = (0..220).map(|n| line(5, n % 50, 200)).collect::<Vec<_>>().join("\r\n");
    h.send(&format!("{}{page}", image(5, 200, 50, 5)));
    let mut seen = Seen::of(&mut h);
    h.send(&format!("\r\n{page}"));
    seen.update(&mut h);
    assert!((-170..50).all(|line| seen.line(line).len() == 200));

    // Nor do they wait for an image.
    for _ in 0..3 {
        h.send(&(0..220).map(|_| line(6, 0, 1) + "\r\n").collect::<String>());
        seen.update(&mut h);
    }
    assert_eq!(lock(&h.tap.shared).images.waiting(), 219);
}

#[test]
fn placements_that_no_text_shows_do_not_pile_up() {
    let mut h = terminal();
    h.send(UPLOAD);
    let place = |name: u32| format!("\x1b_Gq=2,a=p,U=1,i=7,p={name},c=1,r=1\x1b\\");
    h.send(&place(0).repeat(100));
    assert_eq!(lock(&h.tap.shared).images.placed(), 1);
    h.send(&(1..=5000).map(place).collect::<String>());
    assert_eq!(lock(&h.tap.shared).images.placed(), 4096);
    h.send(&line(7, 0, 1).replace(PLACEHOLDER, &format!("\x1b[58;2;0;19;136m{PLACEHOLDER}")));
    assert_eq!(Seen::of(&mut h).line(0).len(), 1);
}

#[test]
fn clears_are_not_tracked_for_text() {
    let mut h = terminal();
    h.send(&format!("{}{}", image(5, 4, 1, 5), line(5, 0, 4)));
    assert_eq!(values(&Seen::of(&mut h), 0), run(0..4, 5));
    assert_eq!(lock(&h.tap.shared).images.newest_rows(), [0, 0]);
}

#[test]
fn a_new_width_leaves_text_to_be_read_again() {
    // 64,800 cells, and a picture of 960 before a session reads them again.
    let mut h = terminal();
    h.send(&image(5, 80, 200, 5));
    h.send(&(0..810).map(|n| line(5, n % 200, 80) + "\r\n").collect::<String>());
    h.capture();
    h.dimensions(40, 24);
    h.send(&block(40, 24, 1, ""));
    h.publisher = Publisher::default();
    let seen = Seen::of(&mut h);
    assert_eq!([values(&seen, -1), values(&seen, -2)], [run(0..40, 1), run(0..40, 5)]);

    let mut h = terminal();
    h.send(&format!("{}{}\x1b[5;1H{}", block(4, 1, 1, ""), image(5, 4, 1, 5), line(5, 0, 4)));
    h.capture();
    h.dimensions(100, 24);
    let picture = h.term.grid()[alacritty_terminal::index::Line(0)].row_stamp().0;
    assert_eq!(lock(&h.tap.shared).images.newest_rows(), [picture, 0], "clears are not tracked for text");
}

#[test]
fn an_image_whose_text_is_gone_makes_room_after_a_new_width() {
    let mut h = terminal();
    // 12.8 MB each, so 12 fit. When the first in the history has to go, others
    // that nobody sees go too.
    let page = |keys: &str| super::states::blank(&format!("q=2,a=T,{keys}"), 800, 4000);
    let (first, second) = (page("U=1,c=80,r=200,i=1"), page("U=1,c=80,r=200,i=2"));
    h.send(&[page("c=1,r=1"), first, second, "\r\n".repeat(30), line(1, 0, 1)].concat());
    h.capture();
    h.send(&format!("\r\x1b[2K{}", page("c=1,r=1")));
    h.capture();
    h.dimensions(100, 24);
    h.send(&page("c=1,r=1").repeat(9));
    h.send(&format!("\x1b[20;1H{}\r\n{}", line(1, 0, 1), line(2, 0, 1)));
    h.publisher = Publisher::default();
    let seen = Seen::of(&mut h);
    assert_eq!([19, 20].map(|at| seen.line(at).len()), [0, 1], "only the image that no text has shown is kept for it");
}

#[test]
fn no_line_waits_for_an_image_after_a_reset_or_a_new_width() {
    let waiting = |h: &Harness| lock(&h.tap.shared).images.waiting();
    for (id, then) in [(5, 0), (0, 0)] {
        let mut h = terminal();
        h.send(&(line(id, 0, 1) + "\r\n").repeat(40));
        h.capture();
        assert_eq!(waiting(&h), if id == 0 { 0 } else { 40 }, "nothing can be sent as image 0");
        h.dimensions(100, 24);
        assert_eq!(waiting(&h), then);
        h.capture();
        h.send("\x1bc");
        assert_eq!(waiting(&h), then);
    }
}
