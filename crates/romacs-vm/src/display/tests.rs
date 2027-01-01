use super::*;
use std::sync::{Arc, atomic::{AtomicBool, AtomicUsize, Ordering}};

#[test]
fn conditional_display_reports_only_at_publication_and_only_once() {
    let mut vm = Vm::new();
    vm.eval_source(r#"
        (insert (propertize "AAAA" 'display '(when t . "constant: shown")) "\n"
                (propertize "BBBB" 'display '(when (identity t) . "call: shown")) "\n")
        (goto-char 1)
    "#).unwrap();
    // The iterator looks at BBBB to finish the first row.
    let window = vm.selected_window_value().unwrap();
    let first = vm.snapshot_window(window, 640, 1).unwrap();
    assert_eq!(first.text.utf8, "constant: shown\n");
    assert!(vm.take_display_diagnostics().is_empty());
    assert_eq!(vm.eval_source("(vertical-motion 1)").unwrap().display().unwrap(), "1");
    assert_eq!(vm.eval_source("(point)").unwrap().display().unwrap(), "6");
    vm.eval_source("(window-text-pixel-size)").unwrap();
    let constant = vm.eval_source_raw("(get-text-property 1 'display)").unwrap();
    assert!(crate::prim::Leaf::new(&mut vm).display_replaces(constant));
    let call = vm.eval_source_raw("(get-text-property 6 'display)").unwrap();
    assert!(!crate::prim::Leaf::new(&mut vm).display_replaces(call));
    let window = vm.selected_window_value().unwrap();
    let query = vm.window_text_for_query(window, 0..10, None, None).unwrap();
    assert_eq!(query.text.utf8, "constant: shown\nBBBB\n");
    assert!(vm.take_display_diagnostics().is_empty());

    let frame = vm.frame_snapshot(640, 480).unwrap();
    assert_eq!(frame.windows[0].snapshot.text.utf8, query.text.utf8);
    let messages = vm.take_display_diagnostics();
    assert_eq!(messages.len(), 1);
    assert!(messages[0].contains("when") && !messages[0].contains("identity") && !messages[0].contains("call: shown"));
    vm.frame_snapshot(640, 480).unwrap();
    vm.eval_source("(force-window-update)").unwrap();
    vm.frame_snapshot(640, 480).unwrap();
    assert!(vm.take_display_diagnostics().is_empty());
}

#[test]
fn conditional_display_keeps_string_indicators_and_reports_skipped_overlay_images() {
    let mut vm = Vm::new();
    vm.eval_source(r#"
        (insert (propertize "a" 'display '(when nil . "hidden"))
                (propertize "b" 'display '(disable-eval (when (identity t) . "hidden")))
                (propertize "c" 'display '(when t . "C"))
                (propertize "d" 'display '(when (predicate))))
        (overlay-put (make-overlay 1 2) 'before-string
                     (propertize "!" 'display '(when (identity t) (margin left-margin) "mark")))
    "#).unwrap();
    let shown = vm.display_snapshot(640, 480).unwrap();
    assert_eq!(shown.text.utf8, "abCd");
    assert_eq!(shown.chrome.indicators.rows.len(), 1);
    assert!(vm.take_display_diagnostics().is_empty());

    vm.eval_source(r#"
        (overlay-put (make-overlay 1 2) 'display
                     '(when (private-call "secret") image :data "private-image"))
    "#).unwrap();
    assert_eq!(vm.display_snapshot(640, 480).unwrap().text.utf8, "abCd");
    let messages = vm.take_display_diagnostics();
    assert_eq!(messages.len(), 1);
    assert!(!messages[0].contains("private") && !messages[0].contains("secret"));
}

#[test]
fn idle_frame_snapshots_read_no_busy_badge_options_or_faces() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.leave_busy();
    let resolutions = || BUSY_COLOR_RESOLUTIONS.with(std::cell::Cell::get);
    let before = resolutions();
    let first = vm.frame_snapshot(640, 480).unwrap();
    assert_eq!(resolutions(), before + 1, "initial face revision");
    for _ in 0..3 {
        let next = vm.frame_snapshot(640, 480).unwrap();
        assert_eq!(next.chrome.busy_caption, first.chrome.busy_caption);
        assert_eq!(next.chrome.busy_plate, first.chrome.busy_plate);
    }
    assert_eq!(resolutions(), before + 1, "idle snapshots read cached colours");
    for option in ["romacs-motion-reduced", "romacs-animation"] {
        assert!(!vm.names.contains_key(option), "the snapshot must not look up {option}");
    }
    vm.eval_source_raw(r##"(defface font-lock-comment-face '((t (:foreground "#123456"))) "Comment.")"##).unwrap();
    assert_eq!(vm.frame_snapshot(640, 480).unwrap().chrome.busy_caption, Some([0x12, 0x34, 0x56]));
    assert_eq!(resolutions(), before + 2, "face changes refresh the cache once");
}

#[test]
fn busy_badge_plate_uses_the_visible_minibuffer_host() {
    let mut vm = Vm::new();
    vm.ensure_windows().unwrap();
    let background = vm.intern("background-color");
    let ink = vm.eval_source_raw(r##""#293842""##).unwrap();
    let top = vm.selected_top_frame();
    let geometry = crate::frame::ChildGeometry { left: 10, top: 10, width: 280, height: 80, border: 0, input_room: [0; 2] };
    let child = vm.allocate_child_frame(top, vm.buffer_cell(), geometry, vec![(background, ink)]).unwrap();
    let child_id = vm.frame(child).unwrap().id;
    vm.frame_mut(child).unwrap().visible = true;
    let fallback = vm.frame_snapshot(640, 480).unwrap().chrome.busy_plate;
    let child = vm.frame_of_id(child_id).unwrap();
    vm.host_minibuffer(vm.selected_top_frame(), Some(child)).unwrap();
    assert_eq!(vm.frame_snapshot(640, 480).unwrap().chrome.busy_plate, Some(([0x29, 0x38, 0x42], 0.0)));
    let child = vm.frame_of_id(child_id).unwrap();
    vm.frame_mut(child).unwrap().visible = false;
    assert_eq!(vm.frame_snapshot(640, 480).unwrap().chrome.busy_plate, fallback);
}

#[test]
fn snapshot_survives_source_string_and_property_compaction() {
    let mut vm = Vm::new();
    vm.set_gc_moving(true);
    vm.set_collection_floor(1_000_000);
    vm.eval_source_raw("(progn (vector 9) (cons 8 nil))").unwrap();
    vm.eval_source_raw(
        r##"(progn
      (defface g1-face '((t (:foreground "#ff0000"))) "G1")
      (setq source (copy-sequence "Ωμέγα Hello\n"))
      (setq property (list 'g1-face))
      (put-text-property 6 11 'face property source)
      (set-buffer (get-buffer-create "g1"))
      (insert source)
      (set-window-buffer nil (current-buffer)))"##,
    )
    .unwrap();
    let source = vm.eval_source_raw("source").unwrap();
    let property = vm.eval_source_raw("property").unwrap();
    let mut roots = [source, property];
    let snapshot = vm.display_snapshot(640, 480).unwrap();
    vm.collect(&mut roots);
    assert_ne!(roots[0], source, "source string must really move");
    assert_ne!(roots[1], property, "source property cons must really move");
    assert_eq!(vm.source_string(roots[0]).unwrap(), "Ωμέγα Hello\n");
    let after = vm
        .display_snapshot(640, 480)
        .expect("target extraction after compaction");
    assert_eq!(snapshot, after);
    let red = snapshot
        .text
        .face_runs
        .iter()
        .find(|r| snapshot.faces[r.face.0 as usize].foreground == [255, 0, 0])
        .expect("owned red run after GC");
    assert_eq!(&snapshot.text.utf8[red.bytes.clone()], "Hello");
}
/// D3 / VM2-FACEFN1: the lface keeps a function :height as GNU does; the
/// theme, which holds data only, gets the function's value over the default
/// face's height. Validation calls the function with 10 (`merge_face_heights`)
/// and refuses one that yields no positive integer, signalling or not.
#[test]
fn a_function_height_stays_in_the_lface_and_realizes_over_the_default_height() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let eval = |vm: &mut Vm, s: &str| vm.eval_source(s).map_or_else(|e| format!("VM-ERROR {e}"), |v| v.display().unwrap());
    eval(&mut vm, "(internal-set-lisp-face-attribute 'default :height 200 (selected-frame))");
    eval(&mut vm, "(internal-make-lisp-face 'fh-face)");
    eval(&mut vm, "(defun fh-half (h) (if (integerp h) (/ h 2) h))");
    assert_eq!(eval(&mut vm, "(progn (internal-set-lisp-face-attribute 'fh-face :height 'fh-half (selected-frame)) (internal-get-lisp-face-attribute 'fh-face :height (selected-frame)))"), "fh-half");
    assert_eq!(vm.snapshot_face("fh-face").unwrap().pixel_size.to_bits(), (100.0_f32 * 96.0 / 720.0).to_bits());
    for bad in ["(lambda (_) nil)", "(lambda (_) (error \"x\"))"] {
        assert_eq!(eval(&mut vm, &format!("(condition-case e (internal-set-lisp-face-attribute 'fh-face :height {bad} (selected-frame)) (error (car (cdr e))))")),
                   "\"Face height does not produce a positive integer\"", "{bad}");
    }
    assert_eq!(eval(&mut vm, "(internal-get-lisp-face-attribute 'fh-face :height (selected-frame))"), "fh-half");
}

#[test]
fn a_band_shows_control_characters_as_gnu_display_does() {
    // TAB, ^A and U+0085 in a header line: caret forms and an octal
    // escape, the face runs moved with the text they cover.
    let (text, runs, _, _) = super::shown_band("a\tb\u{1}c\u{85}d", vec![(0..1, 'x'), (1..4, 'y'), (4..8, 'z')], &[]);
    assert_eq!(text, "a^Ib^Ac\\205d");
    assert_eq!(runs, vec![(0..1, 'x'), (1..6, 'y'), (6..12, 'z')]);
    let (plain, same, _, _) = super::shown_band("plain", vec![(0..5, 'x')], &[]);
    assert_eq!((plain.as_str(), same), ("plain", vec![(0..5, 'x')]));
    // A `(space ...)' run shows as one placeholder at its stretch, the
    // runs after it moved back.
    let align = romacs_layout_input::StretchWidth::AlignTo(40, romacs_layout_input::AlignEdge::Left);
    let (spaced, runs, stretches, _) = super::shown_band("ab   cd", vec![(0..2, 'x'), (2..5, 'y'), (5..7, 'z')], &[(2..5, align)]);
    assert_eq!(spaced, "ab cd");
    assert_eq!(runs, vec![(0..2, 'x'), (2..3, 'y'), (3..5, 'z')]);
    assert_eq!(stretches, vec![romacs_layout_input::Stretch { byte: 2, width: align, tree: None, rule: None }]);
}

/// A lone surrogate and a code above U+10FFFF are not printable, so a
/// window row shows each as GNU's octal escape in `escape-glyph`
/// (`get_next_display_element`), not the Unicode character its placeholder
/// borrows; those characters themselves show as themselves.
#[test]
fn a_row_shows_codes_unicode_lacks_as_octal_escapes_and_their_twins_as_themselves() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.eval_source(
        r##"(progn
      (internal-make-lisp-face 'escape-glyph)
      (internal-set-lisp-face-attribute 'escape-glyph :foreground "#123456" (selected-frame))
      (set-buffer (get-buffer-create "placeholders"))
      (insert (string ?a #xd800 #x11f600 #x1f600 #xe800 #xe9 ?b) "\n")
      (set-window-buffer nil (current-buffer)))"##,
    )
    .unwrap();
    let snapshot = vm.display_snapshot(640, 480).unwrap();
    let text = &snapshot.text;
    let row = "a\\154000\\4373000\u{1f600}\u{e800}\u{e9}b";
    let start = text.utf8.find(row).unwrap_or_else(|| panic!("{:?}", text.utf8));
    let escaped = |at: usize| text.face_runs.iter().find(|run| run.bytes.contains(&(start + at)))
        .is_some_and(|run| snapshot.faces[run.face.0 as usize].foreground == [0x12, 0x34, 0x56]);
    let octal = 1..1 + "\\154000\\4373000".len();
    assert!(octal.clone().all(escaped), "{:?}", text.face_runs);
    assert!(!escaped(0) && !(octal.end..row.len()).any(escaped), "{:?}", text.face_runs);
}

#[test]
fn set_window_vscroll_initializes_selected_window_before_validating_amount() {
    let mut vm = Vm::new();
    assert_eq!(vm.selected_window_peek(), Value::UNBOUND);
    let err = vm.eval_source(r#"(set-window-vscroll nil "not-a-number")"#).unwrap_err();
    assert!(err.contains("numberp"), "unexpected error: {err}");
    assert_ne!(
        vm.selected_window_peek(),
        Value::UNBOUND,
        "set-window-vscroll must initialize the selected window before validating VSCROLL"
    );
}

#[test]
fn busy_badge_can_target_a_command_before_its_first_park() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let signal = std::sync::Arc::new(crate::QuitSignal::new());
    vm.share_quit_signal(signal.clone());
    vm.ensure_windows().unwrap();
    let frame = vm.frame_snapshot(640, 480).unwrap();
    let owner = vm.window(vm.selected_window_peek()).unwrap().buffer;
    let id = vm.busy_buffer_id(owner).expect("visible owner has a display id before input");
    assert!(frame.windows.iter().any(|placed| placed.buffer_id == Some(id)));
}

struct Counting { calls: Arc<AtomicUsize>, fail_next: Arc<AtomicBool> }

impl crate::LayoutHost for Counting {
    fn measure(&mut self, input: &romacs_layout_input::MeasureInput, _: &dyn romacs_layout_input::Columns) -> std::result::Result<romacs_layout_input::Measured, String> {
        self.calls.fetch_add(1, Ordering::Relaxed);
        if self.fail_next.swap(false, Ordering::Relaxed) { return Err("stopped".into()); }
        let width = romacs_display_protocol::px::extent(input.faces[0].pixel_size).max(1);
        Ok(romacs_layout_input::Measured {
            glyphs: vec![(width, 20)],
            face_heights: vec![20],
            ascents: vec![16],
            face_ascents: vec![16],
            fallback: vec![false],
        })
    }
    fn lay_out(&mut self, _: &romacs_layout_input::FrameSnapshot, _: &dyn romacs_layout_input::Columns) -> std::result::Result<Vec<crate::WindowEnd>, String> { Ok(vec![]) }
    fn query(&mut self, _: &dyn romacs_layout_input::TextView, _: &romacs_layout_input::WindowCtx<'_>, _: &dyn romacs_layout_input::Columns, _: romacs_layout_input::Query) -> std::result::Result<romacs_layout_input::Reply, String> { unreachable!() }
}

#[test]
fn scaled_band_column_is_cached_per_face_revision() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let calls = Arc::new(AtomicUsize::new(0));
    let fail_next = Arc::new(AtomicBool::new(false));
    vm.set_layout_host(Some(Box::new(Counting { calls: calls.clone(), fail_next: fail_next.clone() })));
    vm.eval_source("(internal-set-lisp-face-attribute 'header-line :height 200 (selected-frame))").unwrap();
    let window = vm.selected_window_peek();
    let buffer = vm.window(window).unwrap().buffer;
    let table = vm.display_faces_for(window, buffer).unwrap();
    // Populate default_cell first, then fail the first scaled band measurement.
    let default_width = vm.default_cell(&table)[1];
    fail_next.store(true, Ordering::Relaxed);
    assert_eq!(vm.band_column(&table, "header-line").unwrap(), vm.window_state.column.max(1));
    let after_fail = calls.load(Ordering::Relaxed);
    // Next call must re-measure (not stick on fallback) and then stay cached.
    let first = vm.band_column(&table, "header-line").unwrap();
    assert!(first > default_width);
    assert_eq!(calls.load(Ordering::Relaxed), after_fail + 1);
    for _ in 0..3 { assert_eq!(vm.band_column(&table, "header-line").unwrap(), first); }
    assert_eq!(calls.load(Ordering::Relaxed), after_fail + 1, "cached scaled band column must not re-measure");
    // A font order change invalidates measurements but retains the palette.
    vm.eval_source("(internal-set-font-selection-order '(:weight :width :height :slant))").unwrap();
    assert_eq!(vm.display_faces_for(window, buffer).unwrap().id(), table.id());
    vm.default_cell(&table);
    let after_default = calls.load(Ordering::Relaxed);
    assert_eq!(vm.band_column(&table, "header-line").unwrap(), first);
    assert_eq!(calls.load(Ordering::Relaxed), after_default + 1, "the retained table needs a fresh band width");
    vm.eval_source("(internal-set-lisp-face-attribute 'header-line :height 300 (selected-frame))").unwrap();
    let table = vm.display_faces_for(window, buffer).unwrap();
    let grown = vm.band_column(&table, "header-line").unwrap();
    assert!(grown > first);
    let after_grown = calls.load(Ordering::Relaxed);
    assert_eq!(vm.band_column(&table, "header-line").unwrap(), grown);
    assert_eq!(calls.load(Ordering::Relaxed), after_grown, "updated scaled band column stays cached");
}
