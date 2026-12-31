//! Every command and publication against the stores that make it hardest, by
//! the instructions of this thread.

use super::costs::cost_of;
use super::seen::terminal;
use super::states::{block, sent};
use super::text::{colour, image, line};
use super::*;
use crate::terminal::placeholders::PLACEHOLDER;

/// The lines of the history and the screen.
const LINES: u32 = 2_024;
/// As many lines of WIDTH cells as a full screen of images has room for.
const MANY: u32 = 1_900;
const WIDTH: u32 = 32;

/// Text that shows an image, or its placements 1 to COUNT, a cell each.
fn placements(count: u32) -> (String, u32) {
    let cell = |p: u32| format!("\x1b[58;2;0;{};{}m{PLACEHOLDER}", p >> 8, p & 255);
    (colour(7) + &(1..=count).map(cell).collect::<String>() + "\x1b[39;59m\r\n", count.div_ceil(80))
}

/// A full history: END at its top and just above the prompt, and between
/// them LINES that the image SHOWN, 5 or 6, may show.
fn history(first: &str, (end, height): &(String, u32), shown: u32, lines: u32) -> Harness {
    let mut h = terminal();
    h.term.set_options(Config { scrolling_history: LINES as usize - 24, ..Config::default() });
    h.dimensions(80, 24);
    // The images of FIRST are the oldest, so they are the first to go.
    h.send(&(first.to_owned() + &image(5, WIDTH, 1, 1) + "\x1b_Gq=2,a=t,i=6,f=24,s=1,v=1;AQID\x1b\\"));
    let plain = "\r\n".repeat((LINES - lines - 2 * height - 1) as usize);
    h.send(&(end.clone() + &(line(shown, 0, WIDTH) + "\r\n").repeat(lines as usize) + &plain + end));
    h.capture();
    h
}

