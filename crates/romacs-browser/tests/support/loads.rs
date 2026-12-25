//! Loads the session asks for before the last one is there, on a real CEF.

use std::io::Write;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use romacs_browser_proto::{Go, Push, Request};

use super::http::{http_held, http_response};
use super::runtime::cef;
use super::session::{page_with, scratch, shut};

/// Chromium makes one load of two reloads, and none of a move forward and
/// back: the wait for the second ends all the same, and the load after it
/// is not taken for it.
#[test]
fn a_request_chromium_folds_into_another_ends() {
    let Some(runtime) = cef() else { return };
    let hold = Arc::new(AtomicBool::new(false));
    let (url, kept, stop) = http_held(Arc::clone(&hold));
    let (child, mut session) = page_with(&scratch("loads-folded"), &runtime, "<p>before</p>");
    for (load, name) in [(2, "a"), (3, "b")] {
        session.send(&Request::Navigate { page: 1, url: format!("{url}{name}"), load });
        session.wait_for_load(1, load);
    }
    session.send(&Request::Go { page: 1, go: Go::Back, load: 4 });
    session.wait_for_load(1, 4);
    for (load, first, second) in [(5, Go::Forward, Go::Back), (8, Go::Reload, Go::Reload)] {
        hold.store(true, Ordering::Release);
        session.send(&Request::Go { page: 1, go: first, load });
        session.send(&Request::Go { page: 1, go: second, load: load + 1 });
        std::thread::sleep(Duration::from_millis(200));
        hold.store(false, Ordering::Release);
        for mut stream in kept.lock().expect("kept").drain(..) {
            let _ = stream.write_all(http_response("200 OK", "Content-Type: text/html\r\n", "<!doctype html><title>Late</title>").as_bytes());
        }
        session.until("the second's end", |push| matches!(push, Push::Event { load: ended, .. } if *ended == load + 1));
        session.send(&Request::Navigate { page: 1, url: format!("{url}{load}"), load: load + 2 });
        let end = session.until("the next load's end", |push| matches!(push, Push::Event { .. }));
        assert!(matches!(end, Push::Event { load: ended, .. } if ended == load + 2), "{end:?}");
    }
    stop.store(true, Ordering::Release);
    shut(child, session);
}
