//! The staged helper, driven over a control socket.
//!
//! What needs a real CEF runs on the runtime `support/runtime.rs` chooses:
//! `ROMACS_TEST_CEF` names, and so requires, one; unset, Linux's
//! `/usr/lib/cef` or `skipped:`. Only the DMA-BUF journeys need Linux
//! (`support/framed.rs`). The ABI and loader refusals run on Linux: their
//! libcef is the build's ELF stub, or none.

#[cfg(target_os = "linux")]
#[path = "support/formats.rs"]
mod formats;
#[cfg(target_os = "linux")]
#[path = "support/framed.rs"]
mod framed;
#[path = "support/hold.rs"]
mod hold;
#[path = "support/http.rs"]
mod http;
#[path = "support/loads.rs"]
mod loads;
#[path = "support/mailto.rs"] mod mailto;
#[path = "support/menu.rs"] mod menu;
#[path = "support/paint.rs"]
mod paint;
#[path = "support/private.rs"]
mod private;
#[path = "support/processes.rs"]
mod processes;
#[path = "support/runtime.rs"]
mod runtime;
#[path = "support/session.rs"]
mod session;
#[path = "support/software.rs"]
mod software;
#[path = "support/webstore.rs"]
mod webstore;
#[path = "support/video.rs"] mod video;

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use http::{http_held, http_response, http_serve, http_server, http_trickle};
use processes::{group_alive, leftovers, sandboxed_renderers};
use romacs_browser_proto::{Ask, Dialog, DownloadStatus, FileMode, Go, POPUP_BASE, PageEvent, PageState, PopupDisposition, Push, Request, Viewport, exit};
use runtime::cef;
use session::{BOUND, Launch, Session, answered, evaluate_call, evaluate_on, fixture, next_prompt, page_launched, page_with, scratch, shut, spawn, staged, value_of, viewport, wait};

/// The ELF stub the binary links: Linux's alone.
#[cfg(target_os = "linux")]
#[test]
fn a_stub_libcef_is_refused_by_its_abi() {
    use romacs_browser_proto::stage::Runtime;
    let dir = scratch("abi");
    let runtime = dir.join("runtime");
    std::fs::create_dir_all(&runtime).expect("runtime");
    std::fs::copy(env!("ROMACS_BROWSER_STUB_LIBCEF"), runtime.join("libcef.so")).expect("the stub");
    std::fs::write(runtime.join("icudtl.dat"), b"").expect("icu data");
    let staged = staged(&Runtime::at(&runtime).expect("a runtime"), &dir.join("staged"));
    let mut child = spawn(&staged, &dir.join("profile")).0;
    let (code, stderr) = wait(&mut child);
    println!("exit {code:?}: {stderr}");
    assert_eq!(code, Some(exit::ABI), "{stderr}");
    assert!(stderr.contains("does not serve CEF API 15100"), "{stderr}");
}

/// Linux's loader names `libcef.so`; macOS's framework loader is the
/// helper's to come.
#[cfg(target_os = "linux")]
#[test]
fn no_libcef_stops_the_loader() {
    use romacs_browser_proto::stage;
    use session::{SPAWN, helper};
    let dir = scratch("loader");
    {
        let _guard = SPAWN.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        std::fs::copy(helper(), dir.join(stage::HELPER)).expect("the helper alone");
    }
    let mut child = spawn(&dir, &dir.join("profile")).0;
    let (code, stderr) = wait(&mut child);
    println!("exit {code:?}: {stderr}");
    assert_eq!(code, Some(exit::LOADER), "{stderr}");
    assert!(stderr.contains("libcef.so"), "{stderr}");
}

#[test]
fn a_page_opens_answers_navigates_and_closes() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("page");
    let staged = staged(&runtime, &dir.join("staged"));
    let (mut child, mut session) = spawn(&staged, &dir.join("profile"));
    let ready = session.until("Ready", |push| matches!(push, Push::Ready { .. }));
    assert!(matches!(&ready, Push::Ready { api: 15100, .. }), "{ready:?}");

    let first = fixture(&dir, "first.html", "First fixture");
    session.send(&Request::Open { page: 1, url: first, viewport: viewport(), hidden: false, load: 1 });
    session.until("the first title", |push| matches!(push, Push::State { page: 1, state: PageState { title, .. } } if title == "First fixture"));
    session.wait_for_load(1, 1);

    session.send(&Request::Call { page: 1, request: 41, method: "Runtime.evaluate".into(), params: r#"{"expression":"1+1","returnByValue":true}"#.into() });
    let Push::Reply { ok, result, .. } = session.until("the reply", |push| matches!(push, Push::Reply { request: 41, .. })) else { unreachable!() };
    let value: serde_json::Value = serde_json::from_str(&result).expect("a JSON result");
    assert!(ok, "{result}");
    assert_eq!(value["result"]["value"], 2, "{result}");

    // A renderer is confined a moment after it starts (on Linux, in its
    // namespaces before its seccomp filter): look again, within a bound.
    let pid = child.id();
    let deadline = Instant::now() + Duration::from_secs(10);
    let renderers = loop {
        let renderers = sandboxed_renderers(pid);
        if (!renderers.is_empty() && renderers.iter().all(|(_, sandboxed, _)| *sandboxed)) || Instant::now() > deadline {
            break renderers;
        }
        std::thread::sleep(Duration::from_millis(50));
    };
    for (renderer, sandboxed, report) in &renderers {
        println!("sandbox: renderer {renderer} sandboxed={sandboxed}: {report}");
    }
    assert!(!renderers.is_empty() && renderers.iter().all(|(_, sandboxed, _)| *sandboxed), "renderers not sandboxed: {renderers:?}\nthe helper's group:\n{}", leftovers(pid));

    let second = fixture(&dir, "second.html", "Second fixture");
    session.send(&Request::Navigate { page: 1, url: second, load: 2 });
    session.until("the second title", |push| matches!(push, Push::State { page: 1, state: PageState { title, .. } } if title == "Second fixture"));

    session.send(&Request::Close { page: 1 });
    session.until("Closed", |push| matches!(push, Push::Closed { page: 1, itself: false }));
    session.send(&Request::Shutdown);
    let (code, stderr) = wait(&mut child);
    println!("exit {code:?}: {stderr}");
    assert_eq!(code, Some(0), "{stderr}");
    let deadline = Instant::now() + Duration::from_secs(10);
    while group_alive(pid) && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(50));
    }
    assert!(!group_alive(pid), "processes left in the helper's group:\n{}", leftovers(pid));
}

