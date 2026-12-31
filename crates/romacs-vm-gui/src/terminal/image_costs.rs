//! What placing, deleting and making room cost a terminal that shows many
//! images, by the instructions of this thread.

use super::seen::terminal;
use super::states::{blank, block, sent};
use super::*;
use crate::terminal::kitty::{MAX_CELLS, MAX_IMAGES};

const STEPS: u32 = 240;

type Sent<'a> = &'a dyn Fn(std::ops::Range<u32>) -> String;

/// One-cell placements with these names, 80 to a line.
fn placed(names: std::ops::Range<u32>) -> String {
    let place = |p| format!("\x1b_Gq=2,a=p,i=7,p={p},c=1,r=1,C=1\x1b\\");
    names.map(|p| place(p) + if p % 80 == 79 { "\r\n" } else { "\x1b[C" }).collect()
}

pub(super) fn cost_of(run: impl FnOnce()) -> u64 {
    let count = || romacs_vm::host::instruction_count().expect("no instruction counter on this thread");
    let before = count();
    run();
    count() - before
}

fn cost(h: &mut Harness, steps: u32, stream: &str) -> u64 {
    cost_of(|| h.send(stream)) / u64::from(steps)
}

/// What a character typed on a line of its own costs to send.
fn typed(h: &mut Harness) -> u64 {
    h.capture();
    let count = || romacs_vm::host::instruction_count().unwrap();
    let steps = (0..STEPS).map(|_| {
        h.send("x\x08");
        let before = count();
        assert!(h.capture().is_some());
        count() - before
    });
    steps.sum::<u64>() / u64::from(STEPS)
}

/// A picture of the rows given that shows nothing on a terminal made narrow:
/// it starts past the edge, or another covers the ten columns it has there.
#[test]
fn a_keystroke_does_not_pay_for_cells_a_narrow_terminal_hides() {
    for left in [40, 30] {
        let hidden = |rows: usize| {
            let mut h = terminal();
            h.dimensions(200, 300);
            h.send(&format!("\x1b[1;{}H{}", left + 1, block(200 - left, rows, 7, ",C=1")));
            h.dimensions(40, 300);
            if left < 40 {
                h.send(&format!("\x1b[1;{}H{}", left + 1, block(40 - left, rows, 7, ",C=1")));
            }
            h.send("\x1b[H");
            let sent = h.capture().unwrap().pixels.uploads.len();
            assert_eq!(sent, usize::from(left < 40), "only what is seen is sent");
            typed(&mut h)
        };
        let (few, many) = (hidden(10), hidden(300));
        // It looks once at each row, and at the ten columns.
        assert!(many < few * 6, "from column {left}: {few} instructions for 10 rows, then {many}");
    }
}

/// Which pictures a session has to have changes with them and with the lines
/// that are kept, not with a character or a new line.
#[test]
fn what_is_written_after_a_gallery_does_not_pay_for_it() {
    let after = |pictures: usize| {
        let mut h = terminal();
        for picture in 0..pictures {
            h.send(&(block(2, 1, u8::try_from(picture % 250).unwrap(), "") + "\r\n"));
        }
        h.send("$ ");
        let mut projection = Projection::default();
        projection.apply(roundtrip(h.capture().unwrap())).unwrap();
        let mut step = |input: &str| {
            let count = || romacs_vm::host::instruction_count().unwrap();
            let mut total = 0;
            for _ in 0..STEPS {
                h.send(input);
                let before = count();
                let damage = h.capture().unwrap();
                projection.has_room(&damage.pixels, damage.base == 0).unwrap();
                projection.apply(damage).unwrap();
                total += count() - before;
            }
            total / u64::from(STEPS)
        };
        [step("x\x08"), step("one more line\r\n")]
    };
    let (none, many) = (after(0), after(4_000));
    eprintln!("instructions a character and a line: {none:?} without pictures, {many:?} after 4,000");
    assert!((0..2).all(|i| many[i] * 2 < none[i] * 3), "{none:?} without pictures, {many:?} after 4,000");
}

/// With all of the table visible, the walk for more to end finds nothing, so
/// a pass makes it once. What could go is counted no further than it has to be.
#[test]
fn a_full_table_costs_each_placement_what_it_ends() {
    let images = |names: std::ops::Range<u32>| -> String {
        names.map(|p| block(1, 1, 7, ",C=1") + if p % 80 == 79 { "\r\n" } else { "\x1b[C" }).collect()
    };
    let limits: [(usize, &str, Sent); 2] = [(MAX_CELLS, UPLOAD, &placed), (MAX_IMAGES, "", &images)];
    for (full, first, sent) in limits {
        let full = u32::try_from(full).unwrap();
        let mut h = terminal();
        h.dimensions(80, 900);
        h.send(first);
        let room = cost(&mut h, full, &sent(0..full));
        let [short, long] = [full..full + STEPS, full + STEPS..full + 3 * STEPS].map(|names| cost(&mut h, 1, &sent(names)));
        let more = long.saturating_sub(short) / u64::from(STEPS);
        assert!(more < room * 2, "{full}: {room} instructions with room, then {more}");
    }
}

/// Drawing this canvas of 95 MB costs 2,000 million.
#[test]
fn a_canvas_there_is_no_room_for_is_not_drawn() {
    let mut h = terminal();
    h.send(&blank("q=2,a=t,i=1", 5000, 5000));
    lock(&h.tap.shared).cell = [40, 80];
    let spent = cost(&mut h, 1, "\x1b_Ga=p,i=1,c=80,r=93\x1b\\");
    assert!(h.replies.try_recv().unwrap().contains("E2BIG"));
    assert!(spent < 1_000_000, "{spent} instructions");
}

