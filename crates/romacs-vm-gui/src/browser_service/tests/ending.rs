//! How a helper's service ends when its stream breaks, and when the session
//! gives up a start while its helper is being made.
use super::*;
use romacs_keeper::spawn::{self, Spec};
use romacs_record::record;

/// A service on generation 0 whose link is LINK, and nothing else of it.
fn shared_and_owned(link: Link) -> (Arc<Shared>, Arc<Mutex<Owned>>) {
    let shared = Arc::new(Shared { mirror: Mutex::default(), pending: Arc::default(), wake: Arc::new(|| {}) });
    (shared, Arc::new(Mutex::new(Owned { link, ..Owned::default() })))
}

fn gone_within(shared: &Shared, limit: Duration) -> bool {
    let deadline = Instant::now() + limit;
    while shared.mirror().gone.is_none() && Instant::now() < deadline { std::thread::sleep(Duration::from_millis(5)); }
    shared.mirror().gone.is_some()
}

/// A record longer than any may be ends the helper's service at once, with
/// the peer's socket still open: nothing after it can be read.
#[test]
fn a_record_too_long_ends_the_pages_of_a_helper_still_connected() {
    let (ours, peer) = UnixStream::pair().expect("a socketpair");
    let (shared, owned) = shared_and_owned(Link::Idle);
    listen(ours, Decoder::default(), Weak::new(), shared.clone(), owned, 0).expect("the reader runs");
    let mut wire = Vec::new();
    record::encode(1, proto::CLASS, proto::kind::STATE, &[], &mut wire);
    let len = wire.len() - 4;
    wire[len..].copy_from_slice(&(record::MAX_PAYLOAD + 1).to_le_bytes());
    channel::send_all(&peer, &wire, &[]).expect("sent");
    assert!(gone_within(&shared, Duration::from_secs(5)), "the pages wait on a stream no one can read");
    drop(peer);
}

/// Another class's record is not the browser's, whatever its kind.
#[test]
fn a_record_of_another_class_is_no_push() {
    let (shared, _) = shared_and_owned(Link::Idle);
    shared.mirror().open(1, "about:blank");
    let state = proto::PageState { title: "Theirs".into(), ..proto::PageState::default() };
    let (kind, payload) = proto::Push::State { page: 1, state }.encode();
    let title = |class| {
        let (mut decoder, mut wire) = (Decoder::default(), Vec::new());
        record::encode(1, class, kind, &payload, &mut wire);
        decoder.push(&wire);
        assert!(apply_pushes(&mut decoder, &shared, 0));
        shared.mirror().state(1).expect("the page").title
    };
    assert_eq!(title(proto::FRAME_CLASS), "");
    assert_eq!(title(proto::CLASS), "Theirs");
}

fn sleeper() -> Child {
    let argv = ["/bin/sleep", "60"].map(|arg| arg.as_bytes().to_vec()).to_vec();
    spawn::spawn(&Spec { argv, cwd: b"/".to_vec(), umask: 0o022, setsid: true, ..Spec::default() }).expect("spawned")
}

/// A start waits on its helper only while the session wants that start: a
/// shutdown that came first never learns of a helper made after it.
#[test]
fn a_helper_made_after_the_session_gave_up_is_refused() {
    let child = sleeper();
    let (shared, owned) = shared_and_owned(Link::Starting(Vec::new()));
    assert!(wait_on(&owned, &shared, 0, Some(&child)));
    assert!(!wait_on(&owned, &shared, 1, Some(&child)), "a later start's helper is another");
    assert_eq!(lock(&owned).ending.len(), 1, "the helper waited on before is still tracked");
    let _ = lock(&owned).let_go();
    assert!(!wait_on(&owned, &shared, 0, Some(&child)));
    assert!(lock(&owned).waiting.is_none());
    browser_start::end(&child, Duration::ZERO).expect("ended");
}

/// A start whose helper the session refuses ends that helper and says so,
/// without reading a word from it.
#[test]
fn a_refused_helper_is_ended() {
    let (dir, cef) = scratch("refused");
    std::fs::write(cef.join("STUB-SLOW"), b"").expect("slow marker");
    let kept = RefCell::new(None);
    let refuse = |child: Option<&Child>| {
        if let Some(child) = child { *kept.borrow_mut() = Some(child.pidfd.try_clone().expect("a pidfd")); }
        false
    };
    let made = browser_start::start(&Start {
        cef_path: &[cef], helper: Path::new(STUB), profile: &dir.join("profile"), temporary_profile: false, stage_root: &dir.join("stage"),
        temporary: &|| unreachable!("the profile is free"), waiting: &refuse, wanted: &|| true, target: Target::Headless,
        log: &BrowserLog::at(dir.join("browser.log")),
    });
    assert!(made.err().is_some_and(|why| why.contains("gave up")));
    let pidfd = kept.into_inner().expect("a helper was made");
    assert!(browser_start::exits_within(&pidfd, Duration::ZERO), "it runs on");
    let _ = std::fs::remove_dir_all(dir);
}
