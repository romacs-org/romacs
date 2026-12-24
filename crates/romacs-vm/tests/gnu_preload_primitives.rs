//! C primitives that GNU's preloaded Lisp (custom, faces, frame, startup,
//! mule-conf, mule-cmds, url) reaches at load time.
use romacs_vm::Vm;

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
fn a_let_of_exec_path_is_seen_by_symbol_value() {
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
