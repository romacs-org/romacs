use super::*;
use crate::terminal::projection::Projection;
use crate::terminal::proto::{Damage, Incoming, State, VERSION, kind};
use crate::terminal::publication::{Publisher, Wanted};
use alacritty_terminal::grid::Dimensions;
use alacritty_terminal::term::{Config, test::TermSize};
use std::sync::mpsc;

#[cfg(target_os = "linux")]
#[path = "image_costs.rs"]
mod costs;
#[path = "image_random.rs"]
mod random;
#[cfg(target_os = "linux")]
#[path = "image_scaling.rs"]
mod scaling;
#[path = "image_seen.rs"]
mod seen;
#[path = "image_states.rs"]
mod states;
#[path = "image_streams.rs"]
mod streams;
#[path = "image_text.rs"]
mod text;

const UPLOAD: &str = "\x1b_Gq=2,a=t,i=7,f=24,s=1,v=1,m=0;AQID\x1b\\";
const PLACE: &str = "\x1b_Gq=2,a=p,i=7,p=1,x=0,y=0,w=1,h=1,c=1,r=1,C=1\x1b\\";
const DELETE: &str = "\x1b_Gq=2,a=d,d=i,i=7,p=1\x1b\\";
const DROP: &str = "\x1b_Gq=2,a=d,d=I,i=7\x1b\\";
const END: &str = "\x1b[?2026l";

#[derive(Clone)]
struct Replies(mpsc::Sender<String>);

impl EventListener for Replies {
    fn send_event(&self, event: Event) {
        if let Event::PtyWrite(reply) = event {
            self.0.send(reply).unwrap();
        }
    }
}

const CELL: [u32; 2] = [10, 20];

struct Harness {
    tap: Tap<Replies>,
    parser: Processor,
    term: Term<Replies>,
    replies: mpsc::Receiver<String>,
    publisher: Publisher,
}

impl Harness {
    fn new() -> Self {
        let (tx, replies) = mpsc::channel();
        let listener = Replies(tx);
        let term = Term::new(Config::default(), &TermSize::new(8, 3), listener.clone());
        let tap = Tap::new(None, Shared::default(), listener);
        lock(&tap.shared).cell = CELL;
        Self { tap, parser: Processor::new(), term, replies, publisher: Publisher::default() }
    }

    fn send(&mut self, s: &str) {
        self.tap.parse(&mut self.parser, &mut self.term, s.as_bytes());
    }

    fn capture(&mut self) -> Option<Damage> {
        self.capture_wanted(true)
    }

    fn capture_wanted(&mut self, history: bool) -> Option<Damage> {
        let state = State {
            columns: u16::try_from(self.term.columns()).unwrap(),
            rows: u16::try_from(self.term.screen_lines()).unwrap(),
            running: true,
            mode: self.term.mode().bits(),
            ..State::default()
        };
        let alt = self.term.mode().contains(TermMode::ALT_SCREEN);
        let revision = self.publisher.sent() + 1;
        let wanted = Wanted { history, placeholders: self.term.has_placeholders() };
        self.publisher.capture(self.term.grids_mut(), alt, wanted, state, revision, &mut lock(&self.tap.shared).images)
    }

    fn resize(&mut self, columns: usize) {
        self.dimensions(columns, 3);
    }

    fn dimensions(&mut self, columns: usize, rows: usize) {
        let lineage = lock(&self.tap.shared).resize(&mut self.term, TermSize::new(columns, rows), CELL);
        let (primary, alternate) = self.term.grids_mut();
        self.publisher.resized(lineage, primary, alternate);
    }
}

fn roundtrip(damage: Damage) -> Damage {
    transfer(damage).0
}

