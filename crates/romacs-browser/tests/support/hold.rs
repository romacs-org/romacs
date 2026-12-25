//! Input to a document that is slow to paint, on a real CEF.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use romacs_browser_proto::{Button, Go, Mouse, PageEvent, Push, Request};

use super::http::{http_response, http_serve};
use super::runtime::cef;
use super::session::{Session, page_with, scratch, shut};

/// `/` paints nothing before its style sheet, which takes 1.5 s; `/leaves`
/// neither, and goes to `/next` before that. Each says where it was clicked.
fn slow_to_paint(head: &str) -> String {
    if head.starts_with("GET /slow.css") {
        std::thread::sleep(Duration::from_millis(1500));
        return http_response("200 OK", "Content-Type: text/css\r\n", "p { color: red }");
    }
    let next = head.starts_with("GET /next");
    let sheet = if next { "" } else { "<link rel=stylesheet href=/slow.css>" };
    let leave = if head.starts_with("GET /leaves") { "setTimeout(() => location = '/next', 300);" } else { "" };
    http_response("200 OK", "Content-Type: text/html\r\n", &format!(
        "<!doctype html><title>Slow</title><script>{leave}addEventListener('mousedown', event => {{ document.title = 'Clicked ' + event.x; }})</script>{sheet}<p>text</p>"))
}

/// Waits for the document's text, which its style sheet does not hold up.
const PARSED: &str = r#"{"expression":"new Promise(function wait(done) { document.querySelector('p') ? done() : setTimeout(wait, 5, done) })","awaitPromise":true}"#;

/// Page 1 of a fresh helper, at the server's PATH once its document started.
fn slow(name: &str, path: &str) -> Option<(std::process::Child, Session, Arc<AtomicBool>)> {
    let runtime = cef()?;
    let (url, stop) = http_serve(slow_to_paint);
    let (child, mut session) = page_with(&scratch(name), &runtime, "<p>before</p>");
    session.send(&Request::Navigate { page: 1, url: format!("{url}{}", path.trim_start_matches('/')), load: 2 });
    at(&mut session, path);
    Some((child, session, stop))
}

/// Wait until page 1 is at a URL that ends in PATH.
fn at(session: &mut Session, path: &str) {
    session.until("the new document", |push| matches!(push, Push::State { state, .. } if state.url.starts_with("http") && state.url.ends_with(path)));
}

fn click(session: &mut Session, x: i32) {
    for action in [Mouse::Down { button: Button::Left, clicks: 1 }, Mouse::Up { button: Button::Left, clicks: 1 }] {
        session.send(&Request::Mouse { page: 1, action, x, y: 100, mods: 0 });
    }
}

/// The first click page 1 gets is the one at X.
fn gets(session: &mut Session, x: i32) {
    let push = session.until("a click", |push| matches!(push, Push::State { state, .. } if state.title.starts_with("Clicked")));
    assert!(matches!(&push, Push::State { state, .. } if state.title == format!("Clicked {x}")), "{push:?}");
}

#[test]
fn a_click_waits_for_a_document_that_is_slow_to_paint() {
    let Some((child, mut session, stop)) = slow("hold-slow", "/") else { return };
    click(&mut session, 100);
    gets(&mut session, 100);
    stop.store(true, Ordering::Release);
    shut(child, session);
}

#[test]
fn a_click_on_a_document_that_leaves_is_not_the_next_ones() {
    let Some((child, mut session, stop)) = slow("hold-leaves", "leaves") else { return };
    click(&mut session, 100);
    at(&mut session, "next");
    click(&mut session, 200);
    gets(&mut session, 200);
    stop.store(true, Ordering::Release);
    shut(child, session);
}

/// Not even on a hidden page, which paints nothing.
#[test]
fn a_stop_does_not_wait_behind_input() {
    let Some((child, mut session, stop)) = slow("hold-stop", "/") else { return };
    // Chromium calls a document whole that is stopped before it is parsed.
    session.send(&Request::Call { page: 1, request: 1, method: "Runtime.evaluate".into(), params: PARSED.into() });
    session.until("the parsed document", |push| matches!(push, Push::Reply { request: 1, .. }));
    session.send(&Request::Hidden { page: 1, hidden: true });
    click(&mut session, 100);
    session.send(&Request::Go { page: 1, go: Go::Stop, load: 2 });
    let end = session.until("the load's end", |push| matches!(push, Push::Event { load: 2, .. }));
    assert!(matches!(end, Push::Event { event: PageEvent::LoadFinished, status: -3, .. }), "stopped before it was whole: {end:?}");
    stop.store(true, Ordering::Release);
    shut(child, session);
}
