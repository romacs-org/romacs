//! Frame delivery and acknowledgements shared by both display transports.

use std::io::Write;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::Child;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use romacs_browser_proto::{Push, Request};
use romacs_record::{ClassRange, Hello};

use super::session::{BOUND, Session, fixture, shut, viewport, wait};

/// Each transport decodes and keeps its own pictures. Count the view
/// before withholding its ack so a test can wait for the next one.
pub(super) struct Display<T> {
    stream: UnixStream,
    count: AtomicUsize,
    withheld: Mutex<Option<Vec<u8>>>,
    pub kept: T,
}

impl<T> Display<T> {
    pub fn new(mut stream: &UnixStream, class: ClassRange, kept: T) -> Arc<Self> {
        let mut bytes = Vec::new();
        Hello { epoch: 0, pid: std::process::id(), classes: vec![class] }.record().encode_into(&mut bytes);
        stream.write_all(&bytes).expect("the display's hello");
        Arc::new(Self { stream: stream.try_clone().expect("clone"), count: AtomicUsize::new(0), withheld: Mutex::default(), kept })
    }

    pub fn received(&self, view: bool, ack: &[u8]) {
        let mut withheld = self.withheld.lock().expect("withheld");
        if view { self.count.fetch_add(1, Ordering::SeqCst); }
        match &mut *withheld {
            Some(bytes) => bytes.extend_from_slice(ack),
            None => { let _ = (&self.stream).write_all(ack); }
        }
    }

    pub fn count(&self) -> usize { self.count.load(Ordering::SeqCst) }

    pub fn withhold(&self) { *self.withheld.lock().expect("withheld") = Some(Vec::new()); }

    pub fn release(&self) {
        let mut withheld = self.withheld.lock().expect("withheld");
        if let Some(bytes) = withheld.take() {
            let _ = (&self.stream).write_all(&bytes);
        }
    }

    /// Wait, within the bound, for a paint while acks are withheld.
    pub fn owes_an_ack(&self) {
        let deadline = Instant::now() + BOUND;
        while self.withheld.lock().expect("withheld").as_ref().is_none_or(Vec::is_empty) {
            assert!(Instant::now() < deadline, "no paint within {BOUND:?}");
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    /// The paints that came over the next SPAN.
    pub fn over(&self, span: Duration) -> u32 {
        let before = self.count();
        std::thread::sleep(span);
        u32::try_from(self.count() - before).unwrap_or(u32::MAX)
    }

    /// Wait, within the bound, for a paint after the COUNT-th.
    pub fn after(&self, count: usize) {
        let deadline = Instant::now() + BOUND;
        while self.count() <= count {
            assert!(Instant::now() < deadline, "no paint within {BOUND:?}");
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    pub fn quiet(&self) {
        let deadline = Instant::now() + BOUND;
        while self.over(Duration::from_millis(1500)) > 0 {
            assert!(Instant::now() < deadline, "a still page went on painting");
        }
    }
}

/// A page whose square slides back and forth while its URL ends in `#anim`.
pub fn animation(dir: &Path) -> String {
    let path = dir.join("anim.html");
    let html = "<!doctype html><title>Animation</title><style>body{margin:0;background:white}\
                #anim{position:absolute;left:20px;top:20px;width:80px;height:80px;background:#004080}\
                #anim:target{animation:slide 1s linear infinite alternate}@keyframes slide{to{transform:translateX(400px)}}</style>\
                <div id=anim></div>";
    std::fs::write(&path, html).expect("fixture");
    format!("file://{}#anim", path.display())
}

/// Open page 1 at URL, shown, and WATCHED when a surface shows it, as the
/// session tells it right after the open.
pub fn open(session: &mut Session, url: String, watched: bool) {
    session.send(&Request::Open { page: 1, url, viewport: viewport(), hidden: false, load: 1 });
    if watched {
        session.send(&Request::Watched { page: 1, watched });
    }
}

type Fixture<T> = (Child, Session, Arc<Display<T>>);

pub fn watch_again<T>(dir: &Path, (child, mut session, display): Fixture<T>) {
    open(&mut session, fixture(dir, "still.html", "Still"), true);
    session.wait_for_load(1, 1);
    display.after(0);
    display.quiet();
    let before = display.count();
    session.send(&Request::Watched { page: 1, watched: false });
    assert!(session.evaluate(11, "document.body.style.background = 'red'").is_some());
    std::thread::sleep(Duration::from_secs(1));
    assert_eq!(display.count(), before, "an unwatched paint was sent");
    session.send(&Request::Watched { page: 1, watched: true });
    display.after(before);
    shut(child, session);
}

pub fn show_hidden<T>(dir: &Path, (child, mut session, display): Fixture<T>) {
    let url = fixture(dir, "hidden.html", "Hidden");
    session.send(&Request::Open { page: 1, url, viewport: viewport(), hidden: true, load: 1 });
    session.wait_for_load(1, 1);
    assert_eq!(display.count(), 0);
    session.send(&Request::Watched { page: 1, watched: true });
    session.send(&Request::Hidden { page: 1, hidden: false });
    display.after(0);
    shut(child, session);
}

/// The last change of a page that then stays still is painted again,
/// whether its first paint was late or skipped: nothing but the helper asks
/// for another.
pub fn make_up<T>(dir: &Path, (child, mut session, display): Fixture<T>) {
    open(&mut session, fixture(dir, "still.html", "Still"), true);
    session.wait_for_load(1, 1);
    display.after(0);
    for (call, colours) in [(11, &["red"][..]), (21, &["green", "blue"])] {
        display.quiet();
        display.withhold();
        let before = display.count();
        for (nth, colour) in (0..).zip(colours) {
            assert!(session.evaluate(call + nth, &format!("document.body.style.background = '{colour}'")).is_some());
            display.after(before);
        }
        display.owes_an_ack();
        assert_eq!(display.over(Duration::from_millis(500)), 0, "a paint behind an unacked one");
        let unacked = display.count();
        display.release();
        display.after(unacked);
    }
    shut(child, session);
}

/// Once hidden there are no more paints to discover the socket's end.
pub fn break_hidden<T>(session: &mut Session, display: &Display<T>) {
    display.withhold();
    display.owes_an_ack();
    session.send(&Request::Hidden { page: 1, hidden: true });
    std::thread::sleep(Duration::from_secs(1));
}

pub fn hangs_up<T>(dir: &Path, (mut child, mut session, display): Fixture<T>, before: impl FnOnce(&mut Session, &Display<T>)) {
    open(&mut session, animation(dir), true);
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