#[test]
fn a_second_helper_on_a_profile_in_use_is_refused() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("lock");
    let staged = staged(&runtime, &dir.join("staged"));
    let profile = dir.join("profile");
    let (mut first, mut session) = spawn(&staged, &profile);
    session.until("Ready", |push| matches!(push, Push::Ready { .. }));
    let (mut second, _second_session) = spawn(&staged, &profile);
    let (code, stderr) = wait(&mut second);
    println!("second exit {code:?}: {stderr}");
    assert_eq!(code, Some(exit::INIT), "{stderr}");
    assert!(stderr.contains("profile-locked:") && stderr.contains(&profile.display().to_string()), "{stderr}");
    session.send(&Request::Shutdown);
    assert_eq!(wait(&mut first).0, Some(0));
}

#[test]
fn text_commits_into_password_and_text_inputs() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("text-commit");
    let staged = staged(&runtime, &dir.join("staged"));
    let (mut child, mut session) = spawn(&staged, &dir.join("profile"));
    session.until("Ready", |push| matches!(push, Push::Ready { .. }));

    let html = "<!doctype html><title>Inputs</title>\
                <input id=pw type=password><input id=txt type=text>\
                <textarea id=ta></textarea><div id=ce contenteditable=true></div>";
    let path = dir.join("inputs.html");
    std::fs::write(&path, html).expect("fixture");
    let url = format!("file://{}", path.display());
    session.send(&Request::Open { page: 1, url, viewport: viewport(), hidden: false, load: 1 });
    session.wait_for_load(1, 1);

    let mut req = 10u64;
    let mut expect_text = |session: &mut Session, setup: &str, blur_host: bool, text: &str, read: &str| {
        req += 1;
        assert_eq!(session.evaluate(req, setup), Some(serde_json::json!(true)), "{setup}");
        if blur_host {
            session.send(&Request::Focus { page: 1, focused: false });
            req += 1;
            let _ = session.evaluate(req, "true");
        }
        session.send(&Request::Text { page: 1, text: text.into() });
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            req += 1;
            let got = session.evaluate(req, read);
            if got == Some(serde_json::json!(text)) {
                return;
            }
            assert!(Instant::now() < deadline, "{read}: expected {text:?}, got {got:?}");
            std::thread::sleep(Duration::from_millis(20));
        }
    };

    expect_text(&mut session, "pw.focus(); true", true, "s3cr3t!λ", "pw.value");
    expect_text(&mut session, "txt.focus(); true", false, "hello ünï", "txt.value");
    expect_text(&mut session, "ta.focus(); true", true, "line1\nline2", "ta.value");
    expect_text(&mut session, "ce.focus(); true", false, "rich text", "ce.textContent");

    session.send(&Request::Close { page: 1 });
    session.until("Closed", |push| matches!(push, Push::Closed { page: 1, .. }));
    session.send(&Request::Shutdown);
    let (code, stderr) = wait(&mut child);
    assert_eq!(code, Some(0), "{stderr}");
}

#[test]
fn close_during_bootstrap_keeps_helper_alive() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("bootstrap-close");
    let staged = staged(&runtime, &dir.join("staged"));
    let (url, _hits, stop) = http_server("<!doctype html><title>Fast</title><p>ok</p>");
    let (mut child, mut session) = spawn(&staged, &dir.join("profile"));
    session.until("Ready", |push| matches!(push, Push::Ready { .. }));

    for page in 1..=5u64 {
        session.send(&Request::Open { page, url: url.clone(), viewport: viewport(), hidden: false, load: 1 });
        session.send(&Request::Close { page });
        session.until("Closed", |push| matches!(push, Push::Closed { page: p, .. } if *p == page));
    }
    session.send(&Request::Open { page: 1, url: "about:blank".into(), viewport: viewport(), hidden: false, load: 1 });
    session.wait_for_load(1, 1);
    assert_eq!(session.evaluate(10, "1+1"), Some(serde_json::json!(2)));
    session.send(&Request::Close { page: 1 });
    session.until("Closed", |push| matches!(push, Push::Closed { page: 1, .. }));
    session.send(&Request::Shutdown);
    let (code, stderr) = wait(&mut child);
    stop.store(true, Ordering::Release);
    assert_eq!(code, Some(0), "{stderr}");
}

