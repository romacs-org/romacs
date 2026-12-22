//! The accelerated helper against a display of `browser-frames` over a
//! socketpair, played by the test.

use std::io::{Read, Write};
use std::os::fd::{AsFd, OwnedFd};

use romacs_record::Decoder;

use super::*;

/// No record, as [`unread`] gives them.
const NOTHING: [u16; 0] = [];

fn paint(page: u64) -> frame::Paint {
    frame::Paint { page, seq: 0, width: 4, height: 2, format: 0x3432_5241, modifier: 7, planes: vec![frame::Plane { stride: 16, offset: 0, size: 32 }] }
}

/// The display's end: greeted, and its decoder.
fn display(stream: &UnixStream) -> Decoder {
    let mut bytes = Vec::new();
    Hello { epoch: 0, pid: 1, classes: vec![frame_class()] }.record().encode_into(&mut bytes);
    (&*stream).write_all(&bytes).expect("hello");
    Decoder::default()
}

/// The kinds of the records the display has not read, but for the filler.
fn unread(stream: &UnixStream, decoder: &mut Decoder) -> Vec<u16> {
    stream.set_nonblocking(true).expect("nonblocking");
    let mut buffer = [0u8; 4096];
    while let Ok(count @ 1..) = romacs_record::channel::receive(stream, &mut buffer, &mut Vec::new()) {
        decoder.push(&buffer[..count]);
    }
    stream.set_nonblocking(false).expect("blocking");
    std::iter::from_fn(|| decoder.pop().expect("decode")).filter(|record| record.class == FRAME_CLASS).map(|record| record.kind).collect()
}

/// The display's next record, and the descriptors that came with it.
fn next(stream: &UnixStream, decoder: &mut Decoder) -> (Record, Vec<OwnedFd>) {
    let (mut buffer, mut fds) = ([0u8; 4096], Vec::new());
    loop {
        if let Some(record) = decoder.pop().expect("decode") {
            return (record, fds);
        }
        let count = romacs_record::channel::receive(stream, &mut buffer, &mut fds).expect("receive");
        assert_ne!(count, 0, "the helper closed");
        decoder.push(&buffer[..count]);
    }
}

fn ack(stream: &UnixStream, page: u64, seq: u64) {
    let mut bytes = Vec::new();
    romacs_record::record::encode(seq, FRAME_CLASS, frame::ACK, &frame::ack(page, seq), &mut bytes);
    (&*stream).write_all(&bytes).expect("ack");
}

#[test]
fn an_acked_paint_crosses_with_its_descriptors() {
    let (helper, theirs) = UnixStream::pair().expect("pair");
    let mut decoder = display(&theirs);
    let mut frames = Frames::new(helper).expect("frames");
    let display = std::thread::spawn(move || {
        // The hello and the paint may come in one receive.
        let (hello, early) = next(&theirs, &mut decoder);
        assert!(Hello::read(&hello).is_ok());
        let (record, fds) = next(&theirs, &mut decoder);
        let got = frame::Paint::decode(&record.payload).expect("paint");
        ack(&theirs, got.page, got.seq + 10);
        ack(&theirs, got.page, got.seq);
        (got, early.len() + fds.len())
    });
    let plane = std::fs::File::open("/dev/null").expect("a descriptor");
    assert_eq!(frames.paint(paint(3), &[plane.as_fd()]), Outcome::Acked);
    let (got, fds) = display.join().expect("display");
    assert_eq!((got.page, got.seq, got.modifier, fds), (3, 1, 7, 1));
    assert_eq!(frames.counts, Counts { sent: 1, acked: 1, dropped: 0 });
}

fn long_ago() -> Instant { Instant::now().checked_sub(Duration::from_secs(1)).expect("a host up for a second") }

/// A paint started now that waited for anything would wait past any test.
fn far_off() -> Instant { Instant::now() + Duration::from_hours(1) }

