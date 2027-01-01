//! The service against the stand-in helper, and on Linux the real one.

use super::*;
use romacs_vm::BrowserEventKind;
use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
use std::time::Instant;
mod ending;
mod turns;
mod watched;
mod private;

#[test]
fn a_reply_drain_never_wakes_its_own_wait_but_new_pushes_still_do() {
    let (wake, wakes) = std::sync::mpsc::channel();
    let mut service = Service::new(Arc::new(move || wake.send(()).expect("wake observer")));
    let shared = service.shared.clone();
    let push = |event: proto::Push| {
        let (kind, payload) = event.encode();
        let (mut decoder, mut wire) = (Decoder::default(), Vec::new());
        romacs_record::record::encode(1, proto::CLASS, kind, &payload, &mut wire);
        decoder.push(&wire);
        assert!(apply_pushes(&mut decoder, &shared, 0));
        wakes.try_recv().expect("a new push wakes even with events held");
    };
    let mail = |page| proto::Push::Mailto { page, url: "mailto:x@example.invalid".into() };
    push(mail(1));
    assert!(service.take_events(true).is_empty());
    assert!(wakes.try_recv().is_err(), "drain woke its own caller");
    assert!(service.pending_flag().load(Ordering::Acquire));

    assert!(shared.mirror().expect_reply(3, None, None).expect("accept call"));
    push(proto::Push::Reply { request: 3, ok: true, result: "42".into() });
    assert_eq!(service.take_events(true)[0].kind, BrowserEventKind::ReplyReady);
    assert!(service.pending_flag().load(Ordering::Acquire));
    assert!(wakes.try_recv().is_err());
    push(mail(2));
    assert!(service.take_events(true).is_empty());
    let pages: Vec<_> = service.take_events(false).into_iter().map(|event| event.page).collect();
    assert_eq!(pages, [1, 2]);
    assert!(!service.pending_flag().load(Ordering::Acquire));
    assert!(wakes.try_recv().is_err());
}

fn open() -> BrowserOpen {
    BrowserOpen { url: "about:blank".into(), width: 8, height: 8, scale: 1.0, hidden: false, private: false, cef_path: vec![], profile: None, helper: None }
}

/// Without a runtime directory each user has their own private one, so
/// one's temporary profiles never stand in another's way.
#[test]
fn temporary_profiles_are_each_users_own() {
    let (_temp, dir, _) = scratch("profiles");
    let run = Root::new(Some(dir.join("run")), Some(dir.clone()), 7);
    assert!(!run.shared);
    let shared = [7, 8].map(|uid| Root::new(None, Some(dir.clone()), uid));
    assert!(shared.iter().all(|root| root.shared));
    // Not a private directory of the system's either: checked as shared space.
    for unset in ["", "run", "~/run"] {
        let root = Root::new(Some(unset.into()), Some(dir.clone()), 7);
        assert_eq!((root.shared, &root.base), (true, &shared[0].base), "{unset:?}");
    }
    assert_ne!(shared[0].base, shared[1].base);
    for root in [run, Root { base: dir.join("romacs7"), shared: true }] {
        for _ in 0..2 {
            let profile = temporary_profile(&root).expect("a profile");
            assert!(profile.starts_with(root.base.join("romacs/browser/profiles")));
            assert_eq!(std::fs::metadata(&profile).expect("made").permissions().mode() & 0o777, 0o700);
        }
    }
}

/// A directory gone between its making and its check is not a checked one.
#[test]
fn a_vanished_temporary_directory_gets_no_profile() {
    let (_temp, dir, _) = scratch("vanished");
    // Whatever the umask left others.
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).expect("made private");
    checked(&dir, 0o022).expect("there");
    let gone = dir.join("gone");
    let refused = checked(&gone, 0o022).expect_err("refused");
    assert!(refused.to_string().contains(&gone.display().to_string()), "{refused}");
}

