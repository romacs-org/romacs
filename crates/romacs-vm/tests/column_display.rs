//! `current-column` and `move-to-column` against pinned GNU (indent.c
//! `scan_for_column`) over text the display changes: `invisible` text
//! properties and overlays under each `buffer-invisibility-spec` shape,
//! ellipsis text, hidden newlines, `display` strings and `(space ...)`
//! specs from text and overlays, tabs after them, FORCE, narrowing and
//! unibyte buffers, display-table glyphs under `:relative-width` (a raw
//! byte's by its own code, as `standard-display-8bit` sets them), and
//! GNU's `skip_invisible` boundary, which a `display` jump past it leaves
//! untested for the rest of the line (each case puts its runs in one
//! `insert`: GNU's boundary is its next interval, and intervals split
//! where no property changes too). One divergence is deliberate: where a `display`
//! stretch runs past a narrowing, GNU's `move-to-column` leaves point past
//! `point-max`; Romacs stops at it, so that case compares columns only.
use romacs_vm::Vm;
include!("support/eval.rs");

/// A composed `display` string counts its characters' own widths, as the
/// display draws composed text (VM2-COMPOSITE1). GNU counts the
/// composition's width instead (`(compose-string "ab")` is 1 there, so
/// its first case is column 2), so these are Romacs's values, not GNU's.
/// The strings carry the property `compose-string` puts.
#[test]
fn composed_display_strings_count_their_characters() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let cases = [
        (r#"(with-temp-buffer (insert (propertize "XYZ" 'display #("ab" 0 2 (composition ((2))))) "z") (list (current-column) (progn (goto-char 1) (list (move-to-column 2) (point)))))"#, "(3 (2 4))"),
        (r#"(with-temp-buffer (insert "- " (propertize "[-]" 'display #("□–" 0 2 (composition ((2))))) " item") (list (current-column) (progn (goto-char 1) (list (move-to-column 4) (point)))))"#, "(9 (4 6))"),
    ];
    for (expression, expected) in cases {
        assert_eq!(eval_display(&mut vm, expression).as_deref(), Ok(expected), "{expression}");
    }
}