fn transfer(damage: Damage) -> (Damage, usize) {
    let mut size = 0;
    let mut incoming = None;
    let mut result = None;
    assert!(damage.write_frames(|kind, bytes| {
        size += romacs_record::record::HEADER + bytes.len();
        match kind {
            kind::DAMAGE => incoming = Some(Incoming::start(bytes, VERSION).unwrap()),
            kind::PIXELS => incoming.as_mut().unwrap().pixels(bytes).unwrap(),
            kind::ROWS => incoming.as_mut().unwrap().push(bytes).unwrap(),
            kind::COMMIT => result = Some(incoming.take().unwrap().finish().unwrap()),
            _ => panic!("unexpected frame"),
        }
        true
    }));
    (result.unwrap(), size)
}

fn split_stream(stream: &str, split: usize) -> Harness {
    let mut h = Harness::new();
    feed_split(&mut h, stream, split);
    h
}

fn feed_split(h: &mut Harness, stream: &str, split: usize) {
    if split == 0 {
        for byte in stream.as_bytes().chunks(1) {
            h.tap.parse(&mut h.parser, &mut h.term, byte);
        }
    } else {
        h.send(&stream[..split]);
        h.send(&stream[split..]);
    }
}

#[test]
fn yazi_direct_and_shared_memory_probes_finish_before_da1() {
    let stream = concat!(
        "\x1b_Gi=278941603,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\",
        "\x1b_Gi=916472805,s=1,v=1,a=q,t=s,f=24,S=3;L3lhemktWEVSUjNHV0VVWllMSFVVT0M1V0ozS0lF\x1b\\",
        "\x1b[0c"
    );
    for split in 0..=stream.len() {
        let mut h = split_stream(stream, split);
        let replies: Vec<_> = h.replies.try_iter().collect();
        assert_eq!(replies.len(), 3);
        assert_eq!(replies[0], "\x1b_Gi=278941603;OK\x1b\\");
        assert!(replies[1].starts_with("\x1b_Gi=916472805;ENOTSUP"));
        assert_eq!(replies[2], "\x1b[?62;22c");
        assert!(h.capture().unwrap().pixels.uploads.is_empty());
    }
}

#[test]
fn recorded_yazi_placements_use_their_own_cursor_and_signed_z() {
    let mut h = Harness::new();
    h.resize(100);
    h.send("\x1b[?1049h");
    let chunk = "/wAA".repeat(1024);
    h.send(&format!("\x1b_Gq=2,a=t,i=2597557,f=24,s=574,v=383,m=1;{chunk}\x1b\\"));
    h.send(&format!("\x1b_Gm=1;{chunk}\x1b\\").repeat(574 * 383 / 1024 - 1));
    h.send(&format!("\x1b_Gm=0;{}\x1b\\", "/wAA".repeat(574 * 383 % 1024)));
    let stream = concat!("\x1b[?25;2026h", include_str!("yazi-placements.ansi"), "\x1b[?2026l");
    for split in 0..=stream.len() {
        h.send("\x1b[2J\x1b[H");
        feed_split(&mut h, stream, split);
        let damage = h.capture().unwrap();
        let grid = &damage.grids[0];
        assert!(grid.alternate);
        assert_eq!(grid.cursor_column, 97);
        let cells = &grid.images[&grid.screen[1]];
        assert_eq!(cells.len(), 28);
        for (i, cell) in cells.iter().enumerate() {
            assert_eq!(cell.column, 70 + i);
            assert_eq!(cell.source, [u32::try_from(i).unwrap() * 14, 0, 14, 34]);
        }
    }
    h.send("\x1b_Gq=2,a=d,d=I,i=2597557\x1b\\");
    assert_eq!(h.capture().unwrap().pixels.retired.len(), 1);
    assert!(h.replies.try_recv().is_err());
}

#[test]
fn placement_z_must_fit_a_signed_word() {
    let mut h = Harness::new();
    h.send(UPLOAD);
    for z in ["-2147483648", "0", "2147483647", "2147483648", "-2147483649", "-", "3.5"] {
        h.send(&PLACE.replace("q=2,", "").replace("C=1", &format!("z={z},C=1")));
        assert_eq!(h.replies.try_recv().unwrap().contains(";OK"), z.parse::<i32>().is_ok(), "{z}");
    }
}

