//! The buffer list's order (`buffer_order.rs`), linked through an arena the VM
//! owns: against pinned GNU after each step that changes it; the lead step
//! `romacs--lead-buffer-list`, as its comment states; across a moving
//! collection; and through a world image, which keeps the name slots the
//! VM's own.
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;
#[path = "support/gnu_batch.rs"]
mod gnu_batch;
use gnu_lisp::gnu_lisp;
use romacs_vm::world::store::World;
use std::path::Path;
include!("support/eval_printed.rs");

/// The names of the `bo-` buffers in `buffer-list`'s order: only those, as
/// each engine may make buffers of its own as it runs.
const NAMES: &str = r#"(lambda () (delq nil (mapcar (lambda (b) (let ((n (buffer-name b))) (and n (string-match "\\`bo-" n) n))) (buffer-list))))"#;

fn printed(mut vm: romacs_vm::Vm, source: &str) -> String {
    eval_printed(&mut vm, &format!("(prin1-to-string {source})"))
        .unwrap_or_else(|error| format!("error: {error}"))
}
fn in_thread<T: Send + 'static>(f: impl FnOnce() -> T + Send + 'static) -> T {
    std::thread::Builder::new().stack_size(256 << 20).spawn(f).unwrap().join().unwrap()
}

/// Values one session gives in turn, `names` reading the order; the buffers
/// a row leaves are killed after it.
const ORDERS: &[&str] = &[
    // A batch session starts with *scratch*, the minibuffer's buffer and
    // *Messages*, and `message' logs to *Messages* (romacs#350).
    r#"(list (mapcar #'buffer-name (buffer-list))
          (with-current-buffer "*Messages*" (list major-mode (file-equal-p default-directory (with-current-buffer "*scratch*" default-directory))))
          (progn (message "bo-%d" 350) (with-current-buffer "*Messages*" (and (string-match-p "^bo-350\n\\'" (buffer-string)) t))))"#,
    // After each step: create, switch to, bury, kill, record a window's
    // selection, rename, and a buffer made and killed in a temporary one.
    r#"(let* ((log nil) (step (lambda () (push (funcall names) log)))
               (a (get-buffer-create "bo-a")) (b (get-buffer-create "bo-b")) (c (get-buffer-create "bo-c")))
          (funcall step)
          (switch-to-buffer b) (funcall step)
          (bury-buffer a) (funcall step)
          (kill-buffer c) (funcall step)
          (get-buffer-create "bo-d") (funcall step)
          (set-window-buffer nil a) (select-window (selected-window)) (funcall step)
          (with-current-buffer b (rename-buffer "bo-b2")) (funcall step)
          (with-temp-buffer (let ((x (get-buffer-create "bo-inner"))) (funcall step) (kill-buffer x)) (funcall step))
          (nreverse log))"#,
    // `generate-new-buffer' (subr.el) finds a free name and passes on INHIBIT.
    r#"(let* ((events nil) (kill-buffer-query-functions nil) (buffer-list-update-hook (list (lambda () (push 'list events))))
               (first (generate-new-buffer "bo-new")) (second (generate-new-buffer "bo-new" t)) (made (list (buffer-name first) (buffer-name second) (funcall names) events)))
          (kill-buffer second)
          (list made (funcall names) events (progn (kill-buffer first) events)))"#,
];

/// `romacs--lead-buffer-list`: BUFFERS first, each once, a dead one passed
/// over. Burying a dead buffer leaves the order and keeps it dead.
const LEAD: &str = r#"(let* ((a (get-buffer-create "bo-a")) (b (get-buffer-create "bo-b")) (c (get-buffer-create "bo-c")) (d (get-buffer-create "bo-d"))
         (dead (get-buffer-create "bo-dead")))
    (kill-buffer dead)
    (romacs--lead-buffer-list (list c dead b c))
    (bury-buffer-internal dead)
    (list (funcall names) (memq dead (buffer-list)) (buffer-live-p dead)))"#;

