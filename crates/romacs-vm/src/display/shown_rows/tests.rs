use super::*;

/// Lines with hidden delimiters, a face, an overlay's strings and
/// face, a display string, TABs, a control character, multibyte text
/// and a joined emoji: the forms that make them, positions counted
/// in characters from 1.
fn forms() -> Vec<String> {
    let line = "line NN with **bold**\tand\u{1} caf\u{e9} \u{2764}\u{200d}\u{1F525} words\n";
    let text: String = (0..12).map(|i| line.replace("NN", &format!("{i:02}"))).collect();
    let quoted = text.replace('\\', "\\\\").replace('"', "\\\"");
    let mut forms = vec![format!("(insert \"{quoted}\")")];
    let chars: Vec<char> = text.chars().collect();
    for at in (0..chars.len() - 1).filter(|&i| chars[i] == '*' && chars[i + 1] == '*') {
        forms.push(format!("(put-text-property {} {} 'invisible t)", at + 1, at + 3));
    }
    forms.extend([
        "(put-text-property 30 40 'face 'bold)".into(),
        "(setq ov (make-overlay 60 75))".into(),
        "(overlay-put ov 'before-string \"<<\")".into(),
        "(overlay-put ov 'after-string \">>\")".into(),
        "(overlay-put ov 'face 'italic)".into(),
        "(put-text-property 100 104 'display \"DISPLAYED\")".into(),
        "(goto-char 120)".into(),
    ]);
    forms
}

/// The window's publication with runs delivered or not, and how many
/// characters they were.
fn snapshot(extra: &[&str], runs: bool) -> (romacs_layout_input::WindowSnapshot, usize) {
    let mut vm = Vm::new();
    vm.set_frame_geometry(800, 280, 20, 10).unwrap();
    for form in forms() { vm.eval_source(&form).unwrap(); }
    for form in extra { vm.eval_source(form).unwrap(); }
    crate::prim::NO_RUNS.set(!runs);
    let taken = crate::prim::RUN_CHARS.get();
    let snapshot = vm.frame_snapshot(800, 280);
    crate::prim::NO_RUNS.set(false);
    (snapshot.unwrap().windows[0].snapshot.as_ref().clone(), crate::prim::RUN_CHARS.get() - taken)
}

/// Plain characters taken as runs show as the same characters taken one
/// element each: text, faces, line ends, start, point, stretches and wraps.
#[test]
fn plain_runs_publish_what_one_element_each_does() {
    let ((runs, taken), (elements, none)) = (snapshot(&[], true), snapshot(&[], false));
    assert!(taken > runs.text.utf8.len() / 2 && none == 0, "runs were {taken} of {} bytes, and {none} with them off", runs.text.utf8.len());
    assert!(!runs.text.utf8.contains("**") && runs.text.utf8.contains("DISPLAYED"), "the elements were shown: {:?}", runs.text.utf8);
    assert_eq!(runs, elements);
}

/// Bulk plain-run painting matches per-element painting with an extended
/// face spanning newlines and with an active region (`Highlight::Laid`
/// and `Highlight::Merged`).
#[test]
fn plain_runs_match_elements_with_extend_faces_and_region() {
    let extra = [
        "(put-text-property 1 180 'face '(:background \"#112233\" :extend t))",
        "(set-marker (mark-marker) 25)",
        "(setq mark-active t transient-mark-mode t)",
        "(goto-char 140)",
    ];
    let ((runs, taken), (elements, none)) = (snapshot(&extra, true), snapshot(&extra, false));
    assert!(taken > 0 && none == 0);
    assert!(!runs.text.extends.is_empty(), "extended face painted line ends");
    assert_eq!(runs, elements);

    // Also verify `Highlight::Merged` parity (`paint_styled_run` path).
    let merged = |runs: bool| {
        let mut vm = Vm::new();
        vm.set_frame_geometry(800, 280, 20, 10).unwrap();
        for form in forms() { vm.eval_source(&form).unwrap(); }
        for form in extra { vm.eval_source(form).unwrap(); }
        let window = vm.selected_window_value().unwrap();
        let buffer = vm.window(window).unwrap().buffer;
        let table = vm.display_faces_for(window, buffer).unwrap();
        let len = vm.shown_text(buffer).unwrap().accessible().end.0;
        crate::prim::NO_RUNS.set(!runs);
        let walk = vm.convert_rows(window, 0..len, Input::Elements(None), &Highlight::Merged(25..140), &table).unwrap().unwrap();
        crate::prim::NO_RUNS.set(false);
        (walk.text.utf8, walk.text.face_runs, walk.text.extends, walk.open)
    };
    assert_eq!(merged(true), merged(false));
}