#[test]
fn cross_document_history_waits_for_the_document() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("history-document");
    let (child, mut session) = page_with(&dir, &runtime, "<p>First</p>");
    let other = fixture(&dir, "other.html", "Other");
    session.send(&Request::Navigate { page: 1, url: other, load: 2 });
    session.wait_for_load(1, 2);
    for (load, go) in [(3, Go::Back), (4, Go::Forward)] {
        let script = "onbeforeunload = () => {
            history.replaceState(null, '', '#replace');
            history.pushState(null, '', '#push');
            location.hash = 'click';
        }; true";
        assert_eq!(session.evaluate(1, script), Some(true.into()));
        session.send(&Request::Go { page: 1, go, load });
        let end = session.until("history load", |push| matches!(push, Push::Event { load: serial, .. } if *serial == load));
        assert!(matches!(end, Push::Event { event: PageEvent::LoadFinished, status: 200, .. }), "{end:?}");
    }
    shut(child, session);
}

/// The outgoing document can even claim the target's exact URL.
#[test]
fn history_waits_through_a_matching_replace_state() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("history-replace");
    let staged = staged(&runtime, &dir.join("staged"));
    let (url, _, stop) = http_server("<!doctype html><title>History</title>");
    let (child, mut session) = spawn(&staged, &dir.join("profile"));
    session.until("Ready", |push| matches!(push, Push::Ready { .. }));
    session.send(&Request::Open { page: 1, url: url.clone(), viewport: viewport(), hidden: false, load: 1 });
    session.wait_for_load(1, 1);
    session.send(&Request::Navigate { page: 1, url: format!("{url}other"), load: 2 });
    session.wait_for_load(1, 2);
    let script = "history.replaceState(null, '', '/#here');
                  onbeforeunload = () => { history.replaceState(null, '', '/') }; true";
    assert_eq!(session.evaluate(11, script), Some(true.into()));
    session.send(&Request::Go { page: 1, go: Go::Back, load: 3 });
    // Restoring a cached document can also have status zero. Count
    // through CEF's final loading-state update, after the document end.
    let mut ends = Vec::new();
    session.until("Back finished", |push| {
        if let Push::Event { event: PageEvent::LoadFinished, load, .. } = push {
            ends.push(*load);
        }
        matches!(push, Push::State { state, .. } if !state.loading && state.can_go_forward)
    });
    shut(child, session);
    stop.store(true, Ordering::Release);
    assert_eq!(ends, [3]);
}

#[test]
fn fragment_history_finishes_each_requested_load() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("fragment-history");
    let (child, mut session) = page_with(&dir, &runtime, "<p id=there>There</p>");
    let url = format!("file://{}", dir.join("page.html").display());
    for (load, fragment) in [(2, "#there"), (3, "#here")] {
        session.send(&Request::Navigate { page: 1, url: format!("{url}{fragment}"), load });
        session.wait_for_load(1, load);
    }
    for (load, go, fragment) in [(4, Go::Back, "#there"), (5, Go::Back, ""), (6, Go::Forward, "#there")] {
        session.send(&Request::Go { page: 1, go, load });
        let expected = format!("{url}{fragment}");
        session.until("the destination", |push| matches!(push, Push::State { state, .. } if state.url == expected));
        session.wait_for_load(1, load);
    }
    shut(child, session);
}

#[test]
fn reload_stop_and_history_during_bootstrap() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("bootstrap-go-history");
    let staged = staged(&runtime, &dir.join("staged"));
    let (url, hits, stop) = http_server("<!doctype html><title>Boot</title><p>ok</p>");
    let (mut child, mut session) = spawn(&staged, &dir.join("profile"));
    session.until("Ready", |push| matches!(push, Push::Ready { .. }));

    // B2: Open(load=1) -> immediate Go(Reload, load=2) must settle serial 2.
    session.send(&Request::Open { page: 1, url: url.clone(), viewport: viewport(), hidden: false, load: 1 });
    session.send(&Request::Go { page: 1, go: Go::Reload, load: 2 });
    session.wait_for_load(1, 2);

    // B3: Fresh HTTP open has exactly 1 navigation history entry (no about:blank) and can_go_back == false.
    session.send(&Request::Call { page: 1, request: 20, method: "Page.getNavigationHistory".into(), params: "{}".into() });
    let Push::Reply { ok, result, .. } = session.until("history", |push| matches!(push, Push::Reply { request: 20, .. })) else { unreachable!() };
    assert!(ok, "{result}");
    let hist: serde_json::Value = serde_json::from_str(&result).expect("history json");
    assert_eq!(hist["currentIndex"], 0, "{hist}");
    assert_eq!(hist["entries"].as_array().map(Vec::len), Some(1), "{hist}");
    assert_eq!(hist["entries"][0]["url"], url, "{hist}");
    session.send(&Request::Close { page: 1 });
    session.until("Closed 1", |push| matches!(push, Push::Closed { page: 1, .. }));

    // B2: Open(load=1) -> immediate Go(Stop) settles and never contacts the HTTP server.
    hits.store(0, Ordering::SeqCst);
    session.send(&Request::Open { page: 2, url: url.clone(), viewport: viewport(), hidden: false, load: 1 });
    session.send(&Request::Go { page: 2, go: Go::Stop, load: 1 });
    session.until("stop settled", |push| matches!(push, Push::Event { page: 2, event: PageEvent::LoadFailed, load: 1, .. }));
    std::thread::sleep(Duration::from_millis(350));
    assert_eq!(hits.load(Ordering::SeqCst), 0, "stopped bootstrap must not hit the HTTP server");
    session.send(&Request::Close { page: 2 });
    session.until("Closed 2", |push| matches!(push, Push::Closed { page: 2, .. }));

    // Direct about:blank open still settles serial 1 cleanly.
    session.send(&Request::Open { page: 3, url: "about:blank".into(), viewport: viewport(), hidden: false, load: 1 });
    session.wait_for_load(3, 1);
    session.send(&Request::Close { page: 3 });
    session.until("Closed 3", |push| matches!(push, Push::Closed { page: 3, .. }));

    session.send(&Request::Shutdown);
    let (code, stderr) = wait(&mut child);
    stop.store(true, Ordering::Release);
    assert_eq!(code, Some(0), "{stderr}");
}

