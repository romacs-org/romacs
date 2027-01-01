//! The session's requests, carried out on CEF's UI thread.
//!
//! The reader thread posts each request as a task ([`post`]). Every
//! function here reads what it needs from the state, lets go of it, and
//! only then calls CEF.

use std::rc::Rc;
use std::sync::Arc;
use std::sync::atomic::AtomicU64;

use arc_swap::ArcSwap;
// cef-rs's wrap macros name its traits and types unqualified.
use cef::*;
use romacs_browser::adblock::host_of_url;
use romacs_browser_proto::{Go, Push, Request, Viewport};

use crate::adblock_cef;
use crate::client;
use crate::watch;
use romacs_browser::hold::Event;
use romacs_browser::loads::Loads;
use crate::state::{self, Life, Page, Profile};

/// The longest input waits for a document's first paint, from its start
/// (`hold.rs`).
const PAINT_MS: i64 = 10_000;

/// How long the helper waits for its pages to close once asked to end.
const END_GRACE_MS: i64 = 5000;

/// Fallback bound before launching a bootstrapped page if its `DevTools`
/// registration acks never arrive.
const BOOTSTRAP_TIMEOUT_MS: i64 = 250;

wrap_task! {
    struct Carry { request: Request }
    impl Task {
        fn execute(&self) { carry(self.request.clone()); }
    }
}

wrap_task! {
    struct Due { page: u64, document: u64 }
    impl Task {
        fn execute(&self) { hold(self.page, Event::Due(self.document)); }
    }
}

wrap_task! {
    struct LaunchBootstrap { page: u64 }
    impl Task {
        fn execute(&self) { launch_bootstrap(self.page); }
    }
}

wrap_task! {
    struct Quit;
    impl Task {
        fn execute(&self) { cef::quit_message_loop(); }
    }
}

/// Carry out REQUEST on the UI thread. Callable from any thread once CEF
/// runs.
pub fn post(request: Request) { cef::post_task(ThreadId::UI, Some(&mut Carry::new(request))); }

pub fn browser(page: u64) -> Option<Rc<Browser>> {
    state::with(|helper| helper.pages.get(&page).and_then(|entry| entry.browser.clone())).flatten()
}

pub fn host(page: u64) -> Option<BrowserHost> { browser(page)?.host() }

/// Carry out REQUEST. A navigation refuses what the page still asks
/// first, but where its downloads go: a script dialog's renderer would
/// never get to leave, and nothing else would ever end the questions of a
/// document that is gone.
fn carry(request: Request) {
    match request {
        Request::Key { page, .. } | Request::Text { page, .. } | Request::Mouse { page, .. } => hold(page, Event::Input(request)),
        Request::Hidden { page, hidden } => {
            state::with(|helper| if let Some(entry) = helper.pages.get_mut(&page) { entry.hidden = hidden; });
            if let Some(host) = host(page) {
                host.was_hidden(i32::from(hidden));
                if !hidden {
                    watch::repaint(page, &host);
                }
            }
        }
        Request::Open { page, url, viewport, hidden, load } => open(page, &url, viewport, hidden, load, Some(Profile::Normal)),
        Request::OpenPrivate { page, url, viewport, hidden, load } => open(page, &url, viewport, hidden, load, private_profile()),
        Request::Navigate { page, url, load } => {
            crate::prompts::cancel(page, crate::prompts::Which::Page);
            navigate(page, &url, load);
        }
        Request::Go { page, go, load } => move_page(page, go, load),
        Request::Resize { page, viewport } => resize(page, viewport),
        Request::Watched { page, watched } => watch::set(page, watched),
        Request::Focus { page, focused } => {
            if let Some(host) = host(page) {
                host.set_focus(i32::from(focused));
            }
        }
        Request::Call { page, request, method, params } => call(page, request, &method, &params),
        Request::Close { page } => {
            state::with(|helper| (helper.discard_popups(page, None), helper.pages.get_mut(&page).map(Page::begin_close)));
            if let Some(host) = host(page) {
                host.close_browser(1);
            }
        }
        Request::Shutdown => end(),
        // A display arrives only before CEF starts, from a session that
        // gave a frame socket; once pages run it changes nothing.
        Request::SoftwareDisplay | Request::Display { .. } => {}
        Request::PromptReply { prompt, ok, values } => crate::prompts::reply(prompt, ok, &values),
        Request::Download { download, action } => crate::downloads::act(download, action),
        Request::PopupIds { base } => { state::with(|helper| helper.popup_ids(base)); }
    }
}