#[test]
fn synchronized_timeout_exit_and_overflow_replay_once() {
    for exit in [true, false] {
        let mut h = Harness::new();
        h.send(&format!(
            "{UPLOAD}\x1b[?02026h\x1b[2;3H{PLACE}\x1b[?2026h{END}\x1b[?2026h\x1b[3;4H{}",
            PLACE.replace("p=1", "p=2")
        ));
        assert_eq!(h.term.grid().cursor.point.column.0, 2);
        if !exit {
            h.tap.until = Some(Instant::now());
        }
        h.tap.release(&mut h.parser, &mut h.term, exit);
        let damage = h.capture().unwrap();
        assert_eq!(damage.grids[0].images.len(), 2);
        assert_eq!(h.tap.held(), 0);
        assert!(h.tap.deadline().is_none());
    }
    let mut h = Harness::new();
    h.send("\x1b[?2026h");
    h.send(&"\0".repeat(MAX_HELD));
    h.send(&format!("{UPLOAD}{PLACE}"));
    assert_eq!(h.capture().unwrap().pixels.uploads.len(), 1);
}

#[test]
fn image_only_damage_preserves_wide_text_links_and_trailing_placeholders() {
    let mut h = Harness::new();
    let mut projection = Projection::default();
    h.send(&format!("{UPLOAD}\x1b]8;;https://example.org\x07\x1b[4m界a\u{301}\x1b]8;;\x07\x1b[0m\x1b[1;2H"));
    projection.apply(roundtrip(h.capture().unwrap())).unwrap();
    let original = projection.text(false);
    h.send(PLACE);
    let (delta, pixels) = projection.apply(roundtrip(h.capture().unwrap())).unwrap();
    assert_eq!(pixels.uploads[0].rgba, [1, 2, 3, 255]);
    assert!(projection.text(false).starts_with("  a\u{301}"));
    assert_eq!(delta[0].images[0].byte, 1);
    assert_eq!(delta[0].links[0].bytes.start, 2);
    h.send(&format!("\x1b[1;3H{PLACE}\x1b[1;8H{}\x1b[H", PLACE.replace("p=1", "p=2")));
    let (delta, pixels) = projection.apply(roundtrip(h.capture().unwrap())).unwrap();
    assert!(pixels.uploads.is_empty());
    assert_eq!(delta[0].images[1].byte, 8);
    assert_eq!(delta[0].links[0].bytes, 0..3);
    assert!(projection.text(false).starts_with("界      \n"));
    h.send(DROP);
    let (_, pixels) = projection.apply(roundtrip(h.capture().unwrap())).unwrap();
    assert_eq!(pixels.retired.len(), 1);
    assert_eq!(projection.text(false), original);
}

#[test]
fn clear_uses_the_rows_visible_at_the_escape() {
    for (order, survives) in [("\x1b[2J\x1b[S", false), ("\x1b[S\x1b[2J", true)] {
        let mut h = Harness::new();
        h.send(&format!("{UPLOAD}x{PLACE}{order}"));
        let damage = h.capture().unwrap();
        assert_eq!(!damage.pixels.uploads.is_empty(), survives);
        if survives {
            h.send("\x1b[3J");
            assert_eq!(h.capture().unwrap().pixels.retired.len(), 1);
        }
    }
    let mut h = Harness::new();
    h.send(&format!("{UPLOAD}{PLACE}\x1b[?1049h{PLACE}\x1b[?1049l\x1b[?1049h"));
    assert!(h.capture().unwrap().pixels.uploads.is_empty());
    h.send("\x1b[?1049l");
    assert_eq!(h.capture().unwrap().pixels.uploads.len(), 1);
    h.send("\x1bc");
    assert_eq!(h.capture().unwrap().pixels.retired.len(), 1);
}

