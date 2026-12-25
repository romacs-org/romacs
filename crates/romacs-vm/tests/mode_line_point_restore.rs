//! Redisplay restores the shown buffer's point after a mode line's `:eval`
//! narrows the buffer, as GNU's `redisplay_window` does: point saved beyond
//! the new ZV goes to the true end, Z, in a unibyte buffer as in a
//! multibyte one, and stays there through a second redisplay.
use romacs_vm::Vm;

/// The buffer of kind MULTI shown in the selected window, point at its end,
/// under a mode line whose `:eval` narrows it to its first character.
fn scene(multi: &str) -> String {
    format!(
        "(progn (set-buffer (get-buffer-create \"{multi}\")) (set-buffer-multibyte {multi})
           (insert (if {multi} \"aéλz\" (unibyte-string 97 233 255 122)))
           (goto-char (point-max)) (set-window-buffer nil (current-buffer))
           (setq mode-line-format '(:eval (progn (narrow-to-region 1 2) \"x\"))))"
    )
}

const READ: &str = "(list enable-multibyte-characters (point) (point-min) (point-max))";

/// The buffer after a first redisplay, then after a forced mode-line update
/// and a second one of the same size.
fn romacs(multi: &str) -> String {
    let mut vm = Vm::new();
    vm.eval_source(&scene(multi)).unwrap();
    vm.display_snapshot(400, 300).unwrap();
    let first = vm.eval_source(READ).unwrap().display().unwrap();
    vm.eval_source("(force-mode-line-update t)").unwrap();
    vm.display_snapshot(400, 300).unwrap();
    let second = vm.eval_source(READ).unwrap().display().unwrap();
    format!("({first} {second})")
}

#[test]
fn point_past_a_mode_line_narrowing_goes_to_z_in_both_kinds() {
    let ours = format!("({} {})", romacs("t"), romacs("nil"));
    assert_eq!(ours, "(((t 5 1 2) (t 5 1 2)) ((nil 5 1 2) (nil 5 1 2)))");
}