/// In shared temporary space another user may have made a directory of the
/// path first: a link or one others may change is refused, and nothing is
/// made in it.
#[test]
fn a_planted_temporary_directory_gets_no_profile() {
    let (_temp, dir, _) = scratch("planted");
    let parts = ["", "romacs", "romacs/browser", "romacs/browser/profiles"];
    for (n, part) in parts.iter().enumerate() {
        for link in [true, false] {
            let root = Root { base: dir.join(format!("romacs{n}{link}")), shared: true };
            let planted = root.base.join(part).components().collect::<PathBuf>();
            let above = planted.parent().expect("a parent");
            std::fs::DirBuilder::new().mode(0o700).recursive(true).create(above).expect("above");
            let target = if link { dir.join(format!("theirs{n}")) } else { planted.clone() };
            std::fs::create_dir(&target).expect("planted");
            if link {
                std::os::unix::fs::symlink(&target, &planted).expect("a link");
            } else {
                std::fs::set_permissions(&target, std::fs::Permissions::from_mode(0o777)).expect("open");
            }
            let refused = temporary_profile(&root).expect_err("refused").to_string();
            assert!(refused.contains(&format!("{} is not a private directory", planted.display())), "{refused}");
            assert_eq!(std::fs::read_dir(&target).expect("read").count(), 0, "nothing made in {}", target.display());
        }
    }
}

/// A start the service thread cannot take fails as a start does: the
/// page ends with `start-failed`, and the link is idle again, with the
/// error, so the next open starts afresh.
#[test]
fn a_start_the_service_cannot_take_fails_the_start() {
    let mut service = Service::new(Arc::new(|| {}));
    let (jobs, queue) = std::sync::mpsc::channel();
    drop(queue);
    service.jobs = Some(Arc::new(jobs));
    let page = service.open(&open()).expect("the open returns");
    let events = service.take_events(false);
    assert!(events.iter().any(|event| event.page == page && event.kind == BrowserEventKind::StartFailed), "{events:?}");
    let status = service.status();
    assert!(!status.starting && !status.running, "{status:?}");
    assert_eq!(status.error.as_deref(), Some("The browser service thread ended"));
    assert!(matches!(service.owned().link, Link::Idle));
}

/// The stand-in helper of romacs-browser-tests.el, which needs no CEF.
const STUB: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../../test/romacs/lisp/romacs-browser-resources/stub-helper.py");

/// A display with a mutable [`proto::Presentation`], which keeps the line
/// each frame socket it is handed carries.
struct Display {
    presentation: Mutex<proto::Presentation>,
    seen: Mutex<Vec<String>>,
}

impl Display {
    fn new(presentation: proto::Presentation) -> Self { Self { presentation: Mutex::new(presentation), seen: Mutex::default() } }
    fn set(&self, presentation: proto::Presentation) { *self.presentation.lock().expect("presentation") = presentation; }
}

impl Frames for Display {
    fn presentation(&self) -> proto::Presentation { self.presentation.lock().expect("presentation").clone() }

    fn attach(&self, stream: UnixStream) -> Result<(), String> {
        use std::io::BufRead;
        stream.set_read_timeout(Some(Duration::from_secs(5))).map_err(|e| e.to_string())?;
        let mut line = String::new();
        std::io::BufReader::new(stream).read_line(&mut line).map_err(|e| e.to_string())?;
        self.seen.lock().expect("the lines").push(line.trim_end().to_owned());
        Ok(())
    }
}

/// A private directory for test NAME, with a directory in it that looks
/// like a CEF runtime to the stub: (its guard, it, the runtime).
fn scratch(name: &str) -> (tempfile::TempDir, PathBuf, PathBuf) {
    // A short path: the service's sockets lie under it.
    let temp = tempfile::Builder::new().prefix(&format!("browser-{name}-")).tempdir().expect("a private directory");
    let dir = temp.path().to_path_buf();
    let cef = dir.join("cef");
    std::fs::create_dir_all(&cef).expect("the runtime's directory");
    for file in ["libcef.so", "icudtl.dat"] { std::fs::write(cef.join(file), "").expect("the runtime's file"); }
    (temp, dir, cef)
}

/// A service whose helpers stage under DIR, painting for FRAMES.
fn service(dir: &Path, frames: Option<Arc<dyn Frames>>) -> Service {
    let mut service = Service::new(Arc::new(|| {}));
    service.place = Place { root: Root { base: dir.join("run"), shared: false }, stages: dir.join("run/stage"), frames, log: BrowserLog::at(dir.join("browser.log")) };
    service
}

