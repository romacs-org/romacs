use romacs_vm::Vm;
include!("support/eval.rs");
#[path = "support/own_test.rs"]
mod own_test;

#[test]
fn dynamic_environment_binding_and_gc_preserve_exact_values() {
    let mut vm = Vm::new();
    let source = r#"(progn
      (setq process-environment '("ROMACS_ENV_TEST=base"))
      (defun environment-test-read () (getenv-internal "ROMACS_ENV_TEST"))
      (list (special-variable-p 'process-environment)
            (special-variable-p 'initial-environment)
            (let ((process-environment '("ROMACS_ENV_TEST=dynamic")))
              (garbage-collect) (equal (environment-test-read) "dynamic"))
            (condition-case nil
                (let ((process-environment '("ROMACS_ENV_TEST=unwind"))) (error "stop"))
              (error (equal (environment-test-read) "base")))))"#;
    assert_eq!(vm.eval_source(source).unwrap().display().unwrap(), "(t t t t)");
    let source = r#"(let* ((entry (copy-sequence "ROMACS_ENV_TEST=value"))
                          (value (getenv-internal "ROMACS_ENV_TEST" (list entry))))
                     (aset value 0 ?x) (equal entry "ROMACS_ENV_TEST=value"))"#;
    assert_eq!(vm.eval_source(source).unwrap().display().unwrap(), "t");
}

#[test]
fn environment_snapshot_is_local_to_each_vm() {
    use std::os::unix::ffi::OsStringExt;
    if std::env::var_os("ROMACS_ENVIRONMENT_CHILD").is_some() {
        let mut first = Vm::new();
        let mut second = Vm::new();
        let source = r#"(list (equal (getenv-internal "ROMACS_ENV_TEST") "launch")
            (equal (getenv-internal "ROMACS_ENV_BYTES") (unibyte-string 255 254))
            (not (eq process-environment initial-environment))
            (let ((entry (car process-environment)))
              (eq entry (car initial-environment))))"#;
        assert_eq!(first.eval_source(source).unwrap().display().unwrap(), "(t t t t)");
        first.eval_source(r#"(setq process-environment '("ROMACS_ENV_TEST=local"))"#).unwrap();
        assert_eq!(second.eval_source(r#"(equal (getenv-internal "ROMACS_ENV_TEST") "launch")"#).unwrap().display().unwrap(), "t");
        assert_eq!(first.eval_source(r#"(equal (getenv-internal "ROMACS_ENV_TEST" initial-environment) "launch")"#).unwrap().display().unwrap(), "t");
        return;
    }
    let result = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", &own_test::name(module_path!(), "environment_snapshot_is_local_to_each_vm")])
        .env_clear().env("ROMACS_ENVIRONMENT_CHILD", "1")
        .env("ROMACS_ENV_TEST", "launch")
        .env("ROMACS_ENV_BYTES", std::ffi::OsString::from_vec(vec![255, 254]))
        .output().unwrap();
    assert!(result.status.success(), "synthetic snapshot child failed: {}", String::from_utf8_lossy(&result.stdout));
}

// GNU appends its installation's libexec helper directory (exec-directory) to
// exec-path; Romacs installs no helpers, so the comparison drops GNU's tail.
const EXEC_PATH_PROBE: &str = r#"(prin1 (list (butlast exec-path) (special-variable-p 'exec-path)
  (let ((exec-path '("/let"))) (garbage-collect) exec-path)))"#;
const EXEC_PATH_ROMACS: &str = r#"(prin1-to-string (list exec-path (special-variable-p 'exec-path)
  (let ((exec-path '("/let"))) (garbage-collect) exec-path)))"#;

/// A primitive that resolves an environment variable reads the session's
/// `process-environment`, as `getenv` does, never the process's own: the
/// keeper's socket lies in the `XDG_RUNTIME_DIR` the session names, and in
/// a session that unsets it under romacsUID in its `TMPDIR` or /tmp on macOS.
#[test]
fn the_keepers_socket_lies_in_the_sessions_runtime_directory() {
    let mut vm = Vm::new();
    let mut shown = |form: &str| vm.eval_source(form).unwrap().display().unwrap();
    let named = shown(r#"(let ((process-environment (cons "XDG_RUNTIME_DIR=/romacs-env-test/run" process-environment)))
                           (romacs--keeper-call 'socket "s"))"#);
    assert!(named.starts_with("\"/romacs-env-test/run/"), "{named}");
    let root = if cfg!(target_os = "macos") { "/tmp" } else { "/romacs-env-test/tmp" };
    let unset = shown(&format!(r#"(let ((process-environment (append '("XDG_RUNTIME_DIR" "TMPDIR=/romacs-env-test/tmp") process-environment)))
                           (equal (romacs--keeper-call 'socket "s") (format "{root}/romacs%d/romacs/s/keeper.sock" (user-uid))))"#));
    assert_eq!(unset, "t");
}
