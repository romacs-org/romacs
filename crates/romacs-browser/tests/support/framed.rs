//! A framed helper, the test playing the display runtime on its frame
//! socket: Linux's DMA-BUF presentation, on a GPU Vulkan samples them on,
//! and its X11 run beside the private Xvfb of `romacs_infra::display` (its
//! tools from `ROMACS_DISPLAY_TOOLS` or `PATH`).

use std::io::Write;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::Child;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use romacs_browser_proto::stage::Runtime;
use romacs_browser_proto::{Button, FRAME_CLASS, Mouse, Push, Request, exit, frame};
use romacs_infra::display::DisplaySession;
use romacs_record::{Decoder, Hello};

use super::formats;
use super::processes::cpu;
use super::runtime::cef;
use super::session::{BOUND, Launch, Session, evaluate_call, fixture, scratch, shut, spawn_with, staged, value_of, viewport, wait};
use super::POPUP;

/// The paints not acked, by page and sequence number, while acks are
/// withheld.
type Withheld = Option<Vec<(u64, u64)>>;

/// The test's side of a frame socket: it plays the display runtime, keeps
/// each paint and when it came, and acks them unless they are withheld.
struct Display {
    stream: UnixStream,
    paints: Arc<Mutex<Vec<(Instant, frame::Paint)>>>,
    /// Descriptors that came beside the paints.
    fds: Arc<Mutex<usize>>,
    withheld: Arc<Mutex<Withheld>>,
    /// Paints of popup widgets, acked as the page's are.
    popups: Arc<AtomicUsize>,
}

impl Display {
    fn play(stream: UnixStream) -> Self {
        let display = Self { stream: stream.try_clone().expect("clone"), paints: Arc::default(), fds: Arc::default(), withheld: Arc::default(), popups: Arc::default() };
        let (paints, fds, withheld, popups) = (display.paints.clone(), display.fds.clone(), display.withheld.clone(), display.popups.clone());
        let mut bytes = Vec::new();
        Hello { epoch: 0, pid: std::process::id(), classes: vec![romacs_browser_proto::frame_class()] }.record().encode_into(&mut bytes);
        (&stream).write_all(&bytes).expect("the display's hello");
        std::thread::spawn(move || {
            let (mut decoder, mut buffer) = (Decoder::default(), vec![0u8; 16 << 10]);
            loop {
                let mut arrived = Vec::new();
                match romacs_record::channel::receive(&stream, &mut buffer, &mut arrived) {
                    Ok(0) | Err(_) => return,
                    Ok(count) => decoder.push(&buffer[..count]),
                }
                *fds.lock().expect("fds") += arrived.len();
                while let Some(record) = decoder.pop().expect("well-formed frames") {
                    let paint = match (record.class, record.kind) {
                        (FRAME_CLASS, frame::PAINT) => frame::Paint::decode(&record.payload).expect("a paint"),
                        (FRAME_CLASS, frame::POPUP_PAINT) => {
                            popups.fetch_add(1, Ordering::SeqCst);
                            frame::PopupPaint::decode(&record.payload).expect("a popup's paint").paint
                        }
                        _ => continue,
                    };
                    match &mut *withheld.lock().expect("withheld") {
                        Some(paints) => paints.push((paint.page, paint.seq)),
                        None => ack(&stream, (paint.page, paint.seq)),
                    }
                    if record.kind == frame::PAINT {
                        paints.lock().expect("paints").push((Instant::now(), paint));
                    }
                }
            }
        });
        display
    }

    /// Ack no paint from now on.
    fn withhold(&self) { *self.withheld.lock().expect("withheld") = Some(Vec::new()); }

    /// Ack what was withheld, and every paint from now on.
    fn release(&self) {
        let mut withheld = self.withheld.lock().expect("withheld");
        withheld.take().into_iter().flatten().for_each(|paint| ack(&self.stream, paint));
    }