/// A stop ends the load it gives up, whatever names it: CEF names no URL
/// for a reload or a move in history.
#[test]
fn a_stop_ends_the_load_the_session_waits_for() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("stop");
    let staged = staged(&runtime, &dir.join("staged"));
    let hold = Arc::new(AtomicBool::new(false));
    let (url, kept, stop) = http_held(Arc::clone(&hold));
    // Else a page gone back to is there at once.
    let launch = Launch { switches: vec!["--disable-features=BackForwardCache".into()], ..Launch::default() };
    let (child, mut session, _) = session::spawn_with(&staged, &dir.join("profile"), &launch);
    session.until("Ready", |push| matches!(push, Push::Ready { .. }));
    session.send(&Request::Open { page: 1, url: url.clone(), viewport: viewport(), hidden: false, load: 1 });
    session.wait_for_load(1, 1);
    session.send(&Request::Navigate { page: 1, url: format!("{url}other"), load: 2 });
    session.wait_for_load(1, 2);

    let keep_waiting = |session: &mut Session, request: &Request| {
        let before = kept.lock().expect("kept").len();
        session.send(request);
        let deadline = Instant::now() + Duration::from_secs(10);
        while kept.lock().expect("kept").len() == before {
            assert!(Instant::now() < deadline, "{request:?} reaches the server");
            std::thread::sleep(Duration::from_millis(10));
        }
    };
    let ended = |session: &mut Session| session.until("an end", |push| matches!(push, Push::Event { .. }));
    let aborted = |load| Push::Event { page: 1, event: PageEvent::LoadFailed, status: -3, load };
    let done = |load| Push::Event { page: 1, event: PageEvent::LoadFinished, status: 200, load };
    hold.store(true, Ordering::Release);
    for (load, go) in [(3, Go::Reload), (4, Go::Back)] {
        keep_waiting(&mut session, &Request::Go { page: 1, go, load });
        session.send(&Request::Go { page: 1, go: Go::Stop, load });
        assert_eq!(ended(&mut session), aborted(load));
    }
    // What CEF says of the stopped load is not taken for the next one's.
    keep_waiting(&mut session, &Request::Navigate { page: 1, url: format!("{url}away"), load: 5 });
    hold.store(false, Ordering::Release);
    session.send(&Request::Go { page: 1, go: Go::Stop, load: 5 });
    session.send(&Request::Navigate { page: 1, url: format!("{url}away"), load: 6 });
    assert_eq!((ended(&mut session), ended(&mut session)), (aborted(5), done(6)));

    // A document that is there in part is a load that finished.
    session.send(&Request::Navigate { page: 1, url: format!("{url}half"), load: 7 });
    session.until("its start", |push| matches!(push, Push::State { state, .. } if state.url.ends_with("half")));
    session.send(&Request::Go { page: 1, go: Go::Stop, load: 7 });
    session.wait_for_load(1, 7);
    // A stop on a page at rest ends nothing, and leaves the next load alone.
    session.send(&Request::Go { page: 1, go: Go::Stop, load: 7 });
    session.send(&Request::Navigate { page: 1, url, load: 8 });
    assert_eq!(ended(&mut session), done(8));
    shut(child, session);
    stop.store(true, Ordering::Release);
}

#[test]
fn script_dialogs_wait_for_the_sessions_answer() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("script-dialogs");
    let (child, mut session) = page_with(&dir, &runtime, "<p>dialogs");
    let (ask, value) = answered(&mut session, 11, "confirm('Sure?')", true, &[]);
    assert!(matches!(&ask, Ask::Script { dialog: Dialog::Confirm, message, .. } if message == "Sure?"), "{ask:?}");
    assert_eq!(value, serde_json::json!(true));
    assert_eq!(answered(&mut session, 12, "confirm('Again?')", false, &[]).1, serde_json::json!(false));
    let (ask, value) = answered(&mut session, 13, "prompt('Name?', 'λ')", true, &["Ann"]);
    assert!(matches!(&ask, Ask::Script { dialog: Dialog::Prompt, default, .. } if default == "λ"), "{ask:?}");
    assert_eq!(value, serde_json::json!("Ann"));
    assert_eq!(answered(&mut session, 14, "prompt('Name?')", false, &[]).1, serde_json::Value::Null);
    let (ask, _) = answered(&mut session, 15, "alert('Hi'); 1", true, &[]);
    assert!(matches!(ask, Ask::Script { dialog: Dialog::Alert, .. }));

    // A reply to a prompt no longer held changes nothing.
    session.send(&Request::PromptReply { prompt: 1, ok: true, values: vec![] });
    assert_eq!(session.evaluate(16, "1+1"), Some(serde_json::json!(2)));
    shut(child, session);
}