/// SERVICE's status once a start on the stub has settled.
fn started(service: &mut Service, cef: &Path) -> BrowserStatus {
    service.open(&BrowserOpen { cef_path: vec![cef.to_path_buf()], helper: Some(STUB.into()), ..open() }).expect("the open returns");
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        let status = service.status();
        if !status.starting || Instant::now() > deadline { return status; }
        std::thread::sleep(Duration::from_millis(20));
    }
}

/// A GUI session's helper starts framed: it is told the display first,
/// and its frame socket's other end is handed to the display; a start
/// after a shutdown hands over a new one.
#[test]
fn a_gui_start_tells_the_helper_its_display_and_hands_over_its_frames() {
    let (_temp, dir, cef) = scratch("framed");
    let dmabuf = proto::DmabufDisplay::from_raw(0xe280, vec![(0x3432_5241, 0), (0x3432_5241, 0x0100_0000_0000_0001)]).expect("dmabuf");
    let display = Arc::new(Display::new(proto::Presentation::Dmabuf(dmabuf)));
    let mut service = service(&dir, Some(display.clone()));
    let generations = [(); 2].map(|()| {
        let status = started(&mut service, &cef);
        assert!(status.running && status.note.is_none() && status.cef_version.as_deref().is_some_and(|v| v.starts_with("0.0.0+stub-framed ")), "{status:?}");
        service.shutdown();
        status.generation
    });
    assert_ne!(generations[0], generations[1], "each helper has its own generation");
    let line = "display 57984 0x34325241:0x0 0x34325241:0x100000000000001";
    assert_eq!(*display.seen.lock().expect("the lines"), [line, line]);
    drop(service);
}

/// The display side of a window, as the render thread runs it: its
/// import thread reads each frame socket handed over. DMA-BUF frames,
/// and so the import thread, are Linux's.
#[cfg(target_os = "linux")]
struct Importing(romacs_display_runtime::browser_testing::Import);

#[cfg(target_os = "linux")]
impl Frames for Importing {
    fn presentation(&self) -> proto::Presentation { presentation_from_browser_display(Some(self.0.display())) }

    fn attach(&self, stream: UnixStream) -> Result<(), String> {
        self.0.attach(stream);
        Ok(())
    }
}

/// Run the test NAME again as a child whose environment names no
/// display: the helper inherits this process's, and a test's must never
/// reach the session's display. True in the child.
#[cfg(target_os = "linux")]
fn in_child_without_a_display(name: &str) -> bool {
    const CHILD: &str = "ROMACS_BROWSER_SERVICE_TEST_CHILD";
    if std::env::var_os(CHILD).is_some() { return true; }
    let exe = std::env::current_exe().expect("the test binary");
    let mut command = std::process::Command::new(exe);
    command.args(["--exact", &format!("browser_service::tests::{name}"), "--nocapture", "--test-threads=1"]).env(CHILD, "1");
    for variable in ["DISPLAY", "WAYLAND_DISPLAY", "WAYLAND_SOCKET", "XDG_SESSION_TYPE"] { command.env_remove(variable); }
    let output = command.output().expect("the child ran");
    // Straight to stderr, which the harness does not capture: a skip
    // must never read as a pass of the body.
    let _ = std::io::Write::write_all(&mut std::io::stderr(), &output.stderr);
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(output.status.success(), "the child failed: {}\n{stdout}", output.status);
    assert!(stdout.contains("test result: ok. 1 passed"), "the child ran no test: {stdout}");
    false
}