/// Send small records of no class, LIMIT at most, until the socket takes
/// no more; how many went. FRAMES' sends no longer wait.
pub(super) fn fill(frames: &Frames, limit: usize) -> usize {
    frames.link.stream.set_nonblocking(true).expect("nonblocking");
    let mut filler = Vec::new();
    romacs_record::record::encode(0, 99, 1, &[], &mut filler);
    (0..limit).take_while(|_| romacs_record::channel::send(&frames.link.stream, &filler, &[]).is_ok()).count()
}

fn next_paint(stream: &UnixStream, decoder: &mut Decoder) -> frame::Paint {
    loop {
        let (record, _) = next(stream, decoder);
        if (record.class, record.kind) == (FRAME_CLASS, frame::PAINT) {
            return frame::Paint::decode(&record.payload).expect("paint");
        }
    }
}

#[test]
fn a_popup_paint_is_acked_as_a_paint_and_a_hide_goes_unanswered() {
    let (helper, theirs) = UnixStream::pair().expect("pair");
    let mut decoder = display(&theirs);
    let mut frames = Frames::new(helper).expect("frames");
    let display = std::thread::spawn(move || {
        let mut fds = next(&theirs, &mut decoder).1.len();
        let (record, more) = next(&theirs, &mut decoder);
        assert_eq!(record.kind, frame::POPUP_PAINT);
        let got = frame::PopupPaint::decode(&record.payload).expect("popup");
        ack(&theirs, got.paint.page, got.paint.seq);
        let (hide, _) = next(&theirs, &mut decoder);
        assert_eq!((hide.kind, frame::read_hide(&hide.payload)), (frame::POPUP_HIDE, Ok(5)));
        fds += more.len();
        (got, fds)
    });
    let plane = std::fs::File::open("/dev/null").expect("a descriptor");
    let popup = frame::PopupPaint { x: -4, y: 30, paint: paint(5) };
    assert_eq!(frames.popup(popup, &[plane.as_fd()]), Outcome::Acked);
    assert_eq!(frames.hide_popup(5), None);
    let (got, fds) = display.join().expect("display");
    assert_eq!((got.x, got.y, got.paint.page, got.paint.seq, fds), (-4, 30, 5, 1, 1));
    assert_eq!(frames.counts, Counts { sent: 1, acked: 1, dropped: 0 }, "a hide is no paint");
}

#[test]
fn a_hide_on_a_broken_socket_closes_it_once() {
    let (helper, theirs) = UnixStream::pair().expect("pair");
    let mut frames = Frames::new(helper).expect("frames");
    drop(theirs);
    assert!(matches!(frames.hide_popup(1), Some(Outcome::Closed(_))));
    assert_eq!(frames.hide_popup(1), None, "closed already");
    assert_eq!(frames.paint(paint(1), &[]), Outcome::Dropped);
}

#[test]
fn a_closed_display_closes_the_socket_for_good() {
    let (helper, theirs) = UnixStream::pair().expect("pair");
    let mut frames = Frames::new(helper).expect("frames");
    drop(theirs);
    assert!(matches!(frames.paint(paint(1), &[]), Outcome::Closed(_)));
    assert_eq!(frames.paint(paint(1), &[]), Outcome::Dropped);
    assert_eq!(frames.counts.dropped, 2);
}

#[test]
fn a_display_without_the_frame_class_closes_the_socket() {
    let (helper, theirs) = UnixStream::pair().expect("pair");
    let mut bytes = Vec::new();
    Hello { epoch: 0, pid: 1, classes: vec![] }.record().encode_into(&mut bytes);
    (&theirs).write_all(&bytes).expect("hello");
    let mut frames = Frames::new(helper).expect("frames");
    let Outcome::Closed(reason) = frames.paint(paint(1), &[]) else { panic!("not closed") };
    assert!(reason.contains("browser-frames"), "{reason}");
    theirs.set_read_timeout(Some(Duration::from_secs(5))).expect("timeout");
    let mut rest = Vec::new();
    (&theirs).read_to_end(&mut rest).expect("the display reads its end at once");
}

/// A helper greeted by its display, and the display's end.
fn pair() -> (Frames, UnixStream, Decoder) {
    let (helper, theirs) = UnixStream::pair().expect("pair");
    let decoder = display(&theirs);
    (Frames::new(helper).expect("frames"), theirs, decoder)
}

