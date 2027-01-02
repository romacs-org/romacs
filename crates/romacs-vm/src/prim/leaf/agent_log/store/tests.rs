use super::super::tests::{corpus, resumed, text, vm};
use romacs_core::{Step, TurnId, Woke};
use std::cell::Cell;
use std::path::Path;
use std::time::{Duration, Instant};

thread_local! {
    /// The looks at a store this test's VM started.
    pub(super) static LOOKS: Cell<usize> = const { Cell::new(0) };
    pub(super) static AHEAD: Cell<Duration> = const { Cell::new(Duration::ZERO) };
}

/// The host's clock, as far AHEAD as a test has moved it.
pub(super) fn monotonic() -> Instant { crate::host::monotonic() + AHEAD.get() }

/// A slow look or listing: under a root named `held*`, each session waits
/// until its parent holds `release` or the work is given up.
pub(super) fn hold(root: &Path, stop: crate::worker_jobs::Stop<'_>) {
    let Some(release) = root.parent().map(|p| p.join("release")) else { return };
    let end = Instant::now() + Duration::from_secs(20);
    while root.file_name().is_some_and(|n| n.to_string_lossy().starts_with("held"))
        && !release.exists() && !stop() && Instant::now() < end {
        std::thread::sleep(Duration::from_millis(1));
    }
}

fn ids(root: &Path, prefix: &str) -> String { format!("(romacs--agent-rows-ids {root:?} {prefix})") }

/// The ids of the rows FORM answers.
fn named(form: &str) -> String {
    format!("(let ((rows {form}) (ids nil)) (while rows (setq ids (cons (plist-get (car rows) :id) ids) rows (cdr rows))) (nreverse ids))")
}

fn all(root: &Path) -> String { named(&format!("(romacs--agent-rows-all {root:?} nil loaded)")) }

fn record(root: &Path, id: &str) {
    std::fs::create_dir_all(root.join(id)).unwrap();
    std::fs::write(root.join(id).join("manifest.json"), format!("{{\"id\":\"{id}\"}}")).unwrap();
}

/// Whether the store is only looked at now and then. If so its last look is
/// now too old to answer from; on Linux its feed must tell of every change.
fn sampled() -> bool {
    let sampled = cfg!(not(target_os = "linux"));
    if sampled { AHEAD.set(AHEAD.get() + Duration::from_secs(30)); }
    sampled
}

fn asking(vm: &mut crate::Vm, turn: u64, name: &str, form: &str) -> Step {
    vm.run_turn(TurnId(turn), &format!("(setq {name} (condition-case nil {form} (quit 'quit)))")).unwrap()
}

/// Every question asked while the store is read parks its turn, others run
/// meanwhile, a quit ends one wait and not the look, and the rest are
/// answered by the sessions loaded as they are.
#[test]
fn questions_wait_for_the_store_and_a_quit_leaves_it_being_read() {
    let tmp = tempfile::TempDir::new().unwrap();
    let held = tmp.path().join("held");
    corpus(&held);
    let mut vm = vm();
    LOOKS.set(0);
    text(&mut vm, "(setq loaded (make-hash-table :test #'equal))");
    let forms = [
        all(&held),
        named(&format!("(car (cdr (romacs--agent-rows-window {held:?} (list loaded) 2)))")),
        format!("(car (romacs--agent-rows-since {held:?} 0))"),
        format!("(romacs--agent-rows-requested {held:?} nil \"r\" loaded)"),
    ];
    let mut waits: Vec<(TurnId, Step)> = Vec::new();
    for (n, form) in (1..).zip(forms.iter().chain([&all(&held)])) {
        let step = asking(&mut vm, n, &format!("r{n}"), form);
        assert!(matches!(step, Step::Waiting(_)), "{form} parked its turn: {step:?}");
        waits.push((TurnId(n), step));
    }
    assert_eq!(text(&mut vm, &format!("(romacs--agent-rows-window {held:?} (list loaded) 2 nil t)")), "t", "told now");
    assert_eq!(text(&mut vm, &format!("(plist-get (romacs--agent-rows-one {held:?} \"bb000002\") :id)")), "\"bb000002\"");
    assert_eq!(text(&mut vm, &format!("(integerp (romacs--agent-rows-place {held:?}))")), "t");
    assert_eq!(vm.resume_turn(TurnId(5), Woke::Quit).unwrap(), Step::Done);
    assert_eq!(text(&mut vm, "(list r5 (boundp 'r1))"), "(quit nil)");
    text(&mut vm, "(puthash \"cc000003\" t loaded)");
    std::fs::write(tmp.path().join("release"), "").unwrap();
    waits.truncate(4);
    for (turn, step) in waits { resumed(&mut vm, turn, step); }
    assert_eq!(text(&mut vm, "(list r1 r2 r3 r4)"),
               "((\"bb000002\" \"aa000001\") (\"bb000002\" \"aa000001\") (\"aa000001\" \"bb000002\" \"cc000003\") nil)");
    assert!(vm.agent_logs.scans.is_empty(), "each wait's ticket is retired");
    // Unwatched, what a request started is told only by a look begun after it was asked.
    let looks = if cfg!(target_os = "linux") { 1 } else { 2 };
    assert_eq!(LOOKS.get(), looks, "one look answered them all, but a request where it is unwatched");
    assert_eq!(asking(&mut vm, 9, "again", &all(&held)), Step::Done, "read, it waits no more");
    // A table only Lisp can ask would pass for one that holds none of them.
    text(&mut vm, "(progn (define-hash-table-test 'mine 'equal 'sxhash-equal) (setq loaded (make-hash-table :test 'mine)))");
    let refused = "\"Hash table test `mine' is a Lisp function, which cannot run here\"";
    assert_eq!(text(&mut vm, &format!("(condition-case e {} (error (car (cdr e))))", all(&held))), refused);
}