/// EVENT happened to PAGE: give it the input its hold lets go.
pub fn hold(page: u64, event: Event) {
    for input in state::with(|helper| helper.step_hold(page, event)).unwrap_or_default() {
        give(page, &input);
    }
}

/// PAGE's DOCUMENT started: its input waits for its paint, but no longer
/// than it may take.
pub fn document_started(page: u64, document: u64) {
    hold(page, Event::Started(document));
    cef::post_delayed_task(ThreadId::UI, Some(&mut Due::new(page, document)), PAINT_MS);
}

/// Give PAGE the key, text or pointer INPUT.
fn give(page: u64, input: &Request) {
    let Some(host) = host(page) else { return };
    match input {
        Request::Key { key, mods, commands, .. } if !commands.is_empty() => {
            if let Some(ids) = state::with(|helper| (helper.call_id(), helper.call_id())) {
                crate::keys::press_commands(&host, ids, *key, *mods, commands);
            }
        }
        Request::Key { key, mods, text, .. } => crate::keys::press(page, &host, *key, *mods, text),
        Request::Text { text, .. } => crate::keys::commit(page, &host, text),
        Request::Mouse { action, x, y, mods, .. } => {
            let held = state::with(|helper| helper.buttons(page, *action)).unwrap_or(0);
            crate::pointer::act(&host, *action, (*x, *y), *mods, held);
        }
        _ => {}
    }
}

/// PAGE painted: what waited for that is given after this callback.
pub fn painted(page: u64) {
    if let Some(document) = state::with(|helper| helper.pages.get(&page)?.hold.unpainted()).flatten() {
        cef::post_task(ThreadId::UI, Some(&mut Due::new(page, document)));
    }
}

/// Schedule [`launch_bootstrap`] on CEF's UI thread outside callbacks.
pub fn post_launch_bootstrap(page: u64) {
    cef::post_task(ThreadId::UI, Some(&mut LaunchBootstrap::new(page)));
}

/// Start loading PAGE's bootstrapped target URL once its document-start
/// scripts have been acknowledged (or the fallback timer fires).
/// Web URLs replace the temporary `"about:blank"` entry via `location.replace`
/// so session history contains only the target URL at index 0.
pub fn launch_bootstrap(page: u64) {
    let target = state::with(|helper| {
        let entry = helper.pages.get_mut(&page)?;
        let url = entry.loads.launch()?;
        Some((entry.browser.clone()?, url, entry.video.frames.clone()))
    })
    .flatten();
    let Some((browser, url, frames)) = target else { return };
    frames.bootstrap();
    if adblock_cef::is_web_url(&url)
        && let Ok(url_json) = serde_json::to_string(&url)
        && let Some(host) = browser.host()
    {
        let expr = format!("window.location.replace({url_json})");
        if adblock_cef::send_internal(
            &host,
            "Runtime.evaluate",
            &serde_json::json!({ "expression": expr }),
            adblock_cef::InternalCall::Ignore(page),
        ) {
            return;
        }
    }
    if let Some(frame) = browser.main_frame() {
        frame.load_url(Some(&CefString::from(url.as_str())));
    }
}

fn navigate(page: u64, url: &str, load: u32) {
    let deferred = state::with(|helper| helper.pages.get_mut(&page).is_some_and(|entry| entry.navigate(load, url))) == Some(true);
    if deferred {
        let next_host = host_of_url(url).unwrap_or_default();
        state::with(|helper| {
            if let Some(entry) = helper.pages.get(&page) {
                entry.host.store(Arc::new(next_host.clone()));
            }
        });
        if !next_host.is_empty() {
            adblock_cef::prepare_cosmetics(page, &next_host, url, false);
        }
        return;
    }
    if let Some(frame) = browser(page).and_then(|browser| browser.main_frame()) {
        frame.load_url(Some(&CefString::from(url)));
    }
}