/// The real helper, started by the service for a window, paints a page
/// into the display's import thread: a paint of the page the service
/// opened lands in the surface it is bound to. Skipped, saying so,
/// without a CEF at /usr/lib/cef, the helper built beside this test
/// (`cargo build -p romacs-browser`, or `ROMACS_BROWSER_HELPER`), or a GPU
/// that imports DMA-BUFs, which only Linux has.
#[cfg(target_os = "linux")]
#[test]
fn a_window_helper_paints_its_page_into_the_import_thread() {
    use romacs_display_runtime::browser_testing::{Import, helper_binary};
    use std::io::Write;
    if !in_child_without_a_display("a_window_helper_paints_its_page_into_the_import_thread") { return; }
    let skip = |why: &str| drop(writeln!(std::io::stderr(), "skipped: {why}"));
    let cef = PathBuf::from("/usr/lib/cef");
    if romacs_browser_proto::stage::Runtime::at(&cef).is_none() { return skip("no CEF at /usr/lib/cef"); }
    let Some(helper) = helper_binary() else { return skip("no romacs-browser helper beside the test") };
    let Some(import) = Import::new() else { return skip("no GPU that imports DMA-BUFs") };
    let (_temp, dir, _) = scratch("real");
    let page_file = dir.join("page.html");
    std::fs::write(&page_file, "<!doctype html><title>Page</title><body style=background:#204080>").expect("the page");
    let importing = Arc::new(Importing(import));
    let mut service = service(&dir, Some(importing.clone()));
    let open = BrowserOpen { url: format!("file://{}", page_file.display()), width: 320, height: 200, cef_path: vec![cef], helper: Some(helper),
                             profile: Some(dir.join("profile")), ..open() };
    let page = service.open(&open).expect("the open returns");
    importing.0.bind(page, 7);
    service.set_watched(page, true).expect("the page is told of its surface");
    let deadline = Instant::now() + Duration::from_mins(1);
    let landed = loop {
        if importing.0.take_installs().contains(&(page, 7)) { break true; }
        if Instant::now() > deadline { break false; }
        std::thread::sleep(Duration::from_millis(10));
    };
    let status = service.status();
    service.shutdown();
    drop(service);
    assert!(status.running && status.note.is_none(), "{status:?}");
    assert!(landed, "no paint of page {page} was imported within a minute: {status:?}");
}

/// Mapping the display's raw DMA-BUF fact: lacking DMA-BUF or receiving
/// invalid formats uses SHM; validated formats use DMA-BUF.
#[test]
fn gui_display_fact_maps_missing_or_invalid_dmabuf_to_shm() {
    assert_eq!(presentation_from_browser_display(None), proto::Presentation::Shm);
    assert_eq!(presentation_from_browser_display(Some((0xe280, vec![]))), proto::Presentation::Shm);
    assert_eq!(presentation_from_browser_display(Some((0xe280, vec![(0, 0)]))), proto::Presentation::Shm);
    let valid = proto::DmabufDisplay::from_raw(0xe280, vec![(0x3432_5241, 0)]).expect("valid");
    assert_eq!(presentation_from_browser_display(Some((0xe280, vec![(0x3432_5241, 0)]))), proto::Presentation::Dmabuf(valid));
}

/// A GUI with explicit Headless starts headless and says why; a batch
/// session starts headless and says nothing.
#[test]
fn a_start_with_no_display_that_imports_is_headless() {
    let (_temp, dir, cef) = scratch("headless");
    let display = Arc::new(Display::new(proto::Presentation::Headless));
    let mut gui = service(&dir, Some(display.clone()));
    let status = started(&mut gui, &cef);
    assert!(status.running && status.headless.as_deref() == Some(HEADLESS) && status.note.is_none() && status.cef_version.as_deref().is_some_and(|v| v.starts_with("0.0.0+stub ")), "{status:?}");
    assert!(display.seen.lock().expect("the lines").is_empty());
    drop(gui);
    let mut batch = service(&dir, None);
    let status = started(&mut batch, &cef);
    assert!(status.running && status.note.is_none() && status.headless.is_none() && status.cef_version.as_deref().is_some_and(|v| v.starts_with("0.0.0+stub ")), "{status:?}");
    drop(batch);
}

/// A GUI lacking DMA-BUF negotiates SHM on a v7 helper, attaches its frame
/// socket without marking the session headless, and later picks up DMA-BUF
/// on restart once the renderer reports validated formats.
#[test]
fn a_gui_lacking_dmabuf_uses_shm_and_upgrades_when_dmabuf_appears() {
    let (_temp, dir, cef) = scratch("shm-and-upgrade");
    std::fs::write(cef.join("STUB-VERSION"), "7").expect("version ceiling");
    let display = Arc::new(Display::new(proto::Presentation::Shm));
    let mut gui = service(&dir, Some(display.clone()));
    let status = started(&mut gui, &cef);
    assert!(status.running && status.headless.is_none() && status.cef_version.as_deref() == Some("0.0.0+v7 (Chromium 0.0.0.0)"), "{status:?}");
    gui.shutdown();
    let dmabuf = proto::DmabufDisplay::from_raw(0xe280, vec![(0x3432_5241, 0)]).expect("dmabuf");
    display.set(proto::Presentation::Dmabuf(dmabuf));
    let status = started(&mut gui, &cef);
    assert!(status.running && status.headless.is_none(), "{status:?}");
    assert_eq!(*display.seen.lock().expect("lines"), ["shm", "display 57984 0x34325241:0x0"]);
    drop(gui);
}

