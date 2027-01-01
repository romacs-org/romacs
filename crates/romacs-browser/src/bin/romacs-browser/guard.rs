//! Render-process guard for page context-menu edits: checks the clicked
//! element and performs Cut, Paste, or Replace in the same renderer task.
//!
//! Security against untrusted page script:
//! - `WATCH` runs in strict mode (`'use strict'`) in `on_context_created`
//!   before any page script executes and returns its closure directly to Rust
//!   without binding any property on `window`, `globalThis`, or any prototype,
//!   so page script cannot call it or reach it from a `beforeinput` handler
//!   via `Function.caller` or `Error.prepareStackTrace`.
//! - Every prototype getter, DOM method, `InputEvent` constructor, and
//!   `Function.prototype.call.bind` is captured up front; internal records and
//!   event-init dictionaries use null prototypes (`__proto__: null`) so
//!   `Object.prototype` pollution cannot steer checks; untrusted or
//!   re-dispatched `contextmenu` events are ignored via `e.isTrusted`.
//! - Clipboard and replacement text is passed to the `insert` branch only
//!   after the frame focus, element identity, `queryCommandEnabled`, and
//!   misspelling checks succeed, so untrusted script never sees text for a
//!   refused edit.
//! - The renderer answers the browser before running the edit so a page's
//!   slow `beforeinput` or `input` handler cannot trigger a browser timeout
//!   after Cut deletes text; as a trade-off, a page whose `beforeinput`
//!   handler moves the focus gets nothing pasted though the paste is reported
//!   as done.

use std::cell::RefCell;
use std::collections::BTreeMap;
use std::rc::Rc;

use cef::*;

/// Browser-to-renderer and renderer-to-browser edit message name.
pub const EDIT: &str = "romacs-edit";
/// Renderer monotonic deadline (0.6 s); shorter than the browser timeout so a
/// timed-out Cut never deletes after the browser already reported failure.
pub const RENDERER_DEADLINE_MS: f64 = 600.0;
/// Browser wait timeout (0.9 s) for a renderer edit answer.
pub const BROWSER_TIMEOUT_MS: i64 = 900;

/// Monotonic clock in milliseconds, shared across browser and render processes.
pub fn monotonic_ms() -> f64 {
    let ts = rustix::time::clock_gettime(rustix::time::ClockId::Monotonic);
    #[expect(clippy::cast_precision_loss, reason = "monotonic uptime in milliseconds fits within f64's 53-bit significand")]
    let ms = (ts.tv_sec as f64) * 1000.0 + (ts.tv_nsec as f64) / 1_000_000.0;
    ms
}

const WATCH: &str = r"(() => {
    'use strict';
    const bind = f => Function.call.bind(f);
    const getter = (proto, name) => bind(Object.getOwnPropertyDescriptor(proto, name).get);
    const activeIn = getter(Document.prototype, 'activeElement');
    const activeInRoot = getter(ShadowRoot.prototype, 'activeElement');
    const shadow = getter(Element.prototype, 'shadowRoot');
    const phase = getter(Event.prototype, 'eventPhase');
    const path = bind(Event.prototype.composedPath);
    const name = getter(Element.prototype, 'localName');
    const editable = getter(HTMLElement.prototype, 'isContentEditable');
    const contains = bind(Node.prototype.contains);
    const listen = bind(EventTarget.prototype.addEventListener);
    const dispatch = bind(EventTarget.prototype.dispatchEvent);
    const exec = bind(Document.prototype.execCommand);
    const enabled = bind(Document.prototype.queryCommandEnabled);
    const Input = InputEvent;
    const field = el => { try { const n = name(el); return n === 'input' || n === 'textarea'; } catch { return false; } };
    const rich = el => { try { return editable(el); } catch { return false; } };
    const active = () => {
        let el = activeIn(document);
        while (el) {
            const root = shadow(el), inner = root && activeInRoot(root);
            if (!inner) break;
            el = inner;
        }
        return el;
    };
    let event = null, moved = false, focused = null, light = true, held = null, target = null;
    // A field cannot host a shadow root; any other element might hide one.
    const here = () => ({ __proto__: null, el: active(), exact: light });
    const exact = at => !!at && !!at.el && (field(at.el) || at.exact);
    const click = e => {
        if (!e.isTrusted) return;
        event = e; moved = false; held = null;
        const p = path(e);
        target = p.length ? p[0] : null;
        focused = here();
    };
    // `document.open' drops a window's listeners. Adding the same listener
    // again is a no-op when present, so each focus report re-arms it.
    const arm = () => listen(window, 'contextmenu', click, true);
    arm();
    return (op, a, b) => {
        if (op === 'focus') {
            arm();
            // A page that dispatches a saved event again makes it untrusted.
            const dispatching = !!event && event.isTrusted && phase(event) !== 0;
            // A focus report during dispatch belongs to the click; the first
            // report after dispatch snapshots the element focused at the menu.
            if (event && !dispatching && !moved) { moved = true; held = focused; }
            light = a;
            focused = here();
            return '';
        }
        if (op === 'check') {
            if (!event) return 'no click';
            const at = { __proto__: null, el: active(), exact: a };
            const was = moved ? held : at;
            if (!at.el) return 'no focus';
            if (moved && !(exact(held) && exact(at) && held.el === at.el)) return 'focus moved';
            // A click on one field while another (or non-editable body) kept focus.
            if ((field(target) || rich(target)) && !(was.el === target || (rich(was.el) && contains(was.el, target)))) return 'other field';
            // An EditContext takes no command.
            return enabled(document, b) ? '' : 'refused';
        }
        if (op === 'insert') {
            const el = active();
            if (el && !dispatch(el, new Input('beforeinput', { __proto__: null, bubbles: true, cancelable: true, composed: true, inputType: b, data: a }))) return 'handled';
            if (active() !== el) return 'focus moved';
            return exec(document, 'insertText', false, a) ? '' : 'refused';
        }
    };
})()";

