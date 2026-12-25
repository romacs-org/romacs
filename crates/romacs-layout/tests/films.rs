//! Marks of films, from Lisp's text property to the rows a frame draws.
//! A row reads as its text with each glyph that shows a film replaced by
//! the column it shows, so `x0120y` has a mark of four on a film of three.

use crate::support;
use romacs_display_protocol::display_rows::{FrameRow, RowId, RowKind};
use romacs_layout::LayoutEngine;
use romacs_layout_input::{Columns, FrameSnapshot, Query, Reply, TextView, WindowCtx};
use std::rc::Rc;

/// The layout that paints, which tells the VM what a window can show.
struct Host(LayoutEngine);
impl romacs_vm::LayoutHost for Host {
    fn measure(&mut self, input: &romacs_layout_input::MeasureInput, columns: &dyn Columns) -> Result<romacs_layout_input::Measured, String> {
        self.0.measure(input, columns)
    }
    fn lay_out(&mut self, frame: &FrameSnapshot, columns: &dyn Columns) -> Result<Vec<romacs_layout_input::WindowEnd>, String> {
        self.0.lay_out(frame, columns)
    }
    fn query(&mut self, view: &dyn TextView, window: &WindowCtx<'_>, columns: &dyn Columns, query: Query) -> Result<Reply, String> {
        self.0.query(view, window, columns, query)
    }
}

struct Show {
    vm: romacs_vm::Vm,
    engine: LayoutEngine,
    size: (u32, u32),
}

/// One drawn row: how it reads, its lasting id, and the films' ids on it.
#[derive(Clone, Debug, PartialEq)]
struct Drawn {
    text: String,
    id: RowId,
    films: Vec<u64>,
}

fn drawn(engine: &mut LayoutEngine, frame: &Rc<FrameSnapshot>) -> Vec<Drawn> {
    let (painted, _) = engine.layout_frame(frame, 1, None).unwrap();
    painted.rows.rows().filter_map(|row| match row {
        FrameRow::Placed(placed) => Some(&placed.row),
        FrameRow::Loose { .. } => None,
    }).map(|row| {
        let mut text: Vec<String> = row.glyphs.iter().map(|glyph| match glyph.kind {
            RowKind::Char => char::from_u32(glyph.ch).unwrap().into(),
            RowKind::Stretch => "_".into(),
            _ => "+".into(),
        }).collect();
        for film in &row.films {
            for (nth, at) in film.glyphs.clone().enumerate() {
                text[at as usize] = film.film.column(film.column as usize + nth).to_string();
            }
        }
        Drawn { text: text.concat(), id: row.id, films: row.films.iter().map(|film| film.film.id()).collect() }
    }).collect()
}