/// `Walk::open` holds iff the last displayed element is an `OWN` newline
/// ending at `shown.end`, never after a trailing `after-string` or a
/// display-string newline.
#[test]
fn walk_open_tracks_trailing_own_newline_only() {
    let convert = |setup: &str, end: usize| -> (bool, usize) {
        let mut vm = Vm::new();
        vm.set_frame_geometry(800, 280, 20, 10).unwrap();
        vm.eval_source(setup).unwrap();
        let window = vm.selected_window_value().unwrap();
        let buffer = vm.window(window).unwrap().buffer;
        let table = vm.display_faces_for(window, buffer).unwrap();
        let walk = vm.convert_rows(window, 0..end, Input::Elements(None), &Highlight::None, &table).unwrap().unwrap();
        let q = Question { shown: 0..end, start_byte: 0, start: 1, point_byte: 0, point: 1, at_zv: true, screen: None };
        let to = vm.shown_text(buffer).unwrap().char_of_byte(ByteOffset(end)).unwrap().position();
        (walk.open, walk.newlines(&q, to, true))
    };
    assert_eq!(convert("(insert \"hello\\nworld\\n\")", 12), (true, 2));
    assert_eq!(convert("(insert \"hello\\nworld\")", 11), (false, 1));
    assert_eq!(
        convert("(insert \"hello\\n\")(let ((o (make-overlay 1 7)))(overlay-put o 'after-string \"!\"))", 6),
        (false, 1),
    );
    assert_eq!(
        convert("(insert \"helloX\")(put-text-property 6 7 'display \"\\n\")", 6),
        (false, 1),
    );
}

/// Real element walk compresses large ASCII buffers into few marks and
/// slices mid-run identically across `NO_RUNS=false` and `NO_RUNS=true`.
#[test]
fn large_ascii_walk_compresses_marks_and_slices_mid_run() {
    let mut vm = Vm::new();
    vm.set_frame_geometry(800, 280, 20, 10).unwrap();
    vm.eval_source("(let ((s (make-string 79 ?a)))(dotimes (_ 300)(insert s \"\\n\")))(put-text-property 1 2 'invisible t)").unwrap();
    let window = vm.selected_window_value().unwrap();
    let buffer = vm.window(window).unwrap().buffer;
    let table = vm.display_faces_for(window, buffer).unwrap();
    let len = vm.shown_text(buffer).unwrap().accessible().end.0;
    let walk = vm.convert_rows(window, 0..len, Input::Elements(None), &Highlight::None, &table).unwrap().unwrap();
    // 24,000 bytes of ASCII collapse into a tiny handful of compressed Marks.
    assert!(walk.marks.run_count() <= 8, "expected compressed marks, got {}", walk.marks.run_count());
    let q = Question { shown: 8000..16000, start_byte: 8000, start: 8001, point_byte: 12000, point: 12001, at_zv: false, screen: None };
    assert_eq!(walk.newlines(&q, 16001, false), 100);
    let shown = vm.shown_from(window, &walk, q).unwrap();
    assert_eq!(shown.text.utf8.len(), 8000);
    assert_eq!(shown.start_byte, 0);
    assert_eq!(shown.point_byte, 4000);
}