/// A legacy v6 Linux helper still runs Headless and DMA-BUF, and is
/// rejected explicitly when the session requires SHM.
#[test]
fn a_legacy_v6_helper_runs_headless_and_dmabuf_but_rejects_shm() {
    let (_temp, dir, cef) = scratch("v6-compat");
    std::fs::write(cef.join("STUB-VERSION"), "6").expect("version ceiling");
    let dmabuf = proto::DmabufDisplay::from_raw(0xe280, vec![(0x3432_5241, 0)]).expect("dmabuf");

    let mut batch = service(&dir, None);
    let status = started(&mut batch, &cef);
    assert!(status.running && status.cef_version.as_deref() == Some("0.0.0+v6 (Chromium 0.0.0.0)"), "{status:?}");
    drop(batch);

    let display = Arc::new(Display::new(proto::Presentation::Dmabuf(dmabuf)));
    let mut gui = service(&dir, Some(display.clone()));
    let status = started(&mut gui, &cef);
    assert!(status.running && status.cef_version.as_deref() == Some("0.0.0+v6 (Chromium 0.0.0.0)"), "{status:?}");
    assert_eq!(*display.seen.lock().expect("lines"), ["display 57984 0x34325241:0x0"]);
    gui.shutdown();

    display.set(proto::Presentation::Shm);
    let status = started(&mut gui, &cef);
    assert!(!status.running && !status.starting, "{status:?}");
    let err = status.error.as_deref().unwrap_or("");
    assert!(err.contains("v6") && err.contains("v7") && err.contains("shared-memory"), "{err}");
    drop(gui);
}

/// `cef_runtime` returns the running helper's directory with zero
/// filesystem stats (even after the directory is deleted from disk), and
/// probes off-thread for non-running paths (returning None for empty dirs).
#[test]
fn cef_runtime_fast_paths_running_helper_and_probes_off_thread() {
    let (_temp, dir, cef) = scratch("cef-probe");
    let empty = dir.join("empty");
    std::fs::create_dir_all(&empty).expect("empty");
    let mut svc = service(&dir, None);
    assert_eq!(svc.cef_runtime(&[]), None);
    assert_eq!(svc.cef_runtime(&[empty]), None);
    assert_eq!(svc.cef_runtime(std::slice::from_ref(&cef)), Some(cef.clone()));
    let status = started(&mut svc, &cef);
    assert!(status.running, "{status:?}");
    // Remove CEF dir from disk: fast-path must still return it without statting.
    std::fs::remove_dir_all(&cef).expect("remove cef");
    assert_eq!(svc.cef_runtime(std::slice::from_ref(&cef)), Some(cef));
    let framework = dir.join("Release").join(proto::stage::darwin::FRAMEWORK);
    if let Link::Running(connection) = &mut svc.owned().link {
        connection.cef_dir = framework.clone();
    }
    for root in [&dir, &dir.join("Release"), &framework] {
        assert_eq!(svc.cef_runtime(std::slice::from_ref(root)), Some(framework.clone()));
    }
    drop(svc);
}

/// Shutting down during the ready handoff kills and waits on the starting
/// child and removes its temporary profile only once it has exited.
#[test]
fn shutdown_during_start_handoff_tracks_and_ends_the_child() {
    let (_temp, dir, cef) = scratch("handoff");
    std::fs::write(cef.join("STUB-SLOW"), b"").expect("slow marker");
    let mut svc = service(&dir, None);
    let open = BrowserOpen { url: "about:blank".into(), cef_path: vec![cef], helper: Some(STUB.into()), profile: None, ..open() };
    let _page = svc.open(&open).expect("open");
    let deadline = Instant::now() + Duration::from_secs(5);
    while lock(&svc.owned).waiting.is_none() && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(10));
    }
    assert!(lock(&svc.owned).waiting.is_some(), "child tracked in waiting");
    svc.shutdown_handle().run();
    assert!(lock(&svc.owned).waiting.is_none());
    assert!(lock(&svc.owned).temporary.is_empty(), "temporary profile cleaned after confirmed exit");
}

