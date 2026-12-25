//! A window deep inside one long line. Compare a slice with the whole
//! line and a layout engine that kept earlier versions with a fresh one.
use super::*;
use super::twin::{Twin, twins};
use romacs_layout_input::WindowSnapshot;
use serde_json::{Value, json};
use std::ops::Range;

fn counted(indexed: bool) -> (Hosted, Rc<std::cell::Cell<usize>>) {
    let mut h = hosted();
    let reads = scaling::count_view(&mut h.vm, h.engine.clone(), indexed);
    (h, reads)
}

fn line_view(h: &mut Hosted, edit: &str) -> (std::sync::Arc<WindowSnapshot>, Paint) {
    h.eval(edit);
    let frame = h.vm.frame_snapshot(h.width, h.height).unwrap();
    let window = frame.windows.into_iter().next().unwrap().snapshot;
    let paint = h.paint();
    let (x, y, ..) = paint.cursor.expect("point on a visible row");
    assert_eq!(h.eval("(pos-visible-in-window-p (point) nil t)"), visible_at(x, y), "{edit}");
    (window, paint)
}

/// The test TEST beside its control: its twin, whose host walks whole lines.
/// BODY takes the hosted window and how much its host measured.
fn beside_control(test: &str, new: impl FnOnce() -> (Hosted, Rc<std::cell::Cell<usize>>), body: impl FnOnce(&mut Hosted, &std::cell::Cell<usize>, &mut Twin)) {
    twins(module_path!(), test, |twin| {
        let (mut h, reads) = if twin.is_twin() { counted(false) } else { new() };
        body(&mut h, &reads, twin);
    });
}

/// Handles belong to a frame. Compare the faces they name, rejecting non-finite sizes
/// because `Debug` string equality would treat matching `NaN`s as equal.
fn colors(snapshot: &WindowSnapshot) -> Vec<(usize, usize, String)> {
    snapshot.text.face_runs.iter().map(|run| {
        let face = &snapshot.faces[run.face.0 as usize];
        assert!(face.pixel_size.is_finite(), "non-finite face metric: {face:?}");
        (run.bytes.start, run.bytes.end, format!("{face:?}"))
    }).collect()
}

/// COLORS clipped to SPAN, the same bytes in both publications.
fn clipped(colors: Vec<(usize, usize, String)>, span: &Range<usize>) -> Vec<(usize, usize, String)> {
    colors.into_iter().map(|(start, end, face)| (span.start.max(start), span.end.min(end), face))
        .filter(|(start, end, _)| start < end).map(|(start, end, face)| (start - span.start, end - span.start, face)).collect()
}

/// Snapshot and `WindowEnd` bytes count from the published slice. Only
/// the VM's answers count from the buffer, here one byte per character.
/// The test publishes SIZES bytes. Returns how many this process published.
fn compare_line(h: &mut Hosted, twin: &mut Twin, edit: &str, sizes: Range<usize>) -> usize {
    let (view, paint) = line_view(h, edit);
    let positions = h.eval("(list (window-start) (window-end) (point) (cdr (posn-at-point (point))))");
    let len = view.text.utf8.len();
    if twin.is_twin() {
        assert_eq!(h.eval("(list (buffer-size) (window-start) (point))"),
                   format!("({len} {} {})", view.start_byte + 1, view.point_byte + 1), "{edit}");
    } else {
        assert!(sizes.contains(&len), "{edit}: published {len} bytes, not {sizes:?}");
    }
    let mine = json!({"start": view.start_byte, "point": view.point_byte, "text": view.text.utf8, "colors": colors(&view),
        "rows": paint.rows.iter().map(|row| row.start).collect::<Vec<_>>(), "positions": positions});
    let base = twin.said(&mine.to_string()).map_or(0, |full| same_line(&view, &positions, &serde_json::from_str(&full).unwrap(), edit));
    twin.agrees(&painted(&paint, base), &format!("{edit}: painted rows, cursor and glyphs"));
    len
}

/// VIEW is a slice of FULL, what the control published, with POSITIONS.
/// Returns the byte of FULL it starts at.
fn same_line(view: &WindowSnapshot, positions: &str, full: &Value, edit: &str) -> usize {
    let at = |name: &str| usize::try_from(full[name].as_u64().unwrap()).unwrap();
    let base = at("start") - view.start_byte;
    let len = view.text.utf8.len();
    assert!(full["text"].as_str().unwrap()[base..].starts_with(&view.text.utf8), "{edit}: published text");
    assert_eq!(base + view.point_byte, at("point"), "{edit}");
    let theirs = serde_json::from_value(full["colors"].clone()).unwrap();
    assert_eq!(clipped(colors(view), &(0..len)), clipped(theirs, &(base..base + len)), "{edit}: face runs");
    let row_bytes = full["rows"][1].as_u64().unwrap() - full["rows"][0].as_u64().unwrap();
    assert!(view.start_byte as u64 >= row_bytes, "{edit}: missing preceding row");
    assert_eq!(positions, full["positions"].as_str().unwrap(), "{edit}");
    base
}

