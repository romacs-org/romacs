//! Input to a document that is slow to paint, on a real CEF.

use std::sync::atomic::Ordering;
use std::time::Duration;

use romacs_browser_proto::{Button, Mouse, Push, Request};

use super::http::{http_response, http_serve};
use super::runtime::cef;
use super::session::{page_with, scratch, shut};

/// A page that says it was clicked and paints nothing before its style
/// sheet, which takes longer than a document may to start.
fn slow_to_paint(head: &str) -> String {
    if head.starts_with("GET /slow.css") {
        std::thread::sleep(Duration::from_millis(1500));
        return http_response("200 OK", "Content-Type: text/css\r\n", "p { color: red }");
    }
    http_response("200 OK", "Content-Type: text/html\r\n",
                  "<!doctype html><title>Slow</title><link rel=stylesheet href=/slow.css>\
                   <script>addEventListener('mousedown', () => { document.title = 'Clicked'; })</script><p>text</p>")
}

#[test]
fn a_click_waits_for_a_document_that_is_slow_to_paint() {
    let Some(runtime) = cef() else { return };
    let (url, stop) = http_serve(slow_to_paint);
    let (child, mut session) = page_with(&scratch("hold-slow"), &runtime, "<p>before</p>");
    session.send(&Request::Navigate { page: 1, url: url.clone(), load: 2 });
    session.until("the new document", |push| matches!(push, Push::State { state, .. } if state.url == url));
    for action in [Mouse::Down { button: Button::Left, clicks: 1 }, Mouse::Up { button: Button::Left, clicks: 1 }] {
        session.send(&Request::Mouse { page: 1, action, x: 100, y: 100, mods: 0 });
    }
    session.until("the click", |push| matches!(push, Push::State { state, .. } if state.title == "Clicked"));
    stop.store(true, Ordering::Release);
    shut(child, session);
}