impl Show {
    /// A window COLUMNS wide with the films `three` and `two`, named for
    /// their columns, and what INSERT inserts.
    fn new(columns: u32, insert: &str) -> Self {
        let mut vm = romacs_vm::Vm::new();
        vm.set_layout_host(Some(Box::new(Host(LayoutEngine::new().unwrap()))));
        let (line, column) = support::set_geometry(&mut vm, 800, 400);
        let size = (columns * column + 16, 12 * line);
        vm.set_frame_geometry(size.0, size.1, line, column).unwrap();
        let mut show = Self { vm, engine: LayoutEngine::new().unwrap(), size };
        show.eval(r"(defun film (name columns samples)
                       (put name 'romacs-film (romacs--film-compile columns (list (list 60 samples)) 0))
                       (force-window-update))");
        show.eval(r#"(progn (film 'three 3 "0f8") (film 'two 2 "f0"))"#);
        show.eval("(defun mark (film text) (propertize text 'romacs-film film))");
        show.eval("(progn (set-buffer (get-buffer-create \"films\")) (set-window-buffer nil (current-buffer)) (set-window-fringes nil 8 8))");
        show.eval(insert);
        show.eval("(goto-char 1)");
        show
    }

    fn eval(&mut self, form: &str) { self.vm.eval_source(form).unwrap(); }

    /// The rows after FORM, the same from what was kept as from nothing.
    fn after(&mut self, form: &str) -> Vec<Drawn> {
        self.eval(form);
        let frame = Rc::new(self.vm.frame_snapshot(self.size.0, self.size.1).unwrap());
        let kept = drawn(&mut self.engine, &frame);
        let fresh = drawn(&mut LayoutEngine::new().unwrap(), &frame);
        let reads = |rows: &[Drawn]| rows.iter().map(|row| (row.text.clone(), row.films.clone())).collect::<Vec<_>>();
        assert_eq!(reads(&kept), reads(&fresh), "after {form}");
        kept
    }

    fn reads(&mut self, form: &str) -> Vec<String> {
        self.after(form).into_iter().map(|row| row.text).filter(|text| !text.is_empty()).collect()
    }
}

/// A mark goes on over a wrap and a window's start inside it, and starts
/// again on the next line.
#[test]
fn a_mark_counts_from_its_start_or_its_lines() {
    let mut show = Show::new(10, r#"(insert "ab" (mark 'three "................\n....") "z")"#);
    assert_eq!(show.reads("nil"), ["ab01201201\\", "20120120", "0120z"]);
    assert_eq!(show.reads("(progn (goto-char 13) (set-window-start nil 13))"), ["120120", "0120z"]);
    assert_eq!(show.reads("(progn (goto-char 21) (set-window-start nil 21))"), ["120z"]);
}

/// Lines scrolled into view join those a window kept, their marks at their
/// own places.
#[test]
fn lines_scrolled_into_view_show_their_marks() {
    let mut show = Show::new(40, r#"(let ((n 0)) (while (< n 60) (insert (format "%02d" n) (mark 'three "....") "\n") (setq n (1+ n))))"#);
    for top in [0, 1, 4, 9, 3] {
        let rows = show.reads(&format!("(progn (goto-char {0}) (set-window-start nil {0}))", 1 + 7 * top));
        assert!(rows.len() > 5, "{rows:?}");
        let expected: Vec<String> = (top..).take(rows.len()).map(|line| format!("{line:02}0120")).collect();
        assert_eq!(rows, expected);
    }
}

/// Folded lines make a window read on for more, past what it read first.
/// No two neighbours are of one length, so no mark fits another's place.
#[test]
fn lines_after_a_fold_show_their_marks() {
    let mut show = Show::new(40, r#"(let ((n 0)) (while (< n 60) (insert (format "%02d" n) (mark 'three (make-string (+ 3 (% n 4)) ?.)) "\n") (setq n (1+ n))))"#);
    // Lines 1 to 5.
    let rows = show.reads("(put-text-property 7 44 'invisible t)");
    assert!(rows.len() > 8, "{rows:?}");
    let expected: Vec<String> = std::iter::once(0).chain(6..).take(rows.len()).map(|line| format!("{line:02}{}", &"012012"[..3 + line % 4])).collect();
    assert_eq!(rows, expected);
}

/// In right to left text a mark still counts in reading order, whichever
/// way its glyphs go.
#[test]
fn bidirectional_text_shows_each_character_its_column() {
    let mut show = Show::new(40, r#"(insert "\u05d0" (mark 'three "\u2824\u2824\u2824") "\u05d1")"#);
    let island = show.reads("nil");
    assert!(island[0].contains("012"), "{island:?}");
    let turned = show.reads(r#"(progn (erase-buffer) (insert "a\u202e" (mark 'three "\u2824\u2824\u2824\u2824") "\u202c"))"#);
    assert!(turned[0].contains("0210"), "{turned:?}");
}

/// Faces split the property runs a mark is stored in, not the mark.
#[test]
fn faces_and_overlays_do_not_restart_a_mark() {
    let mut show = Show::new(80, r#"(insert "a" (mark 'three (make-string 70 ?.)))"#);
    let whole = format!("a{}", "012".repeat(24)).get(..71).unwrap().to_owned();
    assert_eq!(show.reads("nil"), [whole.as_str()]);
    let split = r##"(let ((at 2)) (while (< at 72) (put-text-property at (1+ at) 'face (list :foreground (format "#0000%02x" at))) (setq at (1+ at))))"##;
    assert_eq!(show.reads(split), [whole.as_str()]);
    assert_eq!(show.reads("(overlay-put (make-overlay 10 20) 'face 'underline)"), [whole.as_str()]);
    // Started past every split, from a row of its own.
    assert_eq!(show.reads("(progn (goto-char 70) (set-window-start nil 70))"), ["20"]);
}

/// A mark on another line is another picture of the same text.
#[test]
fn frames_of_one_text_differ_by_where_its_films_are() {
    let mut show = Show::new(40, r#"(insert (mark 'three "...") "\n...")"#);
    let mut painted = |form: &str| {
        show.eval(form);
        let frame = Rc::new(show.vm.frame_snapshot(show.size.0, show.size.1).unwrap());
        show.engine.layout_frame(&frame, 1, None).unwrap().0.rows.clone()
    };
    let first = painted("nil");
    let second = painted("(progn (remove-text-properties 1 4 '(romacs-film nil)) (put-text-property 5 8 'romacs-film 'three))");
    assert!(first.glyphs().eq(second.glyphs()));
    assert_ne!(first, second);
}

/// Every character of a mark counts, whatever hides it and whatever it
/// looks like. A string among them is not of the mark, even one that reads
/// as the character it stands before.
#[test]
fn what_shows_no_film_still_counts() {
    let mut show = Show::new(40, r#"(insert (mark 'three "abcdefgh"))"#);
    assert_eq!(show.reads("nil"), ["01201201"]);
    assert_eq!(show.reads("(put-text-property 2 4 'invisible t)"), ["001201"]);
    assert_eq!(show.reads("(put-text-property 2 4 'invisible nil)"), ["01201201"]);
    assert_eq!(show.reads("(overlay-put (make-overlay 5 6) 'before-string \"e\")"), ["0120e1201"]);
    assert_eq!(show.reads("(put-text-property 7 8 'display \"xyz\")"), ["0120e12xyz1"]);
    let wide = r#"(progn (delete-overlay (car (overlays-in 1 9))) (erase-buffer) (insert (mark 'three "a\u754cbc\u0001de") "\n" (mark 'three "a\u0301bc")))"#;
    let rows = show.reads(wide);
    assert_eq!(rows[0], "0\u{754c}20^A20");
    // Whether the first is one glyph or two is the font's.
    assert!(rows[1].ends_with("20"), "{rows:?}");
}

/// Narrowing and text scale change no column; an insertion moves the ones
/// after it and undoing it moves them back.
#[test]
fn editing_and_undoing_a_long_line_agree_with_drawing_it_afresh() {
    let long = "word ".repeat(16);
    let mut show = Show::new(100, &format!(r#"(progn (buffer-enable-undo) (insert (mark 'three "......") "{long}" (mark 'three ".....")))"#));
    let first = format!("012012{long}01201");
    assert_eq!(show.reads("nil"), [first.as_str()]);
    // The deleted text comes back from the undo list, its mark with it.
    let short = format!("0120{long}01201");
    assert_eq!(show.reads("(progn (undo-boundary) (delete-region 3 5))"), [short.as_str()]);
    assert_eq!(show.reads("(let ((undone (if (car buffer-undo-list) (car buffer-undo-list) (car (cdr buffer-undo-list))))) (goto-char (abs (cdr undone))) (insert (car undone)))"), [first.as_str()]);
    // An unmarked character cuts the mark, and hiding one moves the rest.
    assert_eq!(show.reads("(progn (goto-char 88) (insert \"-\"))"), [format!("012012{long}0-0120")]);
    assert_eq!(show.reads("(put-text-property 7 8 'invisible t)"), [format!("012012{}0-0120", &long[1..])]);
    assert_eq!(show.reads("(narrow-to-region 2 5)"), ["120"]);
    assert_eq!(show.reads("(progn (make-local-variable 'face-remapping-alist) (setq face-remapping-alist '((default :height 2.0))))"), ["120"]);
}

/// A line that ends as an older version of it did, but whose mark there
/// counts from elsewhere, takes none of that version's rows.
#[test]
fn a_kept_row_is_not_reused_under_other_columns() {
    let mark = ".".repeat(90);
    let mut show = Show::new(10, &format!(r#"(insert "a" (mark 'three "{mark}"))"#));
    show.after("nil");
    show.after("(put-text-property 2 3 'invisible t)");
    show.after("(remove-text-properties 5 6 '(romacs-film nil))");
    show.after("(delete-region 3 4)");
}

/// A definition can have the memory of one that a collection freed.
#[test]
fn a_film_is_not_taken_for_one_a_collection_freed() {
    let mut show = Show::new(40, r#"(insert "x" (mark 'three "......") "y")"#);
    for round in 0..60 {
        let columns = 1 + round % 4;
        show.eval("(put 'three 'romacs-film nil)");
        show.eval("(garbage-collect)");
        let shown: String = "012345".chars().zip("0123".chars().take(columns).cycle()).map(|(_, column)| column).collect();
        assert_eq!(show.reads(&format!(r#"(film 'three {columns} "{}")"#, &"0f8a"[..columns])), [format!("x{shown}y")], "round {round}");
    }
}

/// Of a long truncated line only what the window can show is read.
#[test]
fn a_long_truncated_line_shows_its_marks_wherever_it_is_scrolled() {
    let mut show = Show::new(40, r#"(progn (setq truncate-lines t) (let ((n 0)) (while (< n 9000) (insert (format "%04d" n) (mark 'three "....") "||") (setq n (1+ n)))))"#);
    for unit in [0, 2000, 5000, 8990] {
        let at = unit * 10;
        let rows = show.reads(&format!("(progn (goto-char {}) (set-window-hscroll nil {at}))", at + 12));
        assert!(rows[0].contains(&format!("{:04}0120||{:04}0120||", unit + 1, unit + 2)), "{unit}: {rows:?}");
    }
}

/// An edit in a mark moves its films alone: past the mark the line keeps
/// its rows, as it does where nothing is marked.
#[test]
fn an_edit_in_a_mark_wraps_the_rows_an_edit_wraps() {
    let rest = "lorem ipsum dolor sit amet ".repeat(100);
    let wrapped = |property: &str| {
        let mut show = Show::new(60, &format!(r#"(progn (setq word-wrap t) (insert "abcd" (propertize "0123456789" '{property} 'three) "{rest}"))"#));
        let (line, column) = support::set_geometry(&mut show.vm, 800, 400);
        show.size.1 = 60 * line;
        show.vm.set_frame_geometry(show.size.0, show.size.1, line, column).unwrap();
        assert!(show.after("nil").len() > 40);
        ["(progn (goto-char 8) (delete-char 1) (insert \"-\"))", "(progn (goto-char 8) (insert \"-\"))", "(delete-region 8 9)"].map(|edit| {
            let before = show.engine.counts().0.rows_wrapped;
            show.after(edit);
            show.engine.counts().0.rows_wrapped - before
        })
    };
    let unmarked = wrapped("help-echo");
    assert_eq!(unmarked[0], 1);
    assert_eq!(wrapped("romacs-film"), unmarked);
}

/// Marks of one film that touch are one; of two films, two. Defining a film
/// again draws the rows that show it again and no other.
#[test]
fn defining_a_film_again_redraws_only_the_rows_that_show_it() {
    let mut show = Show::new(40, r#"(insert (mark 'three "ab") (mark 'three "cd") (mark 'two "ef") "\nplain\n" (mark 'two "gh"))"#);
    let mut before = show.after("nil");
    before.pop_if(|row| row.text.is_empty());
    assert_eq!(before.iter().map(|row| row.text.as_str()).collect::<Vec<_>>(), ["012001", "plain", "01"]);
    assert_eq!((before[0].films.len(), before[0].films[1]), (2, before[2].films[0]));
    assert_eq!(show.after(r#"(film 'two 2 "f0")"#)[..3], before, "the same film again");
    let after = &show.after(r#"(film 'three 2 "0f")"#)[..3];
    assert_eq!(after.iter().map(|row| row.text.as_str()).collect::<Vec<_>>(), ["010101", "plain", "01"]);
    assert_ne!(after[0].id, before[0].id);
    assert_eq!(after[1..], before[1..]);
    // One that is no film any more, or never was, shows its text.
    assert_eq!(show.reads("(progn (put 'three 'romacs-film '(1 2)) (put-text-property 14 16 'romacs-film \"no\") (force-window-update))"), ["abcd01", "plain", "gh"]);
}
