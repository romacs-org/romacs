//! Overlapping session and page navigations on a real CEF.

use std::io::Write;
use std::sync::{Arc, mpsc};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::Duration;

use romacs_browser_proto::{Button, Go, Mouse, PageEvent, Push, Request};

use super::http::{answer, http_held, http_response, request_head, serve};
use super::runtime::cef;
use super::session::{BOUND, Session, page_with, scratch, shut, spawn, staged, viewport};

fn finished(session: &mut Session, url: &str) {
    let mut idle = false;
    let end = session.until("document end", |push| {
        if let Push::State { page: 1, state } = push { idle = state.url == url && !state.loading; }
        matches!(push, Push::Event { .. })
    });
    assert_eq!(end, Push::Event { page: 1, event: PageEvent::LoadFinished, status: 200, load: 1 });
    assert!(idle, "idle at {url} before its end");
}

#[test]
fn an_immediate_replacement_is_loading_before_its_response() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("immediate-replacement");
    let (child, mut session) = spawn(&staged(&runtime, &dir.join("staged")), &dir.join("profile"));
    let (requested, held) = mpsc::channel();
    let (port, stop) = serve(move |stream| answer(stream, |head| {
        let body = if head.starts_with("GET /next ") {
            let (release, wait) = mpsc::channel();
            requested.send(release).expect("destination requested");
            if wait.recv_timeout(BOUND).is_err() { return String::new() }
            "<title>Next</title>"
        } else {
            "<title>First</title><script>location.replace('/next')</script>"
        };
        http_response("200 OK", "Content-Type: text/html\r\n", body)
    }));
    let url = format!("http://127.0.0.1:{port}/");
    session.send(&Request::Open { page: 1, url: url.clone(), viewport: viewport(), hidden: false, load: 1 });
    finished(&mut session, &url);
    let release = held.recv_timeout(BOUND).expect("replacement request");
    stop.store(true, Ordering::Release);

    // Read through a round trip made after CEF requested the second document.
    session.send(&Request::Call { page: 1, request: 2, method: "Page.getNavigationHistory".into(), params: "{}".into() });
    let mut loading = false;
    session.until("history while loading", |push| {
        if let Push::State { page: 1, state } = push { loading = state.loading; }
        assert!(!matches!(push, Push::Event { .. }), "premature end: {push:?}");
        matches!(push, Push::Reply { request: 2, .. })
    });
    assert!(loading, "the replacement is still waiting for its response");
    release.send(()).expect("release destination");
    finished(&mut session, &format!("{url}next"));
    shut(child, session);
}

#[test]
fn a_clicked_link_is_still_loading_when_the_old_image_finishes() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("link-before-end");
    let (child, mut session) = spawn(&staged(&runtime, &dir.join("staged")), &dir.join("profile"));
    let (image, images) = mpsc::channel();
    let (next, links) = mpsc::channel();
    let (port, stop) = serve(move |mut stream| {
        let Some(head) = request_head(&stream) else { return };
        if head.starts_with("GET /image ") { return image.send(stream).expect("image") }
        if head.starts_with("GET /next ") { return next.send(stream).expect("link") }
        let body = "<a href=/next style='display:block;height:200px'>go</a><img src=/image><script>document.title='Click'</script>";
        let _ = stream.write_all(http_response("200 OK", "Content-Type: text/html\r\n", body).as_bytes());
    });
    let url = format!("http://127.0.0.1:{port}/");
    session.send(&Request::Open { page: 1, url: url.clone(), viewport: viewport(), hidden: false, load: 1 });
    let mut image = images.recv_timeout(BOUND).expect("image requested");
    session.until("link ready", |push| matches!(push, Push::State { state, .. } if state.title == "Click" && state.loading));
    for action in [Mouse::Down { button: Button::Left, clicks: 1 }, Mouse::Up { button: Button::Left, clicks: 1 }] {
        session.send(&Request::Mouse { page: 1, action, x: 30, y: 30, mods: 0 });
    }
    let mut next = links.recv_timeout(BOUND).expect("link followed");
    stop.store(true, Ordering::Release);
    let svg = "<svg xmlns='http://www.w3.org/2000/svg' width='1' height='1'/>";
    image.write_all(http_response("200 OK", "Content-Type: image/svg+xml\r\n", svg).as_bytes()).expect("image response");
    let end = session.until("old document end", |push| {
        if let Push::State { state, .. } = push { assert!(state.loading, "link still pending: {state:?}"); }
        matches!(push, Push::Event { .. })
    });
    assert_eq!(end, Push::Event { page: 1, event: PageEvent::LoadFinished, status: 200, load: 1 });
    next.write_all(http_response("200 OK", "Content-Type: text/html\r\n", "<title>Next</title>").as_bytes()).expect("destination");
    finished(&mut session, &format!("{url}next"));
    shut(child, session);
}