/// Changes missed, what is held still answers a board, which is told of it;
/// before the first look there is nothing to hold.
#[test]
fn a_held_answer_is_the_last_look_s_until_the_store_is_read_again() {
    let tmp = tempfile::TempDir::new().unwrap();
    let held = tmp.path().join("held-stale");
    corpus(&held);
    let mut vm = vm();
    text(&mut vm, "(setq loaded nil)");
    let window = |now: &str| format!("(let ((w (romacs--agent-rows-window {held:?} (list loaded) nil 'all {now}))) \
                                      (if (consp w) (list (length (car (cdr w))) (car (nthcdr 7 w))) w))");
    assert_eq!(text(&mut vm, &window("'held")), "t", "nothing yet");
    let step = asking(&mut vm, 1, "rows", &all(&held));
    std::fs::write(tmp.path().join("release"), "").unwrap();
    resumed(&mut vm, TurnId(1), step);
    assert_eq!(text(&mut vm, &window("'held")), "(3 nil)");
    std::fs::remove_file(tmp.path().join("release")).unwrap();
    record(&held, "aa000004");
    // Marks made anew are no session's change: all are looked at again.
    std::fs::create_dir(held.join("marks")).unwrap();
    sampled();
    assert_eq!(text(&mut vm, &window("t")), "t");
    assert_eq!(text(&mut vm, &window("'held")), "(3 reading)");
    assert_eq!(text(&mut vm, &format!("(length (romacs--agent-rows-all {held:?} nil nil nil 'held))")), "3");
    let step = asking(&mut vm, 2, "rows", &all(&held));
    std::fs::write(tmp.path().join("release"), "").unwrap();
    resumed(&mut vm, TurnId(2), step);
    assert_eq!(text(&mut vm, &window("'held")), "(4 nil)");
}

/// Where nothing can be watched, a view that opens has the files compared
/// once, on the worker: it lists what is held, says so, and waits for the
/// end apart. A look that began before it opened is not enough.
#[test]
fn an_unwatched_store_is_compared_once_when_a_view_opens() {
    use std::os::unix::fs::PermissionsExt;
    let tmp = tempfile::TempDir::new().unwrap();
    let held = tmp.path().join("held-unwatched");
    corpus(&held);
    std::fs::create_dir(held.join("marks")).unwrap();
    // A directory that cannot be read cannot be watched.
    std::fs::set_permissions(held.join("marks"), std::fs::Permissions::from_mode(0o300)).unwrap();
    let release = |on: bool| if on { std::fs::write(tmp.path().join("release"), "").unwrap() } else { std::fs::remove_file(tmp.path().join("release")).unwrap() };
    let mut vm = vm();
    let window = format!("(let ((w (romacs--agent-rows-window {held:?} nil nil 'all 'held))) (list (length (car (cdr w))) (car (nthcdr 7 w))))");
    let compare = |wait: &str| format!("(romacs--agent-rows-compare {held:?} {wait})");
    let step = asking(&mut vm, 1, "first", &compare("t"));
    assert!(matches!(step, Step::Waiting(_)), "{step:?}");
    release(true);
    resumed(&mut vm, TurnId(1), step);
    assert_eq!(text(&mut vm, &window), "(3 nil)");
    // Held: a question alone compares nothing.
    release(false);
    record(&held, "aa000004");
    LOOKS.set(0);
    assert_eq!(text(&mut vm, &window), "(3 nil)");
    for _ in 0..3 { assert_eq!(text(&mut vm, &compare("nil")), "nil", "it never waits"); }
    assert_eq!(text(&mut vm, &window), "(3 comparing)", "the store is not watched here");
    // Written behind the look under way: another follows it.
    record(&held, "aa000005");
    text(&mut vm, &compare("nil"));
    let step = asking(&mut vm, 2, "second", &compare("t"));
    assert!(matches!(step, Step::Waiting(_)), "{step:?}");
    release(true);
    resumed(&mut vm, TurnId(2), step);
    assert_eq!(text(&mut vm, &window), "(5 nil)");
    assert_eq!(LOOKS.get(), 2, "the look asked for while one was under way is another");
    assert_eq!(asking(&mut vm, 3, "third", &compare("t")), Step::Done, "none is under way");
}

