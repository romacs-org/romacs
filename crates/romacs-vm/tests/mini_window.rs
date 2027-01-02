//! The mini-window's display (display.rs, `display/mini_window.rs`): its buffer with
//! the overlay strings xdisp.c delivers there, and the height
//! `resize_mini_window` gives it. An 800x400 frame of 20-pixel lines: the
//! default `max-mini-window-height` 0.25 allows five lines.
use romacs_vm::Vm;
include!("support/eval.rs");

const LINE: u32 = 20;

fn vm() -> Vm {
    let mut vm = Vm::new();
    vm.set_frame_geometry(800, 400, LINE, 10).unwrap();
    vm
}

fn eval(vm: &mut Vm, source: &str) -> String {
    eval_display(vm, source).unwrap_or_else(|error| format!("VM-ERROR {error}"))
}

/// Show TEXT in the mini-window's buffer, with point at its end.
fn show(vm: &mut Vm, text: &str) {
    eval(vm, &format!("(let ((old (current-buffer)))
        (set-buffer (window-buffer (minibuffer-window))) (erase-buffer) (insert {}) (set-buffer old))",
        serde_json::to_string(text).unwrap()));
}

/// The mini-window's (text, height, point byte, start byte) and the root's height.
fn mini(vm: &mut Vm) -> (String, u32, usize, usize, u32) {
    let frame = vm.frame_snapshot(800, 400).unwrap();
    let mini = &frame.windows.last().unwrap().snapshot;
    let root: u32 = frame.windows[..frame.windows.len() - 1].iter().map(|w| w.snapshot.height).max().unwrap();
    (mini.text.utf8.clone(), mini.height, mini.point_byte, mini.start_byte, root)
}

#[test]
fn echo_area_fits_its_lines_within_the_maximum() {
    let mut vm = vm();
    eval(&mut vm, "(setq resize-mini-windows 'grow-only)");
    show(&mut vm, "a\nb\nc");
    let (_, height, _, start, root) = mini(&mut vm);
    assert_eq!((height, start, root), (3 * LINE, 0, 400 - 3 * LINE), "three lines, the root shrinks");
    // Nine lines take the five allowed; ad hoc scrolling shows the end.
    show(&mut vm, "1\n2\n3\n4\n5\n6\n7\n8\n9");
    let (text, height, _, start, _) = mini(&mut vm);
    assert_eq!((height, &text[start..]), (5 * LINE, "5\n6\n7\n8\n9"));
    // The echo area fits exactly: one line again, from the beginning.
    show(&mut vm, "x");
    let (_, height, _, start, _) = mini(&mut vm);
    assert_eq!((height, start), (LINE, 0));
    // An integer maximum counts lines.
    eval(&mut vm, "(setq max-mini-window-height 2)");
    show(&mut vm, "a\nb\nc");
    assert_eq!(mini(&mut vm).1, 2 * LINE);
}

#[test]
fn nil_never_resizes_and_t_always_fits() {
    let mut vm = vm();
    eval(&mut vm, "(setq resize-mini-windows nil)");
    show(&mut vm, "a\nb\nc");
    assert_eq!(mini(&mut vm).1, LINE);
    eval(&mut vm, "(setq resize-mini-windows t)");
    assert_eq!(mini(&mut vm).1, 3 * LINE);
    show(&mut vm, "a");
    assert_eq!(mini(&mut vm).1, LINE);
}

#[test]
fn an_active_minibuffer_only_grows_until_it_empties() {
    let mut vm = vm();
    // minibuf.c minibuf_level, as the Lisp half of read-from-minibuffer keeps it.
    eval(&mut vm, "(setq resize-mini-windows 'grow-only romacs--minibuf-level 1)");
    show(&mut vm, "a\nb\nc");
    assert_eq!(mini(&mut vm).1, 3 * LINE);
    show(&mut vm, "a");
    assert_eq!(mini(&mut vm).1, 3 * LINE, "grow-only keeps the height");
    show(&mut vm, "");
    assert_eq!(mini(&mut vm).1, LINE, "an empty minibuffer shrinks");
}