/// Whether PAGE's next paint crosses and is acked; the records of the
/// frame class the display read up to it.
fn acked(frames: &mut Frames, page: u64, theirs: &UnixStream, decoder: &mut Decoder) -> Vec<u16> {
    std::thread::scope(|scope| {
        let display = scope.spawn(|| {
            let mut kinds = Vec::new();
            loop {
                let (record, _) = next(theirs, decoder);
                if record.class != FRAME_CLASS {
                    continue;
                }
                kinds.push(record.kind);
                if record.kind == frame::PAINT {
                    ack(theirs, page, record.seq);
                    return kinds;
                }
            }
        });
        assert_eq!(frames.paint(paint(page), &[]), Outcome::Acked);
        display.join().expect("display")
    })
}

/// A popup's paint in PAGE.
fn popup(page: u64) -> frame::PopupPaint { frame::PopupPaint { x: 1, y: 2, paint: paint(page) } }

#[test]
fn an_expired_deadline_sends_nothing_and_the_next_paint_is_acked() {
    let (mut frames, theirs, mut decoder) = pair();
    assert_eq!(frames.paint_at(long_ago(), paint(1), &[]), Outcome::Skipped);
    assert_eq!(frames.counts, Counts { sent: 0, acked: 0, dropped: 1 });
    assert_eq!(unread(&theirs, &mut decoder), NOTHING);
    assert_eq!(acked(&mut frames, 1, &theirs, &mut decoder), [frame::PAINT]);
}

#[test]
fn a_full_socket_that_takes_no_byte_does_not_close() {
    let (mut frames, theirs, mut decoder) = pair();
    assert!(fill(&frames, usize::MAX) > 0);
    assert_eq!(frames.paint(paint(1), &[]), Outcome::Skipped);
    frames.link.stream.set_nonblocking(false).expect("blocking");
    assert_eq!(acked(&mut frames, 1, &theirs, &mut decoder), [frame::PAINT]);
}

#[test]
fn a_record_cut_short_closes_the_socket() {
    let (mut frames, theirs, _decoder) = pair();
    // Larger than any socket buffer, and nothing waits for room.
    frames.link.stream.set_nonblocking(true).expect("nonblocking");
    let Outcome::Closed(reason) = frames.exchange(far_off(), 1, frame::PAINT, &[], |_| vec![0; 8 << 20]) else { panic!("not closed") };
    assert!(reason.contains("cut short"), "{reason}");
    assert_eq!(frames.paint(paint(1), &[]), Outcome::Dropped);
    (&theirs).read_to_end(&mut Vec::new()).expect("the display reads its end");
}

#[test]
fn a_paint_behind_an_unacked_one_is_skipped_at_once_and_never_sent() {
    let (mut frames, theirs, mut decoder) = pair();
    assert_eq!(frames.paint(paint(1), &[]), Outcome::Late);
    assert_eq!(frames.paint_at(far_off(), paint(1), &[]), Outcome::Skipped);
    assert_eq!(frames.paint_at(far_off(), paint(2), &[]), Outcome::Skipped, "one paint is outstanding, whatever its page");
    assert_eq!(frames.popup_at(far_off(), popup(1), &[]), Outcome::Skipped);
    assert_eq!(frames.counts, Counts { sent: 1, acked: 0, dropped: 4 });
    assert_eq!(unread(&theirs, &mut decoder), [frame::PAINT]);
}

/// Were each skip to wait for the bound, these would take ten seconds.
#[test]
fn skipped_paints_do_not_wait() {
    let (mut frames, _theirs, _decoder) = pair();
    assert_eq!(frames.paint(paint(1), &[]), Outcome::Late);
    let start = Instant::now();
    for _ in 0..200 {
        assert_eq!(frames.paint(paint(1), &[]), Outcome::Skipped);
    }
    let took = start.elapsed();
    assert!(took < 100 * ACK_BOUND, "200 skipped paints took {took:?}");
}

