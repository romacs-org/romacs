//! A software helper, the test playing the display runtime of
//! `surface-frames` on its frame socket: it needs no GPU.

use std::os::fd::AsFd;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::Child;
use std::sync::{Arc, Mutex};

use romacs_browser_proto::stage::Runtime;
use romacs_browser_proto::{Button, Mouse, Push, Request};
use romacs_record::surface::{self, RegionMap, SURFACE_CLASS, ShmPaint, surface_class};
use romacs_record::{Decoder, RegionReader};

use super::paint;
use super::runtime::cef;
use super::session::{Launch, Session, scratch, shut, spawn_with, staged, viewport};

type Display = paint::Display<Mutex<Vec<u8>>>;

/// Keep the last picture and acknowledge each paint on STREAM.
fn play(stream: UnixStream) -> Arc<Display> {
    let display = Display::new(&stream, surface_class(), Mutex::default());
    let receiver = Arc::clone(&display);
    std::thread::spawn(move || {
        let (mut decoder, mut buffer, mut fds, mut region) = (Decoder::default(), vec![0u8; 16 << 10], Vec::new(), None);
        while let Ok(read @ 1..) = romacs_record::channel::receive(&stream, &mut buffer, &mut fds) {
            decoder.push(&buffer[..read]);
            while let Some(record) = decoder.pop().expect("well-formed frames") {
                match (record.class, record.kind) {
                    (SURFACE_CLASS, surface::REGION_MAP) => {
                        let map = RegionMap::decode(&record.payload).expect("a map");
                        region = Some(RegionReader::open_len(fds.remove(0).as_fd(), usize::try_from(map.size).expect("a size")).expect("a region"));
                    }
                    (SURFACE_CLASS, surface::SHM_PAINT) => {
                        let paint = ShmPaint::decode(&record.payload).expect("a paint");
                        let picture = region.as_ref().expect("a map first").copy(paint.span().expect("a span")).expect("in the region");
                        *receiver.kept.lock().expect("last") = picture;
                        let mut ack = Vec::new();
                        romacs_record::record::encode(paint.seq, SURFACE_CLASS, surface::ACK, &surface::ack(paint.producer, paint.seq), &mut ack);
                        receiver.received(true, &ack);
                    }
                    _ => {}
                }
            }
        }
    });
    display
}

/// How many pixels of DISPLAY's last picture under the select, where its
/// list opens, are not the page's white.
fn listed(display: &Display) -> usize {
    let last = display.kept.lock().expect("last");
    let row = viewport().width as usize * 4;
    (50..90).flat_map(|y| (30..200).map(move |x| y * row + x * 4)).filter(|at| last[*at..at + 3] != [0xff; 3]).count()
}

fn software(dir: &Path, runtime: &Runtime) -> (Child, Session, Arc<Display>) {
    let staged = staged(runtime, &dir.join("staged"));
    let (child, mut session, frames) = spawn_with(&staged, &dir.join("profile"), &Launch { frames: true, ..Launch::default() });
    let display = play(frames.expect("a frame socket"));
    session.send(&Request::SoftwareDisplay);
    session.until("Ready", |push| matches!(push, Push::Ready { .. }));
    (child, session, display)
}

#[test]
fn a_still_page_paints_again_what_was_late_or_skipped() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("software-skipped");
    paint::make_up(&dir, software(&dir, &runtime));
}

#[test]
fn a_frame_socket_that_breaks_behind_a_hidden_page_hangs_up() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("software-broken-hidden");
    paint::hangs_up(&dir, software(&dir, &runtime), paint::break_hidden);
}

#[test]
fn an_unwatched_page_paints_once_watched_again() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("software-rewatch");
    paint::watch_again(&dir, software(&dir, &runtime));
}

#[test]
fn a_page_opened_hidden_paints_once_watched_and_shown() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("software-show");
    paint::show_hidden(&dir, software(&dir, &runtime));
}

/// A still page and its open popup widget are one picture, and a display
/// that has it is sent no more.
#[test]
fn a_still_software_page_goes_quiet_with_its_popup_widget_open() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("software-popup");
    let (child, mut session, display) = software(&dir, &runtime);
    let path = dir.join("select.html");
    std::fs::write(&path, "<!doctype html><title>Select</title><style>body{background:white}select{position:absolute;left:20px;top:20px;width:200px}</style>\
                           <select><option>One<option>Two<option>Three</select>").expect("fixture");
    session.send(&Request::Open { page: 1, url: format!("file://{}", path.display()), viewport: viewport(), hidden: false, load: 1 });
    session.send(&Request::Watched { page: 1, watched: true });
    session.wait_for_load(1, 1);
    display.after(0);
    display.quiet();
    assert_eq!(listed(&display), 0, "no list yet");
    let before = display.count();
    for action in [Mouse::Down { button: Button::Left, clicks: 1 }, Mouse::Up { button: Button::Left, clicks: 1 }] {
        session.send(&Request::Mouse { page: 1, action, x: 100, y: 30, mods: 0 });
    }
    display.after(before);
    display.quiet();
    assert!(listed(&display) > 100, "the open list is in the picture");
    let before = display.count();
    session.send(&Request::Watched { page: 1, watched: true });
    display.after(before);
    display.quiet();
    assert!(listed(&display) > 100, "and in the next surface's");
    shut(child, session);
}

#[test]
fn an_oversized_software_view_warns_once_and_recovers_on_resize() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("software-size");
    let (mut child, mut session, display) = software(&dir, &runtime);
    let path = dir.join("large.html");
    std::fs::write(&path, "<!doctype html><body><script>
        let n = 0;
        function paint() {
            document.body.style.background = ++n % 2 ? 'red' : 'blue';
            if (n < 12) requestAnimationFrame(paint);
            else document.title = 'Painted';
        }
        requestAnimationFrame(paint);
    </script>").expect("fixture");
    let large = romacs_browser_proto::Viewport { width: 4096, height: 4097, scale: 1.0 };
    session.send(&Request::Open { page: 1, url: format!("file://{}", path.display()), viewport: large, hidden: false, load: 1 });
    session.send(&Request::Watched { page: 1, watched: true });
    session.until("the last change", |push| matches!(push, Push::State { state, .. } if state.title == "Painted"));
    assert_eq!(display.count(), 0);
    session.send(&Request::Resize { page: 1, viewport: viewport() });
    display.after(0);
    session.send(&Request::Shutdown);
    let (code, stderr) = super::session::wait(&mut child);
    assert_eq!(code, Some(0), "{stderr}");
    assert_eq!(stderr.matches("frame-too-large: page 1, 4096x4097").count(), 1, "{stderr}");
    assert!(stderr.contains("64 MiB"), "{stderr}");
}
