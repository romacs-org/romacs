//! A software helper, the test playing the display runtime of
//! `surface-frames` on its frame socket: it needs no GPU.

use std::io::Write;
use std::os::unix::net::UnixStream;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use romacs_browser_proto::{Button, Mouse, Push, Request};
use romacs_record::surface::{self, SURFACE_CLASS, ShmPaint, surface_class};
use romacs_record::{Decoder, Hello};

use super::runtime::cef;
use super::session::{BOUND, Launch, scratch, shut, spawn_with, staged, viewport};

/// Ack every paint that comes on STREAM; how many came.
fn play(stream: UnixStream) -> Arc<AtomicUsize> {
    let paints = Arc::new(AtomicUsize::new(0));
    let mut hello = Vec::new();
    Hello { epoch: 0, pid: std::process::id(), classes: vec![surface_class()] }.record().encode_into(&mut hello);
    (&stream).write_all(&hello).expect("the display's hello");
    let count = Arc::clone(&paints);
    std::thread::spawn(move || {
        let (mut decoder, mut buffer) = (Decoder::default(), vec![0u8; 16 << 10]);
        while let Ok(read @ 1..) = romacs_record::channel::receive(&stream, &mut buffer, &mut Vec::new()) {
            decoder.push(&buffer[..read]);
            while let Some(record) = decoder.pop().expect("well-formed frames") {
                if (record.class, record.kind) != (SURFACE_CLASS, surface::SHM_PAINT) {
                    continue;
                }
                let paint = ShmPaint::decode(&record.payload).expect("a paint");
                let mut ack = Vec::new();
                romacs_record::record::encode(paint.seq, SURFACE_CLASS, surface::ACK, &surface::ack(paint.producer, paint.seq), &mut ack);
                let _ = (&stream).write_all(&ack);
                count.fetch_add(1, Ordering::SeqCst);
            }
        }
    });
    paints
}

/// Wait, within the bound, for a paint after the BEFORE-th.
fn after(paints: &AtomicUsize, before: usize) {
    let deadline = Instant::now() + BOUND;
    while paints.load(Ordering::SeqCst) <= before {
        assert!(Instant::now() < deadline, "no paint within {BOUND:?}");
        std::thread::sleep(Duration::from_millis(10));
    }
}

/// Wait, within the bound, for a second and a half with no paint: longer
/// than any wait for a repaint.
fn quiet(paints: &AtomicUsize) {
    let deadline = Instant::now() + BOUND;
    loop {
        let before = paints.load(Ordering::SeqCst);
        std::thread::sleep(Duration::from_millis(1500));
        if paints.load(Ordering::SeqCst) == before {
            return;
        }
        assert!(Instant::now() < deadline, "a still page went on painting");
    }
}

/// A still page and its open popup widget are one picture, and a display
/// that has it is sent no more.
#[test]
fn a_still_software_page_goes_quiet_with_its_popup_widget_open() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("software-popup");
    let staged = staged(&runtime, &dir.join("staged"));
    let (child, mut session, frames) = spawn_with(&staged, &dir.join("profile"), &Launch { frames: true, ..Launch::default() });
    let paints = play(frames.expect("a frame socket"));
    session.send(&Request::SoftwareDisplay);
    session.until("Ready", |push| matches!(push, Push::Ready { .. }));
    let path = dir.join("select.html");
    std::fs::write(&path, "<!doctype html><title>Select</title><style>select{position:absolute;left:20px;top:20px;width:200px}</style>\
                           <select><option>One<option>Two<option>Three</select>").expect("fixture");
    session.send(&Request::Open { page: 1, url: format!("file://{}", path.display()), viewport: viewport(), hidden: false, load: 1 });
    session.send(&Request::Watched { page: 1, watched: true });
    session.wait_for_load(1, 1);
    after(&paints, 0);
    quiet(&paints);
    let before = paints.load(Ordering::SeqCst);
    for action in [Mouse::Down { button: Button::Left, clicks: 1 }, Mouse::Up { button: Button::Left, clicks: 1 }] {
        session.send(&Request::Mouse { page: 1, action, x: 100, y: 30, mods: 0 });
    }
    after(&paints, before);
    quiet(&paints);
    let before = paints.load(Ordering::SeqCst);
    session.send(&Request::Watched { page: 1, watched: true });
    after(&paints, before);
    quiet(&paints);
    shut(child, session);
}