#[test]
fn a_closing_page_drops_its_prompts() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("prompt-close");
    let (child, mut session) = page_with(&dir, &runtime, "<p>close");
    evaluate_call(&mut session, 11, "confirm('Stay?')");
    let (prompt, _) = next_prompt(&mut session);
    session.send(&Request::Close { page: 1 });
    session.until("the prompt gone", |push| matches!(push, Push::PromptGone { page: 1, prompt: p } if *p == prompt));
    session.until("Closed", |push| matches!(push, Push::Closed { page: 1, .. }));
    shut(child, session);
}

#[test]
fn moving_on_drops_the_pages_dialogs() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("prompt-navigate");
    let (child, mut session) = page_with(&dir, &runtime, "<p>stay");
    evaluate_call(&mut session, 11, "confirm('Stay?')");
    let (prompt, _) = next_prompt(&mut session);
    let next = fixture(&dir, "next.html", "Next");
    session.send(&Request::Navigate { page: 1, url: next, load: 2 });
    session.until("the dialog gone", |push| matches!(push, Push::PromptGone { page: 1, prompt: p } if *p == prompt));
    session.wait_for_load(1, 2);
    assert_eq!(session.evaluate(12, "document.title"), Some(serde_json::json!("Next")));
    shut(child, session);
}

#[test]
fn a_file_chooser_takes_the_paths_chosen() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("file-chooser");
    let (child, mut session) = page_with(&dir, &runtime, "<input id=f type=file multiple accept='.txt'>");
    let (a, b) = (dir.join("a.txt"), dir.join("b.txt"));
    std::fs::write(&a, "a").expect("a");
    std::fs::write(&b, "b").expect("b");
    evaluate_call(&mut session, 11, "f.click(); true");
    let (prompt, ask) = next_prompt(&mut session);
    assert!(matches!(&ask, Ask::File { mode: FileMode::OpenMultiple, accept, .. } if accept.iter().any(|f| f == ".txt")), "{ask:?}");
    let paths = vec![a.display().to_string(), b.display().to_string()];
    session.send(&Request::PromptReply { prompt, ok: true, values: paths });
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut request = 20;
    loop {
        request += 1;
        let names = session.evaluate(request, "Array.from(f.files).map(f => f.name).join(',')");
        if names == Some(serde_json::json!("a.txt,b.txt")) {
            break;
        }
        assert!(Instant::now() < deadline, "files: {names:?}");
        std::thread::sleep(Duration::from_millis(50));
    }
    shut(child, session);
}

#[test]
fn a_download_goes_where_the_session_says() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("download");
    let (url, stop) = http_serve(|_| http_response("200 OK", "Content-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=\"data.bin\"\r\n", "payload"));
    let (child, mut session) = page_with(&dir, &runtime, "<p>download");
    session.send(&Request::Navigate { page: 1, url: format!("{url}data.bin"), load: 2 });
    let (prompt, ask) = next_prompt(&mut session);
    assert!(matches!(&ask, Ask::Download { name, .. } if name == "data.bin"), "{ask:?}");
    let target = dir.join("saved.bin");
    session.send(&Request::PromptReply { prompt, ok: true, values: vec![target.display().to_string()] });
    let done = session.until("the download's end", |push| matches!(push, Push::Download { page: 1, download } if download.status.ended()));
    assert!(matches!(&done, Push::Download { download, .. } if download.status == DownloadStatus::Complete), "{done:?}");
    assert_eq!(std::fs::read_to_string(&target).ok().as_deref(), Some("payload"));
    stop.store(true, Ordering::Release);
    shut(child, session);
}

#[test]
fn a_refused_download_is_canceled() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("download-refused");
    let (url, stop) = http_serve(|_| http_response("200 OK", "Content-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=\"no.bin\"\r\n", "payload"));
    let (child, mut session) = page_with(&dir, &runtime, "<p>refuse");
    session.send(&Request::Navigate { page: 1, url: format!("{url}no.bin"), load: 2 });
    let (prompt, _) = next_prompt(&mut session);
    session.send(&Request::PromptReply { prompt, ok: false, values: vec![] });
    let done = session.until("the download's end", |push| matches!(push, Push::Download { page: 1, download } if download.status.ended()));
    assert!(matches!(&done, Push::Download { download, .. } if download.status == DownloadStatus::Canceled), "{done:?}");
    assert_eq!(session.evaluate(12, "1+1"), Some(serde_json::json!(2)), "the page lives on");
    stop.store(true, Ordering::Release);
    shut(child, session);
}

#[test]
fn a_closing_page_cancels_its_downloads() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("download-close");
    let (url, stop) = http_trickle();
    let (child, mut session) = page_with(&dir, &runtime, "<p>slow");
    session.send(&Request::Navigate { page: 1, url, load: 2 });
    let (prompt, _) = next_prompt(&mut session);
    session.send(&Request::PromptReply { prompt, ok: true, values: vec![dir.join("slow.bin").display().to_string()] });
    session.until("the download running", |push| matches!(push, Push::Download { page: 1, download } if download.received > 0));
    session.send(&Request::Close { page: 1 });
    let ended = session.until("its end", |push| matches!(push, Push::Download { page: 1, download } if download.status.ended()) || matches!(push, Push::Closed { .. }));
    assert!(matches!(&ended, Push::Download { download, .. } if download.status == DownloadStatus::Canceled), "said canceled before the close: {ended:?}");
    stop.store(true, Ordering::Release);
    shut(child, session);
}