/// Reject non-finite geometry before comparing by `Debug` text.
fn assert_finite_paint(paint: &Paint) {
    for row in &paint.rows {
        assert!(row.y.is_finite() && row.height.is_finite(), "non-finite row: {row:?}");
    }
    if let Some((x, y, w, h)) = paint.cursor {
        assert!(x.is_finite() && y.is_finite() && w.is_finite() && h.is_finite(), "non-finite cursor: {:?}", paint.cursor);
    }
    for g in &paint.glyphs {
        assert!(g.1.is_finite() && g.2.is_finite() && g.3.is_finite() && g.4.is_finite(), "non-finite glyph: {g:?}");
    }
}

/// PAINT's rows, their bytes counted from BASE, its cursor and its glyphs.
fn painted(paint: &Paint, base: usize) -> String {
    assert_finite_paint(paint);
    let rows: Vec<_> = paint.rows.iter().map(|row| romacs_layout_input::Row { start: row.start + base, ..*row }).collect();
    format!("{rows:?}\n{:?}\n{:?}", paint.cursor, paint.glyphs)
}

/// MOTION after EDIT answers as the control does, measuring only local rows
/// where the control's host measures the line.
fn compare_motion(h: &mut Hosted, reads: &std::cell::Cell<usize>, twin: &mut Twin, motion: &str, edit: &str) {
    reads.set(0);
    twin.agrees(&h.eval(motion), edit);
    let local = if twin.is_twin() { 36000..usize::MAX } else { 1..4096 };
    assert!(local.contains(&reads.get()), "{edit}: measured {} bytes, not {local:?}", reads.get());
}

#[test]
fn plain_long_line_publishes_a_bounded_slice_and_paints_like_the_whole_line() {
    use std::fmt::Write;
    let mut text = String::new();
    for i in 0..10_000 { write!(text, "~{i:06} ").unwrap(); }
    let setup = format!(r#"(progn (erase-buffer) (delete-all-overlays)
      (setq noninteractive nil truncate-partial-width-windows nil)
      (set (make-local-variable 'truncate-lines) nil) (set (make-local-variable 'word-wrap) nil)
      (insert "{text}\n") major-mode)"#);
    beside_control("plain_long_line_publishes_a_bounded_slice_and_paints_like_the_whole_line", || (hosted(), Rc::default()), |h, _, twin| {
        assert_eq!(h.eval(&setup), "fundamental-mode");
        for edit in [
            "(goto-char (1- (point-max)))",
            // A loaded GUI enables face aliases even in unpropertized text.
            "(set (make-local-variable 'char-property-alias-alist) '((face font-lock-face)))",
            "(goto-char 40713)",
            "(put-text-property 1 2 'help-echo t)",
            "(put-text-property 40701 40711 'read-only t)",
            "(put-text-property 70001 70002 'syntax-table '(2))",
            "(forward-char 7)",
            r#"(insert "near point")"#,
            r#"(save-excursion (goto-char 91) (insert "above the window"))"#,
            "(save-excursion (goto-char 132) (delete-char 5))",
            "(goto-char (1- (point-max)))",
        ] {
            compare_line(h, twin, edit, 0..16 * 1024);
        }
        let tab = r#"(save-excursion (goto-char 91) (insert "\t"))"#;
        let len = compare_line(h, twin, tab, 0..usize::MAX);
        assert_eq!(len.to_string(), h.eval("(buffer-size)"), "TAB before the viewport");
    });
}