/// A picture takes the cells of one other or of a thousand placements. Beside
/// its own cells, ending those is little, and the other 64,000 cost nothing.
#[test]
fn making_room_among_many_placements_costs_what_ends() {
    let picture = "\x1b_Gq=2,a=p,i=7,c=80,r=13\x1b\\";
    let count = |h: &Harness| lock(&h.tap.shared).images.placed();
    let evicting = |older: &str| {
        let mut h = terminal();
        h.send(&format!("{UPLOAD}{older}"));
        let before = count(&h);
        // A pass for each. The first of them ends a quarter of the table.
        let spent: u64 = (0..48).map(|_| cost(&mut h, 1, picture)).sum();
        (before, before + 48 - count(&h), spent / 48)
    };
    let few = evicting(&picture.repeat(63));
    let many = evicting(&placed(0..u32::try_from(MAX_CELLS).unwrap()));
    assert_eq!([(few.0, few.1), (many.0, many.1)], [(63, 51), (65_536, 50_496)], "placements before and ended");
    assert!(many.2 < few.2 * 3, "{} instructions a picture among few, then {}", few.2, many.2);
}

/// A gallery written as text, in a full terminal: each picture costs about
/// what one at the cursor does, with the publication. Rows that wait for
/// pictures long gone cost the next ones nothing.
#[test]
fn a_full_terminal_shows_pictures_in_text_for_what_others_cost() {
    let gallery = |picture: &dyn Fn(u32) -> String| {
        let mut h = terminal();
        let count = || romacs_vm::host::instruction_count().expect("no instruction counter on this thread");
        let spent: Vec<u64> = (1..=200)
            .map(|id| {
                let sent = picture(id);
                let before = count();
                h.send(&sent);
                h.capture();
                count() - before
            })
            .collect();
        [70..135, 135..200].map(|some| spent[some].iter().sum::<u64>() / 65)
    };
    let direct = gallery(&|_| super::states::block(80, 13, 1, ""));
    let text = gallery(&|id| super::text::image(id, 80, 13, 1) + &super::text::text(id, 80, 13));
    eprintln!("instructions a picture: {direct:?} at the cursor, {text:?} in text");
    assert!(text[1] * 2 < direct[1] * 3, "{text:?} in text, {direct:?} at the cursor");
    assert!(text[1] * 10 < text[0] * 11, "{text:?} as the history grows");
}

/// Text that fills the table, and lines that wait for the image 6.
fn covered_by_text(lines: u32) -> Harness {
    let mut h = terminal();
    let text: String = (0..lines).map(|n| super::text::line(5, n % 200, 80) + "\r\n").collect();
    let waiting = (super::text::line(6, 0, 1) + "\r\n").repeat(lines as usize);
    h.send(&(super::text::image(5, 80, 200, 1) + &super::text::image(6, 1, 1, 1).replace("a=T,U=1", "a=t")));
    h.send(&(text + &waiting));
    h.capture();
    h
}

/// Each may change what all that text shows, but it is read once, for all of
/// them, when a session gets it.
#[test]
fn a_placement_for_text_does_not_look_for_the_text() {
    let place = |image: u32| format!("\x1b_Gq=2,a=p,U=1,i={image},p=2,c=1,r=1\x1b\\").repeat(2_000);
    for image in [5, 6] {
        let [few, many] = [10, 819].map(|lines| {
            let mut h = covered_by_text(lines);
            let spent = cost(&mut h, 2_000, &place(image));
            (spent, cost_of(|| drop(h.capture())))
        });
        eprintln!("image {image}: instructions a command and to publish: {few:?}, then {many:?}");
        assert!(many.0 * 2 < few.0 * 3, "image {image}: {} instructions a command, then {}", few.0, many.0);
    }
}

/// A line may name another missing image in each of its cells.
#[test]
fn a_wide_line_of_missing_images_costs_what_its_cells_do() {
    let publish = |columns: u32| {
        let mut h = terminal();
        h.dimensions(columns as usize, 24);
        h.send(&(1..=columns).map(|id| super::text::line(id, 0, 1)).collect::<String>());
        cost_of(|| drop(h.capture())) / u64::from(columns)
    };
    let (narrow, wide) = (publish(200), publish(4_000));
    assert!(wide * 2 < narrow * 3, "{narrow} instructions a cell, then {wide}");
}

/// A canvas that can never fit is refused without a look at the thousands of
/// small images, which a program may ask for as often.
#[test]
fn refusing_a_canvas_does_not_look_at_the_other_images() {
    let refused = |others: u32| {
        let mut h = terminal();
        lock(&h.tap.shared).cell = [40, 80];
        h.send(&(100..100 + others).map(|id| sent(&format!("q=2,a=t,f=24,s=1,v=1,i={id}"), &[1; 3])).collect::<String>());
        h.send(&blank("q=2,a=t,i=1", 5000, 5000));
        cost(&mut h, STEPS, &"\x1b_Gq=2,a=p,i=1,c=80,r=93\x1b\\".repeat(STEPS as usize))
    };
    let (few, many) = (refused(10), refused(4_000));
    assert!(many * 2 < few * 3, "{few} instructions, then {many}");
}