/// A page that closes while its download is asked about says it canceled,
/// whether or not CEF reported a change of it first.
#[test]
fn a_page_closed_before_its_download_starts_cancels_it() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("download-asked-close");
    let (url, stop) = http_serve(|_| http_response("200 OK", "Content-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=\"asked.bin\"\r\n", "payload"));
    let (child, mut session) = page_with(&dir, &runtime, "<p>asked");
    private::open_private(&mut session, 2, "about:blank");
    let target = format!("{url}asked.bin");
    for (page, expected) in [(1, target.as_str()), (2, "")] {
        session.send(&Request::Navigate { page, url: target.clone(), load: 2 });
        let prompt = session.until("download prompt", |push| matches!(push, Push::Prompt { page: p, .. } if *p == page));
        let Push::Prompt { ask: Ask::Download { download: asked, url, .. }, .. } = prompt else { panic!("{prompt:?}") };
        assert_eq!(url, expected, "prompt URL on page {page}");
        session.send(&Request::Close { page });
        let ended = session.until("its end", |push| matches!(push, Push::Download { download, .. } if download.status.ended()) || matches!(push, Push::Closed { .. }));
        let Push::Download { page: p, download } = ended else { panic!("expected cancellation before close: {ended:?}") };
        assert_eq!((p, download.id, download.status), (page, asked, DownloadStatus::Canceled));
        assert_eq!(download.url, expected, "cancellation URL on page {page}");
        session.until("page closed", |push| matches!(push, Push::Closed { page: p, .. } if *p == page));
    }
    stop.store(true, Ordering::Release);
    shut(child, session);
}

#[test]
fn a_refused_leave_ends_the_sessions_navigation() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("unload-refused");
    let (child, mut session) = page_with(&dir, &runtime, "<p>stay");
    let guard = "addEventListener('beforeunload', event => { event.preventDefault(); event.returnValue = 'stay'; }); true";
    evaluate_call(&mut session, 11, guard);
    session.until("the guard", |push| matches!(push, Push::Reply { request: 11, .. }));
    let next = fixture(&dir, "next.html", "Next");
    session.send(&Request::Navigate { page: 1, url: next, load: 2 });
    let (prompt, ask) = next_prompt(&mut session);
    assert!(matches!(ask, Ask::Unload { reload: false, .. }), "{ask:?}");
    session.send(&Request::PromptReply { prompt, ok: false, values: vec![] });
    session.until("the navigation's end", |push| matches!(push, Push::Event { page: 1, event: PageEvent::LoadFailed, load: 2, .. }));
    assert_eq!(session.evaluate(12, "document.title"), Some(serde_json::json!("Asks")), "the page stayed");
    shut(child, session);
}

#[test]
fn moving_on_drops_a_credentials_question() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("auth-navigate");
    let (url, stop) = http_serve(|_| http_response("401 Unauthorized", "WWW-Authenticate: Basic realm=\"tests\"\r\n", "no"));
    let (child, mut session) = page_with(&dir, &runtime, "<p>auth");
    session.send(&Request::Navigate { page: 1, url, load: 2 });
    let (prompt, ask) = next_prompt(&mut session);
    assert!(matches!(ask, Ask::Auth { .. }), "{ask:?}");
    let next = fixture(&dir, "next.html", "Next");
    session.send(&Request::Navigate { page: 1, url: next, load: 3 });
    session.until("the question gone", |push| matches!(push, Push::PromptGone { page: 1, prompt: p } if *p == prompt));
    session.wait_for_load(1, 3);
    assert_eq!(session.evaluate(12, "document.title"), Some(serde_json::json!("Next")));
    stop.store(true, Ordering::Release);
    shut(child, session);
}

/// Media access is the one kind a windowless page asks: Chromium itself
/// refuses notifications, geolocation and the clipboard there unasked.
#[test]
fn media_access_is_the_sessions_to_give() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("permission");
    let (url, stop) = http_serve(|_| http_response("200 OK", "Content-Type: text/html\r\n", "<!doctype html><title>Media</title>"));
    // Chromium's own device: it lists no microphone that is not plugged in,
    // and the machine's is not to be opened.
    let launch = Launch { switches: vec!["--use-fake-device-for-media-stream".into()], ..Launch::default() };
    let (child, mut session) = page_launched(&dir, &runtime, "<p>media", &launch);
    session.send(&Request::Navigate { page: 1, url, load: 2 });
    session.wait_for_load(1, 2);
    let ask = "navigator.mediaDevices.getUserMedia({audio: true}).then(() => document.title = 'granted', e => document.title = e.name); true";
    for (request, ok, answer) in [(11, false, "NotAllowedError"), (12, true, "granted")] {
        evaluate_call(&mut session, request, ask);
        let (prompt, asked) = next_prompt(&mut session);
        assert!(matches!(&asked, Ask::Permission { permissions, .. } if permissions == &["microphone"]), "{asked:?}");
        session.send(&Request::PromptReply { prompt, ok, values: Vec::new() });
        let answered = session.until("the page's answer", |push| matches!(push, Push::State { page: 1, state: PageState { title, .. } } if title != "Media"));
        assert!(matches!(&answered, Push::State { state: PageState { title, .. }, .. } if title == answer), "{ok}: {answered:?}");
        let _ = session.evaluate(request + 10, "document.title = 'Media'");
    }
    stop.store(true, Ordering::Release);
    shut(child, session);
}