#[test]
fn resize_uses_only_unambiguous_surviving_columns() {
    let mut h = Harness::new();
    h.send(&format!("{UPLOAD}abcdef\x1b[1;6H{PLACE}\x1b[1;8H{}", PLACE.replace("p=1", "p=2")));
    h.resize(4);
    let narrow = h.capture().unwrap();
    let slices = &narrow.grids[0].images;
    assert_eq!(slices.len(), 1);
    assert_eq!(slices.values().next().unwrap()[0].column, 1);
    h.resize(8);
    assert_eq!(h.capture().unwrap().grids[0].images.values().next().unwrap()[0].column, 5);
    h.send(&format!("\x1b[H\x1b[@\x1b[1;3H{PLACE}"));
    h.resize(6);
    assert!(h.capture().unwrap().grids[0].images.is_empty());
}

#[test]
fn retained_deletion_republishes_the_suffix_from_its_rank() {
    let mut h = Harness::new();
    let mut projection = Projection::default();
    h.send(&"x\r\n".repeat(100));
    h.send(&format!("{UPLOAD}{PLACE}"));
    h.send(&"line\r\n".repeat(9902));
    projection.apply(roundtrip(h.capture().unwrap())).unwrap();
    assert!(h.capture().is_none());
    let start = Instant::now();
    h.send(DELETE);
    let damage = h.capture().unwrap();
    assert_eq!((damage.grids[0].keep_history, damage.grids[0].history.len()), (100, 9900));
    let (decoded, bytes) = transfer(damage);
    let (_, pixels) = projection.apply(decoded).unwrap();
    let elapsed = start.elapsed();
    assert!(projection.text(false).lines().nth(100).is_some_and(|s| s == "line"));
    assert_eq!(pixels.retired.len(), 1);
    eprintln!("9,900 rows: {bytes} bytes, capture through projection {elapsed:?}");
}

#[test]
fn malformed_oversized_and_unfinished_uploads_never_replace_a_raster() {
    let mut h = Harness::new();
    h.send(&format!("{UPLOAD}{PLACE}"));
    let first = h.capture().unwrap().pixels.uploads[0].key;
    for command in [
        "a=t,i=7,f=24,s=1,v=1;AQI=",
        "a=t,i=7,f=24,s=1,v=1;AQIDBA==",
        "a=t,i=7,f=24,s=1,v=1;!!!!",
        "a=t,i=7,f=24,s=10001,v=1;AQID",
        "a=t,i=7,f=32,s=10000,v=10000,m=1;AAAA",
        "a=t,i=7,f=32,s=4294967295,v=2;AAAA",
        "a=t,i=7,f=32,s=4294967295,v=4294967295;AAAA",
        "a=t,i=7,s=8000,v=5000;!!!!",
        "a=T,i=7,s=2,v=1;AQIDBA==",
        "a=T,i=7,s=1,v=1,c=5000;AQIDBA==",
        "a=t,i=7,f=100,s=1,v=1;AQID",
        "a=p,i=7,p=2,x=4294967295,y=0,w=2,h=1,c=1,r=1,C=1",
        "a=d,d=c,i=7",
        &format!("a=t,i=7,s=1,v=1,{};AAAA", "x".repeat(1025)),
        &format!("a=t,i=7,s=10000,v=1,m=1;{}", "A".repeat(131_076)),
    ] {
        h.send(&format!("\x1b_G{command}\x1b\\"));
        let reply = h.replies.try_recv().unwrap();
        assert!(reply.starts_with("\x1b_Gi=7") && !reply.contains(";OK"), "{command}");
        assert!(!command.ends_with(";!!!!") || reply.contains("EINVAL"), "{command}: {reply}");
        assert!(h.capture().is_none());
    }
    let start = "\x1b_Gq=2,a=t,i=7,f=24,s=2,v=1,m=1;AAAA\x1b\\";
    h.send(&format!("{start}\x1b_Gm=0;!\x1b\\"));
    assert!(h.replies.try_recv().is_err());
    h.send(&format!("{start}\x1b_Gq=2,a=d,d=i,i=9\x1b\\"));
    assert!(h.tap.deadline().is_none());
    h.send(start);
    let deadline = h.tap.deadline().unwrap();
    lock(&h.tap.shared).images.expire(deadline, false);
    h.send("\x1b_Gm=0;AQID\x1b\\");
    assert!(h.replies.try_recv().is_err());
    h.publisher = Publisher::default();
    assert_eq!(h.capture().unwrap().pixels.uploads[0].key, first);
    h.send(start);
    h.tap.release(&mut h.parser, &mut h.term, true);
    assert!(h.tap.deadline().is_none());
}

