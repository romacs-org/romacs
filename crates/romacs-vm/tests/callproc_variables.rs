use romacs_vm::Vm;

/// `exec-directory` is a directory name, Romacs's own invocation directory,
/// and `configure-info-directory` the runtime's info (VM2-EXECDIR1).
#[test]
fn exec_and_info_directories_are_romacss_own() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let directory = "(list (special-variable-p 'exec-directory) (equal exec-directory invocation-directory) (directory-name-p exec-directory) (file-name-absolute-p exec-directory) (special-variable-p 'configure-info-directory) (equal (expand-file-name configure-info-directory) (expand-file-name \"../info\" data-directory)))";
    assert_eq!(vm.eval_source(directory).unwrap().display().unwrap(), "(t t t t t t)");
}
