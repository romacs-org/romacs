//! A private user for an in-process loadup: the session reads its HOME and
//! XDG directories (inits, history, agent journals) and its runtime directory
//! (the terminal keeper, the server) through `process-environment`, which
//! would otherwise be the developer's own, or a HOME every test of a check
//! slot shares.
#[path = "../../../romacs-vm/tests/support/fast_tempdir.rs"]
mod fast_tempdir;
use std::cell::RefCell;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;

thread_local! {
    /// The homes this thread's sessions use, removed as the thread ends,
    /// however its test does. A test runs on a thread of its own, or on the
    /// evaluator's, which it joins, so its homes outlive its VMs.
    static HOMES: RefCell<Vec<tempfile::TempDir>> = const { RefCell::new(Vec::new()) };
}

/// Make a fresh directory named for NAME in `TMPDIR` and point VM's HOME,
/// XDG directories and runtime directory (mode 0700) under its `home`, ahead
/// of any others a `getenv` would find. VM's `TMPDIR` is its `tmp`, for what
/// a session that never exits leaves there (Org's directories), and outside
/// HOME, where file names would be abbreviated to ~. Returns that HOME,
/// which lasts as long as the calling thread.
pub fn private_home(vm: &mut romacs_vm::Vm, name: &str) -> PathBuf {
    let temp = fast_tempdir::fast_tempdir(&format!("romacs-home-{name}-"));
    let [home, tmp] = ["home", "tmp"].map(|dir| temp.path().join(dir));
    HOMES.with_borrow_mut(|homes| homes.push(temp));
    let entries = [("HOME", home.clone()), ("XDG_CONFIG_HOME", home.join("config")), ("XDG_CACHE_HOME", home.join("cache")),
                   ("XDG_DATA_HOME", home.join("data")), ("XDG_STATE_HOME", home.join("state")), ("XDG_RUNTIME_DIR", home.join("run")),
                   ("TMPDIR", tmp)]
        .map(|(variable, path)| {
            std::fs::create_dir_all(&path).unwrap();
            serde_json::to_string(&format!("{variable}={}", path.display())).unwrap()
        });
    std::fs::set_permissions(home.join("run"), std::fs::Permissions::from_mode(0o700)).unwrap();
    vm.eval_source(&format!("(setq process-environment (append (list {}) process-environment))", entries.join(" ")))
        .unwrap();
    home
}