    /// Wait, within the bound, for a paint while acks are withheld.
    fn owes_an_ack(&self) {
        let deadline = Instant::now() + BOUND;
        while self.withheld.lock().expect("withheld").as_ref().is_none_or(Vec::is_empty) {
            assert!(Instant::now() < deadline, "no paint within {BOUND:?}");
            std::thread::sleep(Duration::from_millis(10));
        }
        // It is counted right after it is withheld.
        std::thread::sleep(Duration::from_millis(100));
    }

    fn count(&self) -> usize { self.paints.lock().expect("paints").len() }

    /// The paints that came over the next SPAN.
    fn over(&self, span: Duration) -> u32 {
        let before = self.count();
        std::thread::sleep(span);
        u32::try_from(self.count() - before).unwrap_or(u32::MAX)
    }

    /// Wait, within the bound, for a paint after the COUNT-th.
    fn after(&self, count: usize) {
        let deadline = Instant::now() + BOUND;
        while self.count() <= count {
            assert!(Instant::now() < deadline, "no paint within {BOUND:?}");
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    /// Say what the paints were, and check each is a DMA-BUF with an
    /// explicit modifier in a fourcc the display named.
    fn check(&self, formats: &[(u32, u64)]) {
        let paints = self.paints.lock().expect("paints");
        let first = &paints.first().expect("a paint").1;
        let fourcc = String::from_utf8_lossy(&first.format.to_le_bytes()).into_owned();
        println!("paint: {}x{} {fourcc} modifier {:#018x} planes {:?}", first.width, first.height, first.modifier, first.planes);
        let planes: usize = paints.iter().map(|(_, paint)| paint.planes.len()).sum();
        assert_eq!(*self.fds.lock().expect("fds"), planes, "a descriptor beside each plane");
        for (_, paint) in paints.iter() {
            assert_ne!(paint.modifier, formats::MOD_INVALID, "{paint:?}");
            assert!(formats.contains(&(paint.format, paint.modifier)), "a format the display did not name: {paint:?}");
            assert!(!paint.planes.is_empty() && paint.width > 0 && paint.height > 0, "{paint:?}");
        }
    }
}

/// Ack a paint, by its page and sequence number.
fn ack(mut stream: &UnixStream, (page, seq): (u64, u64)) {
    let mut bytes = Vec::new();
    romacs_record::record::encode(seq, FRAME_CLASS, frame::ACK, &frame::ack(page, seq), &mut bytes);
    let _ = stream.write_all(&bytes);
}

/// The GPU the display side names, or a visible skip.
fn gpu() -> Option<(u64, Vec<(u32, u64)>)> {
    let found = formats::display();
    if found.is_none() {
        let _ = writeln!(std::io::stderr(), "skipped: no render node Vulkan samples DMA-BUFs on");
    }
    found
}

/// A page whose square slides back and forth while its URL ends in `#anim`.
fn animation(dir: &Path) -> String {
    let path = dir.join("anim.html");
    let html = "<!doctype html><title>Animation</title><style>body{margin:0;background:white}\
                #anim{position:absolute;left:20px;top:20px;width:80px;height:80px;background:#004080}\
                #anim:target{animation:slide 1s linear infinite alternate}@keyframes slide{to{transform:translateX(400px)}}</style>\
                <div id=anim></div>";
    std::fs::write(&path, html).expect("fixture");
    format!("file://{}#anim", path.display())
}

/// A framed helper staged in DIR, its display told of NODE and FORMATS, and
/// ready; X is the X display it is left beside, if any.
fn framed(dir: &Path, runtime: &Runtime, (node, formats): &(u64, Vec<(u32, u64)>), x: Option<&DisplaySession>) -> (Child, Session, Display) {
    let staged = staged(runtime, &dir.join("staged"));
    let mut display = x.map(|x| x.env().to_vec()).unwrap_or_default();
    if x.is_some() {
        display.push(("XDG_SESSION_TYPE".into(), "x11".into()));
    }
    let (child, mut session, frames) = spawn_with(&staged, &dir.join("profile"), &Launch { frames: true, display });
    let display = Display::play(frames.expect("a frame socket"));
    session.send(&Request::Display { render_node: *node, formats: formats.clone() });
    session.until("Ready", |push| matches!(push, Push::Ready { .. }));
    (child, session, display)
}

/// Open page 1 at URL, shown, and WATCHED when a surface shows it, as the
/// session tells it right after the open.
fn open(session: &mut Session, url: String, watched: bool) {
    session.send(&Request::Open { page: 1, url, viewport: viewport(), hidden: false, load: 1 });
    if watched {
        session.send(&Request::Watched { page: 1, watched });
    }
}

/// Click page 1 at (X, Y).
fn click(session: &mut Session, (x, y): (i32, i32)) {
    for action in [Mouse::Down { button: Button::Left, clicks: 1 }, Mouse::Up { button: Button::Left, clicks: 1 }] {
        session.send(&Request::Mouse { page: 1, action, x, y, mods: 0 });
    }
}

/// The count after `dropped=` in the helper's last words.
fn dropped(stderr: &str) -> u64 {
    stderr.lines().find_map(|line| line.strip_prefix("frames: ")).and_then(|line| line.split_once("dropped=")).and_then(|(_, n)| n.trim().parse().ok())
        .unwrap_or_else(|| panic!("no frame counts in: {stderr}"))
}

#[test]
fn a_framed_page_paints_at_its_rate_only_while_it_changes_and_shows() {
    let (Some(runtime), Some(gpu)) = (cef(), gpu()) else { return };
    let dir = scratch("framed");
    let (mut child, mut session, display) = framed(&dir, &runtime, &gpu, None);
    let moving = animation(&dir);
    open(&mut session, moving.clone(), true);
    session.wait_for_load(1, 1);
    display.after(0);
    let rate = f64::from(display.over(Duration::from_secs(5))) / 5.0;
    println!("animated: {rate:.2} paints/s at 120");
    assert!(rate >= 30.0, "an animated page painted {rate:.2} a second");
    display.check(&gpu.1);

    session.send(&Request::Navigate { page: 1, url: fixture(&dir, "still.html", "Still"), load: 2 });
    session.wait_for_load(1, 2);
    std::thread::sleep(Duration::from_secs(1));
    let still = display.over(Duration::from_secs(5));
    println!("still: {still} paints over 5 s");
    assert_eq!(still, 0);

    session.send(&Request::Navigate { page: 1, url: moving, load: 3 });
    session.wait_for_load(1, 3);
    display.after(display.count());
    session.send(&Request::Hidden { page: 1, hidden: true });
    std::thread::sleep(Duration::from_millis(500));
    let hidden = display.over(Duration::from_secs(5));
    println!("hidden: {hidden} paints over 5 s");
    assert_eq!(hidden, 0);

    session.send(&Request::Shutdown);
    let (code, stderr) = wait(&mut child);
    println!("exit {code:?}: {stderr}");
    assert_eq!(code, Some(0), "{stderr}");
}

/// While the display acks nothing, no paint follows the outstanding one,
/// and the page answers; once acks return it paints on.
#[test]
fn a_page_answers_while_its_display_acks_nothing_and_paints_once_it_does() {
    let (Some(runtime), Some(gpu)) = (cef(), gpu()) else { return };
    let dir = scratch("framed-unacked");
    let (mut child, mut session, display) = framed(&dir, &runtime, &gpu, None);
    open(&mut session, animation(&dir), true);
    session.wait_for_load(1, 1);
    display.after(0);
    display.withhold();
    display.owes_an_ack();
    let (start, before) = (Instant::now(), display.count());
    for request in 0..20 {
        assert_eq!(session.evaluate(100 + request, "6 * 7"), Some(serde_json::json!(42)));
    }
    println!("unacked: 20 calls answered in {:?}", start.elapsed());
    assert_eq!(display.over(Duration::from_secs(1)), 0, "a paint behind an unacked one");
    assert_eq!(display.count(), before, "a paint behind an unacked one");
    display.release();
    display.after(before + 60);
    session.send(&Request::Shutdown);
    let (code, stderr) = wait(&mut child);
    println!("exit {code:?}: {stderr}");
    assert_eq!(code, Some(0), "{stderr}");
    assert!(dropped(&stderr) > 1, "paints behind the unacked ones were skipped: {stderr}");
}

/// The last change of a page that then stays still is painted again,
/// whether its first paint was late or skipped: nothing but the helper asks
/// for another.
#[test]
fn a_still_page_paints_again_what_was_late_or_skipped() {
    let (Some(runtime), Some(gpu)) = (cef(), gpu()) else { return };
    let dir = scratch("framed-skipped");
    let (child, mut session, display) = framed(&dir, &runtime, &gpu, None);
    open(&mut session, fixture(&dir, "still.html", "Still"), true);
    session.wait_for_load(1, 1);
    display.after(0);
    for (call, colours) in [(11, &["red"][..]), (21, &["green", "blue"])] {
        while display.over(Duration::from_millis(500)) > 0 {}
        display.withhold();
        let before = display.count();
        for (nth, colour) in (0..).zip(colours) {
            assert!(session.evaluate(call + nth, &format!("document.body.style.background = '{colour}'")).is_some());
            display.after(before);
        }
        assert_eq!(display.over(Duration::from_millis(500)), 0, "a paint behind an unacked one");
        let unacked = display.count();
        display.release();
        display.after(unacked);
    }
    shut(child, session);
}

#[test]
fn a_broken_frame_socket_hangs_up_and_still_honours_shutdown() { hangs_up("framed-broken", |_, _| {}); }

/// Nothing paints once the page is hidden, but its last paint was late.
#[test]
fn a_frame_socket_that_breaks_behind_a_hidden_page_hangs_up() {
    hangs_up("framed-broken-hidden", |session, display| {
        display.withhold();
        display.owes_an_ack();
        session.send(&Request::Hidden { page: 1, hidden: true });
        std::thread::sleep(Duration::from_secs(1));
    });
}

/// A frame socket that breaks after BEFORE, which has the session and the
/// display of an animated page, ends the helper by way of its session, which
/// reads the control socket's end and asks for it.
fn hangs_up(what: &str, before: impl FnOnce(&mut Session, &Display)) {
    let (Some(runtime), Some(gpu)) = (cef(), gpu()) else { return };
    let dir = scratch(what);
    let (mut child, mut session, display) = framed(&dir, &runtime, &gpu, None);
    open(&mut session, animation(&dir), true);
    session.wait_for_load(1, 1);
    display.after(0);
    before(&mut session, &display);
    display.stream.shutdown(std::net::Shutdown::Both).expect("the display ends");
    let deadline = Instant::now() + BOUND;
    while let Some(record) = session.record(deadline) {
        let push = Push::decode(record.kind, &record.payload).expect("a push");
        assert!(!matches!(push, Some(Push::Closed { .. })), "the session keeps the page, dead");
    }
    assert_eq!(child.try_wait().expect("wait"), None, "the helper waits to be asked");
    session.send(&Request::Shutdown);
    let (code, stderr) = wait(&mut child);
    println!("exit {code:?}: {stderr}");
    assert_eq!(code, Some(0), "{stderr}");
    assert_eq!(stderr.matches("frames-closed:").count(), 1, "{stderr}");
}

#[test]
fn a_framed_page_paints_beside_an_x_display() {
    let (Some(runtime), Some(gpu)) = (cef(), gpu()) else { return };
    let dir = scratch("framed-x11");
    let x = match romacs_infra::display::start_xvfb(&dir.join("xvfb")) {
        Ok(x) => x,
        Err(error) => return drop(writeln!(std::io::stderr(), "skipped: no private Xvfb: {error}")),
    };
    let (mut child, mut session, display) = framed(&dir, &runtime, &gpu, Some(&x));
    open(&mut session, animation(&dir), true);
    display.after(0);
    let rate = f64::from(display.over(Duration::from_secs(2))) / 2.0;
    let on = x.env().iter().find(|(name, _)| name == "DISPLAY").map_or("?", |(_, value)| value.as_str());
    println!("beside X display {on}: {rate:.2} paints/s");
    display.check(&gpu.1);
    session.send(&Request::Shutdown);
    let (code, stderr) = wait(&mut child);
    println!("exit {code:?}: {stderr}");
    assert_eq!(code, Some(0), "{stderr}");
    assert!(rate >= 30.0, "{rate:.2} paints a second");
}

#[test]
fn a_framed_helper_needs_its_display_first() {
    let Some(runtime) = cef() else { return };
    let dir = scratch("framed-display-first");
    let staged = staged(&runtime, &dir.join("staged"));
    let (mut child, mut session, _frames) = spawn_with(&staged, &dir.join("profile"), &Launch { frames: true, ..Launch::default() });
    session.send(&Request::Open { page: 1, url: "about:blank".into(), viewport: viewport(), hidden: false, load: 1 });
    let (code, stderr) = wait(&mut child);
    println!("exit {code:?}: {stderr}");
    assert_eq!(code, Some(exit::INIT), "{stderr}");
    assert!(stderr.contains("display-missing:"), "{stderr}");
}

/// A popup starts hidden, so its first paints may come before the session
/// binds a surface for it: watched, then shown, as the session does it,
/// even a still one paints again.
#[test]
fn a_framed_popup_paints_once_shown() {
    let (Some(runtime), Some(gpu)) = (cef(), gpu()) else { return };
    let dir = scratch("framed-popup");
    let (child, mut session, display) = framed(&dir, &runtime, &gpu, None);
    let still = fixture(&dir, "still.html", "Still");
    open(&mut session, still.clone(), true);
    session.wait_for_load(1, 1);
    evaluate_call(&mut session, 11, &format!("open({}, 'p', 'width=300,height=200') !== null", serde_json::json!(still)));
    session.until("the popup", |push| matches!(push, Push::PopupOpened { page: POPUP, .. }));
    session.wait_for_load(POPUP, 1);
    std::thread::sleep(Duration::from_millis(500));
    let popup_paints = || display.paints.lock().expect("paints").iter().filter(|(_, paint)| paint.page == POPUP).count();
    let before = popup_paints();
    session.send(&Request::Watched { page: POPUP, watched: true });
    session.send(&Request::Hidden { page: POPUP, hidden: false });
    let deadline = Instant::now() + BOUND;
    while popup_paints() <= before {
        assert!(Instant::now() < deadline, "the shown popup never painted");
        std::thread::sleep(Duration::from_millis(10));
    }
    display.check(&gpu.1);
    shut(child, session);
}

/// An animated page with a text field at (20, 200), counting its own
/// frames in `drawn`.
fn counting(dir: &Path) -> String {
    let path = dir.join("counting.html");
    let html = "<!doctype html><title>Counting</title><style>body{margin:0;background:white}\
                #anim{position:absolute;left:20px;top:20px;width:80px;height:80px;background:#004080;\
                animation:slide 1s linear infinite alternate}@keyframes slide{to{transform:translateX(400px)}}\
                input{position:absolute;left:20px;top:200px;width:200px;height:30px}</style><div id=anim></div><input>\
                <script>let drawn = 0; const count = () => { drawn++; requestAnimationFrame(count); }; count();</script>";
    std::fs::write(&path, html).expect("fixture");
    format!("file://{}", path.display())
}

/// Page 1's own frames, the paints that reached DISPLAY and the CPU
/// seconds the helper GROUP's GPU process and all its processes took, each
/// a second, over about 5 s; printed as WHAT. The first two come back.
fn cost(what: &str, session: &mut Session, display: &Display, group: u32) -> (f64, f64) {
    let mut sample = |request| {
        evaluate_call(session, request, "drawn");
        let frames = value_of(session, request).as_f64().expect("a count");
        (Instant::now(), frames, display.count(), cpu(group))
    };
    let before = sample(100);
    std::thread::sleep(Duration::from_secs(5));
    let after = sample(101);
    let seconds = (after.0 - before.0).as_secs_f64();
    let frames = (after.1 - before.1) / seconds;
    let paints = f64::from(u32::try_from(after.2 - before.2).expect("a count")) / seconds;
    println!("{what}: {frames:.1} page frames/s, {paints:.1} paints sent/s, CPU {:.3} s/s in the GPU process, {:.3} s/s in the helper",
             (after.3.0 - before.3.0) / seconds, (after.3.1 - before.3.1) / seconds);
    (frames, paints)
}

/// Click page 1's text field and press a key, until it says so: how long
/// that took. Again every 2 s: `hold.rs` gives input up to a document that
/// has not painted within its bound, and Chromium drops it.
fn typed(session: &mut Session) -> Duration {
    let start = Instant::now();
    session.send(&Request::Focus { page: 1, focused: true });
    while start.elapsed() < BOUND {
        let sent = Instant::now();
        click(session, (60, 215));
        session.send(&Request::Key { page: 1, key: 0x41, mods: 0, text: "a".into(), commands: vec![] });
        while sent.elapsed() < Duration::from_secs(2) {
            if session.evaluate(50, "document.querySelector('input').value").is_some_and(|value| value != "") {
                return start.elapsed();
            }
            std::thread::sleep(Duration::from_millis(5));
        }
    }
    panic!("the page never took a click and a key");
}

/// A page no surface shows runs slowly and sends no paint, yet takes input
/// and gives a picture; one a surface shows paints at the full rate, and
/// is slow and silent again once none does.
#[test]
fn an_unwatched_page_sends_no_paint_but_answers() {
    let (Some(runtime), Some(gpu)) = (cef(), gpu()) else { return };
    let dir = scratch("framed-unwatched");
    let (child, mut session, display) = framed(&dir, &runtime, &gpu, None);
    open(&mut session, counting(&dir), false);
    session.wait_for_load(1, 1);
    println!("unwatched: a click and a key took {:?}, the first paints included", typed(&mut session));
    session.send(&Request::Navigate { page: 1, url: format!("{}?again", counting(&dir)), load: 2 });
    session.wait_for_load(1, 2);
    println!("unwatched: a click and a key at a load's end took {:?}", typed(&mut session));
    session.send(&Request::Call { page: 1, request: 51, method: "Page.captureScreenshot".into(), params: r#"{"format":"png"}"#.into() });
    let shot = session.until("the picture", |push| matches!(push, Push::Reply { request: 51, .. }));
    assert!(matches!(&shot, Push::Reply { ok: true, result, .. } if result.contains("\"data\":\"iVBOR")), "{shot:?}");

    let (frames, _) = cost("unwatched", &mut session, &display, child.id());
    assert_eq!(display.count(), 0, "an unwatched page's paints were sent");
    assert!((1.0..=15.0).contains(&frames), "an unwatched page ran at {frames:.1} frames a second");

    session.send(&Request::Watched { page: 1, watched: true });
    display.after(0);
    let (frames, paints) = cost("watched", &mut session, &display, child.id());
    assert!(frames >= 30.0 && paints >= 30.0, "a watched page ran at {frames:.1} frames and {paints:.1} paints a second");
    display.check(&gpu.1);

    session.send(&Request::Watched { page: 1, watched: false });
    std::thread::sleep(Duration::from_millis(500));
    let before = display.count();
    let (frames, _) = cost("unwatched again", &mut session, &display, child.id());
    assert_eq!(display.count(), before, "a page no longer watched still sent paints");
    assert!((1.0..=15.0).contains(&frames), "a page no longer watched ran at {frames:.1} frames a second");
    shut(child, session);
}

/// A still page has nothing new to paint, and its popup widget neither:
/// each paints again once a surface shows the page, and the page once more
/// for another surface.
#[test]
fn a_still_page_and_its_popup_widget_paint_once_watched() {
    let (Some(runtime), Some(gpu)) = (cef(), gpu()) else { return };
    let dir = scratch("framed-still-watched");
    let (child, mut session, display) = framed(&dir, &runtime, &gpu, None);
    let path = dir.join("select.html");
    std::fs::write(&path, "<!doctype html><title>Select</title><style>select{position:absolute;left:20px;top:20px;width:200px}</style>\
                           <select><option>One<option>Two<option>Three</select>").expect("fixture");
    open(&mut session, format!("file://{}", path.display()), false);
    session.wait_for_load(1, 1);
    std::thread::sleep(Duration::from_secs(1));
    assert_eq!(display.count(), 0, "an unwatched page's paints were sent");
    session.send(&Request::Watched { page: 1, watched: true });
    display.after(0);
    session.send(&Request::Watched { page: 1, watched: false });
    click(&mut session, (100, 30));
    std::thread::sleep(Duration::from_secs(1));
    let (before, popups) = (display.count(), display.popups.load(Ordering::SeqCst));
    assert_eq!(popups, 0, "an unwatched page's popup widget was sent");
    session.send(&Request::Watched { page: 1, watched: true });
    display.after(before);
    let deadline = Instant::now() + BOUND;
    while display.popups.load(Ordering::SeqCst) == 0 {
        assert!(Instant::now() < deadline, "the open popup widget never painted");
        std::thread::sleep(Duration::from_millis(10));
    }
    std::thread::sleep(Duration::from_millis(500));
    let before = display.count();
    session.send(&Request::Watched { page: 1, watched: true });
    display.after(before);
    shut(child, session);
}

/// Page 1's own frames a second, over about a second.
fn frame_rate(session: &mut Session) -> f64 {
    let mut drawn = |request| {
        evaluate_call(session, request, "drawn");
        (value_of(session, request).as_f64().expect("a count"), Instant::now())
    };
    let before = drawn(200);
    std::thread::sleep(Duration::from_secs(1));
    let after = drawn(201);
    (after.0 - before.0) / (after.1 - before.1).as_secs_f64()
}

/// Wait, within the bound, until page 1 runs at a rate FOUND accepts.
fn frame_rate_until(what: &str, session: &mut Session, found: impl Fn(f64) -> bool) {
    let start = Instant::now();
    loop {
        let rate = frame_rate(session);
        if found(rate) {
            println!("{what}: {rate:.1} page frames/s after {:?}", start.elapsed());
            return;
        }
        assert!(start.elapsed() < BOUND, "{what}: still {rate:.1} page frames a second");
    }
}

/// A display that falls behind slows CEF itself, and one that catches up
/// speeds it again; a page that is unwatched meanwhile is slower still, and
/// watched again it is as slow as its display was.
#[test]
fn a_page_slows_with_its_display_and_recovers() {
    let (Some(runtime), Some(gpu)) = (cef(), gpu()) else { return };
    let dir = scratch("framed-paced");
    let (child, mut session, display) = framed(&dir, &runtime, &gpu, None);
    open(&mut session, counting(&dir), true);
    session.wait_for_load(1, 1);
    frame_rate_until("acked", &mut session, |rate| rate >= 60.0);
    display.withhold();
    frame_rate_until("unacked", &mut session, |rate| rate <= 40.0);
    session.send(&Request::Watched { page: 1, watched: false });
    frame_rate_until("unacked, unwatched", &mut session, |rate| rate <= 15.0);
    session.send(&Request::Watched { page: 1, watched: true });
    frame_rate_until("unacked, watched again", &mut session, |rate| rate >= 20.0);
    let rate = frame_rate(&mut session);
    assert!(rate <= 40.0, "a page watched again lost its slowed pace: {rate:.1} frames a second");
    display.release();
    frame_rate_until("acked again", &mut session, |rate| rate >= 60.0);
    shut(child, session);
}
