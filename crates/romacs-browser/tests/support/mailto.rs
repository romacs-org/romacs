//! `mailto:` links on a real CEF: the user's click reaches the session as
//! the URL the page wrote, and the page stays; a page alone starts none.

use std::sync::atomic::Ordering;

use romacs_browser_proto::{Button, Mouse, PageEvent, Push, Request};

use super::http::{http_response, http_serve};
use super::runtime::cef;
use super::session::{Session, evaluate_call, fixture, page_with, scratch, shut, value_of, viewport};

const LINK: &str = "mailto:a%2Bb@example.org,c@example.org?subject=x%20%26%20%C3%A9%3D1&body=one%0D%0Atwo";

/// Click page 1's element ID with the pointer, as the user does.
fn click(session: &mut Session, id: &str) {
    let centre = format!("(() => {{ const r = document.getElementById('{id}').getBoundingClientRect(); return [r.x + r.width / 2, r.y + r.height / 2]; }})()");
    let value = session.evaluate(90, &centre).expect("the element");
    let at = |n: usize| value[n].as_f64().map_or(0, |v| format!("{v:.0}").parse::<i32>().unwrap_or(0));
    let (x, y) = (at(0), at(1));
    for action in [Mouse::Move, Mouse::Down { button: Button::Left, clicks: 1 }, Mouse::Up { button: Button::Left, clicks: 1 }] {
        session.send(&Request::Mouse { page: 1, action, x, y, mods: 0 });
    }
}

/// The next `mailto:` link the session hears of; no load may fail and no
/// page may open before it.
fn followed(session: &mut Session) -> String {
    let push = session.until("the mailto link", |push| {
        assert!(!matches!(push, Push::Event { event: PageEvent::LoadFailed, .. } | Push::PopupOpened { .. }), "{push:?}");
        matches!(push, Push::Mailto { .. })
    });
    let Push::Mailto { page: 1, url } = push else { panic!("{push:?}") };
    url
}

fn title(session: &mut Session, request: u64) -> Option<serde_json::Value> { session.evaluate(request, "document.title") }

/// A clicked link of a page with BODY gives LINK once, and the page stays.
fn follows(name: &str, body: &str) {
    let Some(runtime) = cef() else { return };
    let (child, mut session) = page_with(&scratch(name), &runtime, body);
    click(&mut session, "a");
    assert_eq!(followed(&mut session), LINK);
    stays(&mut session);
    shut(child, session);
}

/// Page 1 is still the page the link was on, and is not left loading.
fn stays(session: &mut Session) {
    assert_eq!(title(session, 11), Some(serde_json::json!("Asks")), "the page stays");
    // A change of state after the link: its `loading` is the page's own.
    evaluate_call(session, 12, "document.title = 'After', 1");
    let settled = session.until("the page at rest", |push| matches!(push, Push::State { page: 1, state } if state.title == "After"));
    assert!(matches!(&settled, Push::State { state, .. } if !state.loading), "{settled:?}");
}

#[test]
fn a_clicked_mailto_link_reaches_the_session_and_the_page_stays() { follows("mailto-click", &format!("<a id=a href='{LINK}'>mail</a>")); }

#[test]
fn a_blank_target_mailto_link_opens_no_page() { follows("mailto-blank", &format!("<a id=a target=_blank href='{LINK}'>mail</a>")); }

#[test]
fn a_script_opening_mailto_on_a_click_opens_no_page() {
    follows("mailto-open", &format!("<button id=a onclick=\"window.open('{LINK}')\">mail</button>"));
}

#[test]
fn a_clicked_mailto_link_in_a_frame_reaches_the_session() {
    let frame = format!("<body style=margin:0><a style=display:block;height:150px href={LINK}>mail</a>").replace('&', "&amp;amp;");
    follows("mailto-frame", &format!("<iframe id=a srcdoc='{frame}'></iframe>"));
}

#[test]
fn a_link_the_server_redirects_to_mailto_reaches_the_session() {
    let Some(runtime) = cef() else { return };
    let (url, stop) = http_serve(|_| http_response("302 Found", &format!("Location: {LINK}\r\n"), ""));
    let (child, mut session) = page_with(&scratch("mailto-redirect"), &runtime, &format!("<a id=a href='{url}contact'>mail</a>"));
    click(&mut session, "a");
    assert_eq!(followed(&mut session), LINK);
    stays(&mut session);
    stop.store(true, Ordering::Release);
    shut(child, session);
}

/// What a page with BODY tries as it loads reaches nobody: the first link
/// the session hears of is the one the user clicks after.
fn starts_none(name: &str, body: &str) {
    let Some(runtime) = cef() else { return };
    let (child, mut session) = page_with(&scratch(name), &runtime, &format!("<a id=a href='{LINK}'>mail</a>{body}"));
    // The page's own try is done once its timer has run.
    evaluate_plain(&mut session, 11, "new Promise(done => setTimeout(() => done(document.title), 1500))");
    assert_eq!(value_of(&mut session, 11), serde_json::json!("Asks"), "the page stays");
    click(&mut session, "a");
    assert_eq!(followed(&mut session), LINK);
    shut(child, session);
}

/// Evaluate EXPRESSION, a promise's, in page 1 with no user's gesture.
fn evaluate_plain(session: &mut Session, request: u64, expression: &str) {
    let params = serde_json::json!({ "expression": expression, "returnByValue": true, "awaitPromise": true }).to_string();
    session.send(&Request::Call { page: 1, request, method: "Runtime.evaluate".into(), params });
}

#[test]
fn a_page_that_goes_to_mailto_by_itself_starts_nothing() {
    starts_none("mailto-script", "<script>setTimeout(() => location.href = 'mailto:auto@example.org', 100)</script>");
}

#[test]
fn a_refresh_to_mailto_starts_nothing() { starts_none("mailto-refresh", "<meta http-equiv=refresh content='0;url=mailto:auto@example.org'>"); }

#[test]
fn a_frame_at_mailto_starts_nothing() { starts_none("mailto-src", "<iframe src='mailto:auto@example.org'></iframe>"); }

/// The session's own navigation to `mailto:` ends, as failed, and the page
/// stays; an ordinary link still goes where it says.
#[test]
fn the_sessions_mailto_navigation_ends_and_links_still_load() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("mailto-navigate");
    let next = fixture(&dir, "next.html", "Next");
    let (child, mut session) = page_with(&dir, &runtime, &format!("<a id=a href='{next}'>next</a>"));
    session.send(&Request::Navigate { page: 1, url: LINK.into(), load: 2 });
    session.until("the navigation's end", |push| {
        assert!(!matches!(push, Push::Mailto { .. }), "nobody followed it");
        matches!(push, Push::Event { page: 1, event: PageEvent::LoadFailed, load: 2, .. })
    });
    assert_eq!(title(&mut session, 11), Some(serde_json::json!("Asks")), "the page stays");
    click(&mut session, "a");
    session.until("the link's page", |push| matches!(push, Push::State { page: 1, state } if state.title == "Next"));
    session.send(&Request::Open { page: 2, url: LINK.into(), viewport: viewport(), hidden: false, load: 1 });
    session.until("the open's end", |push| matches!(push, Push::Event { page: 2, event: PageEvent::LoadFailed, load: 1, .. }));
    evaluate_call(&mut session, 12, "1+1");
    assert_eq!(value_of(&mut session, 12), serde_json::json!(2));
    shut(child, session);
}