#[test]
fn a_display_that_ends_with_a_paint_unacked_closes_the_socket() {
    let (mut frames, theirs, _decoder) = pair();
    assert_eq!(frames.paint(paint(1), &[]), Outcome::Late);
    drop(theirs);
    assert!(matches!(frames.paint_at(far_off(), paint(1), &[]), Outcome::Closed(_)));
}

#[test]
fn a_late_ack_lets_the_next_paint_go() {
    let (mut frames, theirs, mut decoder) = pair();
    assert_eq!(frames.paint(paint(1), &[]), Outcome::Late);
    let late = next_paint(&theirs, &mut decoder);
    ack(&theirs, 1, late.seq + 10);
    assert_eq!(frames.paint(paint(1), &[]), Outcome::Skipped, "another paint's ack is not its");
    ack(&theirs, 1, late.seq);
    assert_eq!(acked(&mut frames, 1, &theirs, &mut decoder), [frame::PAINT]);
    assert_eq!(frames.counts, Counts { sent: 2, acked: 1, dropped: 2 });
}

#[test]
fn a_hide_that_did_not_go_goes_before_the_pages_next_paint() {
    let (mut frames, theirs, mut decoder) = pair();
    assert_eq!(frames.hide_popup_at(long_ago(), 1), Some(Outcome::Skipped));
    assert_eq!(unread(&theirs, &mut decoder), NOTHING);
    assert_eq!(acked(&mut frames, 1, &theirs, &mut decoder), [frame::POPUP_HIDE, frame::PAINT]);
    assert_eq!(acked(&mut frames, 1, &theirs, &mut decoder), [frame::PAINT], "it went once");
}

#[test]
fn a_newer_popups_paint_replaces_a_pending_hide() {
    let (mut frames, theirs, mut decoder) = pair();
    assert_eq!(frames.hide_popup_at(long_ago(), 1), Some(Outcome::Skipped));
    assert_eq!(frames.popup(popup(1), &[]), Outcome::Late);
    assert_eq!(frames.retry_hide(1), None);
    assert_eq!(unread(&theirs, &mut decoder), [frame::POPUP_PAINT]);
}

#[test]
fn a_pending_hide_goes_when_retried_with_no_paint_after_it() {
    let (mut frames, theirs, mut decoder) = pair();
    assert_eq!(frames.paint(paint(1), &[]), Outcome::Late);
    assert_eq!(frames.hide_popup_at(long_ago(), 1), Some(Outcome::Skipped));
    assert_eq!(frames.retry_hide(1), Some(Outcome::Skipped), "the display is behind");
    let late = next_paint(&theirs, &mut decoder);
    ack(&theirs, 1, late.seq);
    assert_eq!(frames.retry_hide(1), None);
    assert_eq!(unread(&theirs, &mut decoder), [frame::POPUP_HIDE]);
    assert_eq!(frames.retry_hide(1), None);
    assert_eq!(unread(&theirs, &mut decoder), NOTHING, "it went once");
}

#[test]
fn a_closed_pages_pending_hide_is_forgotten() {
    let (mut frames, theirs, mut decoder) = pair();
    assert_eq!(frames.hide_popup_at(long_ago(), 1), Some(Outcome::Skipped));
    frames.forget(1);
    assert_eq!(frames.retry_hide(1), None);
    assert_eq!(unread(&theirs, &mut decoder), NOTHING);
}

#[test]
fn an_overdue_paint_is_followed_to_its_ack_or_the_sockets_end() {
    let (mut frames, theirs, mut decoder) = pair();
    assert_eq!(frames.paint(paint(1), &[]), Outcome::Late);
    let first = frames.unacked().expect("unacked");
    assert_eq!(frames.overdue(first), Ok(true));
    ack(&theirs, 1, next_paint(&theirs, &mut decoder).seq);
    assert_eq!(frames.overdue(first), Ok(false));
    assert_eq!(frames.paint(paint(1), &[]), Outcome::Late);
    let second = frames.unacked().expect("unacked");
    assert_eq!(frames.overdue(first), Ok(false), "another paint is its own to follow");
    drop(theirs);
    assert!(matches!(frames.overdue(second), Err(Outcome::Closed(_))));
    assert_eq!(frames.overdue(second), Ok(false), "said once");
}