/// In the GNU target the session is a world's, whose order was captured.
#[test]
fn buffer_list_order_matches_pinned_gnu() {
    let row = |row: &str| format!("(let ((names {NAMES})) (prog1 (prin1-to-string {row}) (mapc #'kill-buffer (funcall names))))");
    let expected = gnu_batch::outputs(&ORDERS.iter().map(|order| format!("(princ {})", row(order))).collect::<Vec<_>>());
    in_thread(move || {
        let mut vm = gnu_lisp(&[]);
        let mut answer = |order: &str| eval_printed(&mut vm, &row(order)).unwrap_or_else(|error| format!("error: {error}"));
        for (order, gnu) in ORDERS.iter().zip(expected) { assert_eq!(answer(order), gnu, "{order}"); }
        assert_eq!(answer(LEAD), r#"(("bo-c" "bo-b" "bo-a" "bo-d") nil nil)"#);
    });
}

/// The order through collections that move every object (forced: every
/// collection compacts, one every 50 allocations), with buffers made, buried,
/// recorded and killed in between. The collector's verifier runs at each,
/// checking that every linked buffer is live and knows its node.
#[test]
fn buffer_order_survives_moving_collections() {
    let mut vm = romacs_vm::Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.set_gc_moving(true);
    vm.set_gc_stress(50);
    vm.set_gc_verify(true);
    let source = format!(r#"(let* ((names {NAMES}) (log nil)
             (churn (lambda () (dotimes (_ 300) (make-string 10 ?x)) (garbage-collect))))
      (dotimes (i 6) (get-buffer-create (format "bo-%d" i)))
      (funcall churn) (push (funcall names) log)
      (bury-buffer-internal (get-buffer "bo-1")) (kill-buffer "bo-3")
      (funcall churn) (push (funcall names) log)
      (get-buffer-create "bo-6") (romacs--lead-buffer-list (list (get-buffer "bo-4")))
      (funcall churn) (push (funcall names) log)
      (nreverse log))"#);
    assert_eq!(printed(vm, &source),
        r#"(("bo-0" "bo-1" "bo-2" "bo-3" "bo-4" "bo-5") ("bo-0" "bo-2" "bo-4" "bo-5" "bo-1") ("bo-4" "bo-0" "bo-2" "bo-5" "bo-1" "bo-6"))"#);
}

/// The builder carries the index it freed. In the GNU target the restored
/// VM must reuse that exact index on its first birth, before any new release.
#[test]
fn buffer_order_survives_a_world_image() {
    fn prepare(vm: &mut romacs_vm::Vm) -> Result<u32, String> {
        let buffer = vm.eval_source(r#"(progn
            (dolist (n '("bo-w1" "bo-w2" "bo-w3" "bo-w4")) (get-buffer-create n))
            (with-current-buffer "bo-w1" (setq buffer-file-name "/bo-w1"))
            (bury-buffer-internal (get-buffer "bo-w1"))
            (get-buffer "bo-w3"))"#)?;
        let freed = buffer.buffer_order_node().expect("live buffer has an order node");
        vm.eval_source(r#"(kill-buffer "bo-w3")"#)?;
        Ok(freed)
    }

    // macOS has no world images: there it boots from source, as the standalone target does.
    let world = cfg!(target_os = "linux") && env!("CARGO_CRATE_NAME") == "gnu";
    let actual = in_thread(move || {
        let (mut vm, freed) = if world {
            let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
            let store = Path::new(env!("CARGO_TARGET_TMPDIR")).join("buffer-order-worlds");
            World::for_test(store, &[format!("buffer order in {}", root.display())], romacs_vm::host::own_arguments, || {
                romacs_vm::host::end_at_dump_point();
                let mut vm = gnu_lisp::booted(&root, true);
                let freed = prepare(&mut vm)?;
                Ok((vm, freed))
            }).expect("GNU target must restore the test world; run it with nextest")
        } else {
            // The standalone test target boots from source.
            let mut vm = gnu_lisp(&[]);
            let freed = prepare(&mut vm).unwrap();
            (vm, freed)
        };
        vm.set_gc_verify(true);
        vm.collect_garbage();
        let names = format!("(funcall {NAMES})");
        assert_eq!(vm.eval_source(&names).unwrap().display().unwrap(), r#"("bo-w2" "bo-w4" "bo-w1")"#);
        // The first birth: in a restored world, the *Messages* its batch
        // startup makes (romacs#350); a source boot made that before PREPARE.
        let first = if world { r#"(get-buffer "*Messages*")"# } else { r#"(get-buffer-create "bo-w5")"# };
        let born = vm.eval_source(first).unwrap();
        assert_eq!(born.buffer_order_node(), Some(freed), "birth uses the slot the builder released");
        // A write before the first lookup must preserve pre-image visits.
        let visits = r#"(progn
            (with-current-buffer (get-buffer-create "bo-w5") (setq buffer-file-name "/bo-w5"))
            (list (buffer-name (get-file-buffer "/bo-w1")) (buffer-name (get-file-buffer "/bo-w5"))))"#;
        assert_eq!(vm.eval_source(visits).unwrap().display().unwrap(), r#"("bo-w1" "bo-w5")"#);
        // The VM's own symbols, a name slot among them, stay in no obarray
        // through the image, and no Lisp name reaches them (romacs#359).
        let hidden = r##"(let ((n 0))
          (mapatoms (lambda (s) (if (string-prefix-p "#:" (symbol-name s)) (setq n (1+ n)))))
          (list n (intern-soft "#:vm2-buffer:bo-w2") (progn (set (intern "#:vm2-buffer:bo-w2") nil) (buffer-name (get-buffer "bo-w2")))))"##;
        assert_eq!(vm.eval_source(hidden).unwrap().display().unwrap(), r#"(0 nil "bo-w2")"#);
        printed(vm, &format!(r#"(progn (bury-buffer-internal (get-buffer "bo-w2")) (kill-buffer "bo-w4")
                                       (garbage-collect) {names})"#))
    });
    assert_eq!(actual, r#"("bo-w1" "bo-w5" "bo-w2")"#);
}