/// Two-step shutdown during startup: explicit `shutdown()` retires
/// `waiting` into `ending`, and an immediate final `Shutdown::run()` still
/// observes child exit before cleaning temporary profiles.
#[test]
fn explicit_shutdown_during_startup_then_final_exit_cleans_after_exit() {
    let (_temp, dir, cef) = scratch("explicit-startup");
    std::fs::write(cef.join("STUB-SLOW"), b"").expect("slow marker");
    let mut svc = service(&dir, None);
    let open = BrowserOpen { url: "about:blank".into(), cef_path: vec![cef], helper: Some(STUB.into()), profile: None, ..open() };
    let _page = svc.open(&open).expect("open");
    let deadline = Instant::now() + Duration::from_secs(5);
    while lock(&svc.owned).waiting.is_none() && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(10));
    }
    assert!(lock(&svc.owned).waiting.is_some(), "child tracked in waiting");
    let temp_dirs = lock(&svc.owned).temporary.clone();
    assert!(!temp_dirs.is_empty(), "temporary profile recorded");
    svc.shutdown();
    svc.shutdown_handle().run();
    assert!(lock(&svc.owned).waiting.is_none());
    assert!(lock(&svc.owned).ending.is_empty());
    assert!(lock(&svc.owned).temporary.is_empty());
    for temp in temp_dirs {
        assert!(!temp.exists(), "temporary profile {} removed after confirmed exit", temp.display());
    }
}

/// Helper launch, live stderr output during its run, and terminating signal
/// exit with paint totals are all recorded to the browser diagnostic log.
#[test]
fn helper_launch_live_stderr_and_signal_exit_are_logged() {
    let (_temp, dir, cef) = scratch("diag-log");
    let mut svc = service(&dir, None);
    let log_path = svc.place.log.path().to_path_buf();
    let status = started(&mut svc, &cef);
    assert!(status.running, "{status:?}");
    // Ask the stub to print a live stderr line, then kill it with SIGTERM.
    let _ = svc.call(1, "Stub.stderr", "live-diagnostic-marker");
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        if std::fs::read_to_string(&log_path).is_ok_and(|s| s.contains("live-diagnostic-marker")) {
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    let _ = svc.call(1, "Stub.sigterm", "{}");
    let deadline = Instant::now() + Duration::from_secs(5);
    let content = loop {
        let text = std::fs::read_to_string(&log_path).unwrap_or_default();
        if text.contains("[exit]") || Instant::now() >= deadline {
            break text;
        }
        std::thread::sleep(Duration::from_millis(10));
    };
    drop(svc);
    assert!(content.contains("[start] launch pid="), "{content}");
    assert!(content.contains("mode=headless"), "{content}");
    assert!(content.contains("[helper:"), "{content}");
    assert!(content.contains("live-diagnostic-marker"), "{content}");
    assert!(content.contains("[exit] pid="), "{content}");
    assert!(content.contains("signal=15 (SIGTERM)"), "{content}");
    assert!(content.contains("paints="), "{content}");
    assert!(content.contains("paints_dropped="), "{content}");
}

/// Call METHOD with PARAMS on PAGE of SERVICE and its answer, within 10 s.
fn answered(service: &mut Service, page: u64, method: &str, params: &str) -> Result<String, String> {
    let ticket = service.call(page, method, params)?;
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        if let Some(answer) = service.take_reply(ticket.id) { return answer.map_err(|error| error.to_string()); }
        if Instant::now() > deadline { return Err(format!("no answer to {method}")); }
        std::thread::sleep(Duration::from_millis(10));
    }
}

/// SERVICE's events until one FOUND accepts, within 10 s: all of them.
fn events_until(service: &mut Service, found: impl Fn(&BrowserEvent) -> bool) -> Vec<BrowserEvent> {
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut seen = Vec::new();
    while !seen.iter().any(&found) && Instant::now() < deadline {
        seen.extend(service.take_events(false));
        std::thread::sleep(Duration::from_millis(10));
    }
    seen
}

