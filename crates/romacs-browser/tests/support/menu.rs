//! Clicks go through the session's actual pointer path, including the up.
use std::sync::atomic::Ordering;

use romacs_browser_proto::{Ask, Button, ContextMenu, Mouse, Push, Request};
use serde_json::{Value, json};

use super::http::{http_response, http_serve};
use super::private::open_private;
use super::runtime::cef;
use super::session::{Session, next_prompt, scratch, shut, spawn, staged, value_of, viewport};

const PAGE: &str = r#"<!doctype html><style>
* { margin:0; border:0; padding:0; font:20px/40px monospace }
body>* { display:block; width:350px; height:40px } iframe {height:100px}
</style><div oncontextmenu="event.preventDefault(); window.stoppedHere=true">site</div>
<div id=shadow></div><img src=/image.svg><iframe id=child src=/field></iframe><iframe id=ad></iframe><input id=main value=main><input id=other value=other><input id=pw type=password value=secret>
<script>
shadow.attachShadow({mode:'closed'}).innerHTML='<a href=/shadow>shadow link</a>';
function load(frame,url) {
  return new Promise(resolve=>{
    frame.onload=()=>requestAnimationFrame(()=>requestAnimationFrame(()=>resolve(true)));
    frame.src=url;
  });
}
function field(op) {
  return new Promise(resolve=>{
    onmessage=e=>resolve(e.data);
    child.contentWindow.postMessage(op,'*');
  });
}
</script>"#;
const FIELD: &str = r"<!doctype html><style>
* {margin:0; padding:0; border:0; font:20px/40px monospace}
input,a {display:block; width:300px; height:40px}
</style><a href=/destination>frame link</a><input id=f value=selected>
<script>
let last;
function reply() {
  last=f.value;
  parent.postMessage(last,'*');
}
onmessage=e=>{
  if(e.data==='select') f.select();
  // The helper queues edits. The reply can precede the renderer's input event.
  if(e.data==='change' && f.value===last) f.addEventListener('input',reply,{once:true});
  else reply();
};
</script>";
const IMAGE: &str = "<svg xmlns='http://www.w3.org/2000/svg' width='300' height='40'><rect width='100%' height='100%'/></svg>";
const GUARD_PAGE: &str = r#"<!doctype html><style>
* { margin:0; border:0; padding:0; font:18px/40px monospace }
body>* { display:block; width:350px; height:40px }
</style><input id=a value=fresh><input id=b value=keep><input id=nofocus value=nof><input id=ctx value=ctx><input id=late value=late><div id=model contenteditable>model</div><iframe id=blank></iframe><input id=slow value=keep><div id=ec tabindex=0>ec</div>
<script>
window.steal = false; window.spin = { on: '', ms: 0 }; window.leaked = [];
a.addEventListener('contextmenu', () => { if (steal) Promise.resolve().then(() => { b.focus(); b.select(); }); });
nofocus.addEventListener('mousedown', e => e.preventDefault());
ctx.addEventListener('contextmenu', () => { ctx.blur(); ctx.focus(); const t = performance.now(); while (performance.now() - t < 20) {} });
late.addEventListener('contextmenu', () => setTimeout(() => { late.blur(); late.focus(); }, 20));
model.addEventListener('beforeinput', e => { e.preventDefault(); model.textContent = 'handled:' + (e.data || ''); });
for (const k of ['beforeinput', 'input']) slow.addEventListener(k, function probe() {
  if (k === 'beforeinput' && window.probeLeak) {
    try { if (probe.caller) window.leaked.push('caller'); } catch {}
    const prev = Error.prepareStackTrace;
    Error.prepareStackTrace = (_, s) => s.slice(1).filter(f => { try { return typeof f.getFunction() === 'function' && f.getFunction() !== probe; } catch { return false; } }).length;
    if (Number(new Error().stack) > 0) window.leaked.push('prepareStackTrace');
    Error.prepareStackTrace = prev;
  }
  if (spin.on === k && spin.ms > 0) { const t = Date.now(); while (Date.now() - t < spin.ms) {} }
});
if (typeof EditContext !== 'undefined') ec.editContext = new EditContext({ text: 'ec' });
blank.contentDocument.open();
blank.contentDocument.write("<style>*{margin:0;border:0;font:18px/40px monospace}</style><input id=f value=blank style='height:40px'>");
blank.contentDocument.close();
</script>"#;

fn site(head: &str) -> String {
    let (mime, body) = if head.starts_with("GET /image.svg ") {
        ("image/svg+xml", if head.contains("id=private") { IMAGE } else { "<svg/>" })
    } else if head.starts_with("GET /field") {
        ("text/html", FIELD)
    } else if head.starts_with("GET /guard") {
        ("text/html", GUARD_PAGE)
    } else {
        ("text/html", PAGE)
    };
    http_response("200 OK", &format!("Content-Type: {mime}\r\nCache-Control: no-store\r\n"), body)
}

