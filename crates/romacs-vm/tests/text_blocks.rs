//! The boxes text asks for with `romacs-block`, as the display receives
//! them: which pieces make one box, in what order and faces, and that an
//! edit leaves no box where its text was.
use romacs_layout_input::{Block, BoxRoom, Extent, WindowSnapshot};
use romacs_vm::Vm;
include!("support/eval_ok.rs");
#[path = "support/gui_probe.rs"]
#[expect(dead_code, reason = "uses the session, not the probe runner")]
mod gui_probe;

/// A session whose buffer is empty, every reused snapshot checked.
fn session() -> Vm {
    let mut vm = gui_probe::gnu_session();
    eval(&mut vm, r##"(progn
      (defface blk-card '((t :background "#102030" :foreground "#405060")) "")
      (defface blk-rail '((t :foreground "#ff0000")) "")
      (setq romacs-display-check t)
      (defun blk (text &rest plist) (propertize text 'romacs-block (cons 'romacs-block plist)))
      (erase-buffer))"##);
    vm
}

fn window(vm: &mut Vm) -> WindowSnapshot {
    let window = vm.frame_snapshot(1216, 876).unwrap().windows[0].snapshot.as_ref().clone();
    let told = vm.take_display_diagnostics();
    assert!(told.iter().all(|told| !told.contains("display-check")), "{told:?}");
    window
}

fn blocks(vm: &mut Vm) -> Vec<Block> { window(vm).blocks }

/// The text of each block shown after FORM.
fn texts(vm: &mut Vm, form: &str) -> Vec<String> {
    eval(vm, form);
    let window = window(vm);
    window.blocks.iter().map(|block| window.text.utf8[block.bytes.clone()].to_owned()).collect()
}

#[test]
fn a_block_carries_its_plist() {
    let mut vm = session();
    eval(&mut vm, r#"(insert (blk "one\n" :face 'blk-card))"#);
    let plain = window(&mut vm);
    let card = plain.blocks[0].face.expect("a face");
    assert_eq!(plain.faces[card.0 as usize].background, [0x10, 0x20, 0x30]);
    assert_eq!(plain.blocks, [Block { bytes: 0..4, depth: 0, face: Some(card), edge: false, rail: None, extent: Extent::Full, radius: 8.0, left: 0.0,
                                      inset_right: 0.0, bleed: (0.0, [0.0; 2]), room: BoxRoom::default(), columns: vec![], rule: None, open: [false; 2], selected: None }]);
    // Columns of ten pixels, or pixels in a list, as a `space' display's.
    eval(&mut vm, r#"(progn (erase-buffer) (insert (blk "one\n" :face '(:inherit blk-card :weight bold) :edge t :rail 'blk-rail :radius 3.5 :extent 'fit
                                                       :left 1.5 :inset-right '(7) :bleed '(14 . 6) :columns '(2 (35)) :rule 'blk-rail)))"#);
    let full = window(&mut vm);
    let block = &full.blocks[0];
    assert_eq!((block.edge, block.extent, block.radius.to_bits(), block.bleed), (true, Extent::Fit, 3.5f32.to_bits(), (14.0, [6.0; 2])));
    assert_eq!(block.columns, [20.0, 35.0]);
    eval(&mut vm, r#"(progn (erase-buffer) (insert (blk "one\n" :face 'blk-card :bleed '(0 -3 . 1))))"#);
    assert_eq!(window(&mut vm).blocks[0].bleed, (0.0, [-3.0, 1.0]));
    // One number is for every side.
    eval(&mut vm, r#"(progn (erase-buffer) (insert (blk "one\n" :face 'blk-card :bleed -2)))"#);
    assert_eq!(window(&mut vm).blocks[0].bleed, (-2.0, [-2.0; 2]));
    assert_eq!((block.left.to_bits(), block.inset_right.to_bits()), (15.0f32.to_bits(), 7.0f32.to_bits()));
    assert_eq!(full.faces[block.face.unwrap().0 as usize].weight, 700);
    assert_eq!([block.rail, block.rule].map(|face| full.faces[face.unwrap().0 as usize].foreground), [[255, 0, 0]; 2]);
}

#[test]
fn pieces_are_one_block_by_id_or_by_the_value_itself() {
    let mut vm = session();
    let card = ":face 'blk-card";
    // Values of their own with an `equal' id; the first piece's look.
    assert_eq!(texts(&mut vm, &format!(r#"(insert (blk "a" :id (list "k" 1) {card}) (blk "b" :id (list "k" 1) {card} :radius 1) (blk "c" :id 2 {card}))"#)), ["ab", "c"]);
    assert_eq!(blocks(&mut vm)[0].radius.to_bits(), 8.0f32.to_bits());
    // Without an id: one value in two pieces, and two equal ones.
    assert_eq!(texts(&mut vm, &format!(r#"(let ((v (list 'romacs-block {card}))) (erase-buffer)
        (insert (propertize "a" 'romacs-block v) (propertize "b" 'romacs-block v 'face 'bold) (blk "c" {card}) (blk "d" {card})))"#)), ["ab", "c", "d"]);
    // Text between two pieces of one id parts them.
    assert_eq!(texts(&mut vm, &format!(r#"(progn (erase-buffer) (insert (blk "a" :id 1 {card}) "-" (blk "b" :id 1 {card})))"#)), ["a", "b"]);
}

#[test]
fn blocks_nest_from_the_outermost_in() {
    let mut vm = session();
    let form = r#"(let* ((o '(romacs-block :id o :face blk-card)) (i '(romacs-block :id i :rail blk-rail)) (j '(romacs-block :id j :face blk-card)))
        (insert (propertize "a" 'romacs-block o) (propertize "b" 'romacs-block (list o i)) (propertize "c" 'romacs-block (list o j)) (propertize "d" 'romacs-block o)))"#;
    assert_eq!(texts(&mut vm, form), ["abcd", "b", "c"]);
    // Four deep, no deeper.
    let deep = r#"(progn (erase-buffer) (insert (propertize "x" 'romacs-block (mapcar (lambda (i) (list 'romacs-block :id i :face 'blk-card)) '(1 2 3 4 5 6)))))"#;
    assert_eq!(texts(&mut vm, deep).len(), 4);
}

#[test]
fn an_overlay_carries_a_block() {
    let mut vm = session();
    let form = r#"(progn (insert "abcdef") (setq ov (make-overlay 2 5)) (overlay-put ov 'romacs-block '(romacs-block :face blk-card)))"#;
    assert_eq!(texts(&mut vm, form), ["bcd"]);
    assert_eq!(texts(&mut vm, "(move-overlay ov 3 4)"), ["c"]);
    assert_eq!(texts(&mut vm, "(overlay-put ov 'romacs-block '(romacs-block :rail blk-rail :extent inline))"), ["c"]);
    assert_eq!(blocks(&mut vm)[0].extent, Extent::Inline);
    assert!(texts(&mut vm, "(delete-overlay ov)").is_empty());
}

/// A selection's box says which row it is on, whatever it looks like, and
/// shows what its value holds now.
#[test]
fn a_selection_says_which_row_it_is_on() {
    let mut vm = session();
    eval(&mut vm, r#"(progn (insert "one\ntwo\n") (setq ov (make-overlay 1 5))
        (defun blk-on (id &rest more) (overlay-put ov 'romacs-block (setq v `(romacs-block :id ,id :face blk-card ,@more :motion selection)))))"#);
    let mut on = |form: &str| { eval(&mut vm, form); let shown = blocks(&mut vm).remove(0); (shown.selected, shown.edge) };
    let one = on("(blk-on 'one)").0.expect("it is selected");
    assert_ne!(on("(blk-on 'two)").0, Some(one));
    assert_eq!(on("(blk-on 'one :edge t)"), (Some(one), true));
    assert_eq!(on("(plist-put (cdr v) :edge nil)"), (Some(one), false), "written in place");
    assert_ne!(on(r#"(blk-on '(list "a" 1))"#), on(r#"(blk-on '(list "a" 2))"#));
    assert_eq!(on("(overlay-put ov 'romacs-block '(romacs-block :id one :face blk-card :motion other))").0, None);
}

/// A selection does not hide its row's card, as another overlay's box does:
/// it lies in it, and the chips of the row lie on it.
#[test]
fn a_selection_lies_on_its_row_s_card() {
    let mut vm = session();
    eval(&mut vm, r#"(progn
        (insert (propertize "ab" 'romacs-block '((romacs-block :id card :rail blk-rail :face blk-card) (romacs-block :id chip :rail blk-rail)))
                (blk "cd\n" :id 'card :rail 'blk-rail :face 'blk-card) "ef\n")
        (setq ov (make-overlay 1 6)))"#);
    let mut found = |block: &str| {
        eval(&mut vm, &format!("(overlay-put ov 'romacs-block '(romacs-block :id row :face blk-card {block}))"));
        blocks(&mut vm).iter().map(|block| (block.bytes.clone(), block.depth, block.rail.is_some(), block.selected.is_some())).collect::<Vec<_>>()
    };
    assert_eq!(found(""), [(0..5, 0, false, false)]);
    assert_eq!(found(":motion selection"), [(0..5, 0, true, false), (0..5, 0, false, true), (0..2, 1, true, false)]);
}

/// Nor does it, or its glow, hide the tags of rows that have no card.
#[test]
fn a_selection_lies_under_the_tags_of_a_plain_row() {
    let mut vm = session();
    eval(&mut vm, r#"(progn
        (insert "a " (blk "tag" :rail 'blk-rail :extent 'inline) "\nb " (blk "tag" :rail 'blk-rail :extent 'inline) "\n")
        (overlay-put (make-overlay 1 7) 'romacs-block '(romacs-block :id row :face blk-card :motion selection)))"#);
    let found: Vec<_> = blocks(&mut vm).iter().map(|block| (block.bytes.clone(), block.depth, block.selected.is_some())).collect();
    assert_eq!(found, [(0..6, 0, true), (2..5, 1, false), (8..11, 1, false)]);
}

#[test]
fn hidden_text_takes_its_block_along() {
    let mut vm = session();
    let form = r#"(progn (setq buffer-invisibility-spec '(gone (folded . t)))
        (insert "x\n" (blk "one\ntwo\n" :face 'blk-card) "y\n"))"#;
    assert_eq!(texts(&mut vm, form), ["one\ntwo\n"]);
    assert_eq!(texts(&mut vm, "(put-text-property 3 7 'invisible 'gone)"), ["two\n"]);
    assert!(texts(&mut vm, "(put-text-property 3 11 'invisible 'gone)").is_empty());
    // An ellipsis stands for the text; nothing of it shows.
    assert!(texts(&mut vm, "(put-text-property 3 11 'invisible 'folded)").is_empty());
    assert_eq!(texts(&mut vm, "(put-text-property 7 11 'invisible nil)"), ["...two\n"]);
    // Text replaced by a string shows it.
    assert_eq!(texts(&mut vm, "(progn (put-text-property 3 11 'invisible nil) (put-text-property 3 11 'display \"new\"))"), ["new"]);
}

#[test]
fn a_box_with_hidden_fences_is_one_box_over_what_shows() {
    let mut vm = session();
    let form = r#"(progn (setq buffer-invisibility-spec '(fence))
        (insert "say\n" (blk "```c\nint a;\n`b` int;\n```\n" :id 1 :face 'blk-card) "end\n")
        (dolist (hidden '((5 . 10) (17 . 18) (19 . 20) (26 . 30))) (put-text-property (car hidden) (cdr hidden) 'invisible 'fence)))"#;
    assert_eq!(texts(&mut vm, form), ["int a;\nb int;\n"]);
    let shown = window(&mut vm);
    assert_eq!((shown.text.utf8.as_str(), shown.blocks[0].open), ("say\nint a;\nb int;\nend\n", [false; 2]));
    // From inside it, its first line scrolled off, and with the fences shown.
    eval(&mut vm, "(progn (goto-char 17) (set-window-start nil 17))");
    assert_eq!(blocks(&mut vm)[0].open, [true, false]);
    assert_eq!(texts(&mut vm, "(progn (setq buffer-invisibility-spec nil) (goto-char 1) (set-window-start nil 1))"), ["```c\nint a;\n`b` int;\n```\n"]);
}

#[test]
fn a_malformed_block_draws_nothing_and_signals_nothing() {
    let mut vm = session();
    for value in ["t", "5", "\"s\"", "'(other :face blk-card)", "'(romacs-block)", "'(romacs-block :face)", "'(romacs-block :id 1)", "'(romacs-block . 3)",
                  "'(romacs-block :face blk-card . 4)", "'((romacs-block :face blk-card :radius big))", "'(romacs-block :face blk-card :radius -1)",
                  "'(romacs-block :face blk-card :bleed wide)", "'(romacs-block :face blk-card :bleed (0 1 . x))", "'(romacs-block :face blk-card :left (a))", "'(romacs-block :face blk-card :extent wide)",
                  "(let ((v (list 'romacs-block :face 'blk-card))) (nconc v v))", "'(romacs-block . romacs-block)", "[romacs-block]"] {
        assert!(texts(&mut vm, &format!("(progn (erase-buffer) (insert (propertize \"ab\" 'romacs-block {value})) nil)")).is_empty(), "{value}");
    }
    // One bad level leaves the others.
    assert_eq!(texts(&mut vm, "(progn (erase-buffer) (insert (propertize \"ab\" 'romacs-block '(7 (romacs-block :face blk-card)))) nil)"), ["ab"]);
}

#[test]
fn an_edit_moves_shows_and_removes_a_block_at_once() {
    let mut vm = session();
    assert_eq!(texts(&mut vm, r#"(insert "x\ny\n" (blk "one\ntwo\n" :id 1 :face 'blk-card) "z\n")"#), ["one\ntwo\n"]);
    // Elsewhere, above and below; inside; and of the property alone.
    assert_eq!(texts(&mut vm, r#"(progn (goto-char 1) (insert "above\n"))"#), ["one\ntwo\n"]);
    assert_eq!(texts(&mut vm, r#"(progn (goto-char (point-max)) (insert "below\n"))"#), ["one\ntwo\n"]);
    assert_eq!(texts(&mut vm, r#"(progn (search-backward "two") (insert (blk "new\n" :id 1 :face 'blk-card)))"#), ["one\nnew\ntwo\n"]);
    assert_eq!(texts(&mut vm, r#"(progn (goto-char 1) (search-forward "one\n") (with-silent-modifications (remove-text-properties (point) (point-max) '(romacs-block))))"#), ["one\n"]);
    assert_eq!(texts(&mut vm, "(with-silent-modifications (put-text-property (- (point) 4) (point) 'romacs-block '(romacs-block :face blk-card :radius 2)))"), ["one\n"]);
    assert_eq!(blocks(&mut vm)[0].radius.to_bits(), 2.0f32.to_bits());
    // A value written in place, as a face list's may be.
    eval(&mut vm, "(progn (setq v (list 'romacs-block :face 'blk-card :radius 3)) (put-text-property (- (point) 4) (point) 'romacs-block v))");
    assert_eq!(blocks(&mut vm)[0].radius.to_bits(), 3.0f32.to_bits());
    eval(&mut vm, "(plist-put (cdr v) :radius 4)");
    assert_eq!(blocks(&mut vm)[0].radius.to_bits(), 4.0f32.to_bits());
    assert!(texts(&mut vm, "(remove-text-properties 1 (point-max) '(romacs-block))").is_empty());
}

#[test]
fn another_value_put_in_a_list_of_blocks_parts_them() {
    // Without an id two pieces are one box by the value itself, so an equal
    // one in its place is another box: with only symbols in it, and with
    // a string.
    for face in ["'blk-card", "(list :background \"#102030\")"] {
        let mut vm = session();
        let form = format!(r#"(progn (setq v (list 'romacs-block :face {face}) w (list v))
            (insert (propertize "one\n" 'romacs-block v) (propertize "two\n" 'romacs-block w)))"#);
        assert_eq!(texts(&mut vm, &form), ["one\ntwo\n"]);
        assert_eq!(texts(&mut vm, "(setcar w (copy-sequence v))"), ["one\n", "two\n"], "{face}");
        assert_eq!(texts(&mut vm, "(setcar w v)"), ["one\ntwo\n"], "{face}");
    }
}

#[test]
fn a_size_past_any_screen_loses_its_box_alone() {
    let mut vm = session();
    for size in ["1.0e100", "3.0e38", "1.0e+INF", "0.0e+NaN", "(expt 10 80)"] {
        for given in [format!(":radius {size}"), format!(":bleed (cons {size} 0)"), format!(":bleed (cons 0 {size})"), format!(":left {size}"),
                      format!(":left (list {size})"), format!(":inset-right {size}"), format!(":inset-right (list {size})")] {
            let form = format!(r#"(progn (erase-buffer) (insert (blk "bad\n" :id 1 :face 'blk-card {given}) (blk "good\n" :id 2 :face 'blk-card)) nil)"#);
            assert_eq!(texts(&mut vm, &form), ["good\n"], "{given}");
            let shown = window(&mut vm);
            assert!(romacs_layout_input::blocks_fit(&shown.blocks, &shown.text.utf8, shown.faces.len()), "{given}");
        }
    }
}

#[test]
fn a_malformed_piece_joins_no_box_of_its_id() {
    let mut vm = session();
    let bad = ":id 1 :face 'blk-card :radius 'big";
    let good = ":id 1 :face 'blk-card";
    let three = |a: &str, b: &str, c: &str| format!(r#"(progn (erase-buffer) (insert (blk "a\n" {a}) (blk "b\n" {b}) (blk "c\n" {c})) nil)"#);
    assert_eq!(texts(&mut vm, &three(good, bad, good)), ["a\n", "c\n"]);
    assert_eq!(texts(&mut vm, &three(bad, good, bad)), ["b\n"]);
    // Nor past the window's start and its end.
    let form = format!(r#"(progn (erase-buffer) (insert (blk "bad\n" {bad}) (blk (mapconcat #'number-to-string (number-sequence 1 400) "\n") {good}))
        (goto-char 5) (set-window-start nil 5))"#);
    eval(&mut vm, &form);
    assert_eq!(blocks(&mut vm)[0].open, [false, true]);
    eval(&mut vm, "(let ((end (progn (redisplay t) (goto-char 5) (forward-line 200) (point)))) (goto-char 5) (setq cut end))");
    let shown = window(&mut vm);
    let past = shown.blocks[0].bytes.end + 5;
    eval(&mut vm, &format!("(put-text-property {past} (point-max) 'romacs-block (list 'romacs-block {bad}))"));
    assert_eq!(blocks(&mut vm)[0].open, [false, false]);
}

#[test]
fn hidden_blocks_part_nothing_and_leave_no_trace() {
    let mut vm = session();
    let form = r#"(progn (setq buffer-invisibility-spec '(gone (folded . t)))
        (insert (blk "a\n" :id 1 :face 'blk-card))
        (dotimes (i 20) (insert (blk "hidden\n" :id (list i) :face 'blk-card)))
        (insert "bare\n" (blk "z\n" :id 1 :face 'blk-card) "end\n")
        (setq ov (make-overlay 3 148)) (overlay-put ov 'invisible 'gone))"#;
    // What shows side by side is one box, whatever is hidden between.
    assert_eq!(texts(&mut vm, form), ["a\nz\n"]);
    // An ellipsis goes with the text after it.
    assert_eq!(texts(&mut vm, "(overlay-put ov 'invisible 'folded)"), ["a\n...z\n"]);
    // A string shown in place of hidden text's neighbour keeps its box.
    assert_eq!(texts(&mut vm, "(progn (overlay-put ov 'invisible 'gone) (put-text-property 148 150 'display \"Z\"))"), ["a\nZ"]);
    // Shown again, each has its own.
    assert_eq!(texts(&mut vm, "(delete-overlay ov)").len(), 22);
}

#[test]
fn a_box_goes_on_past_the_window_by_what_is_not_hidden_there() {
    let mut vm = session();
    // The window starts after a hidden fence of the box: nothing of the
    // box shows above, then its line above does.
    let form = r#"(progn (setq buffer-invisibility-spec '(gone)) (insert "say\n" (blk "\u00e9```\none\n```\ntwo\n" :id 1 :face 'blk-card) "end\n")
        (put-text-property 5 10 'invisible 'gone) (put-text-property 14 18 'invisible 'gone) (goto-char 10) (set-window-start nil 10))"#;
    eval(&mut vm, form);
    assert_eq!(texts(&mut vm, "nil"), ["one\ntwo\n"]);
    assert_eq!(blocks(&mut vm)[0].open, [false, false]);
    eval(&mut vm, "(progn (goto-char 18) (set-window-start nil 18))");
    assert_eq!(blocks(&mut vm)[0].open, [true, false]);
    // The fence above, of no box: it parts the two once it shows.
    eval(&mut vm, "(remove-text-properties 14 18 '(romacs-block nil))");
    assert_eq!(blocks(&mut vm)[0].open, [true, false]);
    eval(&mut vm, "(remove-text-properties 14 18 '(invisible nil))");
    assert_eq!(blocks(&mut vm)[0].open, [false, false]);
}

#[test]
fn a_window_started_inside_a_block_says_it_goes_on() {
    let mut vm = session();
    eval(&mut vm, r#"(progn (insert (blk (mapconcat #'number-to-string (number-sequence 1 400) "\n") :id 1 :face 'blk-card))
                            (goto-char (point-min)) (set-window-start nil (point-min)))"#);
    assert_eq!(blocks(&mut vm)[0].open, [false, true]);
    eval(&mut vm, "(progn (goto-char (point-min)) (forward-line 100) (set-window-start nil (point)))");
    let middle = blocks(&mut vm);
    assert_eq!((middle.len(), middle[0].open), (1, [true, true]));
    // A block of another id ends right above it.
    eval(&mut vm, "(put-text-property (point) (point-max) 'romacs-block '(romacs-block :id 2 :face blk-card))");
    assert_eq!(blocks(&mut vm)[0].open, [false, true]);
}

#[test]
fn a_theme_recolours_a_block_with_no_edit() {
    let mut vm = session();
    eval(&mut vm, r#"(insert (blk "one\n" :face 'blk-card))"#);
    blocks(&mut vm);
    eval(&mut vm, "(set-face-attribute 'blk-card nil :background \"#aabbcc\")");
    let shown = window(&mut vm);
    assert_eq!(shown.faces[shown.blocks[0].face.unwrap().0 as usize].background, [0xaa, 0xbb, 0xcc]);
}

#[test]
fn the_minibuffer_s_strings_move_its_blocks() {
    let mut vm = session();
    eval(&mut vm, r#"(with-current-buffer (window-buffer (minibuffer-window)) (erase-buffer)
        (insert "ab" (blk "cd" :face 'blk-card) "ef") (overlay-put (make-overlay 2 3) 'after-string "+++"))"#);
    let frame = vm.frame_snapshot(1216, 876).unwrap();
    let mini = &frame.windows.last().unwrap().snapshot;
    assert_eq!(mini.text.utf8, "ab+++cdef");
    assert!(mini.text.utf8[mini.blocks[0].bytes.clone()].ends_with("cd"));
}

#[test]
fn a_block_changes_no_measure_of_the_text() {
    let mut vm = session();
    let measures = "(prin1-to-string (list (window-text-pixel-size) (posn-at-point 20) (window-end nil t) (progn (goto-char 1) (vertical-motion 3) (point))
        (string-pixel-width (buffer-substring 1 40))))";
    eval(&mut vm, r#"(insert (mapconcat #'identity (make-list 60 "some words\n") " words and "))"#);
    vm.frame_snapshot(1216, 876).unwrap();
    let plain = eval(&mut vm, measures);
    eval(&mut vm, "(put-text-property 5 300 'romacs-block '((romacs-block :face blk-card :rail blk-rail :left 3 :bleed (20 . 20)) (romacs-block :face blk-rail :edge t :extent fit)))");
    assert_eq!(blocks(&mut vm).len(), 2);
    assert_eq!(eval(&mut vm, measures), plain);
}