#[test]
fn http_credentials_come_from_the_session() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("auth");
    // "ann:pw" in base64.
    let (url, stop) = http_serve(|head| if head.contains("Authorization: Basic YW5uOnB3") {
        http_response("200 OK", "Content-Type: text/html\r\n", "<!doctype html><title>Authed</title>")
    } else {
        http_response("401 Unauthorized", "WWW-Authenticate: Basic realm=\"tests\"\r\nContent-Type: text/html\r\n", "no")
    });
    let (child, mut session) = page_with(&dir, &runtime, "<p>auth");
    session.send(&Request::Navigate { page: 1, url, load: 2 });
    let (prompt, ask) = next_prompt(&mut session);
    assert!(matches!(&ask, Ask::Auth { realm, scheme, proxy: false, .. } if realm == "tests" && scheme == "basic"), "{ask:?}");
    session.send(&Request::PromptReply { prompt, ok: true, values: vec!["ann".into(), "pw".into()] });
    session.until("the authed title", |push| matches!(push, Push::State { page: 1, state: PageState { title, .. } } if title == "Authed"));
    stop.store(true, Ordering::Release);
    shut(child, session);
}

/// The first page a page opens.
const POPUP: u64 = POPUP_BASE + 1;

#[test]
fn window_open_makes_a_linked_page_that_closes_itself() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("popup-linked");
    let popup = dir.join("auth.html");
    std::fs::write(&popup, "<!doctype html><title>Auth</title><script>window.opener.postMessage('oauth-ok', '*')</script>").expect("fixture");
    let body = "<script>window.got = []; addEventListener('message', event => got.push(event.data))</script>";
    let (child, mut session) = page_with(&dir, &runtime, body);
    let url = format!("file://{}", popup.display());
    evaluate_call(&mut session, 11, &format!("window.open({}, 'auth', 'width=400,height=300') !== null", serde_json::json!(url)));
    let opened = session.until("the popup", |push| matches!(push, Push::PopupOpened { .. }));
    assert_eq!(opened, Push::PopupOpened { opener: 1, page: POPUP, url: url.clone(), disposition: PopupDisposition::Popup });
    assert_eq!(value_of(&mut session, 11), serde_json::json!(true));
    session.wait_for_load(POPUP, 1);
    let deadline = Instant::now() + BOUND;
    while session.evaluate(12, "window.got.join()") != Some(serde_json::json!("oauth-ok")) {
        assert!(Instant::now() < deadline, "the opener never got the popup's message");
        std::thread::sleep(Duration::from_millis(50));
    }
    evaluate_on(&mut session, POPUP, 13, "window.close()");
    session.until("the popup closed", |push| matches!(push, Push::Closed { page: POPUP, itself: true }));
    assert_eq!(session.evaluate(14, "1+1"), Some(serde_json::json!(2)), "the opener stays");
    shut(child, session);
}

#[test]
fn a_popup_takes_its_id_past_the_base_the_session_gave() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("popup-base");
    let (child, mut session) = page_with(&dir, &runtime, "<p>opener");
    let base = 5 * POPUP_BASE;
    session.send(&Request::PopupIds { base });
    evaluate_call(&mut session, 11, "window.open('about:blank', 'x', 'width=300,height=200') !== null");
    let opened = session.until("the popup", |push| matches!(push, Push::PopupOpened { .. }));
    assert!(matches!(opened, Push::PopupOpened { page, .. } if page == base + 1), "{opened:?}");
    shut(child, session);
}

#[test]
fn a_blank_target_link_opens_a_page_at_its_url() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("popup-blank");
    let next = fixture(&dir, "next.html", "Next");
    let (child, mut session) = page_with(&dir, &runtime, &format!("<a id=a href=\"{next}\" target=_blank>next</a>"));
    evaluate_call(&mut session, 11, "document.getElementById('a').click(), 1");
    let opened = session.until("the new page", |push| matches!(push, Push::PopupOpened { .. }));
    assert_eq!(opened, Push::PopupOpened { opener: 1, page: POPUP, url: next.clone(), disposition: PopupDisposition::ForegroundTab });
    session.until("its title", |push| matches!(push, Push::State { page: POPUP, state: PageState { title, .. } } if title == "Next"));
    session.wait_for_load(POPUP, 1);
    session.send(&Request::Resize { page: POPUP, viewport: Viewport { width: 640, height: 480, scale: 1.0 } });
    evaluate_on(&mut session, POPUP, 12, "innerWidth");
    assert_eq!(value_of(&mut session, 12), serde_json::json!(640), "it takes its own size");
    session.send(&Request::Close { page: POPUP });
    session.until("Closed", |push| matches!(push, Push::Closed { page: POPUP, itself: false }));
    shut(child, session);
}

/// The opener's page, the popup's, which fetches what the blocker blocks,
/// and that.
fn popup_site(request: &str) -> String {
    let path = request.split_whitespace().nth(1).unwrap_or("/");
    let html = "Content-Type: text/html\r\n";
    match path {
        "/popup" => http_response("200 OK", html, "<!doctype html><title>Popup</title><script>\
            fetch('/ads/x.js').then(() => document.title = 'fetched', () => document.title = 'blocked')</script>"),
        "/ads/x.js" => http_response("200 OK", "Content-Type: text/javascript\r\n", "1"),
        _ => http_response("200 OK", html, "<!doctype html><title>Opener</title>"),
    }
}