fn click(session: &mut Session, y: i32) {
    let button = Button::Right;
    for action in [Mouse::Move, Mouse::Down { button, clicks: 1 }, Mouse::Up { button, clicks: 1 }] {
        session.send(&Request::Mouse { page: 1, action, x: 24, y, mods: 0 });
    }
}

fn menu(session: &mut Session, y: i32) -> ContextMenu {
    click(session, y);
    let push = session.until("context menu", |push| matches!(push, Push::ContextMenu { .. }));
    let Push::ContextMenu { page: 1, menu } = push else { panic!("{push:?}") };
    assert_eq!((menu.x, menu.y), (24, y));
    menu
}

fn script(session: &mut Session, expression: &str) -> Value {
    let params = json!({"expression": expression, "returnByValue": true, "awaitPromise": true});
    session.send(&Request::Call { page: 1, request: 11, method: "Runtime.evaluate".into(), params: params.to_string() });
    value_of(session, 11)
}

fn act(session: &mut Session, params: &Value, accepted: bool) {
    session.send(&Request::Call { page: 1, request: 12, method: "Romacs.page.menu".into(), params: params.to_string() });
    let answer = session.until("menu reply", |push| matches!(push, Push::Reply { request: 12, .. }));
    let Push::Reply { ok, result, .. } = answer else { unreachable!() };
    assert_eq!(ok, accepted, "{params}: {result}");
    if !accepted { assert_eq!(result, "the page moved on"); }
}

fn open(session: &mut Session, url: &str, private: bool) {
    if private {
        open_private(session, 1, url);
    } else {
        session.send(&Request::Open { page: 1, url: url.into(), viewport: viewport(), hidden: false, load: 1 });
        session.wait_for_load(1, 1);
    }
    session.send(&Request::Focus { page: 1, focused: true });
}

fn select(session: &mut Session) -> u64 {
    assert_eq!(script(session, "field('select')"), "selected");
    let target = menu(session, 180);
    assert_eq!(target.selection, "selected");
    assert_eq!(target.edit_flags & 0x1c, 0x1c);
    target.serial
}

#[test]
fn the_site_gets_first_refusal_then_chromium_identifies_even_hidden_targets() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("menu-targets");
    let (url, stop) = http_serve(site);
    let (child, mut s) = spawn(&staged(&runtime, &dir.join("stage")), &dir.join("profile"));
    open(&mut s, &url, false);
    click(&mut s, 20);
    assert_eq!(menu(&mut s, 60).link, format!("{url}shadow"));
    assert_eq!(script(&mut s, "window.stoppedHere"), true);
    let large = "new Promise(resolve=>{let img=document.querySelector('img');
        img.onload=()=>requestAnimationFrame(()=>requestAnimationFrame(()=>resolve(true)));
        img.src='data:image/svg+xml,'+encodeURIComponent(`<svg xmlns='http://www.w3.org/2000/svg'><!--${'x'.repeat(2500000)}--></svg>`)})";
    assert_eq!(script(&mut s, large), true);
    assert_eq!(menu(&mut s, 100).omitted, ["image"]);
    let other = url.replace("127.0.0.1", "localhost");
    assert_eq!(script(&mut s, &format!("load(child,'{other}field')")), true);
    assert_eq!(menu(&mut s, 140).raw_link, format!("{other}destination"));
    let serial = select(&mut s);
    assert_eq!(script(&mut s, "load(ad,'/field')"), true);
    act(&mut s, &json!({"serial": serial, "delete": true}), true);
    assert_eq!(script(&mut s, "field('change')"), "");
    act(&mut s, &json!({"serial": serial, "paste": "hello"}), true);
    assert_eq!(script(&mut s, "field('change')"), "hello");
    stop.store(true, Ordering::Release);
    shut(child, s);
}

fn refused(s: &mut Session, serial: u64) {
    act(s, &json!({"serial": serial, "delete": true}), false);
    act(s, &json!({"serial": serial, "paste": "wrong"}), false);
    act(s, &json!({"serial": serial, "replace": "wrong"}), false);
    assert_eq!(script(s, "field('read')"), "selected");
}

