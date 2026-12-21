//! The X11 reader against a real server and a real selection owner.
//!
//! The live journey runs only when `ROMACS_TEST_X11_DISPLAY` names a private
//! display (an Xvfb started for the test); it owns CLIPBOARD there.

use super::*;

use std::time::Duration;
use x11rb::protocol::xproto::{
    ChangeWindowAttributesAux, PropMode, SELECTION_NOTIFY_EVENT, SelectionNotifyEvent,
    SelectionRequestEvent,
};
use x11rb::wrapper::ConnectionExt as _;

#[test]
fn the_property_read_length_reaches_one_byte_past_the_limit() {
    for limit in [1, 3, 4, 5, 4096, 64 << 20] {
        let words = usize::try_from(limit_words(limit)).unwrap();
        assert!(words * 4 > limit, "{limit}: {words} words cannot show an oversized value");
    }
    assert_eq!(limit_words(usize::MAX), u32::MAX);
}

/// How the test owner serves `image/png`.
#[derive(Clone, Copy)]
enum Serve {
    Whole,
    Incr { chunk: usize },
    Never,
}

/// Own CLIPBOARD on DISPLAY offering PNG (and `UTF8_STRING`), served as SERVE.
/// Returns once ownership is taken; the owner thread lives until the process
/// ends or another client takes the selection and the test moves on.
fn own(display: &str, png: Vec<u8>, serve: Serve) {
    let display = display.to_owned();
    let (ready, owned) = crossbeam_channel::bounded(1);
    std::thread::spawn(move || {
        let (conn, screen) = RustConnection::connect(Some(&display)).unwrap();
        let root = conn.setup().roots[screen].root;
        let atom = |name: &str| conn.intern_atom(false, name.as_bytes()).unwrap().reply().unwrap().atom;
        let (clipboard, targets, incr, png_atom, utf8) =
            (atom("CLIPBOARD"), atom("TARGETS"), atom("INCR"), atom("image/png"), atom("UTF8_STRING"));
        let window = conn.generate_id().unwrap();
        conn.create_window(0, window, root, 0, 0, 1, 1, 0, WindowClass::INPUT_ONLY, 0, &CreateWindowAux::new())
            .unwrap();
        conn.set_selection_owner(window, clipboard, x11rb::CURRENT_TIME).unwrap();
        conn.sync().unwrap();
        ready.send(()).unwrap();
        let notify = |request: &SelectionRequestEvent, property: Atom| {
            let event = SelectionNotifyEvent {
                response_type: SELECTION_NOTIFY_EVENT,
                sequence: 0,
                time: request.time,
                requestor: request.requestor,
                selection: request.selection,
                target: request.target,
                property,
            };
            conn.send_event(false, request.requestor, EventMask::NO_EVENT, event).unwrap();
            conn.flush().unwrap();
        };
        let wait_deleted = |window: Window, property: Atom| loop {
            if let Ok(Event::PropertyNotify(event)) = conn.wait_for_event()
                && event.window == window
                && event.atom == property
                && event.state == Property::DELETE
            {
                return;
            }
        };
        loop {
            let Ok(Event::SelectionRequest(request)) = conn.wait_for_event() else {
                continue;
            };
            if request.target == targets {
                conn.change_property32(PropMode::REPLACE, request.requestor, request.property,
                    AtomEnum::ATOM, &[targets, png_atom, utf8]).unwrap();
                notify(&request, request.property);
            } else if request.target == png_atom {
                match serve {
                    Serve::Never => {}
                    Serve::Whole => {
                        conn.change_property8(PropMode::REPLACE, request.requestor, request.property, png_atom, &png)
                            .unwrap();
                        notify(&request, request.property);
                    }
                    Serve::Incr { chunk } => {
                        conn.change_window_attributes(request.requestor,
                            &ChangeWindowAttributesAux::new().event_mask(EventMask::PROPERTY_CHANGE)).unwrap();
                        conn.change_property32(PropMode::REPLACE, request.requestor, request.property, incr,
                            &[u32::try_from(png.len()).unwrap()]).unwrap();
                        notify(&request, request.property);
                        for piece in png.chunks(chunk).chain([&[][..]]) {
                            wait_deleted(request.requestor, request.property);
                            conn.change_property8(PropMode::REPLACE, request.requestor, request.property,
                                png_atom, piece).unwrap();
                            conn.flush().unwrap();
                        }
                    }
                }
            } else {
                notify(&request, x11rb::NONE);
            }
        }
    });
    owned.recv_timeout(Duration::from_secs(5)).expect("test owner took CLIPBOARD");
}

#[test]
fn live_x11_offers_and_image_reads() {
    let Ok(display) = std::env::var("ROMACS_TEST_X11_DISPLAY") else {
        eprintln!("skipped: set ROMACS_TEST_X11_DISPLAY to a private Xvfb display");
        return;
    };
    let reader = X11SelectionReader::connect(Some(&display)).unwrap();
    let soon = || Instant::now() + Duration::from_secs(2);
    let png: Vec<u8> = (0..=255).cycle().take(1000).collect();
    let request = |limit| ImageRequest::new("image/png", limit).unwrap();

    // No owner yet on a fresh server.
    assert_eq!(reader.offer(soon()).unwrap(), ClipboardOffer::default());
    assert_eq!(reader.read_image(&request(4096), soon()).unwrap(), ImageRead::NotOffered);

    own(&display, png.clone(), Serve::Whole);
    assert_eq!(
        reader.offer(soon()).unwrap().into_mimes(),
        ["image/png", "text/plain;charset=utf-8"]
    );
    assert_eq!(
        reader.read_image(&request(4096), soon()).unwrap(),
        ImageRead::Image { mime: "image/png".to_owned(), bytes: png.clone() }
    );
    assert_eq!(reader.read_image(&request(999), soon()).unwrap(), ImageRead::TooLarge { limit: 999 });
    assert_eq!(
        reader.read_image(&ImageRequest::new("image/tiff", 4096).unwrap(), soon()).unwrap(),
        ImageRead::NotOffered
    );

    own(&display, png.clone(), Serve::Incr { chunk: 97 });
    assert_eq!(
        reader.read_image(&request(4096), soon()).unwrap(),
        ImageRead::Image { mime: "image/png".to_owned(), bytes: png.clone() }
    );
    own(&display, png.clone(), Serve::Incr { chunk: 97 });
    assert_eq!(reader.read_image(&request(500), soon()).unwrap(), ImageRead::TooLarge { limit: 500 });

    own(&display, png, Serve::Never);
    let started = Instant::now();
    let stalled = reader.read_image(&request(4096), started + Duration::from_millis(200));
    assert_eq!(stalled, Err("X11 clipboard owner did not answer in time".to_owned()));
    assert!(started.elapsed() < Duration::from_secs(1), "a stalled owner is abandoned at the deadline");

    // The reader stays usable after an abandoned transfer.
    assert_eq!(reader.offer(soon()).unwrap().into_mimes(), ["image/png", "text/plain;charset=utf-8"]);
}