/// Chromium makes one load of two reloads, and none of a move forward and
/// back: the wait for the newest request ends all the same, be it the second
/// of them or a navigation asked for with them, and so does the next load's.
#[test]
fn a_request_chromium_folds_into_another_ends() {
    let Some(runtime) = cef() else { return };
    let hold = Arc::new(AtomicBool::new(false));
    let (url, kept, stop) = http_held(Arc::clone(&hold));
    let (child, mut session) = page_with(&scratch("loads-folded"), &runtime, "<p>before</p>");
    let mut load = 1;
    for (first, second, navigates) in [(Go::Forward, Go::Back, false), (Go::Reload, Go::Reload, false), (Go::Reload, Go::Reload, true)] {
        for name in ["a", "b"] {
            load += 1;
            session.send(&Request::Navigate { page: 1, url: format!("{url}{name}"), load });
            session.wait_for_load(1, load);
        }
        load += 1;
        session.send(&Request::Go { page: 1, go: Go::Back, load });
        session.wait_for_load(1, load);
        hold.store(true, Ordering::Release);
        for go in [first, second] {
            load += 1;
            session.send(&Request::Go { page: 1, go, load });
        }
        if navigates {
            load += 1;
            session.send(&Request::Navigate { page: 1, url: format!("{url}c"), load });
        }
        std::thread::sleep(Duration::from_millis(200));
        hold.store(false, Ordering::Release);
        for mut stream in kept.lock().expect("kept").drain(..) {
            let _ = stream.write_all(http_response("200 OK", "Content-Type: text/html\r\n", "<!doctype html><title>Late</title>").as_bytes());
        }
        session.until("the newest's end", |push| matches!(push, Push::Event { load: ended, .. } if *ended == load));
        load += 1;
        session.send(&Request::Navigate { page: 1, url: format!("{url}{load}"), load });
        let end = session.until("the next load's end", |push| matches!(push, Push::Event { .. }));
        assert!(matches!(end, Push::Event { load: ended, .. } if ended == load), "{end:?}");
    }
    stop.store(true, Ordering::Release);
    shut(child, session);
}

/// A plain reload takes a fresh script from the cache. One without the cache
/// asks the server again, and ends under its own serial.
#[test]
fn an_uncached_reload_asks_for_what_the_cache_still_holds() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("uncached-reload");
    let (child, mut session) = spawn(&staged(&runtime, &dir.join("staged")), &dir.join("profile"));
    let asked = Arc::new(AtomicUsize::new(0));
    let count = Arc::clone(&asked);
    let (port, stop) = serve(move |stream| answer(stream, |head| {
        if head.starts_with("GET /kept.js ") {
            count.fetch_add(1, Ordering::SeqCst);
            return http_response("200 OK", "Content-Type: text/javascript\r\nCache-Control: max-age=3600\r\n", "1");
        }
        http_response("200 OK", "Content-Type: text/html\r\n", "<title>Page</title><script src=/kept.js></script>")
    }));
    session.send(&Request::Open { page: 1, url: format!("http://127.0.0.1:{port}/"), viewport: viewport(), hidden: false, load: 1 });
    session.wait_for_load(1, 1);
    for (load, go, expected) in [(2, Go::Reload, 1), (3, Go::ReloadUncached, 2)] {
        session.send(&Request::Go { page: 1, go, load });
        session.wait_for_load(1, load);
        assert_eq!(asked.load(Ordering::SeqCst), expected, "{go:?}");
    }
    stop.store(true, Ordering::Release);
    shut(child, session);
}