type Store = (&'static str, u32, fn(bool) -> Harness);

/// What is stored, the image to work on, and how to make a little or as much
/// as there can be of it.
const STORES: [Store; 6] = [
    ("one image on many lines", 5, |full| history("", &(String::new(), 0), 5, if full { MANY } else { 40 })),
    ("one image far apart", 7, |full| {
        history(&image(7, 1, 1, 2), &(line(7, 0, 1) + "\r\n", 1), 5, if full { MANY } else { 40 })
    }),
    ("many images far apart", 1_000, |full| {
        let (count, lines) = if full { (3_900, MANY) } else { (40, 40) };
        let ids = 1_000..1_000 + count;
        let icons = ids.clone().map(|id| line(id, 0, 1)).collect::<String>() + "\r\n";
        history(&ids.map(|id| image(id, 1, 1, 2)).collect::<String>(), &(icons, count.div_ceil(80)), 5, lines)
    }),
    ("4,096 placements of one image", 7, |full| {
        let (count, lines) = if full { (4_095, MANY) } else { (40, 40) };
        let place = |p| format!("\x1b_Gq=2,a=p,U=1,i=7,p={p},c=1,r=1\x1b\\");
        let places: String = (1..=count).map(place).collect();
        history(&format!("{UPLOAD}\x1b[?1049h{places}\x1b[?1049l{places}"), &placements(count), 5, lines)
    }),
    ("many waiting lines", 6, |full| history("", &(String::new(), 0), 6, if full { MANY } else { 40 })),
    ("many pictures at the cursor", 1_000, |full| {
        let mut h = history("", &(String::new(), 0), 5, 0);
        let picture = |id| block(32, 1, 1, &format!(",i={id}")) + "\r\n";
        h.send(&(1_000..if full { 3_000 } else { 1_040 }).map(picture).collect::<String>());
        h.capture();
        h
    }),
];

/// What a cost may grow by, in instructions: for each cell and placement that
/// ends, and for each line and what is stored on it.
#[derive(Clone, Copy)]
struct Grows {
    ended: u64,
    stored: u64,
}

const NOT: Grows = Grows { ended: 0, stored: 0 };
const ENDS: Grows = Grows { ended: 5_000, stored: 0 };
/// One look at everything.
const WALK: Grows = Grows { ended: 0, stored: 300 };
/// The lines are read and sent again.
const READS: Grows = Grows { ended: 0, stored: 5_000 };

type Step = (&'static str, bool, Grows, Grows, fn(&mut Harness, u32));

fn repeat(h: &mut Harness, stream: impl Fn(u32) -> String) {
    h.send(&(0..100).map(stream).collect::<String>());
}

/// What is done, whether that leaves the store as it was for the next one, and
/// how its cost and that of the publication after it may grow. Names from
/// 9,000 are new.
const STEPS: [Step; 14] = [
    ("100 a=T", true, NOT, WALK, |h, _| repeat(h, |_| block(2, 1, 3, ",i=9,p=1,C=1"))),
    ("100 a=p", true, NOT, WALK, |h, _| repeat(h, |n| format!("\x1b_Gq=2,a=p,i=6,p={},c=1,r=1,C=1\x1b\\", 9_000 + n))),
    ("100 a=d", true, ENDS, WALK, |h, _| repeat(h, |_| "\x1b_Gq=2,a=d\x1b\\".into())),
    ("100 times the other screen", true, NOT, WALK, |h, _| {
        repeat(h, |_| "\x1b[?1049h\x1b_Gq=2,a=p,i=6,p=1,c=1,r=1\x1b\\\x1b[?1049l".into());
    }),
    ("a key", true, NOT, NOT, |h, _| h.send("x")),
    ("a session that attaches", true, NOT, READS, |h, _| h.publisher = Publisher::default()),
    ("100 a=p,U=1", false, ENDS, READS, |h, i| {
        repeat(h, |n| format!("\x1b_Gq=2,a=p,U=1,i={i},p={},c=1,r=1\x1b\\", 9_000 + n));
    }),
    ("a=d by i", false, ENDS, READS, |h, i| h.send(&format!("\x1b_Gq=2,a=d,d=i,i={i}\x1b\\"))),
    ("100 a=d by p", false, NOT, WALK, |h, i| repeat(h, |n| format!("\x1b_Gq=2,a=d,d=i,i={i},p={}\x1b\\", n + 1))),
    ("an upload under its id", false, ENDS, READS, |h, i| {
        h.send(&sent(&format!("q=2,a=t,i={i},f=24,s=1,v=1"), &[1; 3]));
    }),
    ("a picture without room", false, ENDS, READS, |h, _| h.send(&block(80, 100, 1, ",i=9"))),
    ("a reset", false, Grows { ended: 5_000, stored: 1_000 }, WALK, |h, _| h.send("\x1bc")),
    ("a line that takes the oldest", false, NOT, WALK, |h, _| h.send("cargo build\r\n")),
    ("a new width", false, Grows { ended: 0, stored: 2_500 }, READS, |h, _| h.dimensions(79, 24)),
];

struct Costs {
    /// Of what is done and of the publication after it.
    spent: [u64; 2],
    /// Cells and placements that ended, and the lines with all there were.
    ended: u64,
    stored: u64,
}

fn costs(h: &mut Harness, image: u32, run: fn(&mut Harness, u32)) -> Costs {
    let kept = |h: &Harness| {
        let images = &lock(&h.tap.shared).images;
        (images.placed() + images.cells() + images.waiting() * WIDTH as usize) as u64
    };
    let before = kept(h);
    let done = cost_of(|| run(h, image));
    let ended = before.saturating_sub(kept(h));
    let sent = cost_of(|| drop(h.capture()));
    Costs { spent: [done, sent], ended, stored: before.max(kept(h)) + u64::from(LINES) }
}

fn table((_, image, store): Store) -> [(Step, [Costs; 2]); 14] {
    let mut stores = [None, None];
    STEPS.map(|step| {
        let costs = [0, 1].map(|full| {
            let mut h = stores[full].take().unwrap_or_else(|| store(full == 1));
            let costs = costs(&mut h, image, step.4);
            stores[full] = step.1.then_some(h);
            costs
        });
        (step, costs)
    })
}

/// A command costs the cells it takes and ends. A publication costs a look at
/// what is stored, or the lines it sends, and neither is multiplied by the
/// images or by the lines between two showings of one.
#[test]
fn nothing_costs_more_than_it_changes_or_one_look_at_what_is_stored() {
    // Not on threads: they would wait for the allocator's lock, which takes
    // instructions, and under load tens of thousands.
    let rows = STORES.into_iter().flat_map(|store| table(store).map(|row| (store.0, row)));
    let over: Vec<_> = rows
        .filter_map(|(store, ((step, _, done, sent, _), [few, many]))| {
            let most = [(done, few.spent[0]), (sent, few.spent[1])]
                .map(|(grows, few)| few * 2 + 10_000 + grows.ended * many.ended + grows.stored * many.stored);
            let row = format!("{store:30} {step:28} {:?}, then {:?}, at most {most:?}", few.spent, many.spent);
            eprintln!("{row}");
            (0..2).any(|i| many.spent[i] > most[i]).then_some(row)
        })
        .collect();
    assert!(over.is_empty(), "instructions to do and to publish it:\n{}", over.join("\n"));
}
