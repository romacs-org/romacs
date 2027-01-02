//! Live images (`romacs_vm::world::save`): a VM copied in steps into the
//! save arena and written as an image, which another process of this test
//! binary adopts. The copy holds what the VM held, kind by kind, and the
//! VM is the same after a pass, completed or abandoned. A worker of the
//! image runs none of the session's sentinels or exit hooks, and an image
//! is due again only once a feature is loaded.
//!
//! The child is handed the image as a worker is: queued first on its socket,
//! its standard input here (`isolate_hand_live_image`), and taken from it
//! without a wait (`isolate_take_live_image`).
#![cfg(any(target_os = "linux", target_os = "macos"))]

#[path = "support/disk_tempdir.rs"]
mod disk_tempdir;
use disk_tempdir::disk_tempdir;
use romacs_vm::Vm;
use romacs_vm::world::arena::{self, Arena};
use romacs_vm::world::save::{Stepped, Written};
use serde_json::{Value as Json, json};
use std::path::Path;
use std::process::Command;
use std::time::{Duration, Instant};

#[global_allocator]
static ALLOCATOR: Arena = Arena;

const ROLE: &str = "ROMACS_LIVE_IMAGE_TEST";
const NAME: &str = "a_live_image_holds_the_vm_and_a_worker_adopts_it";
/// The world a test image derives from: any key will do.
const WORLD: [u8; 32] = [7; 32];

include!("support/hex.rs");

fn eval(vm: &mut Vm, source: &str) -> String {
    vm.eval_source(source).unwrap_or_else(|e| panic!("{source}: {e:?}")).display().unwrap()
}

/// Each kind's count in VM's census, which a copy keeps: every kind but
/// the scalars (numbers and flags), of which a restore adds its own (the
/// image's bitmaps, `make_image_permanent`) and a copy its tables' cards.
fn counts(vm: &Vm) -> Vec<(String, u64)> {
    let census = romacs_vm::world::image::census(vm, &());
    let scalar = |name: &str| !name.contains([':', '<', '[', '(']);
    // The session's own, never copied: a frozen region's encoded bytes, and
    // the entry left until a collection by the handle that carried a literal
    // from the reader to its evaluation. No live handle may be missed here.
    let backing = |name: &str| name.ends_with("frozen::regions::Backing");
    // How a table runs its user's test is found out again by each process.
    let plan = |name: &str| name.contains("hash::in_place::");
    let own = |name: &str| backing(name) || plan(name) || name.starts_with("alloc::sync::Weak<core::sync::atomic::Atomic");
    assert!(!census["kinds"].as_array().unwrap().iter().any(|kind| kind["type"].as_str().unwrap().ends_with("handle::Rooted")), "no handle is live");
    let mut counts: Vec<_> = census["kinds"].as_array().unwrap().iter()
        .map(|kind| (kind["type"].as_str().unwrap().to_owned(), kind["count"].as_u64().unwrap())).collect();
    // macOS has no memfd: there those bytes are vectors of the VM's heap.
    if cfg!(target_os = "macos") {
        let regions: u64 = counts.iter().filter(|(name, _)| backing(name)).map(|(_, count)| count).sum();
        for (_, count) in counts.iter_mut().filter(|(name, _)| ["alloc::vec::Vec<u8>", "alloc::sync::Arc<alloc::vec::Vec<u8>>"].contains(&name.as_str())) {
            *count -= regions;
        }
    }
    counts.retain(|(name, count)| *count > 0 && !scalar(name) && !own(name));
    counts.sort();
    counts
}

