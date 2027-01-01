//! The helper as Chromium's render process: it tells the browser process
//! about trusted video playback and where each page's focus went (clicks,
//! scripts, keys and autofocus).

use std::cell::RefCell;
use std::collections::BTreeMap;

use cef::*;

/// The message a render process sends when a page's focus moves: one
/// bool argument, whether the focused node takes text.
pub const FOCUS: &str = "romacs-focus";
pub const VIDEO: &str = "romacs-video";

/// The render process's handler.
pub fn handler() -> RenderProcessHandler { Renderer::new(RefCell::default(), crate::guard::Guard::default()) }

/// Only ordinary browsers and their popups opt into playback messages.
pub fn extra_info(private: bool) -> Option<DictionaryValue> {
    if private { return None }
    let info = cef::dictionary_value_create()?;
    info.set_bool(Some(&CefString::from(VIDEO)), 1);
    Some(info)
}

/// Whether MESSAGE is a [`FOCUS`] message, and its editable flag.
pub fn focus_message(message: &ProcessMessage) -> Option<bool> {
    (CefString::from(&message.name()).to_string() == FOCUS).then(|| message.argument_list().is_some_and(|args| args.bool(0) != 0))
}

wrap_render_process_handler! {
    struct Renderer { ordinary: RefCell<BTreeMap<i32, usize>>, guard: crate::guard::Guard }
    impl RenderProcessHandler {
        // Cross-origin replacements can briefly share a browser id.
        fn on_browser_created(&self, browser: Option<&mut Browser>, info: Option<&mut DictionaryValue>) {
            if let Some(browser) = browser && info.is_some_and(|info| info.bool(Some(&CefString::from(VIDEO))) != 0) {
                let id = browser.identifier();
                *self.ordinary.borrow_mut().entry(id).or_default() += 1;
            }
        }
        fn on_browser_destroyed(&self, browser: Option<&mut Browser>) {
            let Some(id) = browser.map(|browser| browser.identifier()) else { return };
            let mut ordinary = self.ordinary.borrow_mut();
            if let Some(count) = ordinary.get_mut(&id) {
                *count -= 1;
                if *count == 0 { ordinary.remove(&id); }
            }
        }
        fn on_context_created(&self, browser: Option<&mut Browser>, frame: Option<&mut Frame>, context: Option<&mut V8Context>) {
            if let (Some(frame), Some(context)) = (frame.as_deref(), context.as_deref()) { self.guard.created(frame, context); }
            let Some(id) = browser.map(|browser| browser.identifier()) else { return };
            if self.ordinary.borrow().contains_key(&id) && let Some(context) = context {
                observe_video(context);
            }
        }
        fn on_context_released(&self, _browser: Option<&mut Browser>, frame: Option<&mut Frame>, context: Option<&mut V8Context>) {
            if let (Some(frame), Some(context)) = (frame, context) { self.guard.released(frame, context); }
        }
        fn on_process_message_received(&self, _browser: Option<&mut Browser>, frame: Option<&mut Frame>, _source: ProcessId,
                                       message: Option<&mut ProcessMessage>) -> ::std::os::raw::c_int {
            i32::from(matches!((frame, message), (Some(frame), Some(message)) if self.guard.message(frame, message)))
        }
        fn on_focused_node_changed(&self, browser: Option<&mut Browser>, frame: Option<&mut Frame>, node: Option<&mut Domnode>) {
            let editable = node.as_deref().is_some_and(|node| node.is_editable() != 0);
            let frame = frame.map(|frame| frame.clone()).or_else(|| browser.and_then(|browser| browser.main_frame()));
            let (Some(frame), Some(mut message)) = (frame, cef::process_message_create(Some(&CefString::from(FOCUS)))) else { return };
            self.guard.focus(&frame, node.as_deref());
            if let Some(args) = message.argument_list() {
                args.set_bool(0, i32::from(editable));
            }
            frame.send_process_message(ProcessId::BROWSER, Some(&mut message));
        }
    }
}

// Pass the native function directly into a closure before page scripts run.
// Capture the platform getters too: page code can shadow currentSrc and target.
const OBSERVE: &str = r"report => {
    const getter = (proto, name) => Function.call.bind(Object.getOwnPropertyDescriptor(proto, name).get);
    const target = getter(Event.prototype, 'target');
    const source = getter(HTMLMediaElement.prototype, 'currentSrc');
    const paused = getter(HTMLMediaElement.prototype, 'paused');
    const width = getter(HTMLVideoElement.prototype, 'videoWidth');
    const keys = 'mediaKeys' in HTMLMediaElement.prototype && getter(HTMLMediaElement.prototype, 'mediaKeys');
    const players = new WeakMap();
    const get = players.get.bind(players), set = players.set.bind(players);
    const listen = Function.call.bind(EventTarget.prototype.addEventListener);
    let next = 0;
    const track = video => {
        let player = get(video);
        if (player) return player;
        player = {id: ++next, encrypted: false};
        set(video, player);
        const stop = e => {
            if (!e.isTrusted || target(e) !== video) return;
            report(player.id, '');
        };
        listen(video, 'pause', stop, true);
        listen(video, 'ended', stop, true);
        listen(video, 'emptied', e => {
            if (e.isTrusted && target(e) === video) player.encrypted = false;
            stop(e);
        }, true);
        listen(video, 'error', stop, true);
        return player;
    };
    listen(window, 'encrypted', event => {
        if (!event.isTrusted) return;
        const player = track(target(event));
        player.encrypted = true;
        report(player.id, '');
    }, true);
    listen(window, 'playing', event => {
        if (!event.isTrusted) return;
        const video = target(event);
        try { if (!width(video) || paused(video)) return; } catch { return; }
        const player = track(video);
        const url = player.encrypted || (keys && keys(video)) ? '' : source(video);
        report(player.id, url.length <= 8192 ? url : '');
    }, true);
}";

fn observe_video(context: &V8Context) {
    let mut install = None;
    let mut error = None;
    context.eval(Some(&CefString::from(OBSERVE)), None, 1, Some(&mut install), Some(&mut error));
    if let Some(install) = install {
        let report = cef::v8_value_create_function(Some(&CefString::from("report")), Some(&mut Playback::new()));
        install.execute_function(None, Some(&[report]));
    }
}

wrap_v8_handler! {
    struct Playback;
    impl V8Handler {
        fn execute(&self, _name: Option<&CefString>, _object: Option<&mut V8Value>, arguments: Option<&[Option<V8Value>]>,
                   _retval: Option<&mut Option<V8Value>>, _exception: Option<&mut CefString>) -> i32 {
            let Some([Some(id), Some(url)]) = arguments else { return 0 };
            let Some(frame) = cef::v8_context_get_current_context().and_then(|context| context.frame()) else { return 0 };
            let Some(mut message) = cef::process_message_create(Some(&CefString::from(VIDEO))) else { return 0 };
            if let Some(args) = message.argument_list() {
                args.set_int(0, id.int_value());
                args.set_string(1, Some(&CefString::from(&url.string_value())));
                frame.send_process_message(ProcessId::BROWSER, Some(&mut message));
            }
            1
        }
    }
}