#[test]
fn a_popup_asks_and_blocks_as_any_page() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("popup-asks");
    let (base, stop) = http_serve(popup_site);
    let staged = staged(&runtime, &dir.join("staged"));
    let (child, mut session) = spawn(&staged, &dir.join("profile"));
    session.until("Ready", |push| matches!(push, Push::Ready { .. }));
    session.send(&Request::Open { page: 1, url: base.clone(), viewport: viewport(), hidden: false, load: 1 });
    session.wait_for_load(1, 1);
    let list = dir.join("rules.txt");
    std::fs::write(&list, "/ads/x.js").expect("fixture");
    let rules = serde_json::json!({ "lists": [format!("file://{}", list.display())], "cacheDir": dir.join("adblock") });
    session.send(&Request::Call { page: 1, request: 9, method: "Romacs.adblock.configure".into(), params: rules.to_string() });
    session.send(&Request::Call { page: 1, request: 10, method: "Romacs.adblock.refresh".into(), params: "{\"wait\":true}".into() });
    let Push::Reply { ok, result, .. } = session.until("the rules", |push| matches!(push, Push::Reply { request: 10, .. })) else { unreachable!() };
    assert!(ok, "{result}");
    evaluate_call(&mut session, 11, "window.open('/popup', 'p', 'width=300,height=200') !== null");
    session.until("the popup", |push| matches!(push, Push::PopupOpened { opener: 1, page: POPUP, .. }));
    session.until("its blocked fetch", |push| matches!(push, Push::State { page: POPUP, state: PageState { title, .. } } if title == "blocked"));
    evaluate_on(&mut session, POPUP, 12, "confirm('Popup?')");
    let Push::Prompt { prompt, ask, .. } = session.until("its question", |push| matches!(push, Push::Prompt { page: POPUP, .. })) else { unreachable!() };
    assert!(matches!(&ask, Ask::Script { dialog: Dialog::Confirm, message, .. } if message == "Popup?"), "{ask:?}");
    session.send(&Request::PromptReply { prompt, ok: true, values: vec![] });
    assert_eq!(value_of(&mut session, 12), serde_json::json!(true));
    session.send(&Request::Close { page: 1 });
    session.until("the opener closed", |push| matches!(push, Push::Closed { page: 1, .. }));
    evaluate_on(&mut session, POPUP, 13, "document.title");
    assert_eq!(value_of(&mut session, 13), serde_json::json!("blocked"), "a popup outlives its opener");
    stop.store(true, Ordering::Release);
    shut(child, session);
}

/// An OAuth library's way: an empty popup first, its location set after.
#[test]
fn an_empty_popup_takes_the_location_its_opener_sets() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("popup-empty");
    let next = fixture(&dir, "next.html", "Next");
    let (child, mut session) = page_with(&dir, &runtime, "<p>opener");
    evaluate_call(&mut session, 11, &format!("window.w = open('', 'p', 'width=300,height=200'); w.location = {}; 1", serde_json::json!(next)));
    let opened = session.until("the popup", |push| matches!(push, Push::PopupOpened { .. }));
    assert!(matches!(&opened, Push::PopupOpened { opener: 1, page: POPUP, url, .. } if url.is_empty() || url == "about:blank"), "{opened:?}");
    // Its blank document is its first load; the location the opener sets
    // is the page's own navigation, as a link it follows would be.
    session.wait_for_load(POPUP, 1);
    session.until("the location set", |push| matches!(push, Push::State { page: POPUP, state: PageState { url, title, .. } } if *url == next && title == "Next"));
    session.until("its end", |push| matches!(push, Push::Event { page: POPUP, event: PageEvent::LoadFinished, .. }));
    shut(child, session);
}

/// `FedCM`'s native account-picker bubble dereferences NULL in windowless CEF
/// (no Chrome browser window); `--disable-features=FedCm` keeps it off on
/// secure origins such as localhost.
#[test]
fn fedcm_is_disabled_on_windowless_pages() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("fedcm-off");
    let staged = staged(&runtime, &dir.join("staged"));
    let (url, _hits, stop) = http_server("<!doctype html><title>FedCM</title>");
    let (child, mut session) = spawn(&staged, &dir.join("profile"));
    session.until("Ready", |push| matches!(push, Push::Ready { .. }));
    session.send(&Request::Open { page: 1, url, viewport: viewport(), hidden: false, load: 1 });
    session.wait_for_load(1, 1);
    assert_eq!(
        session.evaluate(11, "isSecureContext && typeof window.IdentityCredential === 'undefined'"),
        Some(serde_json::json!(true)),
        "FedCM must be disabled in windowless CEF"
    );
    stop.store(true, Ordering::Release);
    shut(child, session);
}

/// Overlay scrollbars appear only while scrolling and take zero layout gutter.
#[test]
fn overlay_scrollbars_take_no_layout_gutter() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("overlay-scrollbars");
    let html = "<div style='height:4000px'><div id=b style='width:100px;height:100px;overflow:scroll'><div style='height:500px'></div></div></div>";
    let (child, mut session) = page_with(&dir, &runtime, html);
    let expr = "window.innerWidth - document.documentElement.clientWidth === 0 && b.offsetWidth === b.clientWidth";
    assert_eq!(session.evaluate(11, expr), Some(serde_json::json!(true)), "overlay scrollbars must reserve no layout gutter");
    shut(child, session);
}