/// A VM with something of each kind a session holds: conses, strings, a
/// vector, a hash table, a closure, a buffer with text, and garbage, so its
/// tables have holes; and a process whose sentinel, as the exit hook, would
/// write MARKS: what a worker of its image must never run.
fn session(marks: &Path) -> Vm {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let sentinel = marks.join("sentinel");
    let exit = marks.join("exit");
    // Debug keeps the path literals quoted and escaped for Lisp.
    let (sentinel, exit) = (sentinel.display(), exit.display());
    eval(&mut vm, &format!("(progn (setq exec-suffixes '(\"\") exec-path '(\"/usr/bin\" \"/bin\"))
                                   (setq live-sleeper (make-process :name \"live-sleeper\" :command '(\"sleep\" \"60\")
                                      :sentinel (lambda (_p _e) (write-region \"ran\" nil {sentinel:?}))))
                                   (setq kill-emacs-hook (list (lambda () (write-region \"ran\" nil {exit:?})))) t)"));
    eval(&mut vm, &format!("(with-current-buffer (get-buffer-create \"live\") (setq buffer-auto-save-file-name {:?}))",
                           marks.join("auto-save").to_str().unwrap()));
    eval(&mut vm, "(progn (setq live-list (list 1 2 \"three\") live-vector (make-vector 3 'x) live-table (make-hash-table :test 'equal))
                   (puthash \"key\" live-list live-table)
                   (define-hash-table-test 'live-by-cdr (lambda (a b) (equal (cdr a) (cdr b))) (lambda (k) (sxhash-equal (cdr k))))
                   (setq live-user-table (make-hash-table :test 'live-by-cdr))
                   (puthash '(a . 1) 'user live-user-table) (gethash '(b . 1) live-user-table) (gethash '(b . 1) live-user-table)
                   (fset 'live-function (let ((n 41)) (lambda () (setq n (1+ n)))))
                   (dotimes (i 2000) (list i i))
                   (set-buffer (get-buffer-create (unibyte-string 255))) (insert \"byte\")
                   (set-buffer (get-buffer-create (string #x3fffff))) (insert \"raw\")
                   (set-buffer (get-buffer-create \"live\")) (insert \"some text in a buffer\")
                   (set-syntax-table (copy-syntax-table))
                   (aset (syntax-table) ?x (list 2))
                   (put-text-property 1 5 'face (list 'bold 'live))
                   (setq live-str-key (make-symbol \"live-str-k\")
                         live-str (propertize \"prop-str\" 'face (cons 'str 'live) live-str-key '(7 8))) t)");
    let frozen = "(let ((s (make-symbol \"live-frozen-s\"))) (freeze (list (propertize \"frozen\" 'face '(bold live)) s s [1 2.5] #s(hash-table data (k v)) (make-string 5000 ?z))))";
    eval(&mut vm, &format!("(progn (setq live-frozen (list {frozen}) live-frozen-keys (make-hash-table :test 'eq))
                                   (puthash (nth 3 (car live-frozen)) 'found live-frozen-keys) (set (nth 1 (car live-frozen)) 'valued) t)"));
    vm.collect_garbage_until_key();
    eval(&mut vm, "(dotimes (i 500) (setq live-garbage (list i)))");
    // A reply taken since the last collection, as most a session holds are.
    eval(&mut vm, &format!("(progn (setq live-frozen-young (list {frozen})) (set (nth 1 (car live-frozen-young)) 'valued) nil)"));
    vm
}

/// The frozen values `session` keeps for good, one its last collection saw
/// and one attached since, are the worker's too: the same values, as frozen
/// and as shared, whatever it collects. Each is named by a cons of the image
/// alone, which no collection there reads.
fn frozen_values_last(vm: &mut Vm) {
    const READ: &str = "(mapcar (lambda (f) (list (frozen-p f) (car f) (get-text-property 0 'face (car f)) (eq (nth 1 f) (nth 2 f))
                                                  (symbol-value (nth 1 f)) (intern-soft (symbol-name (nth 1 f))) (nth 3 f)
                                                  (gethash 'k (nth 4 f)) (length (nth 5 f)) (gethash (nth 3 f) live-frozen-keys)
                                                  (condition-case e (setcar f 1) (error (car (cdr e)))) (length (thaw f))))
                                (list (car live-frozen) (car live-frozen-young)))";
    let whole = |found: &str| format!("(t \"frozen\" (bold live) t valued nil [1 2.5] v 5000 {found} \"Attempt to modify read-only object\" 6)");
    let whole = format!("({} {})", whole("found"), whole("nil"));
    assert_eq!(eval(vm, READ), whole, "as adopted");
    eval(vm, "(dotimes (i 200000) (make-symbol (number-to-string i)))");
    assert_eq!(eval(vm, READ), whole, "after minor collections");
    eval(vm, "(progn (garbage-collect) (dotimes (i 1000) (freeze (list (make-symbol \"young\") i))) (garbage-collect))");
    assert_eq!(eval(vm, READ), whole, "after full collections");
    eval(vm, "(garbage-collect)");
    assert_eq!(eval(vm, "(length (romacs--frozen-regions))"), "2", "a region of the worker's own goes");
}

/// Ask VM for a live image, and begin its pass, as the GUI's quiet
/// moment does.
fn ask(vm: &mut Vm) {
    eval(vm, &format!("(romacs--live-image-start {:?})", hex(&WORLD)));
    // The last pass's arena may still be being emptied: begin once it is.
    let start = Instant::now();
    loop {
        if vm.live_image_begin(Vm::live_image_clock()) {
            return;
        }
        assert!(start.elapsed() < Duration::from_secs(10), "no pass began: {}", eval(vm, "(romacs--live-image-state)"));
        std::thread::sleep(Duration::from_millis(5));
        eval(vm, &format!("(romacs--live-image-start {:?})", hex(&WORLD)));
    }
}

/// Step the pass VM was asked for until its image is written: the steps
/// it took, and the image. The state is read past Lisp, which would end
/// the pass.
fn pass(vm: &mut Vm, budget: Duration) -> (usize, Written) {
    let previous = vm.live_image_last().map(|last| last.generation);
    let mut steps = 0;
    let start = Instant::now();
    loop {
        let stepped = vm.live_image_step(budget);
        assert_ne!(stepped, Stepped::Abandoned, "{}", eval(vm, "(romacs--live-image-state)"));
        steps += usize::from(stepped != Stepped::Idle);
        if let Some(last) = vm.live_image_last().filter(|last| Some(last.generation) != previous) {
            return (steps, last.clone());
        }
        assert!(start.elapsed() < Duration::from_mins(1), "no image: {}", eval(vm, "(romacs--live-image-state)"));
    }
}

/// Run a child of this test binary in ROLE, handed the image WRITTEN as a
/// worker is: on the socket that is its standard input, queued before it
/// starts. Its output.
fn child(role: &str, written: &Written, tz: Option<&str>) -> std::process::Output {
    use std::os::fd::AsFd;
    let (ours, theirs) = romacs_vm::host::socketpair().unwrap();
    romacs_vm::isolate_hand_live_image(ours.as_fd(), written.generation, written.image.as_fd()).unwrap();
    let mut command = Command::new(std::env::current_exe().unwrap());
    let image = json!({"generation": written.generation});
    command.args(["--exact", NAME, "--nocapture", "--test-threads=1"]).env(ROLE, role).env("ROMACS_LIVE_IMAGE", image.to_string())
        .stdin(std::process::Stdio::from(theirs));
    if let Some(tz) = tz {
        command.env("TZ", tz);
    }
    let output = command.output().unwrap();
    drop(ours);
    output
}

/// Whether the session still holds the image WRITTEN: someone but this test
/// holds its descriptor.
fn held(written: &Written) -> bool {
    std::sync::Arc::strong_count(&written.image) > 1
}

/// The worker's side of IMAGE: taken from the socket on standard input as
/// a worker takes it, mapped as a worker maps it, and its VM restored.
fn restored(image: &Json) -> Vm {
    use std::os::fd::AsFd;
    let generation = u32::try_from(image["generation"].as_u64().unwrap()).unwrap();
    let key = romacs_vm::world::save::live_key(&WORLD, generation);
    let socket = std::io::stdin().as_fd().try_clone_to_owned().unwrap();
    let file = romacs_vm::isolate_take_live_image(socket.as_fd(), generation).unwrap().expect("the image queued first");
    assert!(romacs_vm::isolate_take_live_image(socket.as_fd(), generation).unwrap().is_none(), "one image is handed");
    assert_eq!(arena::image_key(&file), Some(key), "the image of this world at this generation");
    let stale = romacs_vm::world::save::live_key(&WORLD, generation.wrapping_add(1));
    assert_eq!(arena::adopt_live(&file, &stale), arena::Restore::Format);
    assert_eq!(arena::adopt_live(&file, &key), arena::Restore::Mapped);
    romacs_vm::world::image::restore::<()>(&key).unwrap().0
}

/// The worker's side: adopt the image, as a worker would, and say what it
/// holds.
fn adopt(image: &Json) {
    let mut vm = restored(image);
    // As the image holds it, before this process makes its own state.
    let counts = counts(&vm);
    vm.live_reinit();
    assert_eq!(eval(&mut vm, "(car (current-time-zone 0))"), "0", "the worker reads its own TZ");
    // The session's processes are gone without a sentinel, and its exit
    // hooks with them: a worker's end runs none of the session's.
    let ended = eval(&mut vm, "(progn (romacs--live-image-adopted) (run-hooks 'kill-emacs-hook)
                               (list (process-list) (process-status live-sleeper) kill-emacs-hook
                                     (with-current-buffer \"live\" buffer-auto-save-file-name)))");
    let held = eval(&mut vm, "(list live-list (gethash \"key\" live-table) live-vector (funcall 'live-function)
                              (with-current-buffer \"live\" (buffer-substring-no-properties (point-min) (point-max)))
                              (with-current-buffer \"live\" (get-text-property 2 'face))
                              (get-text-property 0 'face live-str)
                              (get-text-property 0 live-str-key live-str)
                              (romacs--written-p 'live-list)
                              (gethash '(c . 1) live-user-table) (gethash '(c . 2) live-user-table)
                              (with-current-buffer (unibyte-string 255) (buffer-string))
                              (with-current-buffer (string #x3fffff) (buffer-string)) (get-buffer (string #x10ffff)))");
    let changed = eval(&mut vm, "(with-current-buffer \"live\"
        (let ((before (romacs--syntax-cons-writes)))
          (setcar (aref (syntax-table) ?x) 5)
          (list (car (aref (syntax-table) ?x)) (- (romacs--syntax-cons-writes) before))))");
    assert_eq!(changed, "(5 1)", "the worker observes a write to an inherited syntax descriptor");
    frozen_values_last(&mut vm);
    // And it runs: what it makes now is its own.
    let fresh = eval(&mut vm, "(progn (setq live-new (make-list 3 'y)) (garbage-collect) (list live-new (funcall 'live-function)))");
    println!("LIVE-IMAGE {}", json!({"counts": counts, "held": held, "fresh": fresh, "ended": ended}));
}

/// A worker adopting an image captured while memory profiling was on must
/// restore with profiling off and enter closures cleanly on the fast path.
fn adopt_profiled(image: &Json) {
    let mut vm = restored(image);
    vm.live_reinit();
    let out = eval(
        &mut vm,
        "(progn (romacs--live-image-adopted)
                (list (profiler-memory-running-p)
                      (funcall (lambda (x) (+ x 1)) 41)
                      (funcall 'live-function)))",
    );
    println!("LIVE-IMAGE-PROFILED {out}");
}

fn act_in_role() -> bool {
    let image = std::env::var("ROMACS_LIVE_IMAGE").ok().map(|image| serde_json::from_str::<Json>(&image).unwrap());
    match std::env::var(ROLE).as_deref() {
        Ok("adopt") => adopt(&image.unwrap()),
        Ok("adopt_profiled") => adopt_profiled(&image.unwrap()),
        _ => return false,
    }
    true
}

fn scratch(name: &str) -> tempfile::TempDir {
    disk_tempdir(&format!("live-image-{name}-"))
}

#[test]
fn a_live_image_holds_the_vm_and_a_worker_adopts_it() {
    if act_in_role() {
        return;
    }
    let temp = scratch("session");
    let dir = temp.path().to_path_buf();
    let mut vm = session(&dir);
    assert_eq!(eval(&mut vm, "(progn (set-time-zone-rule 19800) (car (current-time-zone 0)))"), "19800");
    ask(&mut vm);
    let before = counts(&vm);
    assert!(vm.live_image_begin(Vm::live_image_clock()), "a pass begun again goes on");
    // A budget that ends each step at its first look at the clock: many steps.
    let (steps, image) = pass(&mut vm, Duration::ZERO);
    assert!(steps > 10, "a pass in steps: {steps}");
    assert_eq!(counts(&vm), before, "the VM is as it was after a pass");
    let output = child("adopt", &image, Some("GMT0"));
    assert_eq!(eval(&mut vm, "(car (current-time-zone 0))"), "19800", "the session keeps its override");
    let text = String::from_utf8_lossy(&output.stdout);
    assert!(output.status.success(), "{text}{}", String::from_utf8_lossy(&output.stderr));
    let outcome = text.lines().find_map(|l| l.split_once("LIVE-IMAGE ").map(|(_, outcome)| outcome)).unwrap_or_else(|| panic!("no outcome: {text}{}", String::from_utf8_lossy(&output.stderr)));
    let adopted: Json = serde_json::from_str(outcome).unwrap();
    assert_eq!(adopted["counts"], json!(before), "the image holds every kind as the VM did");
    assert_eq!(adopted["held"], "((1 2 \"three\") (1 2 \"three\") [x x x] 42 \"some text in a buffer\" (bold live) (str . live) (7 8) t user nil \"byte\" \"raw\" nil)");
    assert_eq!(adopted["fresh"], "((y y y) 43)");
    assert_eq!(adopted["ended"], "(nil signal nil nil)", "no process, exit hook or auto-save file of the session's in its worker");
    assert!(!dir.join("sentinel").exists() && !dir.join("exit").exists(), "no sentinel or exit hook ran");
    assert_eq!(eval(&mut vm, "(process-status live-sleeper)"), "run", "the session's process lives on");
    // Something runs between two steps: the pass is abandoned, and the VM
    // is as the run left it.
    ask(&mut vm);
    assert_eq!(vm.live_image_step(Duration::ZERO), Stepped::Copying);
    eval(&mut vm, "(setq live-list (list 4))");
    let ran = counts(&vm);
    assert_eq!(vm.live_image_step(Duration::ZERO), Stepped::Abandoned);
    assert_eq!(counts(&vm), ran, "the VM is as it was after an abandoned pass");
    assert!(!vm.live_image_copying(), "no pass runs after an abandoned one");
    // Input abandons a pass at once, its arena emptied by a thread of its
    // own, which the next pass waits for. Meanwhile one save arena a
    // process: another VM's pass is refused while this one's holds it.
    ask(&mut vm);
    assert_eq!(vm.live_image_step(Duration::ZERO), Stepped::Copying);
    let mut other = Vm::new();
    eval(&mut other, &format!("(romacs--live-image-start {:?})", hex(&WORLD)));
    assert!(!other.live_image_begin(Vm::live_image_clock()), "a second pass in one process is refused");
    assert!(eval(&mut other, "(plist-get (romacs--live-image-state) :why)").contains("another pass holds the save arena"));
    drop(other);
    assert_eq!(vm.live_image_step(Duration::ZERO), Stepped::Copying, "the first pass goes on");
    vm.live_image_abandon("input arrived");
    assert!(!vm.live_image_copying(), "an abandoned pass ends at once");
    // The next image holds the new value; the one before stays while a
    // worker may still be starting from it, until the image after.
    // Capture with memory profiling on: the restored worker gets a fresh
    // profiler (`at_rest`) and must resync `Vm::call_flags` before entering
    // a closure.
    eval(&mut vm, "(profiler-memory-start)");
    ask(&mut vm);
    let (_, next) = pass(&mut vm, Duration::from_millis(1));
    eval(&mut vm, "(profiler-memory-stop)");
    assert!(next.generation > image.generation);
    assert!(held(&image), "the image before the last is kept");
    let profiled = child("adopt_profiled", &next, None);
    let profiled_text = String::from_utf8_lossy(&profiled.stdout);
    assert!(profiled.status.success(), "{profiled_text}{}", String::from_utf8_lossy(&profiled.stderr));
    let profiled_out = profiled_text
        .lines()
        .find_map(|l| l.split_once("LIVE-IMAGE-PROFILED ").map(|(_, out)| out))
        .unwrap_or_else(|| panic!("no profiled outcome: {profiled_text}{}", String::from_utf8_lossy(&profiled.stderr)));
    assert_eq!(profiled_out, "(nil 42 42)");
    ask(&mut vm);
    let (_, third) = pass(&mut vm, Duration::from_millis(1));
    // The image replaced is closed by a thread of its own.
    let start = Instant::now();
    while held(&image) {
        assert!(start.elapsed() < Duration::from_secs(30), "two images are kept: {third:?}");
        std::thread::sleep(Duration::from_millis(5));
    }
    assert!(held(&next), "two images are kept: {third:?}");
    eval(&mut vm, "(delete-process live-sleeper)");
    drop(vm);
    // One save arena a process: the next VMs' passes after this one's.
    due();
    first_used_after_passes();
    crowded();
    #[cfg(target_os = "linux")]
    after_a_zygote(&dir);
}

/// A database and a result set the session has not used since it made them
/// are first used after two passes: a copy leaves nothing of theirs in the
/// save arena, which the second pass fills again and its end empties. (A
/// lock's native state, made at its first taking on Darwin, would be there.)
fn first_used_after_passes() {
    let mut vm = Vm::new();
    eval(&mut vm, "(progn (setq live-db (sqlite-open) live-set (sqlite-select (sqlite-open) \"select 7\" nil 'set)) t)");
    for _ in 0..2 {
        ask(&mut vm);
        pass(&mut vm, Duration::from_millis(1));
    }
    assert_eq!(eval(&mut vm, "(list (sqlite-select live-db \"select 6\") (sqlite-next live-set) (sqlite-close live-db))"), "(((6)) (7) t)");
}

/// An image is due once the session has been idle for its delay, restored
/// from a world, with a feature loaded since its last image; not again
/// until another is. Native: nothing of it runs Lisp.
fn due() {
    let mut vm = Vm::new();
    eval(&mut vm, "(progn (setq romacs-live-image-idle-delay 0) (romacs--timer-stop-idle) (romacs--timer-start-idle) t)");
    assert_eq!(vm.live_image_due(), None, "not restored from a world");
    eval(&mut vm, "(progn (setq isolate-world '(\"store\" . \"key\")) (romacs--timer-stop-idle) (romacs--timer-start-idle) t)");
    assert_eq!(vm.live_image_due(), Some(Duration::ZERO), "the first is due");
    ask(&mut vm);
    pass(&mut vm, Duration::from_millis(1));
    eval(&mut vm, "(progn (romacs--timer-stop-idle) (romacs--timer-start-idle))");
    assert_eq!(vm.live_image_due(), None, "an image written is not due again");
    eval(&mut vm, "(progn (provide 'live-image-test-feature) (romacs--timer-stop-idle) (romacs--timer-start-idle) t)");
    assert_eq!(vm.live_image_due(), Some(Duration::ZERO), "a feature loaded makes the next due");
    eval(&mut vm, "(progn (setq romacs-live-image-idle-delay 30) (romacs--timer-stop-idle) (romacs--timer-start-idle) t)");
    assert!(vm.live_image_due().is_some_and(|left| left > Duration::from_secs(20)), "due once the delay has passed");
}

/// Three quarters of the 4,096 region ids are the most an image may bring,
/// since its workers keep them for good. One more and the pass is refused:
/// the last image, which fitted, is still the last, and none is due again
/// until a collection. One fewer and the next is made.
fn crowded() {
    const MOST: usize = 3072;
    let mut vm = Vm::new();
    vm.eval_source("(setq gc-cons-threshold 1000000000 romacs-live-image-idle-delay 0 isolate-world '(\"store\" . \"key\") live-many nil)").unwrap();
    let hold = |vm: &mut Vm, n: usize| eval(vm, &format!("(progn (dotimes (_ {n}) (setq live-many (cons (freeze (list 1)) live-many))) (length (romacs--frozen-regions)))"));
    let due = |vm: &mut Vm| { eval(vm, "(progn (provide (make-symbol \"new\")) (romacs--timer-stop-idle) (romacs--timer-start-idle) t)"); vm.live_image_due() };
    assert_eq!(hold(&mut vm, MOST), MOST.to_string());
    ask(&mut vm);
    let fitted = pass(&mut vm, Duration::from_millis(1)).1.generation;
    assert_eq!(hold(&mut vm, 1), (MOST + 1).to_string());
    vm.collect_garbage();
    for _ in 0..2 {
        assert_eq!(due(&mut vm), Some(Duration::ZERO), "tried once after a collection");
        eval(&mut vm, &format!("(romacs--live-image-start {:?})", hex(&WORLD)));
        assert!(!vm.live_image_begin(Vm::live_image_clock()), "one region too many");
        let state = eval(&mut vm, "(romacs--live-image-state)");
        assert!(state.contains("regions is not at rest"), "{state}");
        assert_eq!(due(&mut vm), None, "refused, whatever loads, until a collection");
        assert_eq!(vm.live_image_last().map(|last| last.generation), Some(fitted), "the image that fitted stays");
        vm.collect_garbage();
    }
    eval(&mut vm, "(progn (setq live-many (cdr live-many)) nil)");
    vm.collect_garbage();
    ask(&mut vm);
    assert!(pass(&mut vm, Duration::from_millis(1)).1.generation > fitted, "it fits again");
}

/// A VM whose zygote is ready, having loaded a file of DIR's to prepare.
#[cfg(target_os = "linux")]
fn session_with_zygote(dir: &Path) -> Vm {
    let feature = dir.join("live-image-zygote.el");
    std::fs::write(&feature, ";;; -*- lexical-binding: t -*-\n(provide 'live-image-zygote)\n").unwrap();
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let ready = eval(&mut vm, &format!("(progn (setq isolate-worker-program {:?} isolate-pool-size 2 isolate-zygotes t)
        (push {:?} load-path)
        (isolate-zygote '(live-image-zygote))
        (let ((end (+ (float-time) 60)) (zygote (gethash '(live-image-zygote) romacs--isolate-zygotes)))
          (while (and (eq (aref zygote 3) 'preparing) (< (float-time) end)) (romacs--isolate-pump 0.02))
          (list (aref zygote 3) (and (member {:?} (aref zygote 6)) t))))",
        env!("CARGO_BIN_EXE_romacs-vm-isolate"), dir.to_str().unwrap(), feature.to_str().unwrap()));
    assert_eq!(ready, "(ready t)", "the zygote records the file it loaded");
    vm
}

/// A session with a ready zygote, whose record keeps the worker's frozen
/// reply for as long as it lives, still makes its next live image. Zygotes
/// are Linux's.
#[cfg(target_os = "linux")]
fn after_a_zygote(dir: &Path) {
    let mut vm = session_with_zygote(dir);
    assert_ne!(eval(&mut vm, "(length (romacs--frozen-regions))"), "0", "the record keeps the reply");
    ask(&mut vm);
    pass(&mut vm, Duration::from_millis(1));
    eval(&mut vm, "(isolate-kill-all)");
}

// Linux's: a resumed session is captured into sealed memfds.
#[cfg(target_os = "linux")]
#[path = "support/resume.rs"]
mod resume;