/// Run at each document's start. The Web Store's page gets
/// `chrome.webstorePrivate`, whose install prompt is a dialog on a browser
/// window a windowless page lacks: libcef crashes showing it. At document
/// start the binding is a configurable placeholder, filled in later; pinned
/// to `undefined` for good, the page cannot call it. Other origins are left
/// as they are.
const NO_WEBSTORE: &str = "if ((location.origin === 'https://chromewebstore.google.com' || location.origin === 'https://chrome.google.com') && globalThis.chrome) \
                           Object.defineProperty(chrome, 'webstorePrivate', { value: undefined, writable: false, configurable: false });";

/// Empty `cache_path` requests an independent in-memory context. Reuse
/// only one still owned by an open page, never a closing CEF browser.
fn private_profile() -> Option<Profile> {
    if let Some(context) = state::with(|helper| helper.private.upgrade())? {
        return Some(Profile::Private(context));
    }
    // In single-process mode CEF silently ignores subsequent contexts.
    if cef::command_line_get_global()?.has_switch(Some(&CefString::from("single-process"))) != 0 {
        return None;
    }
    let context = cef::request_context_create_context(Some(&RequestContextSettings::default()), None)?;
    if context.is_global() != 0 || CefString::from(&context.cache_path()).as_slice().is_some() {
        return None;
    }
    Some(Profile::Private(Rc::new(context)))
}

fn open(page: u64, url: &str, viewport: Viewport, hidden: bool, load: u32, profile: Option<Profile>) {
    let bootstrap = adblock_cef::is_web_url(url);
    let initial_host = host_of_url(url).unwrap_or_default();
    let page_host = Arc::new(ArcSwap::from_pointee(initial_host.clone()));
    let blocked_count = Arc::new(AtomicU64::new(0));
    let setup = state::with(|helper| {
        if helper.ending || page >= romacs_browser_proto::POPUP_BASE || helper.pages.contains_key(&page) { return None }
        let Some(profile) = &profile else {
            helper.diagnostic(format_args!("romacs-browser: cannot create private request context for page {page}"));
            helper.push(&Push::Closed { page, itself: false });
            return None;
        };
        let loads = if bootstrap { Loads::behind_blank(url, load) } else { Loads::new(url, load) };
        if let Profile::Private(context) = profile {
            helper.private = Rc::downgrade(context);
        }
        let entry = Page::new(Life::Open(profile.clone()), url.to_owned(), loads, viewport, hidden, Arc::clone(&page_host), Arc::clone(&blocked_count));
        helper.pages.insert(page, entry);
        Some((helper.painting(), helper.blocker.state()))
    }).flatten();
    let (Some((painting, blocker_state)), Some(profile)) = (setup, profile) else { return };
    let mut context = match profile {
        Profile::Normal => None,
        Profile::Private(context) => Some(context.as_ref().clone()),
    };
    let (window, settings) = windowless(painting);
    let mut page_client = client::client(page, context.is_some(), blocker_state, page_host, blocked_count);
    let open_url = if bootstrap { "about:blank" } else { url };
    let mut info = crate::render::extra_info(context.is_some());
    let made = cef::browser_host_create_browser_sync(
        Some(&window), Some(&mut page_client), Some(&CefString::from(open_url)), Some(&settings), info.as_mut(), context.as_mut(),
    );
    finish_open(page, url, &initial_host, bootstrap, hidden, made);
}

fn finish_open(
    page: u64,
    url: &str,
    initial_host: &str,
    bootstrap: bool,
    hidden: bool,
    made: Option<Browser>,
) {
    let Some(host) = made.as_ref().and_then(ImplBrowser::host) else {
        client::closed(page);
        return;
    };
    if hidden {
        host.was_hidden(1);
    }
    let observer = host.add_dev_tools_message_observer(Some(&mut client::observer(page)));
    // A page closed while its browser was made keeps no entry: its
    // handles stay out here, to be closed and dropped outside the borrow.
    let mut handles = Some((made.map(Rc::new), observer));
    state::with(|helper| {
        if let Some(entry) = helper.pages.get_mut(&page).filter(|entry| matches!(entry.life, Life::Open(_))) {
            if let Some((made, observer)) = handles.take() { (entry.browser, entry.observer) = (made, observer); }
            helper.flush_page(page);
        }
    });
    if handles.is_some() {
        host.close_browser(1);
        return;
    }
    watch::settle(page, &host);
    init_page_scripts(page, url, initial_host, bootstrap, &host);
}