/// Names are listed apart, so a start does not wait for every file.
#[test]
fn names_are_answered_while_the_store_is_read() {
    let tmp = tempfile::TempDir::new().unwrap();
    let (held, plain) = (tmp.path().join("held-ids"), tmp.path().join("plain"));
    corpus(&held);
    corpus(&plain);
    std::fs::create_dir(plain.join("aa000009")).unwrap();
    let mut vm = vm();
    let step = asking(&mut vm, 1, "one", &ids(&held, "nil"));
    assert!(matches!(step, Step::Waiting(_)), "{step:?}");
    assert_eq!(vm.resume_turn(TurnId(1), Woke::Quit).unwrap(), Step::Done);
    assert_eq!(text(&mut vm, "one"), "quit");
    // The quitted listing freed its worker; the look at HELD still runs.
    let step = asking(&mut vm, 2, "two", &ids(&held, "\"bb\""));
    std::fs::write(tmp.path().join("release"), "").unwrap();
    resumed(&mut vm, TurnId(2), step);
    assert_eq!(text(&mut vm, "two"), "(\"bb000002\")");
    for (prefix, expected) in [
        ("'(\"aa\" \"cc00\" \"aa0\" \"zz\")", "(\"aa000001\" \"cc000003\")"),
        ("'(\"aa\") t", "(\"aa000001\" \"aa000009\")"),
        ("\"\"", "(\"aa000001\" \"bb000002\" \"cc000003\")"),
        ("\"aa000001-longer\"", "nil"),
        ("nil", "(\"aa000001\" \"bb000002\" \"cc000003\")"),
    ] {
        assert_eq!(text(&mut vm, &ids(&plain, prefix)), expected, "{prefix}");
    }
    record(&plain, "aa000004");
    sampled();
    assert_eq!(text(&mut vm, &ids(&plain, "\"aa\"")), "(\"aa000001\" \"aa000004\")");
    assert_eq!(text(&mut vm, &format!("(condition-case nil {} (wrong-type-argument 'type))", ids(&plain, "'(7)"))), "type");
}