#[test]
fn rejected_pixels_and_retirements_leave_the_prior_revision_usable() {
    let mut h = Harness::new();
    let mut projection = Projection::default();
    h.send(&format!("{UPLOAD}{PLACE}"));
    let first = h.capture().unwrap();
    let mut frames = Vec::new();
    assert!(first.clone().write_frames(|kind, bytes| {
        frames.push((kind, bytes.to_vec()));
        true
    }));
    assert_eq!(frames.iter().map(|x| x.0).collect::<Vec<_>>(), [kind::DAMAGE, kind::PIXELS, kind::ROWS, kind::COMMIT]);
    let mut incoming = Incoming::start(&frames[0].1, VERSION).unwrap();
    assert!(incoming.push(&frames[2].1).is_err());
    assert!(incoming.pixels(&[0; 5]).is_err());
    incoming.pixels(&[0; 3]).unwrap();
    assert!(incoming.finish().is_err());
    let key = first.pixels.uploads[0].key;
    projection.apply(roundtrip(first)).unwrap();
    h.send(&format!("\x1b[2;1H{PLACE}"));
    let next = h.capture().unwrap();
    let mut bad = next.clone();
    bad.pixels.retired.push(key);
    assert!(projection.apply(bad).is_err());
    let mut bad = next.clone();
    bad.grids[0].images.values_mut().next().unwrap()[0].source[0] = 2;
    assert!(projection.apply(bad).is_err());
    projection.apply(next.clone()).unwrap();
    h.send(DELETE);
    let mut deletion = h.capture().unwrap();
    let retired = std::mem::take(&mut deletion.pixels.retired);
    projection.apply(deletion.clone()).unwrap();
    let mut retirement = deletion;
    retirement.grids.clear();
    retirement.base = retirement.state.revision;
    retirement.state.revision += 1;
    retirement.pixels.retired = retired;
    let (deltas, pixels) = projection.apply(roundtrip(retirement)).unwrap();
    assert!(deltas.is_empty());
    assert_eq!(pixels.retired, [key]);
}

fn large_preview(h: &mut Harness, value: u8) {
    use base64::{Engine, engine::general_purpose::STANDARD};

    let chunk = STANDARD.encode([value; 3072]);
    h.send(&format!("\x1b_Gq=2,a=t,i=7,f=32,s=2048,v=1024,m=1;{chunk}\x1b\\"));
    let more = format!("\x1b_Gm=1;{chunk}\x1b\\");
    for _ in 1..(8 << 20) / 3072 {
        h.send(&more);
    }
    let final_chunk = STANDARD.encode([value; (8 << 20) % 3072]);
    h.send(&format!("\x1b_Gm=0;{final_chunk}\x1b\\{PLACE}"));
}