/// Ready PAGE's scripts (the ad-blocker's, the Web Store's guard), its
/// target URL's load bootstrapped behind them when BOOTSTRAP.
pub fn init_page_scripts(page: u64, url: &str, initial_host: &str, bootstrap: bool, host: &BrowserHost) {
    adblock_cef::enable_page(page);
    if bootstrap {
        adblock_cef::send_bootstrap_script(page, host, NO_WEBSTORE);
        if !initial_host.is_empty() {
            adblock_cef::prepare_cosmetics(page, initial_host, url, false);
        }
        if state::with(|helper| helper.pages.get(&page).is_some_and(|entry| entry.loads.ready())) == Some(true) {
            launch_bootstrap(page);
        } else {
            cef::post_delayed_task(ThreadId::UI, Some(&mut LaunchBootstrap::new(page)), BOOTSTRAP_TIMEOUT_MS);
        }
    } else {
        let _ = adblock_cef::send_internal(
            host,
            "Page.addScriptToEvaluateOnNewDocument",
            &serde_json::json!({ "source": NO_WEBSTORE }),
            adblock_cef::InternalCall::Ignore(page),
        );
    }
}

/// A page’s window and settings, at the rate of a page not watched yet.
fn windowless(painting: state::Painting) -> (WindowInfo, BrowserSettings) {
    let (mut window, mut settings) = (WindowInfo::default(), BrowserSettings::default());
    make_windowless(&mut window, &mut settings, painting);
    (window, settings)
}

/// Make WINDOW and SETTINGS a page's, as [`windowless`] says.
pub fn make_windowless(window: &mut WindowInfo, settings: &mut BrowserSettings, painting: state::Painting) {
    *window = window.clone().set_as_windowless(Default::default());
    window.shared_texture_enabled = i32::from(painting == state::Painting::Accelerated);
    if let Some(rate) = watch::first_rate(painting) {
        settings.windowless_frame_rate = rate;
    }
}

// CEF's current history entry already names the pending destination
// after go_back/go_forward. The visible entry still names the old page.
wrap_navigation_entry_visitor! {
    struct Destination { page: u64, load: u32 }
    impl NavigationEntryVisitor {
        fn visit(&self, entry: Option<&mut NavigationEntry>, _current: i32, _index: i32, _total: i32) -> i32 {
            if let Some(entry) = entry {
                let url = CefString::from(&entry.url()).to_string();
                state::with(|helper| {
                    if let Some(entry) = helper.pages.get_mut(&self.page) { entry.loads.destination(self.load, url); }
                });
            }
            0
        }
    }
}

fn move_page(page: u64, go: Go, load: u32) {
    if go == Go::Stop {
        hold(page, Event::Stopped);
    } else {
        crate::prompts::cancel(page, crate::prompts::Which::Page);
    }
    let mut by_cef = true;
    let mut launch = false;
    state::with(|helper| helper.step(page, |entry| {
        let end;
        (by_cef, end) = entry.loads.go(go, load);
        launch = matches!(go, Go::Reload | Go::ReloadUncached) && entry.loads.ready();
        end
    }));
    if by_cef { go_to(page, go, load); } else if launch { launch_bootstrap(page); }
}

fn go_to(page: u64, go: Go, load: u32) {
    let Some(browser) = browser(page) else { return };
    match go {
        Go::Back => browser.go_back(),
        Go::Forward => browser.go_forward(),
        Go::Reload => browser.reload(),
        Go::ReloadUncached => browser.reload_ignore_cache(),
        Go::Stop => browser.stop_load(),
    }
    if matches!(go, Go::Back | Go::Forward) && let Some(host) = browser.host() {
        host.navigation_entries(Some(&mut Destination::new(page, load)), 1);
    }
}

fn resize(page: u64, viewport: Viewport) {
    let before = state::with(|helper| helper.pages.get_mut(&page).map(|entry| std::mem::replace(&mut entry.viewport, viewport))).flatten();
    let (Some(before), Some(host)) = (before, host(page)) else { return };
    if romacs_browser::view::scale(before).to_bits() != romacs_browser::view::scale(viewport).to_bits() {
        host.notify_screen_info_changed();
    }
    host.was_resized();
}

/// Maximum magnitude of a CEF zoom level (`1.2^5` ≈ 249%, `1.2^-5` ≈ 40%).
const ZOOM_LIMIT: f64 = 5.0;