/// A turn that cannot park still gets a prefix's sessions as they are, and
/// t for the rest: a held root would hold it. Once another turn's wait is
/// over it is answered, and of later changes too: at once where the store is
/// watched, elsewhere after the next look.
#[test]
fn where_the_turn_cannot_park_only_names_and_the_index_answer() {
    let tmp = tempfile::TempDir::new().unwrap();
    let root = tmp.path().join("held-later");
    corpus(&root);
    let mut vm = vm();
    text(&mut vm, "(setq loaded nil)");
    vm.set_host_parking(true);
    for form in [ids(&root, "nil"), ids(&root, "'(\"aa\") t"), format!("(romacs--agent-rows-named {root:?} 'title \"T\")"), format!("(romacs--agent-rows-all {root:?} nil nil)"),
                 format!("(romacs--agent-rows-outline {root:?})"), format!("(romacs--agent-rows-directories {root:?})"),
                 format!("(romacs--agent-rows-requested {root:?} nil \"r\" nil)")] {
        assert_eq!(text(&mut vm, &form), "t", "{form}");
    }
    assert_eq!(text(&mut vm, &ids(&root, "\"aa\"")), "(\"aa000001\")");
    record(&root, "aa000005");
    std::fs::create_dir(root.join("aa000006")).unwrap();
    assert_eq!(text(&mut vm, &ids(&root, "\"aa\"")), "(\"aa000001\" \"aa000005\")");
    std::fs::remove_dir_all(root.join("aa000005")).unwrap();
    std::fs::remove_dir(root.join("aa000006")).unwrap();
    // Held as it is inside `save-window-excursion`.
    let form = format!("(progn (current-window-configuration) (setq held {}))", ids(&root, "\"aa\""));
    assert_eq!(vm.run_turn(TurnId(1), &form).unwrap(), Step::Done);
    assert_eq!(text(&mut vm, "held"), "(\"aa000001\")");
    let step = asking(&mut vm, 2, "rows", &all(&root));
    std::fs::write(tmp.path().join("release"), "").unwrap();
    resumed(&mut vm, TurnId(2), step);
    std::fs::remove_file(tmp.path().join("release")).unwrap();
    record(&root, "aa000004");
    let sampled = sampled();
    assert_eq!(text(&mut vm, &ids(&root, "\"aa\"")), "(\"aa000001\" \"aa000004\")");
    if sampled {
        assert_eq!(text(&mut vm, &format!("(romacs--agent-rows-all {root:?} nil nil)")), "t", "too old to answer from");
        let step = asking(&mut vm, 3, "rows", &all(&root));
        std::fs::write(tmp.path().join("release"), "").unwrap();
        resumed(&mut vm, TurnId(3), step);
    }
    assert_eq!(text(&mut vm, &all(&root)), "(\"aa000004\" \"cc000003\" \"bb000002\" \"aa000001\")");
}

/// The outline has every session and its parent, newest first, a shared
/// parent one string; each directory comes with its latest time.
#[test]
fn an_outline_has_every_session_and_each_directory_its_latest() {
    let tmp = tempfile::TempDir::new().unwrap();
    let root = tmp.path().join("outline");
    for (n, id, cwd, options) in [(1, "aa000001", "/w", ""), (2, "bb000002", "/w", "\"parent\":\"aa000001\""),
                                  (3, "cc000003", "/v", "\"parent\":\"aa000001\"")] {
        std::fs::create_dir_all(root.join(id)).unwrap();
        let path = root.join(id).join("manifest.json");
        std::fs::write(&path, format!("{{\"id\":\"{id}\",\"cwd\":\"{cwd}\",\"options\":{{{options}}}}}")).unwrap();
        let written = std::time::UNIX_EPOCH + std::time::Duration::from_secs(1_700_000_000 + n);
        std::fs::File::options().write(true).open(&path).unwrap().set_modified(written).unwrap();
    }
    let mut vm = vm();
    text(&mut vm, &format!("(setq rows (romacs--agent-rows-outline {root:?}))"));
    assert_eq!(text(&mut vm, "rows"), "((\"cc000003\" . \"aa000001\") (\"bb000002\" . \"aa000001\") (\"aa000001\"))");
    assert_eq!(text(&mut vm, "(eq (cdr (nth 0 rows)) (cdr (nth 1 rows)))"), "t");
    assert_eq!(text(&mut vm, &format!("(romacs--agent-rows-directories {root:?})")), "((\"/v\" . 1700000003.0) (\"/w\" . 1700000002.0))");
}

/// A session row is a keyword plist carrying `:status-seq` and `:attention`
/// when validated status says so, and omitting `nil`/`false` fields.
#[test]
fn a_session_row_is_a_compact_keyword_plist() {
    let tmp = tempfile::TempDir::new().unwrap();
    let root = tmp.path().join("plist");
    let dir = root.join("aa000001");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("manifest.json"), r#"{"id":"aa000001","harness":"claude"}"#).unwrap();
    std::fs::write(dir.join("host.json"), r#"{"ring":true,"hostRun":"r1"}"#).unwrap();
    std::fs::write(dir.join("status.json"), r#"{"harness":"claude","hostRun":"r1","state":"idle","seq":11,"doneSeq":4,"asksBytes":64}"#).unwrap();
    let mut vm = vm();
    text(&mut vm, &format!("(setq row (romacs--agent-rows-one {root:?} \"aa000001\"))"));
    assert_eq!(text(&mut vm, "(list (plist-get row :id) (plist-get row :state) (plist-get row :done-seq) (plist-get row :status-seq) (plist-get row :attention))"),
               "(\"aa000001\" \"idle\" 4 11 t)");
    assert_eq!(text(&mut vm, "(list (plist-member row :title) (plist-member row :plan) (plist-member row :failed) (plist-member row :owed))"),
               "(nil nil nil nil)");
}