#[test]
fn replacement_charges_the_reader_until_it_releases_its_pixels() {
    let mut h = Harness::new();
    let mut projection = Projection::default();
    large_preview(&mut h, 1);
    let sending = h.capture().unwrap();
    assert_eq!(lock(&h.tap.shared).images.used().0, 8 << 20);
    large_preview(&mut h, 2);
    let (_, old) = projection.apply(roundtrip(sending)).unwrap();
    assert_eq!(lock(&h.tap.shared).images.used().0, 8 << 20);
    let replacement = h.capture().unwrap();
    let mut too_big = crate::terminal::wire_images::Pixels::default();
    let descriptor =
        romacs_vm::TerminalRaster { key: replacement.pixels.uploads[0].key, width: 10000, height: 4000, rgba: vec![] };
    too_big.uploads.push(std::sync::Arc::new(descriptor));
    assert!(projection.has_room(&too_big, false).is_err());
    assert!(projection.has_room(&too_big, true).is_ok(), "A_SESSION_THAT_STARTS_ANEW_KEEPS_NOTHING");
    too_big.retired.clone_from(&replacement.pixels.retired);
    assert!(projection.has_room(&too_big, false).is_ok());
    projection.has_room(&replacement.pixels, false).unwrap();
    let (_, new) = projection.apply(roundtrip(replacement)).unwrap();
    let overlap = new.uploads[0].rgba.len() + old.uploads[0].rgba.len();
    assert_eq!(overlap, 16 << 20);
    assert_eq!((old.uploads[0].rgba[0], new.uploads[0].rgba[0]), (1, 2));
    // All the bytes a terminal may keep, in one upload.
    h.send(&states::blank("a=t,i=9", 8000, 5000));
    assert!(h.replies.try_recv().unwrap().contains(";OK"));
    assert_eq!(h.capture().unwrap().pixels.retired, [new.uploads[0].key]);
    assert_eq!(lock(&h.tap.shared).images.used().0, 160_000_000);
}

#[test]
fn uppercase_deletes_free_only_the_selected_images() {
    let mut h = Harness::new();
    let other = UPLOAD.replace("i=7", "i=8");
    h.send(&format!("{UPLOAD}{other}{PLACE}"));
    let first = h.capture().unwrap().pixels.uploads[0].key;
    h.send("\x1b_Ga=d,d=a\x1b\\");
    assert_eq!(h.capture().unwrap().pixels.retired, [first]);
    h.send(PLACE);
    assert_eq!(h.capture().unwrap().pixels.uploads[0].key, first);
    h.send("\x1b_Ga=d,d=A\x1b\\");
    assert_eq!(h.capture().unwrap().pixels.retired, [first]);
    let place = PLACE.replace("q=2,", "");
    h.send(&place);
    assert!(h.replies.try_recv().unwrap().contains("ENOENT"));
    h.send("\x1b_Ga=d,d=I,i=8,p=2\x1b\\");
    h.send(&place.replace("i=7", "i=8"));
    assert!(h.replies.try_recv().unwrap().contains(";OK"));
    assert_eq!(h.capture().unwrap().pixels.uploads.len(), 1);
}

#[test]
fn refused_uploads_and_idless_continuations_are_silent() {
    let mut h = Harness::new();
    for header in ["q=2,a=t,i=7,f=32,s=10000,v=5000", "a=T,f=100", "a=t,f=24,s=1,v=4"] {
        h.send(&format!("\x1b_G{header},m=1;AAAA\x1b\\"));
        h.send(&"\x1b_Gm=1;AAAA\x1b\\".repeat(3));
        h.send("\x1b_Gm=0;AAAA\x1b\\");
        assert!(h.replies.try_recv().is_err(), "{header}");
    }
}

#[test]
fn chunk_deadline_follows_progress() {
    let h = Harness::new();
    let mut side = lock(&h.tap.shared);
    let at = Instant::now();
    for (offset, piece) in [(0, &b"a=t,i=7,f=24,s=3,v=1,m=1;AQID"[..]), (20, b"m=1;BAUG"), (40, b"m=0;BwgJ")] {
        let outcome = side.images.execute(piece, view_of(&h.term, CELL), at + Duration::from_secs(offset), &mut true);
        if offset == 40 {
            assert_eq!(outcome.reply.as_deref(), Some("\x1b_Gi=7;OK\x1b\\"));
        }
    }
}