/// An older helper skips the request, and a wait on its load would never end:
/// the session refuses it, and leaves the page at rest.
#[test]
fn an_uncached_reload_settles_or_is_refused() {
    for (version, refused) in [("10", false), ("9", true)] {
        let (_temp, dir, cef) = scratch(&format!("uncached-v{version}"));
        std::fs::write(cef.join("STUB-VERSION"), version).expect("version ceiling");
        let mut svc = service(&dir, None);
        let page = svc.open(&BrowserOpen { cef_path: vec![cef], helper: Some(STUB.into()), ..open() }).expect("open");
        // The helper's version is not known yet, and the page has loaded nothing.
        svc.go(page, BrowserGo::ReloadUncached).expect("queued as a plain reload");
        let loaded = |event: &BrowserEvent| event.page == page && event.kind == BrowserEventKind::LoadFinished;
        events_until(&mut svc, loaded);
        assert_eq!(svc.settled(page), Ok(true), "v{version}");
        let went = svc.go(page, BrowserGo::ReloadUncached);
        assert_eq!(went.as_ref().is_err_and(|why| why.contains("v9") && why.contains("v10")), refused, "{went:?}");
        if !refused { assert!(events_until(&mut svc, loaded).iter().any(loaded)); }
        assert_eq!(svc.settled(page), Ok(true), "v{version}");
    }
}

/// A page's popup, on the stand-in helper: the opener hears it, the
/// session drives it as a page it opened under the helper's id, and
/// its `window.close()` closes it alone.
#[test]
fn a_popup_is_a_page_of_the_session() {
    let (_temp, dir, cef) = scratch("popup");
    let mut svc = service(&dir, None);
    assert!(started(&mut svc, &cef).running);
    let popup = proto::POPUP_BASE + 1;
    assert_eq!(answered(&mut svc, 1, "Stub.popup", r#"{"url":"file:///p.html"}"#), Ok(format!("{{\"page\":{popup}}}")));
    let events = events_until(&mut svc, |event| event.kind == BrowserEventKind::Popup);
    let opened = events.iter().find(|event| event.kind == BrowserEventKind::Popup).expect("the popup event");
    assert_eq!(opened.page, 1);
    assert!(opened.fields.contains(&(":popup-page", romacs_vm::BrowserField::Int(4_294_967_297))), "{opened:?}");
    assert!(svc.settled(popup).is_ok());
    svc.resize(popup, 640, 480, 1.0).expect("a popup resizes as any page");
    svc.navigate(popup, "file:///q.html").expect("and navigates");
    assert_eq!(answered(&mut svc, popup, "Stub.close-self", "{}"), Ok("{}".into()));
    let events = events_until(&mut svc, |event| event.page == popup && event.kind == BrowserEventKind::Closed);
    let closed = events.iter().find(|event| event.page == popup && event.kind == BrowserEventKind::Closed);
    assert_eq!(closed.map(|event| event.fields.clone()), Some(vec![(":itself", romacs_vm::BrowserField::Flag(true))]), "{events:?}");
    assert!(svc.page_state(popup).is_err() && svc.page_state(1).is_ok(), "the opener stays");
    drop(svc);
}

/// Each helper's popups take ids no earlier helper's took: a dead
/// popup's buffer, until it hears, never names a new one's page.
#[test]
fn a_restarted_helpers_popups_take_ids_of_their_own() {
    let (_temp, dir, cef) = scratch("popup-ids");
    let mut svc = service(&dir, None);
    assert!(started(&mut svc, &cef).running);
    let first = answered(&mut svc, 1, "Stub.popup", "{}");
    svc.shutdown();
    assert!(started(&mut svc, &cef).running);
    let again = answered(&mut svc, 2, "Stub.popup", "{}");
    assert_eq!(first, Ok(format!("{{\"page\":{}}}", proto::POPUP_BASE + 1)));
    assert_eq!(again, Ok(format!("{{\"page\":{}}}", 3 * proto::POPUP_BASE + 1)), "the third start's base, past the first's ids");
    drop(svc);
}