const INK: &str = r##"(progn (erase-buffer) (delete-all-overlays)
  (setq noninteractive nil truncate-partial-width-windows nil)
  (set (make-local-variable 'truncate-lines) nil) (set (make-local-variable 'word-wrap) nil)
  (set (make-local-variable 'char-property-alias-alist) '((face font-lock-face)))
  (defface hosted-ink '((t :foreground "#b21c63")) "Colour without a font change.")
  (insert (make-string 36000 ?x) "\n")
  (put-text-property 17000 19000 'font-lock-face 'hosted-ink)
  (goto-char 18000))"##;

#[test]
fn color_aliases_keep_their_ink_and_measure_only_local_rows() {
    beside_control("color_aliases_keep_their_ink_and_measure_only_local_rows", || counted(true), |h, reads, twin| {
        compare_line(h, twin, INK, 0..8192);
        let frame = h.vm.frame_snapshot(h.width, h.height).unwrap();
        let window = &frame.windows[0].snapshot;
        let run = window.text.face_runs.iter().find(|run| run.bytes.contains(&window.point_byte)).unwrap();
        assert_eq!(window.faces[run.face.0 as usize].foreground, [0xb2, 0x1c, 0x63]);
        for edit in [
            "(put-text-property 11 123 'face 'hosted-ink)",
            "(put-text-property 17992 18008 'face nil)",
            "(put-text-property 29000 31000 'face '(:foreground \"blue\"))",
            "(save-excursion (goto-char 50) (insert \"earlier\"))",
            "(goto-char 31001)",
            "(goto-char 18000)",
            // More inert runs than a row can hold, one constant face.
            "(progn (set-text-properties 1 (point-max) '(face hosted-ink))
               (dotimes (i 100) (put-text-property (+ 1 (* 30 i)) (+ 2 (* 30 i)) 'read-only t)))",
        ] {
            compare_line(h, twin, edit, 0..8192);
            compare_motion(h, reads, twin, "(save-excursion (goto-char 12001) (list (vertical-motion -2) (point)))", edit);
        }
    });
}

/// Use the one-word dictionary from the VM's spell frame tests. A
/// synchronous check lands real marks before the host measures them.
fn check_spelling(h: &mut Hosted) {
    let dir = tempfile::tempdir().unwrap();
    let aff = dir.path().join("t.aff");
    let dic = dir.path().join("t.dic");
    std::fs::write(&aff, "SET UTF-8\n").unwrap();
    std::fs::write(&dic, "1\nhello\n").unwrap();
    let setup = format!(r#"(progn (erase-buffer) (delete-all-overlays)
      (setq noninteractive nil truncate-partial-width-windows nil)
      (set (make-local-variable 'truncate-lines) nil) (set (make-local-variable 'word-wrap) nil)
      (set (make-local-variable 'face-remapping-alist) '((flyspell-incorrect (:underline t))))
      (insert (make-string 12000 ?0) " hello helo typo zzzz "
              (make-string 16000 ?0) " hello wrod " (make-string 8000 ?0) "\n")
      (romacs-spell-set-languages (list (list "t" {:?} {:?} nil)))
      (romacs-spell-check-region (point-min) (point-max)))"#,
      aff.display().to_string(), dic.display().to_string());
    assert_eq!(h.eval(&setup), "((12008 . 12012) (12013 . 12017) (12018 . 12022) (28030 . 28034))");
}

/// Read underlines from the glyph faces the renderer receives.
fn underlined(h: &mut Hosted) -> String {
    let snapshot = h.vm.frame_snapshot(h.width, h.height).unwrap();
    let id = snapshot.windows[0].snapshot.id;
    let cursor = Some((id, romacs_display_protocol::Color::from_pixel(0xff_ff_ff)));
    let (frame, _) = h.engine.borrow_mut().layout_frame(&Rc::new(snapshot), 1, cursor).unwrap();
    frame.glyphs().filter_map(|glyph| match glyph {
        FrameGlyph::Char { window_id, char, face_id, row_role: GlyphRowRole::Text, byte: Some(_), .. }
            if window_id.get() == id.cast_signed()
                && frame.resolved_face(face_id).underline != romacs_display_protocol::UnderlineStyle::None => Some(char),
        _ => None,
    }).collect()
}

fn check_tall_spelling(h: &mut Hosted, twin: &mut Twin, marked: &str) {
    let tall = "(setq face-remapping-alist '((flyspell-incorrect (:underline t :height 280))))";
    compare_line(h, twin, tall, 0..usize::MAX);
    assert_eq!(underlined(h), marked);
    assert_eq!(h.eval("(> (cdr (nth 9 (posn-at-point (point)))) (frame-char-height))"), "t");
}

#[test]
fn spelling_marks_follow_long_jumps_and_middle_edits_in_a_bounded_slice() {
    beside_control("spelling_marks_follow_long_jumps_and_middle_edits_in_a_bounded_slice", || counted(true), |h, reads, twin| {
        check_spelling(h);
        for (edit, marked) in [
            ("(goto-char 12010)", "helotypozzzz"),
            ("(goto-char 28031)", "wrod"),
            (r#"(save-excursion (goto-char 16000) (insert " hello "))"#, "wrod"),
            ("(goto-char 12010)", "helotypozzzz"),
            (r#"(insert "l")"#, "typozzzz"),
        ] {
            compare_line(h, twin, edit, 0..8192);
            assert_eq!(underlined(h), marked, "{edit}");
            // Start above the window so the control walks from the line's beginning.
            compare_motion(h, reads, twin, "(save-excursion (goto-char 6010) (list (vertical-motion -2) (point)))", edit);
        }
        // Spelling alone can change geometry even without a single text property.
        compare_line(h, twin, "(goto-char 12016)", 0..usize::MAX);
        check_tall_spelling(h, twin, "typozzzz");
    });
}

#[test]
fn spelling_filters_respect_face_aliases_and_remapped_height() {
    beside_control("spelling_filters_respect_face_aliases_and_remapped_height", || counted(true), |h, _, twin| {
        check_spelling(h);
        let filter = "(progn
          (set (make-local-variable 'char-property-alias-alist) '((face font-lock-face)))
          (set (make-local-variable 'romacs-spell-include-faces) '(font-lock-comment-face))
          (set (make-local-variable 'romacs-spell-exclude-faces) '(font-lock-keyword-face))
          (put-text-property 12008 12012 'font-lock-face 'font-lock-comment-face)
          (put-text-property 12013 12017 'font-lock-face '(font-lock-keyword-face font-lock-comment-face))
          (goto-char 12010))";
        compare_line(h, twin, filter, 0..8192);
        assert_eq!(underlined(h), "helo");
        check_tall_spelling(h, twin, "helo");
    });
}

#[test]
fn distant_face_changes_skip_unrelated_seams_but_keep_their_ink() {
    beside_control("distant_face_changes_skip_unrelated_seams_but_keep_their_ink", || counted(true), |h, _, twin| {
        compare_line(h, twin, INK, 0..8192);
        for edit in [
            "(dotimes (i 1024) (let ((p (1+ (* 32 i)))) (put-text-property p (+ p 32) 'tag i)))",
            "(put-text-property 7 11 'face 'hosted-ink)",
            "(put-text-property 17992 18008 'face nil)",
            "(remove-text-properties 17992 18008 '(face nil))",
            "(save-excursion (goto-char 4) (insert \"x\"))",
            "(save-excursion (goto-char 4) (delete-char 1))",
        ] {
            compare_line(h, twin, edit, 0..8192);
        }
        // A changed input inside the same span still reaches the layout guard.
        let tall = "(put-text-property 27777 27778 'font-lock-face 'hosted-big)";
        compare_line(h, twin, tall, 36001..36002);
        let restore = "(remove-text-properties 27777 27778 '(font-lock-face nil))";
        compare_line(h, twin, restore, 0..8192);
    });
}

#[test]
fn metrics_overlays_and_selection_keep_the_whole_line() {
    beside_control("metrics_overlays_and_selection_keep_the_whole_line", || (hosted(), Rc::default()), |h, _, twin| {
        compare_line(h, twin, INK, 0..8192);
        for edit in [
            "(put-text-property 10 11 'font-lock-face 'hosted-big)",
            "(progn (set-text-properties 10 11 nil) (put-text-property 36001 36002 'face 'hosted-big))",
            "(progn (set-text-properties 36001 36002 nil) (overlay-put (make-overlay 17995 18010) 'face 'hosted-big))",
            "(progn (delete-all-overlays) (set-mark 17980) (setq transient-mark-mode t mark-active t))",
            // The last font change lies past the direct lookup budget.
            "(progn (setq mark-active nil) (set-text-properties 1 (point-max) nil)
               (dotimes (i 100) (put-text-property (+ 1 (* 30 i)) (+ 2 (* 30 i)) 'face 'hosted-ink))
               (put-text-property 35000 35001 'face 'hosted-big))",
        ] {
            compare_line(h, twin, edit, 36001..36002);
        }
    });
}

/// GNU's glyphless substitutions and cursor positions are independent
/// of the character outside the viewport that selected the iterator.
fn glyph_width(tail: &str, setup: &str, ch: char, columns: i64) {
    let mut h = hosted();
    h.eval(&format!(r#"(progn (erase-buffer) (delete-all-overlays)
      (setq noninteractive nil truncate-partial-width-windows nil)
      (set (make-local-variable 'truncate-lines) nil) (set (make-local-variable 'word-wrap) nil)
      (put 'glyphless-char-display 'char-table-extra-slots 1)
      (set (make-local-variable 'glyphless-char-display) (make-char-table 'glyphless-char-display))
      {setup}
      (insert "Xa" {tail})
      (goto-char 2) (set-window-start nil 1))"#));
    let paint = h.paint();
    let first = paint.glyphs.iter().filter(|g| g.5 == GlyphRowRole::Text && g.2 == 0.0)
        .min_by(|a, b| a.1.total_cmp(&b.1)).expect("first row of text");
    assert_eq!(first.0, ch, "glyph {setup} {tail}");
    let (x, y, ..) = paint.cursor.expect("cursor on the first a");
    assert_eq!(px::truncate(x) - px::truncate(first.1), columns * 10, "{setup} {tail}");
    assert_eq!(h.eval("(pos-visible-in-window-p 2 nil t)"), visible_at(x, y), "{setup} {tail}");
}

const OVERRIDE: &str = "(aset glyphless-char-display ?X 'zero-width)";
/// What follows the text shown: nothing, a long line, or many lines.
const NOTHING: &str = r#""""#;
const LONG: &str = r#"(make-string 36000 ?a) "\n\C-a""#;
const LINES: &str = r#"(make-string 60 ?\n) "\C-a""#;

const PARENT: &str = "(let ((p (make-char-table 'glyphless-char-display)))
               (aset p ?X 'zero-width)
               (set-char-table-parent glyphless-char-display p))";
const CLEAR: &str = "(aset glyphless-char-display ?X 'zero-width) (aset glyphless-char-display ?X nil)";
const VECTOR: &str = "(aset glyphless-char-display ?X 'zero-width)
  (put 'display-table 'char-table-extra-slots 18)
  (set (make-local-variable 'buffer-display-table) (make-char-table 'display-table))
  (aset buffer-display-table ?X [?c ?c])";

#[test]
fn ascii_glyphless_override_agrees_with_motion() { glyph_width(NOTHING, OVERRIDE, 'a', 0); }
#[test]
fn ascii_glyphless_override_agrees_with_motion_before_a_long_line() { glyph_width(LONG, OVERRIDE, 'a', 0); }
#[test]
fn ascii_glyphless_override_agrees_with_motion_before_many_lines() { glyph_width(LINES, OVERRIDE, 'a', 0); }
#[test]
fn ascii_glyphless_parent_agrees_with_motion() { glyph_width(NOTHING, PARENT, 'a', 0); }
#[test]
fn ascii_glyphless_parent_agrees_with_motion_before_a_long_line() { glyph_width(LONG, PARENT, 'a', 0); }
#[test]
fn ascii_glyphless_parent_agrees_with_motion_before_many_lines() { glyph_width(LINES, PARENT, 'a', 0); }
#[test]
fn cleared_ascii_glyphless_entry_restores_one_cell() { glyph_width(NOTHING, CLEAR, 'X', 1); }
#[test]
fn cleared_ascii_glyphless_entry_restores_one_cell_before_a_long_line() { glyph_width(LONG, CLEAR, 'X', 1); }
#[test]
fn cleared_ascii_glyphless_entry_restores_one_cell_before_many_lines() { glyph_width(LINES, CLEAR, 'X', 1); }
#[test]
fn ascii_display_vector_wins_over_glyphless() { glyph_width(NOTHING, VECTOR, 'c', 2); }
#[test]
fn ascii_display_vector_wins_over_glyphless_before_a_long_line() { glyph_width(LONG, VECTOR, 'c', 2); }
#[test]
fn ascii_display_vector_wins_over_glyphless_before_many_lines() { glyph_width(LINES, VECTOR, 'c', 2); }

/// A hosted window on a line of WORDS words, word-wrapped, with point at
/// the line's end.
fn long_line(words: usize) -> Hosted {
    let mut h = hosted();
    h.eval(&format!(r#"(progn (erase-buffer) (delete-all-overlays)
      (setq noninteractive nil truncate-partial-width-windows nil)
      (set (make-local-variable 'truncate-lines) nil) (set (make-local-variable 'word-wrap) t)
      (dotimes (i {words}) (insert (format "word%d " i))) (insert "\n") (goto-char (1- (point-max))))"#));
    h.paint();
    h
}

/// Run EDIT, then lay the frame out with the hosted engine (whose
/// `romacs-display-check` finds no window shown stale) and with a fresh
/// one, and expect the same glyphs and window ends.
fn agrees(h: &mut Hosted, edit: &str) {
    h.eval(edit);
    h.paint();
    let snapshot = h.vm.frame_snapshot(h.width, h.height).unwrap();
    let id = snapshot.windows[0].snapshot.id;
    let color = romacs_display_protocol::Color::from_pixel(0x00ff_ffff);
    let (warm, warm_ends) = h.engine.borrow_mut().layout_frame(&std::rc::Rc::new(snapshot.clone()), 1, Some((id, color))).unwrap();
    let (fresh, fresh_ends) = romacs_layout::LayoutEngine::new().unwrap().layout_frame(&std::rc::Rc::new(snapshot.clone()), 1, Some((id, color))).unwrap();
    assert_eq!(warm_ends, fresh_ends, "{edit}");
    assert_eq!(warm.rows.len(), fresh.rows.len(), "{edit}");
    for (mut a, b) in warm.rows.glyphs().zip(fresh.rows.glyphs()) {
        // IDs are local to each resolver and depend on prior font lookups.
        // Compare every font field before translating to the fresh engine's ID.
        if let (FrameGlyph::Shaped { span: left, .. }, FrameGlyph::Shaped { span: right, .. }) = (&mut a, &b) {
            for (l, r) in std::sync::Arc::make_mut(&mut left.glyphs).iter_mut().zip(right.glyphs.iter()) {
                let mut font = warm.fonts[&l.resolved_font_id].clone();
                font.id = r.resolved_font_id;
                assert_eq!(font, fresh.fonts[&r.resolved_font_id], "{edit}");
                l.resolved_font_id = font.id;
            }
        }
        assert_eq!(a, b, "{edit}");
    }
}

/// Text appended a few words at a time, with the window shown far into
/// the line.
#[test]
fn streamed_appends_lay_out_as_a_fresh_engine_does() {
    let mut h = long_line(800);
    assert_ne!(h.eval("(window-start)"), "1", "the window shows the line's tail");
    for _ in 0..6 {
        agrees(&mut h, r#"(progn (goto-char (1- (point-max))) (insert "streamed words more "))"#);
    }
}

/// Edits before the window's start, in the middle of the line, change
/// the rows the window shows.
#[test]
fn middle_of_line_edits_lay_out_as_a_fresh_engine_does() {
    let mut h = long_line(800);
    agrees(&mut h, r#"(save-excursion (goto-char 40) (insert "early "))"#);
    agrees(&mut h, r#"(save-excursion (goto-char 3000) (insert "a much longer middle insertion "))"#);
    agrees(&mut h, r"(save-excursion (goto-char 3000) (delete-char 12))");
    agrees(&mut h, r#"(progn (goto-char 2500) (insert "x"))"#);
    agrees(&mut h, r"(goto-char (1- (point-max)))");
}

/// Faces, overlays and characters the ASCII set does not cover, at the
/// line's start, middle and tail.
#[test]
fn faces_overlays_and_odd_characters_lay_out_as_a_fresh_engine_does() {
    let mut h = long_line(800);
    let tail = "(- (point-max) 200)";
    agrees(&mut h, &format!("(put-text-property {tail} (- (point-max) 150) 'face 'hosted-big)"));
    agrees(&mut h, "(put-text-property 100 3000 'face 'bold)");
    agrees(&mut h, &format!("(overlay-put (make-overlay {tail} (- (point-max) 100)) 'face 'hosted-sans)"));
    agrees(&mut h, "(delete-all-overlays)");
    agrees(&mut h, &format!("(save-excursion (goto-char {tail}) (insert \"\\C-a\"))"));
    agrees(&mut h, &format!("(save-excursion (goto-char {tail}) (insert (string-to-multibyte \"\\310\")))"));
    agrees(&mut h, &format!("(save-excursion (goto-char {tail}) (insert \"é e\\u0301 漢字 \"))"));
    agrees(&mut h, r#"(progn (goto-char (1- (point-max))) (insert "streamed tail "))"#);
}

/// More color changes than there are columns in a window. A write to an
/// unrelated property, a replacement and a text splice each leave just a
/// small hole in the proof. A height change cannot use the same shortcut.
#[test]
fn alternating_ink_keeps_both_colors_but_never_assumes_height() {
    beside_control("alternating_ink_keeps_both_colors_but_never_assumes_height", || counted(true), |h, _, twin| {
        compare_line(h, twin, INK, 0..8192);
        let bands = r##"(progn
          (setq russet (list :foreground "#b21c63") blue (list :foreground "#344f91"))
          (dotimes (i 300)
            (let ((p (1+ (* 120 i))))
              (put-text-property p (+ p 120) 'font-lock-face
                                 (if (= (% i 2) 0) russet blue)))))"##;
        for edit in [
            bands,
            "(put-text-property 14001 14020 'help-echo t)",
            "(put-text-property 17992 18008 'font-lock-face russet)",
            "(save-excursion (goto-char 5000) (insert \"x\"))",
            "(save-excursion (goto-char 5000) (delete-char 1))",
            "(setcar (cdr russet) \"#74c73b\")",
        ] {
            compare_line(h, twin, edit, 0..8192);
        }
        let change = "(put-text-property 27901 27902 'face 'hosted-big)";
        compare_line(h, twin, change, 36001..36002);
        let remove = "(remove-text-properties 27901 27902 '(face nil))";
        compare_line(h, twin, remove, 0..8192);
        let grow = "(progn (setcar blue :height) (setcar (cdr blue) 300))";
        compare_line(h, twin, grow, 36001..36002);
    });
}

#[test]
fn an_unrelated_tall_line_does_not_disable_local_color_runs() {
    beside_control("an_unrelated_tall_line_does_not_disable_local_color_runs", || counted(true), |h, _, twin| {
        compare_line(h, twin, INK, 0..8192);
        // A few input changes fit in the local budget. The nearby rows
        // are still uniform even if the buffer as a whole is not.
        let bands = r#"(progn
          (dotimes (i 4)
            (let ((p (1+ (* 2000 i))))
              (put-text-property p (+ p 1000) 'font-lock-face 'hosted-ink)))
          (save-excursion (goto-char (point-max)) (insert "A\n")
                          (put-text-property 36002 36003 'face 'hosted-big)))"#;
        compare_line(h, twin, bands, 0..8192);
    });
}

#[test]
fn starting_at_the_accessible_end_of_an_unterminated_line_preserves_the_full_walk() {
    beside_control("starting_at_the_accessible_end_of_an_unterminated_line_preserves_the_full_walk", || counted(true), |h, _, twin| {
        for (body, last) in [("?a", ""), ("?α", ""), ("?a", "(insert \"\\t\")"),
                            ("?a", "(insert \"tail\") (narrow-to-region 1 (- (point-max) 4))")] {
            let setup = format!(r"(progn (widen) (erase-buffer) (delete-all-overlays)
              (setq noninteractive nil truncate-partial-width-windows nil)
              (set (make-local-variable 'truncate-lines) nil) (set (make-local-variable 'word-wrap) nil)
              (insert (make-string 36001 {body})) {last}
              (goto-char (point-max)) (set-window-start nil (point))
              (= (point-max) (window-start)))");
            assert_eq!(h.eval(&setup), "t");
            twin.agrees(&painted(&h.paint(), 0), &setup);
            let state = "(list (point) (window-start) (window-end) (pos-visible-in-window-p (point) nil t))";
            twin.agrees(&h.eval(state), &setup);
        }
    });
}

fn truncated_view(h: &mut Hosted, edit: &str) -> (Paint, usize, (String, Option<romacs_layout_input::PointPlace>)) {
    h.eval(edit);
    let paint = h.paint();
    let snapshot = h.vm.frame_snapshot(h.width, h.height).unwrap();
    let bytes = snapshot.windows[0].snapshot.text.utf8.len();
    let id = snapshot.windows[0].snapshot.id;
    let (_, ends) = h.engine.borrow_mut().layout_frame(&Rc::new(snapshot), 2, None).unwrap();
    let place = ends.iter().find(|e| e.id == id).unwrap().point;
    let positions = h.eval(r"(list (window-start) (window-end) (window-end nil t) (window-hscroll)
        (point) (pos-visible-in-window-p (point) nil t) (cdr (posn-at-point (point)))
        (nth 1 (posn-at-x-y 48 (+ (frame-char-height) 3))))");
    (paint, bytes, (positions, place))
}

/// The cursor, positions and glyphs EDIT shows are the control's. Returns
/// the bytes the test and its control published, in the test.
fn compare_truncated(h: &mut Hosted, twin: &mut Twin, edit: &str) -> Option<(usize, usize)> {
    let (paint, bytes, positions) = truncated_view(h, edit);
    assert_finite_paint(&paint);
    if let Some(place) = &positions.1 {
        assert!(place.x.is_finite() && place.line_x.is_finite() && place.gutter.is_finite()
                && place.rtl_width.is_none_or(f32::is_finite), "non-finite placement: {place:?}");
    }
    twin.agrees(&format!("{positions:?}\n{:?}\n{:?}", paint.cursor, paint.glyphs), edit);
    twin.said(&bytes.to_string()).map(|full| (bytes, full.parse().unwrap()))
}

#[test]
fn truncated_utf8_edits_read_only_visible_prefixes() {
    let (mut h, reads) = counted(true);
    for n in [32_768, 262_144] {
        h.eval(&format!(r#"(progn (erase-buffer) (setq noninteractive nil truncate-lines t
            auto-hscroll-mode nil bidi-display-reordering t)
            (dotimes (_ 8) (insert "λ\t" (make-string 64 ?a) "界\t" (make-string {n} ?λ) "\n"))
            (goto-char 54) (set-window-start nil 1) (set-window-hscroll nil 40))"#));
        for edit in ["nil", "(insert ?x)"] {
            h.eval(edit);
            reads.set(0);
            let paint = h.paint();
            assert!(paint.cursor.is_some());
            assert!((1..32_768).contains(&reads.get()), "{n} {edit}: read {} bytes", reads.get());
            assert_eq!(h.eval("(= (window-end) (point-max))"), "t");
        }
    }
}

#[test]
fn truncated_publication_keeps_overflow_and_maps_real_newlines() {
    beside_control("truncated_publication_keeps_overflow_and_maps_real_newlines", || counted(true), |h, _, twin| {
        let setup = r#"(progn (erase-buffer) (setq noninteractive nil truncate-lines t auto-hscroll-mode nil)
            (insert "λ\t" (make-string 12000 ?λ) "\nnext\trow\n" (make-string 48000 ?x))
            (goto-char 4) (set-window-start nil 1))"#;
        for edit in [
            setup,
            "(progn (forward-line 1) (forward-char 3))",
            "(progn (setq auto-hscroll-mode 'current-line nobreak-char-display t) (goto-char 501))",
            "(progn (goto-char 60) (set-window-hscroll nil 40))",
            "(progn (setq auto-hscroll-mode t) (goto-char 501))",
            "(progn (goto-char 6) (insert \"a\"))",
            "(progn (goto-char 1) (forward-line 1) (set-window-start nil (point)))",
            "(progn (narrow-to-region 12100 53456) (goto-char (point-min)) (set-window-start nil (point)))",
        ] {
            if let Some((bytes, size)) = compare_truncated(h, twin, edit) {
                assert!(bytes < 4096 && size > 32768, "{edit}: published {bytes} vs {size}");
            }
            if edit.contains("current-line") {
                if twin.is_twin() { assert_ne!(h.eval("(pos-visible-in-window-p (1+ (point)))"), "nil"); }
                twin.agrees(&h.eval("(list (window-hscroll) (pos-visible-in-window-p (1+ (point)) nil t) (cdr (posn-at-point (1+ (point)))))"), edit);
            }
        }
    });
}

#[test]
fn truncated_publication_falls_back_for_hidden_point_and_substitutions() {
    beside_control("truncated_publication_falls_back_for_hidden_point_and_substitutions", || counted(true), |h, _, twin| {
        let setup = r"(progn (erase-buffer) (setq noninteractive nil truncate-lines t auto-hscroll-mode nil
            nobreak-char-display t) (insert (make-string 48000 ?x)) (goto-char 1) (set-window-start nil 1))";
        h.eval(setup);
        h.paint();
        for edit in ["(goto-char 9000)", "(goto-char (point-max))", "(progn (insert 10) (backward-char 1))",
                     "(progn (goto-char 2) (insert 160))",
                     "(progn (goto-char 1) (put-text-property 1 4 'display \"different\"))"] {
            if let Some((bytes, size)) = compare_truncated(h, twin, edit) { assert_eq!(bytes, size, "{edit}"); }
        }
    });
}

#[test]
fn remote_prefix_does_not_publish_a_multi_megabyte_line() {
    let mut h = hosted();
    for truncate in ["nil", "t"] {
        h.eval(&format!(r#"(progn (erase-buffer) (delete-all-overlays)
            (setq noninteractive nil truncate-partial-width-windows nil word-wrap nil truncate-lines {truncate})
            (insert (make-string 2097152 ?x) "\nremote")
            (add-text-properties (- (point-max) 6) (point-max) '(line-prefix "!" wrap-prefix "~"))
            (goto-char 1) (set-window-start nil 1))"#));
        for start in [1, 1_000_001] {
            if truncate == "t" && start > 1 { break; }
            h.eval(&format!("(progn (goto-char {start}) (set-window-start nil {start}))"));
            let frame = h.vm.frame_snapshot(h.width, h.height).unwrap();
            let shown = frame.windows[0].snapshot.text.utf8.len();
            assert!(shown < 16_384, "truncate-lines {truncate} start {start} published {shown}");
            if truncate == "t" {
                assert!(h.paint().glyphs.iter().any(|g| g.0 == '!' && g.5 == GlyphRowRole::Text));
            }
        }
    }
}