fn zoom_percent(level: f64) -> u32 {
    let scaled = (1.2_f64.powf(level.clamp(-ZOOM_LIMIT, ZOOM_LIMIT)) * 100.0).round();
    format!("{scaled:.0}").parse::<u32>().unwrap_or(100)
}

fn finite_param(parsed: &serde_json::Value, key: &str) -> Result<Option<f64>, String> {
    match parsed.get(key) {
        Some(value) => value
            .as_f64()
            .filter(|n| n.is_finite())
            .map(Some)
            .ok_or_else(|| format!("Romacs.page.zoom: {key} must be a finite number")),
        None => Ok(None),
    }
}

fn page_zoom(page: u64, request: u64, params: &str) {
    let reply = |ok: bool, result: String| {
        state::with(|helper| helper.push(&Push::Reply { request, ok, result }));
    };
    let Some(host) = host(page) else {
        reply(false, format!("no page {page}"));
        return;
    };
    let parsed: serde_json::Value = match serde_json::from_str(params) {
        Ok(value) => value,
        Err(err) => {
            reply(false, format!("Romacs.page.zoom: invalid params: {err}"));
            return;
        }
    };
    let target = match (finite_param(&parsed, "level"), finite_param(&parsed, "delta")) {
        (Ok(Some(_)), Ok(Some(_))) => Err("Romacs.page.zoom: specify level or delta, not both".into()),
        (Ok(Some(raw)), Ok(None)) => Ok(Some(raw.clamp(-ZOOM_LIMIT, ZOOM_LIMIT))),
        (Ok(None), Ok(Some(delta))) => {
            let current = host.zoom_level();
            let base = if current.is_finite() { current } else { 0.0 };
            Ok(Some((base + delta).clamp(-ZOOM_LIMIT, ZOOM_LIMIT)))
        }
        (Ok(None), Ok(None)) => Ok(None),
        (Err(err), _) | (_, Err(err)) => Err(err),
    };
    let level = match target {
        Ok(Some(clamped)) => {
            host.set_zoom_level(clamped);
            clamped
        }
        Ok(None) => {
            let current = host.zoom_level();
            if current.is_finite() { current } else { 0.0 }
        }
        Err(err) => {
            reply(false, err);
            return;
        }
    };
    let body = serde_json::json!({ "level": level, "percent": zoom_percent(level) }).to_string();
    reply(true, body);
}

fn call(page: u64, request: u64, method: &str, params: &str) {
    if method == "Romacs.video.sources" {
        crate::video::reply(page, request);
        return;
    }
    if method.starts_with("Romacs.adblock.") {
        adblock_cef::handle_rpc(page, request, method, params);
        return;
    }
    if method == "Romacs.page.menu" {
        crate::menu::reply(page, request, params);
        return;
    }
    if method == "Romacs.page.zoom" {
        page_zoom(page, request, params);
        return;
    }
    let fail = |result: String| state::with(|helper| helper.push(&Push::Reply { request, ok: false, result }));
    let Some(host) = host(page) else {
        fail(format!("no page {page}"));
        return;
    };
    let Some(id) = state::with(state::Helper::call_id) else { return };
    let message = match romacs_browser::cdp::message(id, method, params) {
        Ok(message) => message,
        Err(error) => {
            fail(error);
            return;
        }
    };
    state::with(|helper| helper.calls.insert(id, (page, request)));
    if host.send_dev_tools_message(Some(message.as_bytes())) == 0 {
        state::with(|helper| helper.calls.remove(&id));
        fail(format!("{method}: CEF refused the message"));
    }
}

/// Close every page, and end the loop once they are gone, or after
/// [`END_GRACE_MS`] whatever is left.
fn end() {
    let closing: Vec<_> = state::with(|helper| {
        helper.ending = true;
        helper.pages.values_mut().filter(|entry| !matches!(entry.life, Life::Opening(_)))
            .map(|entry| (entry.begin_close(), entry.browser.clone())).collect()
    }).unwrap_or_default();
    if closing.is_empty() {
        cef::quit_message_loop();
        return;
    }
    for host in closing.iter().filter_map(|(_, browser)| browser.as_ref()?.host()) {
        host.close_browser(1);
    }
    cef::post_delayed_task(ThreadId::UI, Some(&mut Quit::new()), END_GRACE_MS);
}