#[test]
fn resizing_the_alternate_screen_hides_images_past_its_edge_and_drops_those_above_it() {
    let mut h = Harness::new();
    h.dimensions(8, 4);
    let mut projection = Projection::default();
    h.send(&format!("\x1b[?1049h{UPLOAD}\x1b[1;2H{PLACE}\x1b[1;6H{}\x1b[4;1H", PLACE.replace("p=1", "p=2")));
    let (_, first) = projection.apply(roundtrip(h.capture().unwrap())).unwrap();
    h.dimensions(4, 4);
    let (deltas, pixels) = projection.apply(roundtrip(h.capture().unwrap())).unwrap();
    assert!(deltas[0].alternate_screen && pixels.retired.is_empty());
    assert_eq!(deltas[0].images.len(), 1);
    assert_eq!(deltas[0].images[0].byte, 1);
    h.dimensions(8, 4);
    let (deltas, _) = projection.apply(roundtrip(h.capture().unwrap())).unwrap();
    assert_eq!(deltas[0].images.iter().map(|cell| cell.byte).collect::<Vec<_>>(), [1, 5]);
    h.dimensions(8, 3);
    let (deltas, pixels) = projection.apply(roundtrip(h.capture().unwrap())).unwrap();
    assert!(deltas[0].alternate_screen);
    assert_eq!(pixels.retired, [first.uploads[0].key]);
    assert!(deltas[0].images.is_empty());
}

#[test]
fn clear_tracking_only_remembers_rows_that_could_have_images() {
    let mut h = Harness::new();
    h.send(&format!("{UPLOAD}{PLACE}\x1b[3;1H"));
    // Inspect the clear set just before the tap consumes it at a read boundary.
    let clears = b"x\x1b[2J".repeat(256);
    h.parser.advance(&mut h.term, &clears);
    let [main, _] = h.term.take_image_clears().unwrap();
    assert!(main.unwrap().len() <= h.term.screen_lines());
    h.send(DROP);
    h.parser.advance(&mut h.term, &clears);
    assert!(h.term.take_image_clears().is_none());
}

#[test]
fn unterminated_apc_or_dcs_still_arms_tap_sync_deadline_and_flushes_at_exit() {
    for prefix in ["\x1b_Gq=2,a=t,i=7,f=24,s=9,v=9,m=1;AAAA", "\x1bPq12"] {
        let mut h = Harness::new();
        h.dimensions(40, 4);
        h.send(prefix);
        h.send("\x1b[0m\r\n$ prompt \x1b[?2026hframe one");
        assert!(h.tap.deadline().is_some(), "missing deadline after {prefix:?}");
        assert!(h.parser.sync_timeout().sync_timeout().is_none(), "vte kept sync after {prefix:?}");
        h.send(" and typed text");
        h.tap.release(&mut h.parser, &mut h.term, true);
        let mut projection = Projection::default();
        projection.apply(roundtrip(h.capture().unwrap())).unwrap();
        assert!(
            projection.text(false).contains("$ prompt frame one and typed text"),
            "lost text after {prefix:?}: {:?}",
            projection.text(false)
        );
    }
}

#[test]
fn full_table_prunes_at_most_once_per_parse_or_release() {
    use std::fmt::Write;

    let mut h = Harness::new();
    h.term = Term::new(
        Config { scrolling_history: 1000, ..Config::default() },
        // All of it is visible, so no more goes than has to.
        &TermSize::new(128, 520),
        h.tap.listener.clone(),
    );
    h.send(UPLOAD);
    for row in 0..512 {
        let mut line = String::new();
        for col in 1..=128 {
            let p = row * 128 + col;
            let _ = write!(line, "\x1b[{col}G\x1b_Gq=2,a=p,i=7,p={p},x=0,y=0,w=1,h=1,c=1,r=1,C=1\x1b\\");
        }
        line.push_str("\r\n");
        h.send(&line);
    }
    let before = lock(&h.tap.shared).images.place_prunes();
    assert_eq!(before, 0, "a table that is not over its limit");
    let more = |base: usize| -> String {
        let mut batch = String::new();
        for k in 0..10 {
            let _ = write!(batch, "\x1b[{}G\x1b_Gq=1,a=p,i=7,p={},x=0,y=0,w=1,h=1,c=1,r=1,C=1\x1b\\", base % 100 + k, base + k);
        }
        batch
    };
    h.send(&more(900_001));
    assert!(h.replies.try_recv().is_err());
    assert_eq!(lock(&h.tap.shared).images.place_prunes(), before + 1);
    h.send(&format!("\x1b[?2026h{}", more(910_011)));
    h.tap.release(&mut h.parser, &mut h.term, true);
    assert!(h.replies.try_recv().is_err());
    assert_eq!(lock(&h.tap.shared).images.place_prunes(), before + 2);
}