#[test]
fn overlay_tabs_reach_layout_with_the_raw_bytes_before_them() {
    let mut vm = vm();
    eval(&mut vm, r#"(let ((old (current-buffer)))
        (set-buffer (window-buffer (minibuffer-window)))
        (insert (string-to-multibyte (unibyte-string 255 255 255 255)))
        (overlay-put (make-overlay (point) (point)) 'after-string "\tX")
        (set-buffer old))"#);
    let frame = vm.frame_snapshot(800, 400).unwrap();
    let text = &frame.windows.last().unwrap().snapshot.text;
    assert_eq!(text.raw.len(), 4);
    assert!(text.utf8.ends_with("\tX"));
}

#[test]
fn overlay_strings_show_with_their_faces_and_cursor() {
    let mut vm = vm();
    eval(&mut vm, "(setq resize-mini-windows 'grow-only)");
    show(&mut vm, "M-x fi");
    // icomplete's shape: before-string at the start, after-string at point
    // whose first character asks for the cursor, a face list on a candidate.
    eval(&mut vm, "(let ((old (current-buffer)))
        (set-buffer (window-buffer (minibuffer-window)))
        (let ((o (make-overlay (point-min) (point-max))) (s (concat \" \" \"\\nfind-file\\nfill\")))
          (put-text-property 0 1 'cursor t s)
          (put-text-property 2 11 'face '(mode-line default) s)
          (overlay-put o 'before-string \"1/2 \")
          (overlay-put o 'after-string s))
        (goto-char (point-max)) (set-window-point (minibuffer-window) (point)) (set-buffer old))");
    let (text, height, point, start, _) = mini(&mut vm);
    assert_eq!(text, "1/2 M-x fi \nfind-file\nfill");
    assert_eq!((height, start), (3 * LINE, 0));
    assert_eq!(point, "1/2 M-x fi".len(), "the cursor property puts point before the string");
    let frame = vm.frame_snapshot(800, 400).unwrap();
    let snapshot = &frame.windows.last().unwrap().snapshot;
    let face_at = |byte: usize| snapshot.face_runs_face(byte);
    assert_ne!(face_at(text.find("find-file").unwrap()), 0, "the face list merges to a face of its own");
    assert_eq!(face_at(text.find("fill").unwrap()), 0);
    // A layout's end, a display byte inside the after-string, is the
    // string's buffer position: the window shows its buffer to the end.
    let id = snapshot.id;
    vm.display_apply_layout(&[romacs_vm::WindowEnd { publication: frame.windows.last().unwrap().publication, id, end: text.find("fill").unwrap(), visible_end: 0, body_height: 0.0, rows: vec![], visual_spans: vec![], origin_y: 0.0, point: None }]).unwrap();
    assert_eq!(eval(&mut vm, "(with-current-buffer (window-buffer (minibuffer-window))
        (list (window-end (minibuffer-window)) (point-max)))"), "(7 7)");
    // Without a cursor property point follows the string.
    eval(&mut vm, "(let ((old (current-buffer)))
        (set-buffer (window-buffer (minibuffer-window)))
        (let ((o (car (overlays-in (point-min) (point-max)))))
          (overlay-put o 'after-string \"[x]\") (overlay-put o 'before-string nil))
        (set-buffer old))");
    let (text, _, point, _, _) = mini(&mut vm);
    assert_eq!((text.as_str(), point), ("M-x fi[x]", "M-x fi[x]".len()));
}

trait FaceAt {
    fn face_runs_face(&self, byte: usize) -> u32;
}
impl FaceAt for romacs_layout_input::WindowSnapshot {
    fn face_runs_face(&self, byte: usize) -> u32 {
        self.text.face_runs.iter().find(|r| r.bytes.contains(&byte)).map_or(0, |r| r.face.0)
    }
}

/// xdisp.c `resize_mini_window` counts display lines: a line wider than a
/// row continues on the next one, as a long prompt does. Without fringes a
/// row of the 80-column window holds 79 columns, its last showing the
/// continuation glyph. Ad hoc scrolling then starts at the text line from
/// which the rest fits.
#[test]
fn a_line_wider_than_the_window_takes_its_continuation_lines() {
    let mut vm = vm();
    eval(&mut vm, "(setq resize-mini-windows 'grow-only)");
    show(&mut vm, &"x".repeat(150));
    assert_eq!(mini(&mut vm).1, 2 * LINE, "150 columns in rows of 79 take two lines");
    show(&mut vm, "");
    show(&mut vm, &"y".repeat(79));
    assert_eq!(mini(&mut vm).1, LINE, "a row's width is one line");
    show(&mut vm, &"y".repeat(80));
    assert_eq!(mini(&mut vm).1, 2 * LINE, "the window's width continues");
    let long = format!("a\nb\n{}\nc", "z".repeat(170));
    show(&mut vm, &long);
    let (text, height, _, start, _) = mini(&mut vm);
    assert_eq!((height, &text[start..]), (5 * LINE, &long[2..]), "b, the three-line text line and c fit");
}

/// Text the mini-window hides takes no row, for as long as it is hidden, by
/// text or by an overlay, and a row past it starts where its text does. An
/// overlay string beside it counts where it is drawn.
#[test]
fn hidden_text_gives_its_rows_back() {
    let mut vm = vm();
    eval(&mut vm, "(setq resize-mini-windows t)");
    let mut check = |text: &str, forms: &str, drawn: &str, rows: u32| {
        show(&mut vm, "");
        show(&mut vm, text);
        let done = eval(&mut vm, &format!("(with-current-buffer (window-buffer (minibuffer-window))
            (let ((os (overlays-in 1 (point-max)))) (while os (delete-overlay (car os)) (setq os (cdr os)))) (set (make-local-variable 'buffer-invisibility-spec) '(t (more . t)))
            (put-text-property 1 2 'display \"a\")
            (defun hide (from to how &rest props)
              (let ((o (make-overlay from to))) (overlay-put o 'invisible how) (while props (overlay-put o (car props) (car (cdr props))) (setq props (cdr (cdr props))))))
            {forms} 'done)"));
        assert_eq!(done, "done", "{forms}");
        let (shown, height, _, start, _) = mini(&mut vm);
        assert_eq!((shown.as_str(), height), (drawn, rows * LINE), "{forms}");
        shown[start..].to_owned()
    };
    let wide = format!("a{}b", "x".repeat(150));
    let long = "x".repeat(150);
    check(&wide, "nil", &wide, 2);
    check(&wide, "(put-text-property 2 152 'invisible t)", "ab", 1);
    check(&wide, "(hide 2 152 t)", "ab", 1);
    check(&wide, "(hide 2 152 'no)", &wide, 2);
    check(&wide, "(hide 2 152 t 'window (selected-window))", &wide, 2);
    check("a\nb\nc", "(put-text-property 2 3 'invisible t)", "ab\nc", 2);
    let cut = format!("a{}\nb", "x".repeat(77));
    check(&cut, "(put-text-property 79 80 'invisible 'more)", &format!("a{}...b", "x".repeat(77)), 2);
    // Strings at a hidden stretch: inside it, at both its ends, its own.
    check(&wide, "(hide 2 152 t 'before-string \"1\\n\" 'after-string \"2\\n\") (hide 50 60 nil 'before-string \"3\\n\")", "a1\n2\nb", 3);
    check(&wide, "(put-text-property 2 152 'invisible t) (hide 2 9 nil 'before-string \"1\\n\" 'after-string \"2\\n\")", "a1\nb", 2);
    // A replacement shows where text is hidden too, whichever has either.
    let lines = "a\nb\nc\nd\ne\nf";
    let replaced = "\"\\nb\\nc\\nd\\ne\\n\"";
    for forms in [
        format!("(put-text-property 2 11 'invisible t) (put-text-property 2 11 'display {replaced})"),
        format!("(put-text-property 2 11 'invisible t) (overlay-put (make-overlay 2 11) 'display {replaced})"),
        format!("(hide 2 11 t 'display {replaced})"),
    ] {
        check(lines, &forms, lines, 5);
    }
    check(&wide, "(put-text-property 2 152 'invisible t) (put-text-property 2 152 'display \"-\")", "a-b", 1);
    // Taller than the maximum: the last five rows, from the right byte.
    let tail = check(&format!("a{long}\n1\n2\n3\n4\n5"), "(put-text-property 2 152 'invisible t) (hide 153 155 t)", "a\n2\n3\n4\n5", 5);
    assert_eq!(tail, "a\n2\n3\n4\n5");
    let tail = check(&format!("a\n{long}\n1\n2\n3\n4\n5"), "(put-text-property 3 153 'invisible t)", "a\n\n1\n2\n3\n4\n5", 5);
    assert_eq!(tail, "1\n2\n3\n4\n5");
    // A narrowed buffer has room for all of its text.
    check("a\nb\nc\nd", "(put-text-property 4 5 'invisible t) (narrow-to-region 3 8) (set-window-point (minibuffer-window) 8)", "a\nb\nc\nd", 4);
    // Text with nothing of its own but characters shows what an overlay hides.
    check(&wide, "(remove-text-properties 1 2 '(display)) (hide 2 152 t)", &wide, 2);
    eval(&mut vm, "(with-current-buffer (window-buffer (minibuffer-window)) (let ((os (overlays-in 1 (point-max)))) (while os (delete-overlay (car os)) (setq os (cdr os)))) (kill-local-variable 'buffer-invisibility-spec))");
}

/// Under `word-wrap` the mini-window counts the rows its text breaks
/// into at words, as layout paints them: a word that would pass a row's
/// end starts the next.
#[test]
fn word_wrap_counts_the_rows_broken_at_words() {
    let mut vm = vm();
    eval(&mut vm, "(setq resize-mini-windows t)");
    let text = format!("{} {} {}", "x".repeat(70), "y".repeat(70), "z".repeat(15));
    show(&mut vm, &text);
    assert_eq!(mini(&mut vm).1, 2 * LINE, "157 columns continue in two rows of 79");
    eval(&mut vm, "(with-current-buffer (window-buffer (minibuffer-window)) (set (make-local-variable 'word-wrap) t))");
    show(&mut vm, "");
    show(&mut vm, &text);
    assert_eq!(mini(&mut vm).1, 3 * LINE, "each word starts the row it does not fit");
    eval(&mut vm, "(with-current-buffer (window-buffer (minibuffer-window)) (kill-local-variable 'word-wrap))");
}

/// Without fringes a row keeps room for the continuation glyph its
/// display table sets, as wide as that glyph: a two-column one leaves 78.
#[test]
fn a_rows_end_keeps_the_width_of_its_continuation_glyph() {
    let mut vm = vm();
    eval(&mut vm, "(setq resize-mini-windows t)");
    show(&mut vm, &"y".repeat(79));
    assert_eq!(mini(&mut vm).1, LINE, "79 columns beside a one-column `\\'");
    eval(&mut vm, "(put 'display-table 'char-table-extra-slots 18)
                   (with-current-buffer (window-buffer (minibuffer-window))
                     (set (make-local-variable 'buffer-display-table) (make-char-table 'display-table))
                     (set-char-table-extra-slot buffer-display-table 1 ?界))");
    show(&mut vm, "");
    show(&mut vm, &"y".repeat(79));
    assert_eq!(mini(&mut vm).1, 2 * LINE, "a two-column glyph leaves 78");
    eval(&mut vm, "(with-current-buffer (window-buffer (minibuffer-window)) (kill-local-variable 'buffer-display-table))");
}

/// Character cells whose font "Wide" advances two and "Tall" is twice as
/// tall; any other advances a pixel less than the frame's column, as one
/// rounded otherwise does.
struct Fonts(romacs_layout::LayoutEngine);

impl romacs_vm::LayoutHost for Fonts {
    fn measure(&mut self, input: &romacs_layout_input::MeasureInput, columns: &dyn romacs_layout_input::Columns) -> Result<romacs_layout_input::Measured, String> {
        let mut measured = self.0.measure(input, columns)?;
        let family = input.faces[0].family.as_str();
        for (advance, _) in &mut measured.glyphs { *advance = if family == "Wide" { *advance * 2 } else { *advance - 1 } }
        if family == "Tall" { for height in &mut measured.face_heights { *height *= 2; } }
        Ok(measured)
    }
    fn lay_out(&mut self, frame: &romacs_layout_input::FrameSnapshot, columns: &dyn romacs_layout_input::Columns) -> Result<Vec<romacs_vm::WindowEnd>, String> { self.0.lay_out(frame, columns) }
    fn query(&mut self, view: &dyn romacs_layout_input::TextView, ctx: &romacs_layout_input::WindowCtx<'_>, columns: &dyn romacs_layout_input::Columns, query: romacs_layout_input::Query) -> Result<romacs_layout_input::Reply, String> {
        let mut reply = self.0.query(view, ctx, columns, query)?;
        // A fallback font extending four pixels above the ordinary baseline.
        if let romacs_layout_input::Reply::RowsBetween(span) = &mut reply {
            let mut chunks = Vec::new();
            span.height = 0.0;
            for row in &mut span.rows {
                chunks.clear();
                view.slices(row.start..view.newline_after(row.start, view.bounds().end).unwrap_or(view.bounds().end), &mut chunks);
                if chunks.iter().any(|part| matches!(part, romacs_layout_input::Slice::Utf8(s) if !s.is_ascii())) {
                    row.height += 4.0;
                }
                row.y = span.height;
                span.height += row.height;
            }
        }
        Ok(reply)
    }
}

#[test]
fn fallback_height_belongs_only_to_the_rows_using_it() {
    let mut vm = vm();
    vm.set_layout_host(Some(Box::new(Fonts(romacs_layout::LayoutEngine::cells(LINE, 10)))));
    eval(&mut vm, "(setq resize-mini-windows t)");
    for (text, height) in [("書名 title: ", 24), ("Pick: 🙂", 24), ("First line\n書名 title: ", 44), ("Pick: ", 20)] {
        show(&mut vm, text);
        assert_eq!(mini(&mut vm).1, height, "{text}");
    }
}

#[test]
fn a_pixel_space_in_the_count_preserves_the_input_cursor() {
    let mut vm = vm();
    vm.set_layout_host(Some(Box::new(Fonts(romacs_layout::LayoutEngine::cells(LINE, 10)))));
    let input = "Pick: 🙂";
    show(&mut vm, input);
    eval(&mut vm, r#"(with-current-buffer (window-buffer (minibuffer-window))
        (set-window-point (minibuffer-window) (point-max))
        (overlay-put (make-overlay (point-min) (point-max)) 'after-string
          (concat (propertize " " 'cursor t) (propertize " " 'display '(space :width (16))) "1/2")))"#);
    let frame = vm.frame_snapshot(800, 400).unwrap();
    let mini = &frame.windows.last().unwrap().snapshot;
    assert_eq!(mini.point_byte, input.len());
    assert_eq!(mini.stretches.len(), 1);
    assert_eq!(mini.stretches[0].byte, input.len() + 1);
    assert!(matches!(mini.stretches[0].width, romacs_layout_input::StretchWidth::Width { width: 16, .. }));
}

/// Have the minibuffer's buffer in the font FAMILY.
fn in_font(vm: &mut Vm, family: &str) {
    eval(vm, &format!("(with-current-buffer (window-buffer (minibuffer-window)) (set (make-local-variable 'face-remapping-alist) '((default :family \"{family}\"))))"));
}

/// Have it in the frame's font again.
fn plain(vm: &mut Vm) {
    eval(vm, "(with-current-buffer (window-buffer (minibuffer-window)) (kill-local-variable 'face-remapping-alist))");
}

/// A row holds what its buffer's own font lets it, though that is as tall
/// as the frame's, and in the frame's font the frame's columns.
#[test]
fn a_rows_columns_are_as_wide_as_its_buffers_font() {
    let mut vm = vm();
    vm.set_layout_host(Some(Box::new(Fonts(romacs_layout::LayoutEngine::cells(LINE, 10)))));
    eval(&mut vm, "(setq resize-mini-windows t)");
    show(&mut vm, &"y".repeat(82));
    assert_eq!(mini(&mut vm).1, 2 * LINE, "82 of the frame's columns pass its 80");
    show(&mut vm, &"y".repeat(60));
    assert_eq!(mini(&mut vm).1, LINE);
    in_font(&mut vm, "Wide");
    assert_eq!(mini(&mut vm).1, 2 * LINE, "60 twice as wide do not fit");
}

/// An active minibuffer keeps the pixels it grew to when its text gets
/// another size, within the maximum, and shows the end that fits in them.
#[test]
fn a_grown_minibuffer_keeps_its_pixels_as_its_text_is_zoomed() {
    let mut vm = vm();
    vm.set_layout_host(Some(Box::new(Fonts(romacs_layout::LayoutEngine::cells(LINE, 10)))));
    eval(&mut vm, "(setq resize-mini-windows 'grow-only romacs--minibuf-level 1)");
    show(&mut vm, "1\n2\n3\n4\n5");
    assert_eq!(mini(&mut vm).1, 5 * LINE);
    in_font(&mut vm, "Tall");
    let (text, height, _, start, _) = mini(&mut vm);
    assert_eq!((height, &text[start..]), (5 * LINE, "4\n5"), "two rows twice as tall fit in the maximum");
    plain(&mut vm);
    let (_, height, _, start, _) = mini(&mut vm);
    assert_eq!((height, start), (5 * LINE, 0));
    // One row twice as tall, then as before: it keeps what it grew to.
    show(&mut vm, "");
    assert_eq!(mini(&mut vm).1, LINE);
    show(&mut vm, "1");
    in_font(&mut vm, "Tall");
    assert_eq!(mini(&mut vm).1, 2 * LINE);
    plain(&mut vm);
    assert_eq!(mini(&mut vm).1, 2 * LINE, "no shorter while it is read in");
}

/// Only what a prompt grew to stays: one read after a long message, or over
/// a prompt fitted to larger text, is as tall as it is.
#[test]
fn a_prompt_keeps_no_height_another_text_was_fitted_to() {
    let mut vm = vm();
    vm.set_layout_host(Some(Box::new(Fonts(romacs_layout::LayoutEngine::cells(LINE, 10)))));
    eval(&mut vm, "(setq resize-mini-windows 'grow-only)");
    show(&mut vm, "a\nb\nc");
    assert_eq!(mini(&mut vm).1, 3 * LINE);
    eval(&mut vm, "(setq romacs--minibuf-level 1)");
    show(&mut vm, "M-x ");
    assert_eq!(mini(&mut vm).1, LINE);
    eval(&mut vm, "(setq resize-mini-windows t)");
    in_font(&mut vm, "Tall");
    assert_eq!(mini(&mut vm).1, 2 * LINE);
    eval(&mut vm, "(setq resize-mini-windows 'grow-only)");
    plain(&mut vm);
    assert_eq!(mini(&mut vm).1, LINE);
}

/// Nor does a prompt keep what one read inside it grew to.
#[test]
fn a_prompt_keeps_no_height_an_inner_one_grew_to() {
    let mut vm = vm();
    eval(&mut vm, "(setq resize-mini-windows 'grow-only romacs--minibuf-level 1)");
    show(&mut vm, "M-x ");
    assert_eq!(mini(&mut vm).1, LINE);
    eval(&mut vm, "(setq romacs--minibuf-level 2)");
    show(&mut vm, "a\nb\nc");
    assert_eq!(mini(&mut vm).1, 3 * LINE);
    eval(&mut vm, "(setq romacs--minibuf-level 1)");
    show(&mut vm, "M-x ");
    assert_eq!(mini(&mut vm).1, LINE);
}

/// A height given by hand is kept to the pixel by the prompt it was given
/// to, and by no later one.
#[test]
fn a_height_given_by_hand_is_the_open_prompts() {
    let mut vm = vm();
    let taller = "(let* ((mini (minibuffer-window)) (root (frame-root-window)))
        (set-window-new-pixel root (- (window-pixel-height root) 30))
        (set-window-new-pixel mini (+ (window-pixel-height mini) 30))
        (resize-mini-window-internal mini) (window-pixel-height mini))";
    eval(&mut vm, "(setq resize-mini-windows 'grow-only)");
    show(&mut vm, "");
    assert_eq!(mini(&mut vm).1, LINE);
    assert_eq!(eval(&mut vm, taller), "50");
    eval(&mut vm, "(setq romacs--minibuf-level 1)");
    show(&mut vm, "M-x ");
    assert_eq!(mini(&mut vm).1, LINE, "given before it was read");
    assert_eq!(eval(&mut vm, taller), "50");
    assert_eq!(mini(&mut vm).1, 50);
}

/// The frame's line changes under a prompt whose own font stays as it is.
#[test]
fn a_prompt_fits_its_rows_again_once_the_frames_line_changes() {
    let mut vm = vm();
    vm.set_layout_host(Some(Box::new(Fonts(romacs_layout::LayoutEngine::cells(LINE, 10)))));
    eval(&mut vm, "(setq resize-mini-windows 'grow-only romacs--minibuf-level 1)");
    in_font(&mut vm, "Tall");
    show(&mut vm, "M-x ");
    assert_eq!(mini(&mut vm).1, 2 * LINE);
    vm.set_frame_geometry(800, 400, 25, 10).unwrap();
    assert_eq!(mini(&mut vm).1, 2 * LINE);
}

/// Ad hoc scrolling starts at the screen row that shows the last
/// `max-mini-window-height' rows, a continuation row of a long text line
/// too. Pinned GNU 32.0.50 in an 80x24 tty (-nw -Q, `read-string' with
/// these contents, max-mini-window-height 3): window-start 317 for 500
/// x's, 80 for 170 x's then "\nc"; the window 3 lines high.
#[test]
fn ad_hoc_scrolling_starts_at_a_screen_row() {
    let mut vm = vm();
    eval(&mut vm, "(setq resize-mini-windows 'grow-only max-mini-window-height 3)");
    show(&mut vm, &"x".repeat(500));
    let (_, height, _, start, _) = mini(&mut vm);
    assert_eq!((height, start + 1), (3 * LINE, 317));
    show(&mut vm, "");
    show(&mut vm, &format!("{}\nc", "x".repeat(170)));
    let (_, height, _, start, _) = mini(&mut vm);
    assert_eq!((height, start + 1), (3 * LINE, 80));
}

/// `read_minibuf_unwind` (minibuf.c:1197): leaving the outermost minibuffer
/// resizes the mini-window at once, so the command's next prompt grows
/// from one line rather than keeping the height the last prompt grew to.
#[test]
fn leaving_the_minibuffer_shrinks_the_mini_window_at_once() {
    let mut vm = vm();
    eval(&mut vm, "(setq resize-mini-windows 'grow-only romacs--minibuf-level 1)");
    show(&mut vm, "a\nb\nc");
    assert_eq!(mini(&mut vm).1, 3 * LINE);
    show(&mut vm, "");
    let line = LINE.to_string();
    assert_eq!(eval(&mut vm, "(setq romacs--minibuf-level 0) (list (romacs--resize-mini-window) (window-pixel-height (minibuffer-window)) (romacs--resize-mini-window))"),
               format!("(t {line} nil)"));
    // A minibuffer a child frame hosts: the host frame gives back the rows
    // at once, and the next redisplay keeps them given back.
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.eval_source("(set-buffer \"*scratch*\")").unwrap();
    vm.set_frame_geometry(800, 400, LINE, 10).unwrap();
    eval(&mut vm, "(setq c (romacs--create-frame `((parent-frame . ,(selected-frame)) (minibuffer . ,(minibuffer-window))
                     (width . (text-pixels . 798)) (height . (text-pixels . 100)) (child-frame-border-width . 1) (left . 0) (top . 298))))
                   (romacs--host-minibuffer c)
                   (setq resize-mini-windows 'grow-only romacs--minibuf-level 1)");
    let heights = "(list (window-pixel-height (minibuffer-window)) (frame-text-height c))";
    assert_eq!(eval(&mut vm, heights), format!("({LINE} 100)"));
    show(&mut vm, "a\nb\nc");
    vm.frame_snapshot(800, 400).unwrap();
    assert_eq!(eval(&mut vm, heights), format!("({} 140)", 3 * LINE));
    show(&mut vm, "");
    assert_eq!(eval(&mut vm, &format!("(setq romacs--minibuf-level 0) (list (romacs--resize-mini-window) {heights})")),
               format!("(t ({LINE} 100))"));
    vm.frame_snapshot(800, 400).unwrap();
    assert_eq!(eval(&mut vm, heights), format!("({LINE} 100)"));
}

/// A child frame keeps the room it is asked for above and below the
/// minibuffer it hosts, whose rows grow between them, and gives it up again.
#[test]
fn a_hosted_minibuffer_has_the_room_its_frame_asks_for() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.eval_source("(set-buffer \"*scratch*\")").unwrap();
    vm.set_frame_geometry(800, 400, LINE, 10).unwrap();
    eval(&mut vm, "(setq c (romacs--create-frame `((parent-frame . ,(selected-frame)) (minibuffer . ,(minibuffer-window))
                     (width . (text-pixels . 700)) (height . (text-pixels . 160)) (child-frame-border-width . 5) (left . 40) (top . 30))))
                   (romacs--host-minibuffer c)
                   (setq resize-mini-windows t)");
    // The minibuffer's top and bottom on the root, the rows' top and bottom on the child.
    let mut edges = |form: &str, text: &str| {
        eval(&mut vm, form);
        show(&mut vm, text);
        vm.frame_snapshot(800, 400).unwrap();
        eval(&mut vm, "(apply #'append (mapcar (lambda (w) (list (window-pixel-top w) (+ (window-pixel-top w) (window-pixel-height w)))) (list (minibuffer-window) (frame-root-window c))))")
    };
    assert_eq!(edges("nil", "a"), "(35 55 25 165)");
    assert_eq!(edges("(modify-frame-parameters c '((romacs-input-room . (6 . 11))))", "a"), "(41 61 42 165)");
    assert_eq!(edges("nil", "a\nb"), "(41 81 62 185)", "a second row pushes the rows down");
    assert_eq!(edges("(modify-frame-parameters c '((romacs-input-room . nil)))", "a"), "(35 55 25 165)");
}

/// `read-passwd--hide-password' stars each character by a `display'
/// property, which the prompt draws in place of what was typed.
#[test]
fn a_password_shows_as_its_stars() {
    let mut vm = vm();
    let mask = "(let ((old (current-buffer)))
        (set-buffer (window-buffer (minibuffer-window)))
        (let ((at 9))
          (while (< at (point-max)) (put-text-property at (1+ at) 'display (string ?*)) (setq at (1+ at))))
        (set-window-point (minibuffer-window) (point-max))
        (set-buffer old))";
    show(&mut vm, "Secret: xyzzy");
    assert_eq!(mini(&mut vm).0, "Secret: xyzzy", "shown before it is hidden");
    eval(&mut vm, mask);
    let (text, _, point, _, _) = mini(&mut vm);
    assert_eq!((text.as_str(), point), ("Secret: *****", 13));
    // Beside an overlay's string too, which shows once.
    eval(&mut vm, "(let ((old (current-buffer)))
        (set-buffer (window-buffer (minibuffer-window)))
        (overlay-put (make-overlay (point-max) (point-max)) 'after-string \" [ok]\")
        (set-buffer old))");
    assert_eq!(mini(&mut vm).0, "Secret: ***** [ok]");
}

#[test]
fn unibyte_mini_wraps_escapes_and_clips_at_the_source_row() {
    let mut vm = vm();
    eval(
        &mut vm,
        r#"(let ((old (current-buffer)))
             (setq resize-mini-windows t max-mini-window-height 2)
             (set-buffer (window-buffer (minibuffer-window)))
             (set-buffer-multibyte nil)
             (dotimes (_ 24) (insert (unibyte-string 233)))
             (overlay-put (make-overlay 1 2) 'before-string ">")
             (set-buffer old))"#,
    );
    let (text, height, _, start, _) = mini(&mut vm);
    assert_eq!(text, format!(">{}", "\\351".repeat(24)));
    assert_eq!((height, start), (2 * LINE, 0));
    eval(
        &mut vm,
        "(let ((old (current-buffer)))
           (set-buffer (window-buffer (minibuffer-window)))
           (goto-char (point-max))
           (insert (unibyte-string 10 255 10 66))
           (set-window-point (minibuffer-window) (point-max))
           (set-buffer old))",
    );
    let (text, height, _, start, _) = mini(&mut vm);
    assert_eq!((height, &text[start..]), (2 * LINE, "\\377\nB"));
}
