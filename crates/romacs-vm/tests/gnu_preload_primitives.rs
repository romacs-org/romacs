//! C primitives that GNU's preloaded Lisp (custom, faces, frame, startup,
//! mule-conf, mule-cmds, url) reaches at load time, compared with the pinned
//! GNU oracle in batch. Each expression is self-contained primitive Lisp.
use romacs_vm::Vm;
include!("support/eval_printed.rs");

fn oracle(source: &str) -> String {
    let binary = std::env::var("ROMACS_GNU_ORACLE").expect("pinned GNU oracle");
    let output = std::process::Command::new(binary).args(["-Q", "--batch", "--eval", &format!("(princ {source})")])
        .output().unwrap();
    assert!(output.status.success(), "{source}: {}", String::from_utf8_lossy(&output.stderr));
    String::from_utf8(output.stdout).unwrap()
}

fn romacs(vm: &mut Vm, source: &str) -> String {
    eval_printed(vm, source).unwrap_or_else(|error| panic!("{source}: {error}"))
}

fn compare(expressions: &[&str]) {
    let mut failures = Vec::new();
    for expression in expressions {
        let source = format!("(prin1-to-string (condition-case err {expression} (error (list 'signal err))))");
        let mut vm = Vm::new();
        // GNU batch: the echo area stays empty and faces are not probed.
        vm.eval_source("(setq noninteractive t)").unwrap();
        let (expected, actual) = (oracle(&source), romacs(&mut vm, &source));
        if expected != actual { failures.push(format!("{expression}\n  GNU    {expected}\n  Romacs {actual}")); }
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

#[test]
fn c_specials_bind_dynamically_in_already_read_forms() {
    // JSON forms are compiled before any reader interns their symbols.
    let mut vm = Vm::new();
    let form = romacs_vm::Form::from_json(serde_json::json!(
        ["let", [["inhibit-message", "t"]], ["symbol-value", ["quote", "inhibit-message"]]])).unwrap();
    let id = vm.compile(&form).unwrap();
    assert_eq!(vm.execute(id).unwrap().display().unwrap(), "t");
}

#[test]
fn review_three_regressions_match_gnu() {
    compare(&[
        // Automatically buffer-local C variables stay per buffer.
        "(list (with-temp-buffer (setq syntax-propertize--done 100)) (with-temp-buffer syntax-propertize--done) (local-variable-if-set-p 'fontification-functions))",
        // Bindings that share one prefix map stay independent after copying.
        "(let* ((sub (list 'keymap (cons 1 'old))) (m (make-keymap))) (aset (nth 1 m) ?a sub) (aset (nth 1 m) ?c sub) (let ((c (copy-keymap m))) (setcdr (car (cdr (aref (nth 1 c) ?a))) 'new) (list (cdr (car (cdr (aref (nth 1 c) ?c)))) (cdr (car (cdr sub))))))",
        // An out-of-range high limb never names another account.
        "(user-login-name (cons (ash 1 120) 0))",
    ]);
    let mut vm = Vm::new();
    let form = romacs_vm::Form::from_json(serde_json::json!(
        ["let", [["exec-path", ["quote", ["chosen"]]]], ["symbol-value", ["quote", "exec-path"]]])).unwrap();
    let id = vm.compile(&form).unwrap();
    assert_eq!(vm.execute(id).unwrap().display().unwrap(), "(chosen)");
}

// GNU's C initial values (character.c, xdisp.c, composite.c, coding.c);
// GNU -Q shows them only after characters.el has changed them.
#[test]
fn c_char_tables_start_as_gnus_c_values() {
    let mut vm = Vm::new();
    let source = "(list (char-table-subtype auto-fill-chars) (aref auto-fill-chars 32) (aref auto-fill-chars 10) (aref auto-fill-chars ?a) (aref char-width-table ?a) (aref char-width-table #x80) (aref char-width-table #x9f) (aref char-width-table #x3fff80) (aref printable-chars 31) (aref printable-chars ?a) (aref printable-chars 127) (aref printable-chars 160) (aref printable-chars #x3fff80) (char-table-subtype char-script-table) (char-table-extra-slot char-script-table 0) (char-table-extra-slot glyphless-char-display 0) (char-table-range composition-function-table ?a) (length translation-table-vector) (get 'translation-table 'char-table-extra-slots) unicode-category-table script-representative-chars current-iso639-language (clear-composition-cache))";
    assert_eq!(vm.eval_source(source).unwrap().display().unwrap(),
        "(auto-fill-chars t t nil 1 4 4 4 nil t nil t nil char-script-table nil empty-box nil 16 2 nil nil nil nil)");
}
