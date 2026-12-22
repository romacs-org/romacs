//! The bytes on the wire, fixed: a helper and a session of different builds
//! meet (an update under a running session), so a field moved or widened
//! needs a new version, not a new expectation here.
use super::*;
use std::collections::BTreeSet;
use std::fmt::Write as _;

/// KIND and PAYLOAD as a line: the kind, then the payload in hex.
fn line((kind, payload): (u16, Vec<u8>)) -> String {
    payload.iter().fold(format!("{kind} "), |mut line, byte| { let _ = write!(line, "{byte:02x}"); line })
}

fn assert_wire(lines: &[String], fixed: &str) {
    for (at, (now, then)) in lines.iter().map(|line| line.trim_end()).zip(fixed.lines()).enumerate() { assert_eq!(now, then, "record {at}"); }
    assert_eq!(lines.len(), fixed.lines().count(), "a new record needs its line: {:#?}", lines.last());
}

/// The kinds KNOWN takes, by asking it of each with no payload.
fn kinds(known: impl Fn(u16) -> bool) -> BTreeSet<u16> { (0..=u16::MAX).filter(|kind| known(*kind)).collect() }

#[test]
fn requests_keep_their_bytes() {
    let samples: BTreeSet<u16> = requests().iter().map(|request| request.encode().0).collect();
    assert_eq!(samples, kinds(|kind| Request::decode(kind, &[]) != Ok(None)), "every request has a sample");
    assert_wire(&requests().iter().map(|request| line(request.encode())).collect::<Vec<_>>(), include_str!("wire/requests.txt"));
}

#[test]
fn pushes_keep_their_bytes() {
    let samples: BTreeSet<u16> = pushes().iter().map(|push| push.encode().0).collect();
    assert_eq!(samples, kinds(|kind| Push::decode(kind, &[]) != Ok(None)), "every push has a sample");
    assert_wire(&pushes().iter().map(|push| line(push.encode())).collect::<Vec<_>>(), include_str!("wire/pushes.txt"));
}

#[test]
fn frames_keep_their_bytes() {
    let popup = frame::PopupPaint { x: 1, y: -2, paint: a_paint() };
    let frames = [(frame::PAINT, a_paint().encode()), (frame::POPUP_PAINT, popup.encode()), (frame::ACK, frame::ack(3, 41)), (frame::POPUP_HIDE, frame::hide(77))];
    assert_wire(&frames.into_iter().map(line).collect::<Vec<_>>(), include_str!("wire/frames.txt"));
}