/// An overlay string with `cursor` property wins over a `display` replacement
/// at the same buffer position, with both runs on and off.
#[test]
fn cursor_property_on_overlay_string_wins_over_replaces_in_vm() {
    let setup = [
        "(insert \"abcdef\\n\")",
        "(put-text-property 3 5 'display \"XX\")",
        "(let ((o (make-overlay 3 5))) (overlay-put o 'before-string (propertize \"<\" 'cursor t)))",
        "(goto-char 3)",
    ];
    let run = |runs: bool| {
        let mut vm = Vm::new();
        vm.set_frame_geometry(800, 280, 20, 10).unwrap();
        for form in setup { vm.eval_source(form).unwrap(); }
        crate::prim::NO_RUNS.set(!runs);
        let snap = vm.frame_snapshot(800, 280).unwrap().windows[0].snapshot.as_ref().clone();
        crate::prim::NO_RUNS.set(false);
        snap
    };
    let (with_runs, no_runs) = (run(true), run(false));
    assert_eq!(with_runs, no_runs);
    assert_eq!(with_runs.point_byte, 2, "cursor lands on `<` (display byte 2), not `XX` (byte 3)");
}

#[test]
fn unibyte_ascii_span_keeps_identity_and_escape_glyphs_share_one_origin() {
    let mut vm = Vm::new();
    vm.set_frame_geometry(800, 280, 20, 10).unwrap();
    vm.eval_source("(set-buffer-multibyte nil) (insert (unibyte-string 65 233 66))")
        .unwrap();
    let window = vm.selected_window_value().unwrap();
    let ascii = vm.window_text_for_query(window, 0..1, None, None).unwrap();
    assert!(!ascii.has_segments());
    let buffer = vm.window(window).unwrap().buffer;
    let text = vm.shown_text(buffer).unwrap();
    let end = text.len_bytes();
    let last = text.char_start_before(end);
    let shown = vm
        .window_text_for_query(window, 0..end, None, None)
        .unwrap();
    assert_eq!(shown.text.utf8, "A\\351B");
    assert_eq!(shown.display_byte(last), 5);
    for glyph in 1..5 {
        assert_eq!(shown.buffer_byte(glyph), 1);
    }
    assert_eq!(shown.buffer_byte(5), last);
}

#[test]
fn hosted_octets_publish_before_layout_attaches() {
    let mut vm = Vm::new();
    vm.set_frame_geometry(800, 280, 20, 10).unwrap();
    vm.eval_source("(set-buffer-multibyte nil) (insert (unibyte-string 233 66))")
        .unwrap();
    let window = vm.selected_window_value().unwrap();
    let buffer = vm.window(window).unwrap().buffer;
    vm.mirror_shown(buffer).unwrap();
    let end = vm.shown_text(buffer).unwrap().len_bytes();
    vm.display_state.hosted = true;
    let shown = vm
        .window_text_for_query(window, 0..end, None, None)
        .unwrap();
    assert_eq!(shown.text.utf8, "\\351B");
    assert_eq!(shown.buffer_byte(5), end);
}

#[test]
fn element_walk_advances_one_byte_per_native_octet() {
    let mut vm = Vm::new();
    vm.set_frame_geometry(800, 280, 20, 10).unwrap();
    let window = vm.selected_window_value().unwrap();
    let buffer = vm.window(window).unwrap().buffer;
    let crate::data::Object::Buffer(own) = vm.object_mut(buffer).unwrap() else {
        panic!("expected the initial text buffer");
    };
    let piece = romacs_store::Piece::from_raw(vec![b'A', 0xff, 0xe9, b'B'], false);
    own.text = crate::text::Text::from_store(romacs_store::Buffer::new(&piece, false));
    assert!(!own.text.store_text().is_multibyte());
    assert_eq!(own.text.len_bytes(), 4);
    let elements = crate::prim::Leaf::new(&mut vm)
        .window_shown_elements(window, 1, 5, None, 10)
        .unwrap_or_else(|_| panic!("native element walk refused"));
    let escapes: Vec<_> = elements
        .shown
        .iter()
        .filter(|e| matches!(e.charpos, 2 | 3))
        .map(|e| (e.c, e.charpos))
        .collect();
    let expected: Vec<_> = "\\377"
        .chars()
        .map(|c| (c, 2))
        .chain("\\351".chars().map(|c| (c, 3)))
        .collect();
    assert_eq!(escapes, expected);
    assert_eq!(elements.end, 5);
}
