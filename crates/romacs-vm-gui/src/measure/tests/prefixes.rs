//! Row decorations take space, never buffer positions.
use super::*;

fn text_rows(paint: &Paint) -> Vec<String> {
    paint.rows.iter().map(|row| paint.glyphs.iter()
        .filter(|g| g.5 == GlyphRowRole::Text && (row.y..row.y + row.height).contains(&g.2) && !continuation(g.0))
        .map(|g| g.0).collect()).collect()
}

#[test]
fn prefix_properties_override_variables_and_follow_edits() {
    let mut h = hosted();
    h.eval(r#"(progn (erase-buffer) (set (make-local-variable 'line-prefix) ": ")
        (insert (propertize "abc" 'line-prefix (propertize "> " 'face 'bold)) "\nabc\n\n")
        (goto-char 1) (set-window-start nil 1))"#);
    let paint = h.paint();
    assert_eq!(text_rows(&paint), ["> abc", ": abc", ": ", ": "]);
    let first = paint.glyphs.iter().find(|g| g.0 == 'a' && g.5 == GlyphRowRole::Text).unwrap();
    assert_eq!(paint.cursor.map(|c| (c.0, c.1)), Some((first.1, first.2)));
    assert_eq!(h.eval("(nth 2 (posn-at-point))"), cons(first.1, first.2));
    assert_eq!(h.eval("(nth 1 (posn-at-x-y 1 1 (selected-window)))"), "1");
    let last = paint.glyphs.iter().find(|g| g.0 == 'c' && g.5 == GlyphRowRole::Text).unwrap();
    assert_eq!(h.eval("(window-text-pixel-size nil 1 4)"), cons(last.1 + last.3, paint.rows[0].height));
    h.eval("(overlay-put (make-overlay 1 2) 'line-prefix \"!\")");
    assert_eq!(text_rows(&h.paint())[0], "!abc");
    h.eval("(delete-all-overlays)");
    assert_eq!(text_rows(&h.paint())[0], "> abc");
    h.eval("(aset line-prefix 0 ?+)");
    assert_eq!(text_rows(&h.paint())[1], "+ abc");
    h.eval("(put-text-property 1 2 'line-prefix \"\")");
    assert_eq!(text_rows(&h.paint()), ["abc", "+ abc", "+ ", "+ "]);
    h.eval("(set (make-local-variable 'line-prefix) nil)");
    assert_eq!(text_rows(&h.paint())[1], "abc");
}

#[test]
fn prefixes_break_rows_where_motion_and_clicks_find_them() {
    let mut h = hosted();
    for word in ["nil", "t"] {
        h.eval(&format!(r#"(progn (erase-buffer) (setq truncate-lines nil truncate-partial-width-windows nil word-wrap {word})
            (set (make-local-variable 'line-prefix) "> ") (set (make-local-variable 'wrap-prefix) "~")
            (dotimes (_ 40) (insert "one two "))
            (put-text-property 2 80 'wrap-prefix (propertize "┃ " 'face 'bold))
            (goto-char 1) (set-window-start nil 1))"#));
        let paint = h.paint();
        let rows = text_rows(&paint);
        assert!(rows.len() > 5 && rows[0].starts_with("> ") && rows[1].starts_with("┃ "), "{rows:?}");
        for (i, row) in paint.rows.iter().enumerate().take(5) {
            let prefix = if i == 0 { "> " } else if row.start < 79 { "┃ " } else { "~" };
            let body = rows[i].strip_prefix(prefix).unwrap();
            assert_eq!(row.start + body.len(), paint.rows[i + 1].start);
            if word == "t" { assert!(body.ends_with(' ')); }
            let expected = (row.start + 1).to_string();
            assert_eq!(h.eval(&format!("(progn (goto-char 1) (vertical-motion {i}) (point))")), expected);
            assert_eq!(h.eval(&format!("(nth 1 (posn-at-x-y 1 {} (selected-window)))", px::truncate(row.y) + 1)), expected);
            let glyph = paint.glyphs.iter().filter(|g| g.5 == GlyphRowRole::Text && (row.y..row.y + row.height).contains(&g.2)).nth(prefix.chars().count()).unwrap();
            assert_eq!(h.eval("(nth 2 (posn-at-point))"), cons(glyph.1, glyph.2));
            assert_eq!(h.paint().cursor.map(|c| (c.0, c.1)), Some((glyph.1, glyph.2)));
        }
        h.eval("(set-window-start nil (point))");
        assert_eq!(text_rows(&h.paint())[0], rows[4]);
    }
}

#[test]
fn wrap_prefix_alignment_is_relative_to_each_row() {
    let mut h = hosted();
    h.eval("(progn (erase-buffer) (setq truncate-lines nil truncate-partial-width-windows nil)
        (set (make-local-variable 'wrap-prefix) '(space :align-to (+ (17) (2 . width)))) (insert (make-string 200 ?x))
        (goto-char 1) (set-window-start nil 1))");
    let paint = h.paint();
    assert!(paint.rows.len() > 2);
    let indent = 17 + 2 * h.eval("(frame-char-width)").parse::<i64>().unwrap();
    for row in &paint.rows[1..] {
        let first = paint.glyphs.iter().find(|g| g.0 == 'x' && (row.y..row.y + row.height).contains(&g.2)).unwrap();
        assert_eq!(px::truncate(first.1), indent);
    }
    h.eval("(set (make-local-variable 'wrap-prefix) (make-string 500 ?+))");
    assert!(h.paint().rows.windows(2).all(|rows| rows[0].start < rows[1].start));
}

#[test]
fn variable_only_goals_use_the_continuation_origin() {
    let mut h = hosted();
    for multi in ["nil", "t"] {
        h.eval(&format!(r#"(progn (erase-buffer) (set-buffer-multibyte {multi})
            (setq truncate-lines nil truncate-partial-width-windows nil word-wrap nil)
            (set (make-local-variable 'line-prefix) " ")
            (set (make-local-variable 'wrap-prefix) "        ")
            (insert (make-string 500 ?x)) (goto-char 1) (set-window-start nil 1))"#));
        let paint = h.paint();
        let row = paint.rows[1].start;
        let goal = (row + 3).to_string();
        assert_eq!(h.eval("(progn (vertical-motion '(10 . 1)) (point))"), goal);
        let x = paint.glyphs.iter().filter(|g| g.0 == 'x' && g.2 >= paint.rows[1].y).nth(2).unwrap().1;
        assert_eq!(h.eval("(nth 2 (posn-at-point))"), cons(x, paint.rows[1].y));
        h.eval(&format!("(set-window-start nil {})", row + 1));
        let scrolled = h.paint();
        assert_eq!(text_rows(&scrolled)[0], text_rows(&paint)[1]);
        assert_eq!(scrolled.cursor.map(|c| c.0), Some(x));
        assert_eq!(h.eval("(progn (vertical-motion '(10 . 0)) (point))"), goal);
    }
}

fn first_x(paint: &Paint, i: usize) -> i64 {
    let row = &paint.rows[i];
    let x = paint.glyphs.iter().find(|g| g.0 == 'x' && (row.y..row.y + row.height).contains(&g.2)).unwrap().1;
    px::truncate(x)
}

#[test]
fn visual_wrap_and_explicit_left_share_the_editable_origin() {
    let mut h = hosted();
    let indent = 17 + 2 * h.eval("(frame-char-width)").parse::<i64>().unwrap();
    for numbered in ["nil", "t"] {
        for anchor in ["", "left"] {
            h.eval(&format!("(progn (erase-buffer) (setq truncate-lines nil truncate-partial-width-windows nil)
                (set (make-local-variable 'display-line-numbers) {numbered})
                (set (make-local-variable 'wrap-prefix) '(space :align-to (+ {anchor} (17) (2 . width))))
                (insert (make-string 500 ?x)) (goto-char 1) (set-window-start nil 1))"));
            let paint = h.paint();
            assert_eq!(first_x(&paint, 0) > 0, numbered == "t");
            assert_eq!(first_x(&paint, 1) - first_x(&paint, 0), indent, "{numbered} {anchor}");
            assert_eq!(h.eval("(progn (vertical-motion 2) (point))"), (paint.rows[2].start + 1).to_string());
        }
    }
}

/// Physical glyph order, including the shaper's cluster bases.
fn physical_prefix(h: &mut Hosted) -> Vec<(f32, char)> {
    let snapshot = h.vm.frame_snapshot(h.width, h.height).unwrap();
    let id = snapshot.windows[0].snapshot.id.cast_signed();
    let (frame, _) = h.engine.borrow_mut().layout_frame(&Rc::new(snapshot), 1, None).unwrap();
    let mut cells: Vec<_> = frame.glyph_list().iter().filter_map(|g| match g {
        FrameGlyph::Char { window_id, char, x, row_role: GlyphRowRole::Text, byte: None, .. }
            if window_id.get() == id && !continuation(*char) => Some((*x, *char)),
        FrameGlyph::Shaped { window_id, span, x, row_role: GlyphRowRole::Text, byte: None, .. }
            if window_id.get() == id => Some((*x, span.base)),
        _ => None,
    }).collect();
    cells.sort_by(|a, b| a.0.total_cmp(&b.0));
    cells
}

#[test]
fn rtl_prefix_keeps_its_own_direction_and_scrolls_with_the_row() {
    let mut h = hosted();
    h.eval("(progn (erase-buffer) (setq truncate-lines t auto-hscroll-mode nil)
        (set (make-local-variable 'bidi-paragraph-direction) 'right-to-left)
        (insert (make-string 140 ?א)) (goto-char 1) (set-window-start nil 1))");
    for (input, expected) in [("ABC", "ABC"), ("אבג", "גבא"), ("ABC אבג", "ABC גבא")] {
        h.eval(&format!("(set (make-local-variable 'line-prefix) \"{input}\")"));
        h.paint();
        let cells = physical_prefix(&mut h);
        assert_eq!(cells.iter().map(|c| c.1).collect::<String>(), expected);
        for (x, _) in cells {
            assert_eq!(h.eval(&format!("(nth 1 (posn-at-x-y {} 1 (selected-window)))", px::truncate(x) + 1)), "1");
        }
    }
    h.eval(r#"(progn (setq line-prefix "> ") (set-window-hscroll nil 5))"#);
    h.paint();
    assert!(physical_prefix(&mut h).iter().all(|c| !matches!(c.1, '>' | ' ')));
    h.eval(r#"(setq line-prefix "ABCDEFGH")"#);
    h.paint();
    let cells = physical_prefix(&mut h);
    assert!(cells.iter().any(|c| c.1 == 'A') && !cells.iter().any(|c| c.1 == 'H'), "{cells:?}");
}

#[test]
fn wide_stretches_controls_and_zero_width_rows_match_both_walkers() {
    let mut h = hosted();
    for mode in ["t", "nil"] {
        for spec in ["(space :width 500)", "(space :align-to 500)"] {
            h.eval(&format!(r#"(progn (erase-buffer) (setq truncate-lines {mode} truncate-partial-width-windows nil auto-hscroll-mode nil)
                (set (make-local-variable 'line-prefix) '{spec}) (insert "xxxx") (goto-char 1) (set-window-start nil 1))"#));
            let paint = h.paint();
            assert!(first_x(&paint, 0) > i64::from(paint.window_width / 2), "{mode} {spec}");
        }
    }
    h.eval(r#"(progn (setq line-prefix "\001\177") (goto-char 1))"#);
    assert!(text_rows(&h.paint())[0].starts_with("^A^?"));
    h.eval(r#"(progn (erase-buffer) (setq word-wrap t line-prefix ">" truncate-lines nil)
        (set (make-local-variable 'wrap-prefix) "~")
        (insert "\u200b" (propertize " " 'display '(space :width 100)) "x x x") (goto-char 1))"#);
    let paint = h.paint();
    assert!(paint.rows.len() > 1);
    assert!(text_rows(&paint)[1].starts_with('~'));
}

#[test]
fn warm_prefix_faces_stretches_and_window_overlays() {
    let mut h = hosted();
    h.eval(r#"(progn (erase-buffer) (insert "x")
        (set (make-local-variable 'line-prefix) (copy-sequence "A")) (goto-char 1))"#);
    let normal = h.paint();
    h.eval("(put-text-property 0 1 'face 'hosted-big line-prefix)");
    let tall = h.paint();
    assert!(tall.rows[0].height > normal.rows[0].height);
    assert!(first_x(&tall, 0) > first_x(&normal, 0));
    h.eval("(setq line-prefix (list 'space :width 2))");
    let small = first_x(&h.paint(), 0);
    h.eval("(setcar (cdr (cdr line-prefix)) 4)");
    assert_eq!(first_x(&h.paint(), 0), 2 * small);
    h.eval(r#"(progn (setq local-ov (make-overlay 1 2))
         (overlay-put local-ov 'window (selected-window)) (overlay-put local-ov 'line-prefix "!"))"#);
    assert_eq!(text_rows(&h.paint())[0], "!x");
    h.eval("(overlay-put local-ov 'window (minibuffer-window))");
    assert_eq!(first_x(&h.paint(), 0), 2 * small);
    h.eval("(overlay-put local-ov 'window (selected-window))");
    assert_eq!(text_rows(&h.paint())[0], "!x");
    h.eval("(delete-overlay local-ov)");
    assert_eq!(first_x(&h.paint(), 0), 2 * small);
}

#[test]
fn shr_width_uses_the_inline_face_and_the_last_empty_prefix_counts() {
    let mut h = hosted();
    h.eval(r#"(progn (erase-buffer)
        (insert (propertize "  " 'face 'hosted-big) "x\n"
                (propertize " " 'face 'hosted-big 'display '(space :width (2 . width))) "x\n")
        (set (make-local-variable 'line-prefix) (propertize "LONG" 'face 'hosted-big))
        (put-text-property 1 (point-max) 'line-prefix "") (goto-char 1))"#);
    let paint = h.paint();
    assert_eq!(first_x(&paint, 0), first_x(&paint, 1));
    let last = &paint.rows[2];
    let end = paint.glyphs.iter().find(|g| g.0 == 'G' && g.5 == GlyphRowRole::Text).unwrap();
    assert_eq!(h.eval("(window-text-pixel-size)"), cons(end.1 + end.3, last.y + last.height));
}

#[test]
fn pixel_ranges_and_display_properties_inside_a_prefix() {
    let mut h = hosted();
    h.eval(r#"(progn (erase-buffer) (insert "abc\nx")
        (set (make-local-variable 'line-prefix) "PRE") (set (make-local-variable 'wrap-prefix) "WRAP")
        (goto-char 1))"#);
    let paint = h.paint();
    let cell = h.eval("(frame-char-width)").parse::<u32>().unwrap();
    let height = paint.rows[0].height;
    assert_eq!(h.eval("(window-text-pixel-size nil 3 4)"), cons(px::of(cell), height));
    assert_eq!(h.eval("(window-text-pixel-size nil 1 1)"), cons(px::of(cell * 3), height));
    assert_eq!(h.eval("(window-text-pixel-size nil 2 2)"), cons(0.0, height));
    assert_eq!(h.eval("(window-text-pixel-size nil 3 5)"), cons(px::of(cell * 6), height * 2.0));
    h.eval(r#"(setq line-prefix (propertize "XYZ" 'invisible t))"#);
    assert_eq!(text_rows(&h.paint())[0], "abc");
    h.eval(r#"(setq line-prefix (propertize " " 'display '(space :width 4)))"#);
    assert_eq!(px::truncate(h.paint().cursor.unwrap().0), i64::from(cell * 4));
    h.eval(r#"(setq line-prefix (propertize "x" 'display "test"))"#);
    assert_eq!(text_rows(&h.paint())[0], "testabc");
    h.eval(r#"(progn (setq line-prefix nil) (put-text-property 5 6 'line-prefix "LONG"))"#);
    assert_eq!(h.eval("(window-text-pixel-size nil 1 5)"), cons(px::of(cell * 4), height * 2.0));
}

#[test]
fn prefix_aliases_explicit_limits_and_empty_end_overlay() {
    let mut h = hosted();
    h.eval(r#"(progn (erase-buffer) (insert "x\n")
        (set (make-local-variable 'char-property-alias-alist) '((face font-lock-face)))
        (set (make-local-variable 'line-prefix) (propertize "A" 'font-lock-face 'hosted-big))
        (goto-char 1))"#);
    let big = h.paint();
    h.eval(r#"(setq line-prefix "A")"#);
    assert!(first_x(&big, 0) > first_x(&h.paint(), 0));
    h.eval(r#"(progn (setq line-prefix nil)
        (overlay-put (make-overlay (point-max) (point-max)) 'line-prefix "LONG"))"#);
    assert_eq!(text_rows(&h.paint()), ["x", ""]);
    h.eval("(setq line-prefix (make-string 700 ?x))");
    let column = h.eval("(frame-char-width)").parse::<u32>().unwrap();
    let expected = 701 * column;
    assert_eq!(h.eval(&format!("(car (window-text-pixel-size nil 1 2 {}))", expected + column)), expected.to_string());
}

fn single_row_ranges_use_logical_advances(width: u32) {
    let mut h = hosted_with(Some((width, 450)));
    for (dir, body) in [("right-to-left", "אבג"), ("left-to-right", "abc")] {
        h.eval(&format!(r#"(progn (erase-buffer) (setq auto-hscroll-mode nil)
            (set (make-local-variable 'line-prefix) ">")
            (set (make-local-variable 'bidi-paragraph-direction) '{dir})
            (insert "{body}") (goto-char 1) (set-window-start nil 1) (set-window-hscroll nil 0))"#));
        let expected = h.eval("(- (car (window-text-pixel-size nil 1 4)) (car (window-text-pixel-size nil 1 2)))");
        assert!(expected.parse::<i32>().unwrap() > 0);
        for scroll in [0, 2] {
            h.eval(&format!("(set-window-hscroll nil {scroll})"));
            assert_eq!(h.eval("(car (window-text-pixel-size nil 2 2))"), "0", "{dir} {width} {scroll}");
            assert_eq!(h.eval("(car (window-text-pixel-size nil 2 4))"), expected, "{dir} {width} {scroll}");
        }
    }
}

#[test]
fn single_row_ranges_use_logical_advances_even_when_scrolled() { single_row_ranges_use_logical_advances(460); }
#[test]
fn single_row_ranges_use_logical_advances_in_a_wide_window() { single_row_ranges_use_logical_advances(900); }

#[test]
fn a_head_only_prefix_still_breaks_a_range_starting_later() {
    let mut h = hosted();
    h.eval(r#"(progn (erase-buffer) (setq truncate-lines nil truncate-partial-width-windows nil word-wrap nil)
        (insert (make-string 120 ?x)) (put-text-property 1 2 'line-prefix "        ")
        (goto-char 1) (set-window-start nil 1))"#);
    let paint = h.paint();
    let to = paint.rows[1].start + 4;
    let size = format!("(window-text-pixel-size nil 2 {to})");
    let head_only = h.eval(&size);
    assert_eq!(h.eval(&format!("(cdr {size})")), px::truncate(paint.rows[0].height + paint.rows[1].height).to_string());
    h.eval(r#"(put-text-property 1 (point-max) 'line-prefix "        ")"#);
    assert_eq!(h.eval(&size), head_only);
}

#[test]
fn forced_window_start_counts_continuations_from_the_requested_byte() {
    let mut h = hosted();
    h.eval(r#"(progn (erase-buffer) (setq truncate-lines nil truncate-partial-width-windows nil word-wrap nil)
        (set (make-local-variable 'line-prefix) " ")
        (set (make-local-variable 'wrap-prefix) "        ")
        (insert (make-string 5000 ?x)) (goto-char 5) (set-window-start nil 5))"#);
    let update = h.eval("(window-end nil t)");
    let paint = h.paint();
    assert_eq!(paint.rows[0].start, 4);
    assert_eq!(update, h.eval("(window-end)"));
}

#[test]
fn warm_prefix_observes_mutable_invisibility() {
    let mut h = hosted();
    h.eval(r#"(progn (erase-buffer) (insert "x") (goto-char 1) (setq inv (list 'hide))
        (set (make-local-variable 'buffer-invisibility-spec) (list 'hide))
        (set (make-local-variable 'line-prefix) (propertize "A" 'invisible inv)))"#);
    assert_eq!(text_rows(&h.paint())[0], "x");
    h.eval("(setcar inv 'other)");
    let warm = text_rows(&h.paint());
    assert_eq!(warm[0], "Ax");
    h.eval(r#"(progn (insert "z") (delete-char -1))"#);
    assert_eq!(text_rows(&h.paint()), warm);
}

#[test]
fn neutral_prefix_follows_the_paragraph_unless_reordering_is_disabled() {
    let mut h = hosted();
    h.eval(r#"(progn (erase-buffer) (insert "אבג") (goto-char 1)
        (set (make-local-variable 'bidi-paragraph-direction) 'right-to-left)
        (set (make-local-variable 'line-prefix) "> "))"#);
    for (enabled, prefix, expected) in [("t", "> ", " >"), ("t", "ABC", "ABC"), ("nil", "אבג", "אבג")] {
        h.eval(&format!("(progn (set (make-local-variable 'bidi-display-reordering) {enabled}) (setq line-prefix \"{prefix}\"))"));
        h.paint();
        assert_eq!(physical_prefix(&mut h).iter().map(|c| c.1).collect::<String>(), expected);
    }
}

#[test]
fn motion_rechecks_the_destination_line_for_prefixes() {
    let mut h = hosted();
    h.eval(r#"(progn (erase-buffer) (setq truncate-lines nil truncate-partial-width-windows nil word-wrap nil)
        (insert "x\n" (make-string 120 ?y)) (put-text-property 3 4 'line-prefix "        ")
        (goto-char 1) (set-window-start nil 1))"#);
    let paint = h.paint();
    assert!(text_rows(&paint)[1].starts_with("        y"));
    assert_eq!(h.eval("(progn (vertical-motion '(10 . 1)) (point))"), "5");
    assert_eq!(h.eval("(progn (goto-char 1) (vertical-motion 2) (point))"), (paint.rows[2].start + 1).to_string());
}
