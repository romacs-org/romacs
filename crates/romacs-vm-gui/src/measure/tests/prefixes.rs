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
            let point = (row.start + 1).to_string();
            assert_eq!(h.eval(&format!("(progn (goto-char 1) (vertical-motion {i}) (point))")), point);
            assert_eq!(h.eval(&format!("(nth 1 (posn-at-x-y 1 {} (selected-window)))", px::truncate(row.y) + 1)), point);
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
    h.eval(r#"(progn (erase-buffer) (setq truncate-lines nil truncate-partial-width-windows nil)
        (set (make-local-variable 'wrap-prefix) '(space :align-to (+ (17) (2 . width)))) (insert (make-string 200 ?x))
        (goto-char 1) (set-window-start nil 1))"#);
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
