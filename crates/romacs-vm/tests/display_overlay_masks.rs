//! Regression tests for masked overlay traversal across `display_elements`,
//! `shown_text::shows_elements`, `measure::face_overlays`, and `layout_view::ViewFaces`.
use romacs_vm::Vm;

#[path = "support/cells.rs"]
mod cells;

fn make_vm() -> Vm {
    let mut vm = Vm::new();
    vm.set_frame_geometry(800, 600, 20, 10).unwrap();
    cells::attach(&mut vm);
    vm
}

#[test]
fn thousands_of_face_overlays_keep_display_elements_and_shown_text_exact() {
    let setup = |with_face_overlays: bool| {
        let mut vm = make_vm();
        vm.eval_source(
            r#"(progn
                (let ((i 0))
                  (while (< i 30)
                    (insert "alpha-beta-gamma-delta-epsilon\n")
                    (setq i (1+ i))))
                (goto-char 1)
                (put-text-property 7 12 'invisible t)
                (put-text-property 12 17 'display "REPL")
                (overlay-put (make-overlay 1 6) 'before-string "[[")
                (overlay-put (make-overlay 1 6) 'after-string "]]"))"#,
        )
        .unwrap();
        if with_face_overlays {
            vm.eval_source(
                r##"(let ((i 0))
                      (while (< i 2000)
                        (let* ((s (1+ (% (* i 13) 800)))
                               (e (min (point-max) (+ s 40))))
                          (overlay-put (make-overlay s e) 'face '(:foreground "#ff0000")))
                        (setq i (1+ i))))"##,
            )
            .unwrap();
        }
        let px = vm.eval_source("(window-text-pixel-size)").unwrap().display().unwrap();
        let snap = vm.display_snapshot(800, 600).unwrap();
        (px, snap.text.utf8.clone())
    };

    let (px_clean, utf8_clean) = setup(false);
    let (px_heavy, utf8_heavy) = setup(true);
    assert_eq!(utf8_heavy, utf8_clean);
    assert_eq!(px_heavy, px_clean);
    assert!(
        utf8_heavy.starts_with("[[alpha]]-REPL-delta-epsilon\n"),
        "unexpected shown text: {:?}",
        &utf8_heavy[..utf8_heavy.len().min(60)]
    );

    // Pure face-only overlays without any element properties keep the plain path and faces.
    let mut plain = make_vm();
    plain
        .eval_source(
            r##"(progn
                 (let ((i 0)) (while (< i 40) (insert "plain-line-content\n") (setq i (1+ i))))
                 (goto-char 1)
                 (let ((i 0))
                   (while (< i 2000)
                     (overlay-put (make-overlay (1+ (% (* i 7) 700)) (min (point-max) (+ 20 (% (* i 7) 700)))) 'face '(:foreground "#0000ff"))
                     (setq i (1+ i)))))"##,
        )
        .unwrap();
    let snap = plain.display_snapshot(800, 600).unwrap();
    assert!(snap.text.utf8.starts_with("plain-line-content\n"));
    assert!(snap.text.face_runs.iter().any(|r| r.face.0 != 0));
}

#[test]
fn thousands_of_non_face_overlays_keep_measure_and_layout_view_faces_exact() {
    // 1. Element-walk path (`measure::face_overlays`): 1 before-string forces element walk.
    let run_measure = |with_noise: bool| {
        let mut vm = make_vm();
        vm.eval_source(
            r##"(progn
                 (let ((i 0))
                   (while (< i 40)
                     (insert "0123456789abcdefghijklmnopqrstuvwxyz\n")
                     (setq i (1+ i))))
                 (goto-char 1)
                 (overlay-put (make-overlay 1 5) 'before-string ">")
                 (overlay-put (make-overlay 10 25) 'face '(:foreground "#ff0000"))
                 (overlay-put (make-overlay 15 30) 'face '(:foreground "#0000ff")))"##,
        )
        .unwrap();
        if with_noise {
            vm.eval_source(
                r#"(let ((i 0))
                     (while (< i 2000)
                       (let* ((s (1+ (% (* i 17) 1200)))
                              (e (min (point-max) (+ s 50))))
                         (overlay-put (make-overlay s e) 'help-echo "noise"))
                       (setq i (1+ i))))"#,
            )
            .unwrap();
        }
        let snap = vm.display_snapshot(800, 600).unwrap();
        (snap.text.utf8.clone(), snap.text.face_runs.clone())
    };
    let (utf8_noise, runs_noise) = run_measure(true);
    let (utf8_clean, runs_clean) = run_measure(false);
    assert_eq!((&utf8_noise, &runs_noise), (&utf8_clean, &runs_clean));
    assert!(runs_noise.iter().any(|r| r.face.0 != 0));

    // 2. Plain `layout_view::ViewFaces` path (both 0 face overlays and mixed face overlays).
    for has_faces in [false, true] {
        let run_plain = |with_noise: bool| {
            let mut vm = make_vm();
            vm.eval_source(
                r#"(progn
                    (setq truncate-lines nil truncate-partial-width-windows nil word-wrap nil)
                    (let ((i 0))
                      (while (< i 80)
                        (insert "0123456789abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz0123456789\n")
                        (setq i (1+ i))))
                    (goto-char 1))"#,
            )
            .unwrap();
            if has_faces {
                vm.eval_source(
                    r##"(progn
                         (overlay-put (make-overlay 10 60) 'face '(:foreground "#ff0000"))
                         (overlay-put (make-overlay 200 260) 'face '(:height 240)))"##,
                )
                .unwrap();
            }
            if with_noise {
                vm.eval_source(
                    r#"(let ((i 0))
                         (while (< i 2000)
                           (let* ((s (1+ (% (* i 29) 5500)))
                                  (e (min (point-max) (+ s 80))))
                             (overlay-put (make-overlay s e) 'help-echo "noise"))
                           (setq i (1+ i))))"#,
                )
                .unwrap();
            }
            let pos = vm
                .eval_source("(progn (goto-char 1) (vertical-motion 30) (point))")
                .unwrap()
                .display()
                .unwrap();
            vm.eval_source("(goto-char 1)").unwrap();
            let px = vm.eval_source("(window-text-pixel-size)").unwrap().display().unwrap();
            let snap = vm.display_snapshot(800, 600).unwrap();
            (pos, px, snap.text.utf8.clone(), snap.text.face_runs.clone())
        };
        let noisy = run_plain(true);
        let clean = run_plain(false);
        assert_eq!(noisy, clean, "has_faces={has_faces}");
        if has_faces {
            assert!(noisy.3.iter().any(|r| r.face.0 != 0));
        }
    }
}

#[test]
fn category_and_alias_overlays_are_never_dropped_by_masks() {
    // 1. Category-inherited face (late symbol plist mutation) & category nil face.
    let mut vm = make_vm();
    vm.eval_source(
        r##"(progn
             (insert "abcdef0123456789\n")
             (goto-char 1)
             (let ((ov1 (make-overlay 1 4))
                   (ov2 (make-overlay 5 8)))
               (overlay-put ov1 'category 'late-face-cat)
               (overlay-put ov2 'category nil))
             (put 'late-face-cat 'face '(:foreground "#ff0000"))
             (put nil 'face '(:foreground "#0000ff")))"##,
    )
    .unwrap();
    let snap = vm.display_snapshot(800, 600).unwrap();
    vm.eval_source("(put nil 'face nil)").unwrap();
    assert!(
        snap.text.face_runs.iter().any(|r| r.bytes == (0..3) && r.face.0 != 0),
        "category-inherited face missing: {:?}",
        snap.text.face_runs
    );
    assert!(
        snap.text.face_runs.iter().any(|r| r.bytes == (4..7) && r.face.0 != 0),
        "nil-category face missing: {:?}",
        snap.text.face_runs
    );

    // 2. Category-inherited invisible & display properties (late mutation).
    let mut vm = make_vm();
    vm.eval_source(
        r#"(progn
            (insert "AAABBBCCC\n")
            (goto-char 1)
            (overlay-put (make-overlay 1 4) 'category 'late-disp-cat)
            (overlay-put (make-overlay 4 7) 'category 'late-inv-cat)
            (put 'late-disp-cat 'display "XX")
            (put 'late-inv-cat 'invisible t))"#,
    )
    .unwrap();
    let snap = vm.display_snapshot(800, 600).unwrap();
    assert_eq!(snap.text.utf8, "XXCCC\n");

    // 3. char-property-alias-alist for face, invisible, and display on overlays.
    let mut vm = make_vm();
    vm.eval_source(
        r##"(progn
             (insert "111222333444\n")
             (goto-char 1)
             (setq char-property-alias-alist
                   '((face my-face-alias)
                     (invisible my-inv-alias)
                     (display my-disp-alias)))
             (overlay-put (make-overlay 1 4) 'my-face-alias '(:foreground "#00ff00"))
             (overlay-put (make-overlay 4 7) 'my-inv-alias t)
             (overlay-put (make-overlay 7 10) 'my-disp-alias "ZZ"))"##,
    )
    .unwrap();
    let snap = vm.display_snapshot(800, 600).unwrap();
    assert_eq!(snap.text.utf8, "111ZZ444\n");
    assert!(
        snap.text.face_runs.iter().any(|r| r.bytes == (0..3) && r.face.0 != 0),
        "aliased overlay face missing: {:?}",
        snap.text.face_runs
    );

    // 4. Overlay with aliased before-string triggers shows_elements (never dropped by mask).
    let mut vm = make_vm();
    vm.eval_source(
        r##"(progn
             (insert "abcdef\n")
             (goto-char 1)
             (setq char-property-alias-alist '((before-string my-before)))
             (overlay-put (make-overlay 2 4) 'my-before ">>")
             (overlay-put (make-overlay 1 6) 'face '(:foreground "#ff0000")))"##,
    )
    .unwrap();
    let snap = vm.display_snapshot(800, 600).unwrap();
    assert_eq!(snap.text.utf8, "abcdef\n");
    assert!(snap.text.face_runs.iter().any(|r| r.bytes == (0..5) && r.face.0 != 0));
}

#[test]
fn invisible_text_with_stacked_overlay_strings_dedups_and_orders_cleanly() {
    let mut vm = make_vm();
    vm.eval_source(
        r#"(progn
            (insert "ABhiddenCD")
            (goto-char 1)
            (put-text-property 3 9 'invisible t)
            (let ((o1 (make-overlay 3 9))
                  (o2 (make-overlay 3 9))
                  (o3 (make-overlay 1 3)))
              (overlay-put o1 'before-string "1")
              (overlay-put o1 'priority 10)
              (overlay-put o2 'before-string "2")
              (overlay-put o2 'priority 20)
              (overlay-put o3 'after-string "0")))"#,
    )
    .unwrap();
    let snap = vm.display_snapshot(800, 600).unwrap();
    assert_eq!(snap.text.utf8, "AB012CD");
    let px = vm.eval_source("(window-text-pixel-size)").unwrap().display().unwrap();
    assert_eq!(px, "(70 . 20)");
}

#[test]
fn small_ordinary_buffers_and_window_local_overlays_work() {
    let mut vm = make_vm();
    vm.eval_source(
        r##"(progn
             (insert "hello world\nsecond line\n")
             (goto-char 1)
             (let* ((w1 (selected-window))
                    (h (window-pixel-height w1))
                    (half (/ h 2))
                    (w2 (progn (set-window-new-pixel w1 (- h half))
                               (split-window-internal w1 half nil 0.5)))
                    (o-other (make-overlay 1 6))
                    (o-here (make-overlay 7 12)))
               (overlay-put o-other 'window w2)
               (overlay-put o-other 'face '(:foreground "#ff0000"))
               (overlay-put o-other 'before-string "NOPE")
               (overlay-put o-here 'window w1)
               (overlay-put o-here 'face '(:foreground "#0000ff"))))"##,
    )
    .unwrap();
    let snap = vm.display_snapshot(800, 600).unwrap();
    assert_eq!(snap.text.utf8, "hello world\nsecond line\n");
    assert!(
        snap.text.face_runs.iter().all(|r| r.face.0 == 0 || r.bytes.start >= 6),
        "other-window face leaked into selected window: {:?}",
        snap.text.face_runs
    );
    assert!(
        snap.text.face_runs.iter().any(|r| r.bytes == (6..11) && r.face.0 != 0),
        "selected-window face missing: {:?}",
        snap.text.face_runs
    );
}
