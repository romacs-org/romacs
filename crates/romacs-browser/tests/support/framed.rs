//! A framed helper, the test playing the display runtime on its frame
//! socket: Linux's DMA-BUF presentation, on a GPU Vulkan samples them on,
//! and its X11 run beside the private Xvfb of `romacs_infra::display` (its
//! tools from `ROMACS_DISPLAY_TOOLS` or `PATH`).

use std::io::Write;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::Child;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use romacs_browser_proto::stage::Runtime;
use romacs_browser_proto::{FRAME_CLASS, Push, Request, exit, frame};
use romacs_infra::display::DisplaySession;
use romacs_record::{Decoder, Hello};

use super::formats;
use super::runtime::cef;
use super::session::{BOUND, Launch, Session, evaluate_call, fixture, scratch, shut, spawn_with, staged, viewport, wait};
use super::POPUP;

/// The test's side of a frame socket: it plays the display runtime, keeps
/// each paint and when it came, and acks them while `ack` holds.
struct Display {
    stream: UnixStream,
    paints: Arc<Mutex<Vec<(Instant, frame::Paint)>>>,
    /// Descriptors that came beside the paints.
    fds: Arc<Mutex<usize>>,
    ack: Arc<AtomicBool>,
}

impl Display {
    fn play(stream: UnixStream) -> Self {
        let display = Self { stream: stream.try_clone().expect("clone"), paints: Arc::default(), fds: Arc::default(), ack: Arc::new(AtomicBool::new(true)) };
        let (paints, fds, ack) = (display.paints.clone(), display.fds.clone(), display.ack.clone());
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
                    if record.class != FRAME_CLASS || record.kind != frame::PAINT {
                        continue;
                    }
                    let paint = frame::Paint::decode(&record.payload).expect("a paint");
                    if ack.load(Ordering::SeqCst) {
                        let mut bytes = Vec::new();
                        romacs_record::record::encode(paint.seq, FRAME_CLASS, frame::ACK, &frame::ack(paint.page, paint.seq), &mut bytes);
                        let _ = (&stream).write_all(&bytes);
                    }
                    paints.lock().expect("paints").push((Instant::now(), paint));
                }
            }
        });
        display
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
    session.send(&Request::Open { page: 1, url: moving.clone(), viewport: viewport(), hidden: false, load: 1 });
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

/// While the display acks nothing, one paint at most is outstanding, for
/// a second each, and the page answers; once acks return it paints on.
#[test]
fn a_page_answers_while_its_display_acks_nothing_and_paints_once_it_does() {
    let (Some(runtime), Some(gpu)) = (cef(), gpu()) else { return };
    let dir = scratch("framed-unacked");
    let (mut child, mut session, display) = framed(&dir, &runtime, &gpu, None);
    session.send(&Request::Open { page: 1, url: animation(&dir), viewport: viewport(), hidden: false, load: 1 });
    session.wait_for_load(1, 1);
    display.after(0);
    display.ack.store(false, Ordering::SeqCst);
    display.after(display.count());
    let (start, before) = (Instant::now(), display.count());
    for request in 0..20 {
        assert_eq!(session.evaluate(100 + request, "6 * 7"), Some(serde_json::json!(42)));
    }
    let answered = start.elapsed();
    display.after(before + 1);
    let (unacked, waited) = (display.count() - before, start.elapsed());
    println!("unacked: 20 calls answered in {answered:?}, {unacked} paints in {waited:?}");
    assert!(unacked as u64 <= waited.as_secs() + 2, "{unacked} unacked paints in {waited:?}: more than one outstanding");
    display.ack.store(true, Ordering::SeqCst);
    let resumed = display.count();
    display.after(resumed + 60);
    session.send(&Request::Shutdown);
    let (code, stderr) = wait(&mut child);
    println!("exit {code:?}: {stderr}");
    assert_eq!(code, Some(0), "{stderr}");
    assert!(dropped(&stderr) > unacked as u64, "paints behind the unacked ones were skipped: {stderr}");
}

/// The last change of a page that then stays still is painted, though its
/// first paint was skipped: nothing but the helper asks for another.
#[test]
fn a_still_page_paints_what_was_skipped() {
    let (Some(runtime), Some(gpu)) = (cef(), gpu()) else { return };
    let dir = scratch("framed-skipped");
    let (child, mut session, display) = framed(&dir, &runtime, &gpu, None);
    session.send(&Request::Open { page: 1, url: fixture(&dir, "still.html", "Still"), viewport: viewport(), hidden: false, load: 1 });
    session.wait_for_load(1, 1);
    display.after(0);
    std::thread::sleep(Duration::from_millis(500));
    // The first change's ack is lost; the second's paint comes behind it.
    display.ack.store(false, Ordering::SeqCst);
    let before = display.count();
    assert!(session.evaluate(11, "document.body.style.background = 'red'").is_some());
    display.after(before);
    let first = display.count();
    assert!(session.evaluate(12, "document.body.style.background = 'blue'").is_some());
    display.after(first);
    shut(child, session);
}

/// A frame socket that broke ends the helper by way of its session, which
/// reads the control socket's end and asks for it.
#[test]
fn a_broken_frame_socket_hangs_up_and_still_honours_shutdown() {
    let (Some(runtime), Some(gpu)) = (cef(), gpu()) else { return };
    let dir = scratch("framed-broken");
    let (mut child, mut session, display) = framed(&dir, &runtime, &gpu, None);
    session.send(&Request::Open { page: 1, url: animation(&dir), viewport: viewport(), hidden: false, load: 1 });
    session.wait_for_load(1, 1);
    display.after(0);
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
    session.send(&Request::Open { page: 1, url: animation(&dir), viewport: viewport(), hidden: false, load: 1 });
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
/// binds a surface for it: shown, even a still one paints again.
#[test]
fn a_framed_popup_paints_once_shown() {
    let (Some(runtime), Some(gpu)) = (cef(), gpu()) else { return };
    let dir = scratch("framed-popup");
    let (child, mut session, display) = framed(&dir, &runtime, &gpu, None);
    let still = fixture(&dir, "still.html", "Still");
    session.send(&Request::Open { page: 1, url: still.clone(), viewport: viewport(), hidden: false, load: 1 });
    session.wait_for_load(1, 1);
    evaluate_call(&mut session, 11, &format!("open({}, 'p', 'width=300,height=200') !== null", serde_json::json!(still)));
    session.until("the popup", |push| matches!(push, Push::PopupOpened { page: POPUP, .. }));
    session.wait_for_load(POPUP, 1);
    std::thread::sleep(Duration::from_millis(500));
    let popup_paints = || display.paints.lock().expect("paints").iter().filter(|(_, paint)| paint.page == POPUP).count();
    let before = popup_paints();
    session.send(&Request::Hidden { page: POPUP, hidden: false });
    let deadline = Instant::now() + BOUND;
    while popup_paints() <= before {
        assert!(Instant::now() < deadline, "the shown popup never painted");
        std::thread::sleep(Duration::from_millis(10));
    }
    display.check(&gpu.1);
    shut(child, session);
}