fn check_focus_guards(s: &mut Session) {
    let guarded = select(s);
    assert_eq!(script(s, "main.value='main';main.focus();main.select();true"), true);
    act(s, &json!({"serial": guarded, "paste": "wrong"}), false);
    act(s, &json!({"serial": guarded, "delete": true}), false);
    assert_eq!(script(s, "main.value"), "main");
    let moved = select(s);
    assert_eq!(script(s, "ad.contentDocument.querySelector('a').focus();true"), true);
    refused(s, moved);
    // Same-frame focus moves (another input and a password field) must also refuse.
    for (id, value) in [("other", "keep"), ("pw", "secret")] {
        assert_eq!(script(s, &format!("main.value='fresh';main.focus();main.select();{id}.value='{value}';true")), true);
        let serial = menu(s, 340).serial;
        assert_eq!(script(s, &format!("{id}.focus();{id}.select();true")), true);
        act(s, &json!({"serial": serial, "delete": true}), false);
        act(s, &json!({"serial": serial, "paste": "wrong"}), false);
        assert_eq!(script(s, &format!("{id}.value")), value);
        assert_eq!(script(s, "main.value"), "fresh");
    }
    // Right-clicking an unfocused field and editing after losing host focus still works.
    assert_eq!(script(s, "main.value='';other.focus();true"), true);
    let serial = menu(s, 340).serial;
    s.send(&Request::Focus { page: 1, focused: false });
    act(s, &json!({"serial": serial, "paste": "fresh"}), true);
    assert_eq!(script(s, "main.value"), "fresh");
    s.send(&Request::Focus { page: 1, focused: true });
}

#[test]
fn edits_belong_to_one_click_in_one_focused_document() {
    let Some(runtime) = cef() else { return };
    let (url, stop) = http_serve(site);
    let (third, stop_third) = http_serve(site);
    for private in [false, true] {
        let dir = scratch(if private { "menu-private-frame" } else { "menu-frame" });
        let (child, mut s) = spawn(&staged(&runtime, &dir.join("stage")), &dir.join("profile"));
        open(&mut s, &url, private);
        let first = select(&mut s);
        assert_eq!(script(&mut s, "load(child,'/field2')"), true);
        assert_eq!(script(&mut s, "field('select')"), "selected");
        refused(&mut s, first);
        let second = select(&mut s);
        assert_ne!(first, second);
        refused(&mut s, first);
        assert_eq!(script(&mut s, "load(child,'/field3')"), true);
        assert_eq!(script(&mut s, "field('select')"), "selected");
        refused(&mut s, second);
        let fresh = select(&mut s);
        assert_eq!(script(&mut s, "load(ad,'/field4')"), true);
        act(&mut s, &json!({"serial": fresh, "delete": true}), true);
        assert_eq!(script(&mut s, "field('change')"), "");
        act(&mut s, &json!({"serial": fresh, "paste": "right"}), true);
        assert_eq!(script(&mut s, "field('change')"), "right");
        assert_eq!(script(&mut s, "child.contentDocument.getElementById('f').value='selected';true"), true);
        assert_eq!(script(&mut s, "field('select')"), "selected");
        assert_eq!(script(&mut s, "load(ad,'/field3')"), true);
        let ambiguous = menu(&mut s, 180);
        assert!(!ambiguous.editable);
        assert_eq!(ambiguous.edit_flags, 8);
        assert_eq!(ambiguous.selection, "selected");
        refused(&mut s, ambiguous.serial);
        assert_eq!(script(&mut s, "load(ad,'/field4')"), true);
        check_focus_guards(&mut s);
        let other = url.replace("127.0.0.1", "localhost");
        assert_eq!(script(&mut s, &format!("load(child,'{other}field')")), true);
        let cross = select(&mut s);
        assert_eq!(script(&mut s, &format!("load(child,'{third}field')")), true);
        assert_eq!(script(&mut s, "field('select')"), "selected");
        refused(&mut s, cross);
        shut(child, s);
    }
    stop.store(true, Ordering::Release);
    stop_third.store(true, Ordering::Release);
}

#[test]
fn saving_a_private_image_asks_for_a_path_and_sends_the_private_cookie() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("menu-save");
    let (url, stop) = http_serve(site);
    let (child, mut s) = spawn(&staged(&runtime, &dir.join("stage")), &dir.join("profile"));
    open(&mut s, &url, true);
    let image = menu(&mut s, 100).image;
    assert_eq!(image, format!("{url}image.svg"));
    assert_eq!(script(&mut s, "document.cookie='id=private'"), "id=private");
    act(&mut s, &json!({"save": image}), true);
    let (prompt, ask) = next_prompt(&mut s);
    assert!(matches!(&ask, Ask::Download { url, name, .. } if url.is_empty() && name == "image.svg"), "{ask:?}");
    let target = dir.join("saved.svg");
    s.send(&Request::PromptReply { prompt, ok: true, values: vec![target.display().to_string()] });
    s.until("saved image", |push| matches!(push, Push::Download { page: 1, download } if download.status.ended()));
    assert_eq!(std::fs::read_to_string(target).as_deref().ok(), Some(IMAGE));
    stop.store(true, Ordering::Release);
    shut(child, s);
}