type Watchers = Rc<RefCell<BTreeMap<String, (V8Context, V8Value)>>>;

/// Per-frame main-world watchers held inside the render process.
#[derive(Clone, Default)]
pub struct Guard { watchers: Watchers }

fn frame_id(frame: &Frame) -> String { CefString::from(&frame.identifier()).to_string() }
fn text(s: &str) -> Option<V8Value> { v8_value_create_string(Some(&CefString::from(s))) }
fn flag(b: bool) -> Option<V8Value> { v8_value_create_bool(i32::from(b)) }

/// Whether NODE lies in its document's light DOM rather than a shadow root.
fn in_light(node: &Domnode) -> bool {
    let mut at = node.clone();
    while let Some(parent) = at.parent() { at = parent; }
    at.get_type() == DomNodeType::DOCUMENT
}

#[derive(Default)]
struct Seen { editable: bool, light: bool, selection: String }

wrap_domvisitor! {
    struct Look { seen: Rc<RefCell<Seen>> }
    impl Domvisitor {
        fn visit(&self, document: Option<&mut Domdocument>) {
            let Some(document) = document else { return };
            let focused = document.focused_node();
            let editable = focused.as_ref().is_some_and(|node| node.is_editable() != 0);
            let light = focused.as_ref().is_some_and(in_light);
            let selection = CefString::from(&document.selection_as_text()).to_string();
            *self.seen.borrow_mut() = Seen { editable, light, selection };
        }
    }
}

fn look(frame: &Frame) -> Seen {
    let seen = Rc::new(RefCell::new(Seen::default()));
    frame.visit_dom(Some(&mut Look::new(Rc::clone(&seen))));
    seen.take()
}

impl Guard {
    pub fn created(&self, frame: &Frame, context: &V8Context) {
        if frame.v8_context().map(|mut main| context.is_same(Some(&mut main))) != Some(1) { return }
        let (mut watch, mut error) = (None, None);
        context.eval(Some(&CefString::from(WATCH)), None, 1, Some(&mut watch), Some(&mut error));
        if let Some(watch) = watch { self.watchers.borrow_mut().insert(frame_id(frame), (context.clone(), watch)); }
    }

    pub fn released(&self, frame: &Frame, context: &V8Context) {
        let mut context = context.clone();
        self.watchers.borrow_mut().retain(|key, (held, _)| *key != frame_id(frame) || held.is_same(Some(&mut context)) == 0);
    }

    fn call(&self, frame: &Frame, op: &str, a: Option<V8Value>, b: &str) -> Option<String> {
        let (mut context, watch) = self.watchers.borrow().get(&frame_id(frame)).cloned()?;
        let out = watch.execute_function_with_context(Some(&mut context), None, Some(&[text(op), a.or_else(v8_value_create_undefined), text(b)]))?;
        (out.is_string() != 0).then(|| CefString::from(&out.string_value()).to_string())
    }

    pub fn focus(&self, frame: &Frame, node: Option<&Domnode>) {
        let _ = self.call(frame, "focus", flag(node.is_some_and(in_light)), "");
    }

    /// Handle a browser-to-renderer `EDIT` message; returns whether handled.
    pub fn message(&self, frame: &Frame, message: &ProcessMessage) -> bool {
        if CefString::from(&message.name()).to_string() != EDIT { return false }
        let Some(args) = message.argument_list() else { return true };
        let (kind, value) = (CefString::from(&args.string(1)).to_string(), CefString::from(&args.string(2)).to_string());
        let word = CefString::from(&args.string(3)).to_string();
        let why = if monotonic_ms() > args.double(4) { "too late".into() } else { self.verdict(frame, &kind, &word) };
        // Answer before editing: the edit runs the page's own handlers, which
        // may outlast the browser's wait, and a Cut reported as refused loses its text.
        if let Some(mut answer) = process_message_create(Some(&CefString::from(EDIT))) {
            if let Some(out) = answer.argument_list() {
                out.set_int(0, args.int(0));
                out.set_string(1, Some(&CefString::from(why.as_str())));
            }
            frame.send_process_message(ProcessId::BROWSER, Some(&mut answer));
        }
        if why.is_empty() { self.edit(frame, &kind, &value); }
        true
    }

    /// Why this edit may not touch the focused element, or nothing.
    fn verdict(&self, frame: &Frame, kind: &str, word: &str) -> String {
        if frame.is_focused() == 0 { return "other frame".into() }
        let seen = look(frame);
        if !seen.editable { return "not editable".into() }
        let command = match kind {
            "delete" => "delete",
            "paste" => "insertText",
            // Chromium selects the misspelled word at the click.
            "replace" if !word.is_empty() && seen.selection == word => "insertText",
            "replace" => return "no such word".into(),
            _ => return "unknown page menu action".into(),
        };
        self.call(frame, "check", flag(seen.light), command).unwrap_or_else(|| "no watcher".into())
    }

    fn edit(&self, frame: &Frame, kind: &str, value: &str) {
        match kind {
            "delete" => frame.del(),
            "paste" => { self.call(frame, "insert", text(value), "insertText"); }
            _ => { self.call(frame, "insert", text(value), "insertReplacementText"); }
        }
    }
}