#[test]
fn default_source_extent_uses_remaining_raster_and_refuses_edges() {
    let mut h = Harness::new();
    h.send(&format!("\x1b_Gq=2,a=t,i=7,f=24,s=4,v=3;{}\x1b\\", "A".repeat(48)));
    h.send("\x1b_Ga=p,i=7,p=1,c=1,r=1,C=1\x1b\\");
    let whole = h.replies.try_recv().unwrap();
    h.send("\x1b[1;2H\x1b_Ga=p,i=7,p=2,x=1,c=1,r=1,C=1\x1b\\");
    let rest = h.replies.try_recv().unwrap();
    assert_eq!((whole.as_str(), rest.as_str()), ("\x1b_Gi=7,p=1;OK\x1b\\", "\x1b_Gi=7,p=2;OK\x1b\\"));
    h.send("\x1b[1;3H\x1b_Ga=p,i=7,p=3,x=1,y=1,w=0,h=0,c=1,r=1,C=1\x1b\\");
    assert_eq!(h.replies.try_recv().unwrap(), "\x1b_Gi=7,p=3;OK\x1b\\");
    for bad in ["x=4", "x=5", "y=3", "y=4"] {
        h.send(&format!("\x1b_Ga=p,i=7,p=4,{bad},c=1,r=1,C=1\x1b\\"));
        assert!(h.replies.try_recv().unwrap().contains("EINVAL"), "{bad}");
    }
    let damage = h.capture().unwrap();
    let slices = &damage.grids[0].images[&damage.grids[0].screen[0]];
    assert_eq!(slices.len(), 3);
    assert_eq!(slices[0].source, [0, 0, 4, 3]);
    assert_eq!(slices[1].source, [1, 0, 3, 3]);
    assert_eq!(slices[2].source, [1, 1, 3, 2]);
}

#[test]
fn shared_screen_uploads_deduplicate_and_last_removal_still_retires() {
    let mut h = Harness::new();
    h.send("hi");
    assert!(h.capture().is_some());
    let other = UPLOAD.replace("i=7", "i=8");
    h.send(&format!("{UPLOAD}{other}{PLACE}\x1b[?1049h{PLACE}"));
    let first = h.capture().unwrap();
    assert_eq!(first.pixels.uploads.len(), 1);
    let key = first.pixels.uploads[0].key;
    h.send("\x1b_Gq=2,a=d,d=a\x1b\\");
    assert!(h.capture().unwrap().pixels.retired.is_empty());
    h.send("\x1b[?1049l\x1b_Gq=2,a=d,d=a\x1b\\");
    assert_eq!(h.capture().unwrap().pixels.retired, [key]);
    assert!(h.capture().is_none());
}

#[test]
fn resize_before_first_publication_sends_no_reflow_and_later_resize_still_does() {
    let mut h = seen::terminal();
    h.send(&"a line of ordinary output of a program\r\n".repeat(12_000));
    h.capture();
    h.publisher = Publisher::default();
    h.dimensions(100, 24);
    let first = h.capture_wanted(false).unwrap();
    assert!(first.grids[0].reflow.is_empty());
    let mut projection = Projection::default();
    projection.apply(roundtrip(first)).unwrap();
    h.dimensions(60, 24);
    let second = h.capture_wanted(true).unwrap();
    assert!(!second.grids[0].reflow.is_empty());
    projection.apply(roundtrip(second)).unwrap();
}
