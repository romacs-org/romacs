//! Exercise the element iterator through the window text it publishes.
use crate::Vm;

const CONTROLS: &str = "\u{061c}\u{200c}\u{200d}\u{200e}\u{200f}\u{202a}\u{202b}\u{202c}\u{202d}\u{202e}\u{2066}\u{2067}\u{2068}\u{2069}";

fn window(text: &str, method: &str) -> Vm {
    let mut vm = Vm::new();
    vm.set_frame_geometry(800, 600, 20, 10).unwrap();
    for code in CONTROLS.chars().map(u32::from) {
        vm.eval_source(&format!("(aset glyphless-char-display {code} '{method})"))
            .unwrap();
    }
    vm.eval_source(&format!("(insert \"{text}\")")).unwrap();
    vm
}

#[test]
fn layout_receives_directional_controls_and_joiners_at_their_source_bytes() {
    let text = format!("a\u{2067}אב\u{2069} \u{202e}abc\u{202c} ب\u{200c}ب\u{200d}ب{CONTROLS}");
    for method in ["thin-space", "zero-width", "(zero-width . hex-code)"] {
        let mut vm = window(&text, method);
        vm.eval_source("(goto-char 3)").unwrap();
        let shown = vm.display_snapshot(800, 600).unwrap();
        assert_eq!(shown.text.utf8, text, "{method}");
        assert_eq!(shown.point_byte, "a\u{2067}".len());
        assert!(shown.stretches.is_empty());
    }
}

#[test]
fn a_display_string_keeps_its_isolates_and_joiners() {
    let mut vm = window("xz", "thin-space");
    let replacement = "\u{2067}ب\u{200c}ب\u{2069}";
    vm.eval_source(&format!(
        "(put-text-property 1 2 'display \"{replacement}\")"
    ))
    .unwrap();
    let shown = vm.display_snapshot(800, 600).unwrap();
    assert_eq!(shown.text.utf8, format!("{replacement}z"));
    assert!(shown.stretches.is_empty());
}

#[test]
fn disabling_bidi_restores_glyphless_methods() {
    let mut vm = window("a\u{2067}b\u{2069}c", "thin-space");
    vm.eval_source("(aset glyphless-char-display #x2069 'zero-width)")
        .unwrap();
    vm.eval_source("(setq bidi-display-reordering nil)")
        .unwrap();
    let shown = vm.display_snapshot(800, 600).unwrap();
    assert_eq!(shown.text.utf8, "a bc");
    assert_eq!(shown.stretches.len(), 1);
}

#[test]
fn explicit_display_vectors_boxes_and_unrelated_glyphless_methods_win() {
    let mut vm = window("a\u{2067}b\u{2069}\u{200b}c", "thin-space");
    vm.eval_source(
        "(progn
        (put 'display-table 'char-table-extra-slots 18)
        (setq buffer-display-table (make-char-table 'display-table nil))
        (aset buffer-display-table #x2067 [88])
        (aset glyphless-char-display #x2069 'hex-code)
        (aset glyphless-char-display #x200b 'thin-space))",
    )
    .unwrap();
    let shown = vm.display_snapshot(800, 600).unwrap();
    assert_eq!(shown.text.utf8, "aXb  c");
    assert_eq!(shown.stretches.len(), 2);
}

#[test]
fn a_word_break_survives_glyphless_display_only_when_needed() {
    let text = "a\u{200b}b";
    let mut vm = window(text, "thin-space");
    vm.eval_source("(aset glyphless-char-display #x200b 'thin-space)").unwrap();
    for (setup, expected, spaces) in [
        ("(setq word-wrap nil)", "a b", 1),
        ("(setq word-wrap t)", text, 0),
        ("(setq truncate-lines t)", "a b", 1),
        ("(setq truncate-lines nil)", text, 0),
        ("(set-window-hscroll nil 1)", "a b", 1),
        ("(set-window-hscroll nil 0)", text, 0),
        ("(setq word-wrap nil)", "a b", 1),
    ] {
        vm.eval_source(setup).unwrap();
        let shown = vm.display_snapshot(800, 600).unwrap();
        assert_eq!(shown.text.utf8, expected, "{setup}");
        assert_eq!(shown.stretches.len(), spaces);
    }
}

/// A chat's display table that only gives its own ellipsis: the text around
/// a cut is still taken in runs, and rows are still inserted natively.
#[test]
fn a_table_of_an_ellipsis_alone_costs_the_text_nothing() {
    let mut vm = window("a long plain line, its end cut here", "thin-space");
    vm.eval_source(
        "(progn
        (put 'display-table 'char-table-extra-slots 18)
        (setq buffer-display-table (make-char-table 'display-table nil))
        (set-char-table-extra-slot buffer-display-table 4 [?~])
        (setq buffer-invisibility-spec '((cut . t)))
        (put-text-property 18 (point-max) 'invisible 'cut))",
    )
    .unwrap();
    let before = crate::prim::RUN_CHARS.get();
    assert_eq!(vm.display_snapshot(800, 600).unwrap().text.utf8, "a long plain line~");
    assert!(crate::prim::RUN_CHARS.get() - before > 10);
    assert_eq!(vm.eval_source("(romacs-insert-rows [[\"x\"]] [[0]])").unwrap().as_integer().unwrap(), 1);
}

#[test]
fn plain_glyph_scan_polls_under_a_local_ellipsis_table() {
    use romacs_layout_input::cancel;

    let mut vm = Vm::new();
    let len = 2 * crate::quit::POLL_STEPS as usize;
    vm.eval_source(&format!("(progn
        (put 'display-table 'char-table-extra-slots 18)
        (setq standard-display-table (make-char-table 'display-table))
        (aset standard-display-table ?a [?A])
        (set (make-local-variable 'buffer-display-table) (make-char-table 'display-table))
        (set-char-table-extra-slot buffer-display-table 4 [?~])
        (insert (make-string {len} ?a)))")).unwrap();
    let window = vm.selected_window_value().unwrap();
    // The local table masks the standard mapping. Cancel at the second poll.
    let first = std::cell::Cell::new(true);
    let (result, polls) = crate::quit::query_polls::count(None, || {
        cancel::with_probe(move || !first.replace(false), || vm.window_text_kept(window, 0, Some(0..len), false, None))
    });
    assert_eq!(result.err().as_deref(), Some(cancel::STOPPED));
    assert_eq!(polls, 2);
}

#[test]
fn display_codes_distinguish_native_octets_from_unicode_and_mirrored_bytes() {
    use super::super::display_code;
    for byte in 0..=u8::MAX {
        let scalar = u32::from(byte);
        let raw = romacs_regex::emacs_char::unibyte_to_char(byte);
        assert_eq!(display_code(scalar, false), raw);
        assert_eq!(display_code(scalar, true), scalar);
        assert_eq!(display_code(raw, true), raw);
    }
}