#[test]
fn renderer_guard_checks_element_and_deadlines() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("menu-renderer-guard");
    let (url, stop) = http_serve(site);
    let (child, mut s) = spawn(&staged(&runtime, &dir.join("stage")), &dir.join("profile"));
    open(&mut s, &format!("{url}guard"), false);
    // (prep, y, wait_ms, edit_params, accepted, read_expr, expected)
    let cases = [
        ("a.value='fresh';b.value='keep';a.focus();a.select();steal=true;true", 20, 20, json!({"delete": true}), false, "a.value+'/'+b.value", "fresh/keep"),
        ("steal=false;b.value='keep';b.focus();true", 100, 20, json!({"paste": "Q"}), false, "b.value+'/'+nofocus.value", "keep/nof"),
        ("steal=false;b.value='keep';b.focus();b.select();b.blur();true", 100, 20, json!({"paste": "Q"}), false, "b.value+'/'+nofocus.value", "keep/nof"),
        ("ctx.value='';b.focus();true", 140, 20, json!({"paste": "Q"}), true, "ctx.value", "Q"),
        ("late.value='';b.focus();true", 180, 60, json!({"paste": "Q"}), true, "late.value", "Q"),
        ("blank.contentDocument.getElementById('f').value='';b.focus();true", 260, 20, json!({"paste": "Q"}), true, "blank.contentDocument.getElementById('f').value", "Q"),
        ("model.textContent='model';model.focus();true", 220, 20, json!({"paste": "Q"}), true, "model.textContent", "handled:Q"),
    ];
    for (prep, y, wait_ms, mut params, accepted, read, want) in cases {
        assert_eq!(script(&mut s, prep), true);
        let serial = menu(&mut s, y).serial;
        std::thread::sleep(std::time::Duration::from_millis(wait_ms));
        params["serial"] = json!(serial);
        act(&mut s, &params, accepted);
        assert_eq!(script(&mut s, read), want, "{prep}");
    }
    // Stuck page (> browser timeout 0.9 s): refused, and Cut must never delete after it unblocks.
    assert_eq!(script(&mut s, "steal=false;a.value='fresh';a.focus();a.select();true"), true);
    let stuck = menu(&mut s, 20).serial;
    assert_eq!(script(&mut s, "setTimeout(()=>{const t=Date.now();while(Date.now()-t<1400){}},0);true"), true);
    std::thread::sleep(std::time::Duration::from_millis(30));
    act(&mut s, &json!({"serial": stuck, "delete": true}), false);
    assert_eq!(script(&mut s, "a.value"), "fresh");
    stop.store(true, Ordering::Release);
    shut(child, s);
}

#[test]
fn renderer_guard_answers_before_slow_handlers_stays_strict_and_refuses_edit_context() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("menu-guard-repair6");
    let (url, stop) = http_serve(site);
    let (child, mut s) = spawn(&staged(&runtime, &dir.join("stage")), &dir.join("profile"));
    open(&mut s, &format!("{url}guard"), false);
    // 1. Cut and Paste with 1 s and 2 s beforeinput/input handlers: answer and page agree.
    for (ev, ms, params, want) in [
        ("beforeinput", 1000, json!({"delete": true}), ""),
        ("input", 2000, json!({"delete": true}), ""),
        ("beforeinput", 1000, json!({"paste": "Q"}), "Q"),
        ("input", 2000, json!({"paste": "Q"}), "Q"),
    ] {
        assert_eq!(script(&mut s, &format!("spin={{on:'{ev}',ms:{ms}}};probeLeak=false;slow.value='keep';slow.focus();slow.select();true")), true);
        let mut p = params;
        p["serial"] = json!(menu(&mut s, 300).serial);
        act(&mut s, &p, true);
        assert_eq!(script(&mut s, "slow.value"), want, "{ev} {ms}ms");
    }
    // 2. Neither Function.caller nor Error.prepareStackTrace may reach the closure.
    assert_eq!(script(&mut s, "spin={on:'',ms:0};probeLeak=true;leaked=[];slow.value='keep';slow.focus();slow.select();true"), true);
    let serial = menu(&mut s, 300).serial;
    act(&mut s, &json!({"serial": serial, "paste": "Q"}), true);
    assert_eq!(script(&mut s, "leaked.join(',')"), "");
    // 3. An EditContext ignores execCommand('insertText') and must be refused.
    if script(&mut s, "typeof EditContext !== 'undefined'") == true {
        assert_eq!(script(&mut s, "ec.focus();true"), true);
        let serial = menu(&mut s, 340).serial;
        act(&mut s, &json!({"serial": serial, "paste": "Q"}), false);
        assert_eq!(script(&mut s, "ec.editContext.text"), "ec");
    }
    stop.store(true, Ordering::Release);
    shut(child, s);
}
