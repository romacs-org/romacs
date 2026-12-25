//! Compiled Lisp across HOMEs (src/batch.rs `compile_environment`): a
//! compile runs in the store's own environment, so sessions under
//! different HOMEs share every artifact, and only a real input change (a
//! macro dependency's source, a variable compiles inherit) compiles again.
//! A compile-time read of HOME gives the store's, as GNU's installed `.elc`
//! gives its builder's.
// Linux's: world images are written from the world arena, which macOS does not have (src/world/arena.rs).
#![cfg(target_os = "linux")]
#[path = "support/compiled_store.rs"]
mod compiled_store;
#[path = "support/compiled_uses.rs"]
mod compiled_uses;
use compiled_uses::uses;
use std::path::Path;
use std::process::Command;

const MACROS: &str = ";;; -*- lexical-binding: t -*-\n(defmacro t-store-val () 1)\n(provide 't-store-m)\n";

const USER: &str = ";;; -*- lexical-binding: t -*-
(eval-when-compile (require 't-store-m))
(defun t-store-f () (t-store-val))
(defconst t-store-home (eval-when-compile (getenv \"HOME\")))
(defconst t-store-path (eval-when-compile (getenv \"PATH\")))
(defconst t-store-org (eval-when-compile (getenv \"ORGANIZATION\")))
(provide 't-store-u)
";

/// The variable that names a batch session's world store, and ROOT's compile
/// world, a batch world like any other: a session given it restores that
/// world, where one without boots from source, taking each file its boot
/// loads from the compiled-Lisp store.
fn world(root: &Path) -> (&'static str, String) {
    ("ROMACS_WORLD_STORE", root.join("store/worlds-2").display().to_string())
}

/// A batch session in the fresh HOME ROOT/NAME with ENV over the store:
/// what it prints.
fn session(root: &Path, name: &str, env: &[(&str, &str)]) -> String {
    let home = root.join(name);
    for dir in ["config", "cache", "tmp"] {
        std::fs::create_dir_all(home.join(dir)).unwrap();
    }
    let mut command = Command::new(env!("CARGO_BIN_EXE_romacs-vm-gui"));
    command.args(["-Q", "--batch", "-L"]).arg(root.join("lib"))
        .args(["--eval", "(progn (require 't-store-u) (princ (list (t-store-f) t-store-home t-store-path t-store-org)))"])
        .env_clear().env("PATH", "/usr/bin:/bin").env("HOME", &home).env("XDG_CONFIG_HOME", home.join("config"))
        .env("XDG_CACHE_HOME", home.join("cache")).env("TMPDIR", home.join("tmp")).env("LANG", "C.UTF-8")
        .env("ROMACS_COMPILED_LISP", "on").env("ROMACS_COMPILED_LISP_STORE", root.join("store"))
        .envs(["ROMACS_RUNTIME_ROOT", "ROMACS_LISP_DIR", "LD_LIBRARY_PATH"].iter()
              .filter_map(|name| Some((name, std::env::var_os(name)?))))
        .envs(env.iter().copied());
    let output = command.output().unwrap();
    assert!(output.status.success(), "{name}: {}", String::from_utf8_lossy(&output.stderr));
    String::from_utf8_lossy(&output.stdout).into_owned()
}

/// The artifacts in ROOT's store, with when each was published: a compile
/// that publishes the same artifact again changes its time.
fn artifacts(root: &Path) -> std::collections::BTreeMap<std::path::PathBuf, std::time::SystemTime> {
    let generations = std::fs::read_dir(root.join("store")).unwrap().flatten().filter(|e| e.file_name().len() == 16);
    generations.flat_map(|g| std::fs::read_dir(g.path()).unwrap().flatten())
        .filter(|key| key.path().is_dir())
        .flat_map(|key| std::fs::read_dir(key.path()).unwrap().flatten())
        .filter(|f| f.path().extension().is_some_and(|e| e == "rlc"))
        .map(|f| (f.path(), f.metadata().unwrap().modified().unwrap()))
        .collect()
}

#[test]
fn homes_share_compiled_lisp_and_real_inputs_invalidate_it() {
    let root = std::env::temp_dir().join(format!("romacs-compiled-store-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(root.join("lib")).unwrap();
    compiled_store::seed(&root.join("store"));
    let lib = |name: &str, text: &str| {
        std::fs::write(root.join("lib").join(format!("{name}.el")), text).unwrap();
        // A sibling `.elc`: GNU would load compiled code, so Romacs does.
        std::fs::write(root.join("lib").join(format!("{name}.elc")), "").unwrap();
    };
    lib("t-store-m", MACROS);
    lib("t-store-u", USER);
    let home = root.join("store/home").display().to_string();
    let expected = |value: u8, path: &str| format!("({value} {home} {path} nil)");

    let (store, worlds) = world(&root);
    let world = (store, worlds.as_str());
    // Only the artifacts that are new, or published again, since BEFORE.
    let compiled = |before: &std::collections::BTreeMap<_, _>| -> usize {
        artifacts(&root).iter().filter(|(path, time)| before.get(*path) != Some(*time)).count()
    };
    let first = session(&root, "a", &[]);
    assert_eq!(first, expected(1, "/usr/bin:/bin"));
    let warm = artifacts(&root);
    // Another HOME, and a variable compiles do not inherit: nothing compiles.
    assert_eq!(session(&root, "b", &[("ORGANIZATION", "elsewhere")]), first);
    assert_eq!(compiled(&warm), 0, "a second HOME shares every artifact");

    // A macro dependency's source changed: it and its user compile again.
    std::fs::write(root.join("lib/t-store-m.el"), MACROS.replace("() 1)", "() 2)")).unwrap();
    assert_eq!(session(&root, "c", &[world]), expected(2, "/usr/bin:/bin"));
    assert_eq!(compiled(&warm), 2);
    let warm = artifacts(&root);
    assert_eq!(session(&root, "d", &[world]), expected(2, "/usr/bin:/bin"));
    assert_eq!(compiled(&warm), 0);

    // An inherited variable the compile read changed: its reader compiles again.
    let path = "/usr/local/bin:/usr/bin:/bin";
    assert_eq!(session(&root, "e", &[("PATH", path)]), expected(2, path));
    assert_eq!(compiled(&warm), 1);
    let warm = artifacts(&root);
    assert_eq!(session(&root, "f", &[("PATH", path), world]), expected(2, path));
    assert_eq!(compiled(&warm), 0, "the PATH a compile read holds again");
    let _ = std::fs::remove_dir_all(&root);
}

/// Prints a session's compiled-Lisp store placement and whether its boot took from that store.
const PLACED: &str = "(let* ((stats (romacs-compiled-lisp-stats)) (placed (equal (plist-get stats :store) (getenv \"EXPECTED_LISP\")))) (prin1 (list 'placed placed (and placed (> (or (plist-get stats :taken) 0) 0)))))";

/// `ROMACS_WORLD_STORE` places a batch session's worlds alone, here a store
/// that is refused, so the session boots from source and starts no builder.
/// `--world-store` places its compiled Lisp too, in `lisp/` beside them:
/// it makes `lisp/` from scratch when absent, makes any missing subdirectories,
/// and its boot takes what a seeded store holds.
#[test]
fn only_the_command_line_places_compiled_lisp_beside_the_worlds() {
    let root = std::env::temp_dir().join(format!("romacs-compiled-placed-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    let seed = root.join("seed");
    compiled_store::seed(&seed);
    let cases = [
        ("environment", false, false, "(placed nil nil)"),
        ("flag-seeded", true, true, "(placed t t)"),
        ("flag-absent", true, false, "(placed t nil)"),
    ];
    for (name, flag, seeded, expected) in cases {
        let (home, worlds) = (root.join(name).join("home"), root.join(name).join("stores/worlds"));
        std::fs::create_dir_all(home.join("tmp")).unwrap();
        let lisp = root.join(name).join("stores/lisp");
        if seeded {
            std::fs::create_dir_all(&worlds).unwrap();
            std::fs::write(worlds.join("not-a-store"), "").unwrap();
            compiled_store::seed(&lisp);
            std::fs::remove_dir_all(lisp.join("home")).unwrap();
        } else if flag {
            // A prepared batch world with no sibling `lisp/`: restores without boot compiles
            // while exercising `batch.rs` creating `lisp/` and `lisp/home/` from scratch.
            std::fs::create_dir_all(worlds.parent().unwrap()).unwrap();
            let copied = Command::new("cp").args(["-a", "--reflink=auto"])
                .arg(seed.join("worlds-2")).arg(&worlds).status().unwrap();
            assert!(copied.success(), "{name}: copying prepared batch world");
            assert!(!lisp.exists(), "{name}: sibling lisp/ must start absent");
        } else {
            std::fs::create_dir_all(&worlds).unwrap();
            std::fs::write(worlds.join("not-a-store"), "").unwrap();
        }
        let mut command = Command::new(env!("CARGO_BIN_EXE_romacs-vm-gui"));
        if flag { command.arg("--world-store").arg(&worlds); }
        let output = command.args(["-Q", "--batch", "--eval", PLACED])
            .env_clear().env("PATH", "/usr/bin:/bin").env("HOME", &home).env("XDG_CONFIG_HOME", home.join("config"))
            .env("XDG_CACHE_HOME", home.join("cache")).env("TMPDIR", home.join("tmp")).env("LANG", "C.UTF-8")
            .env("ROMACS_COMPILED_LISP", "on").env("ROMACS_WORLD_STORE", &worlds)
            .env("EXPECTED_LISP", &lisp)
            .envs(["ROMACS_RUNTIME_ROOT", "ROMACS_LISP_DIR", "LD_LIBRARY_PATH"].iter()
                  .filter_map(|name| Some((name, std::env::var_os(name)?))))
            .output().unwrap();
        assert!(output.status.success(), "{name}: {}", String::from_utf8_lossy(&output.stderr));
        let said = String::from_utf8_lossy(&output.stdout).into_owned();
        assert_eq!(said, expected, "{name}: {said}");
        assert_eq!(lisp.join("home").exists(), flag, "{name}");
        assert_eq!(lisp.exists(), flag, "{name}");
    }
    let _ = std::fs::remove_dir_all(&root);
}

/// The builder of a cold store that `ROMACS_WORLD_STORE` names is started
/// with `--world-store`, and still places no compiled Lisp beside it.
#[test]
fn a_world_builder_places_no_compiled_lisp_beside_the_worlds() {
    let root = std::env::temp_dir().join(format!("romacs-compiled-builder-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    let (home, worlds) = (root.join("home"), root.join("stores/worlds"));
    std::fs::create_dir_all(home.join("tmp")).unwrap();
    std::fs::create_dir_all(&worlds).unwrap();
    // Waits for the builder, which a session would leave running.
    let output = Command::new(env!("CARGO_BIN_EXE_romacs-vm-gui")).args(["--world-build", "--batch"])
        .env_clear().env("PATH", "/usr/bin:/bin").env("HOME", &home).env("XDG_CONFIG_HOME", home.join("config"))
        .env("XDG_CACHE_HOME", home.join("cache")).env("TMPDIR", home.join("tmp")).env("LANG", "C.UTF-8")
        .env("ROMACS_COMPILED_LISP", "on").env("ROMACS_WORLD_STORE", &worlds)
        .envs(["ROMACS_RUNTIME_ROOT", "ROMACS_LISP_DIR", "LD_LIBRARY_PATH"].iter()
              .filter_map(|name| Some((name, std::env::var_os(name)?))))
        .output().unwrap();
    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    assert!(std::fs::read_dir(&worlds).unwrap().next().is_some(), "the world was built there");
    assert!(!root.join("stores/lisp").exists());
    let _ = std::fs::remove_dir_all(&root);
}

/// A user's library on `load-path` with no `.elc` compiles into the store
/// (ledger/divergences VM2-LOADCOMPILED) whatever the entry's spelling: a `~`
/// entry, a relative one and nil each name a directory under the session's
/// `default-directory` (lread.c openp), not the process's directory nor the
/// store's HOME and directory a compile runs in. So the compile finds the
/// library's sibling, and the next session loads the artifact without
/// starting a compile.
#[test]
fn a_load_path_library_compiles_through_tilde_relative_and_nil_entries() {
    let root = std::env::temp_dir().join(format!("romacs-compiled-spellings-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    compiled_store::seed(&root.join("store"));
    // (name, the process's directory under its HOME, `default-directory`
    // under it, the load-path entry as Lisp): the two directories agree for
    // `relative', so a resolution recorded absolute must hold against the
    // relative entry, and differ for `relative-elsewhere' and `nil'.
    for (name, cwd, directory, entry) in [("tilde", "", ".", "\"~/lib\""), ("relative", "", ".", "\"lib\""),
                                          ("relative-elsewhere", "lib", ".", "\"lib\""), ("nil", "", "lib", "nil")] {
        let home = root.join(name);
        for dir in ["config", "cache", "tmp", "lib"] {
            std::fs::create_dir_all(home.join(dir)).unwrap();
        }
        std::fs::write(home.join("lib/t-sib-b.el"), ";;; -*- lexical-binding: t -*-\n(defmacro t-sib-val () 42)\n(provide 't-sib-b)\n").unwrap();
        std::fs::write(home.join("lib/t-sib-a.el"), ";;; -*- lexical-binding: t -*-\n(eval-when-compile (require 't-sib-b))\n(defun t-sib-f () (t-sib-val))\n(provide 't-sib-a)\n").unwrap();
        let form = format!("(progn (setq default-directory (file-name-as-directory (expand-file-name {directory:?} \"~\"))) \
                            (push {entry} load-path) (require 't-sib-a) (princ (t-sib-f)))");
        // What the session printed, and whether it started a compile.
        let run = || {
            let output = Command::new(env!("CARGO_BIN_EXE_romacs-vm-gui"))
                .args(["-Q", "--batch", "--eval", &form])
                .current_dir(home.join(cwd))
                .env_clear().env("PATH", "/usr/bin:/bin").env("HOME", &home).env("XDG_CONFIG_HOME", home.join("config"))
                .env("XDG_CACHE_HOME", home.join("cache")).env("TMPDIR", home.join("tmp")).env("LANG", "C.UTF-8")
                .env("ROMACS_COMPILED_LISP", "on").env("ROMACS_COMPILED_LISP_STORE", root.join("store"))
                .env("ROMACS_COMPILED_LISP_TRACE", "1").envs([world(&root)])
                .envs(["ROMACS_RUNTIME_ROOT", "ROMACS_LISP_DIR", "LD_LIBRARY_PATH"].iter()
                      .filter_map(|name| Some((name, std::env::var_os(name)?))))
                .output().unwrap();
            let stderr = String::from_utf8_lossy(&output.stderr);
            assert!(output.status.success(), "{name}: {stderr}");
            (String::from_utf8_lossy(&output.stdout).into_owned(), stderr.contains("romacs-compiled-lisp: {\"compile\""))
        };
        assert_eq!(run(), ("42".into(), true), "{name}: the first session compiles");
        let compiled = artifacts(&root);
        let taken = || uses(&root.join("store"), &format!("{name}/lib/t-sib-a.el"));
        let before = taken();
        assert_eq!(run(), ("42".into(), false), "{name}: the second session started a compile");
        assert_eq!(artifacts(&root), compiled, "{name}: the second session compiled again");
        assert!(taken() > before, "{name}: the second session did not load t-sib-a's artifact");
    }
    let _ = std::fs::remove_dir_all(&root);
}

/// Loads the user twice: as it is, after an edit of each file its compile
/// used, and after the link to their directory leads to another one. What it
/// is each time, and whether that load took an artifact: the first makes it,
/// and the second finds that what it was made from holds.
const RELOAD: &str = r#"(let* ((taken (lambda () (plist-get (romacs-compiled-lisp-stats) :taken)))
       (dir (file-name-directory (locate-library "t-value")))
       (write (lambda (name text) (write-region text nil (expand-file-name name dir) nil 'quiet))))
  (dolist (change (list #'ignore
                        (lambda () (funcall write "t-value.el" ";;; -*- lexical-binding: t -*-\n(defun t-value () 'edited)\n(provide 't-value)\n"))
                        (lambda () (funcall write "t-data" "edited"))
                        (lambda () (make-symbolic-link "b" (directory-file-name dir) t))))
    (funcall change)
    (load "t-value" nil t)
    (dotimes (_ 2)
      (let ((before (funcall taken)))
        (load "t-user" nil t)
        (princ (format "%S %S\n" (t-user) (> (funcall taken) before)))))))"#;

/// What RELOAD prints in a batch session over ROOT's libraries and store,
/// with compiled Lisp SETTING.
fn reload_session(root: &Path, setting: &str) -> String {
    let [lib, current] = ["lib", "current"].map(|name| root.join(name));
    for dir in ["tmp", "lib", "a", "b"] { std::fs::create_dir_all(root.join(dir)).unwrap(); }
    let _ = std::fs::remove_file(&current);
    std::os::unix::fs::symlink("a", &current).unwrap();
    // The other directory's data is what the first one's is edited to.
    for (dir, value, data) in [("a", "old", "old"), ("b", "linked", "edited")] {
        let value = format!(";;; -*- lexical-binding: t -*-\n(defun t-value () '{value})\n(provide 't-value)\n");
        std::fs::write(root.join(dir).join("t-value.el"), value).unwrap();
        std::fs::write(root.join(dir).join("t-data"), data).unwrap();
    }
    std::fs::write(lib.join("t-user.el"), ";;; -*- lexical-binding: t -*-\n(eval-when-compile (require 't-value))\n\
        (defun t-user () (list (eval-when-compile (t-value)) (eval-when-compile (with-temp-buffer\n\
          (insert-file-contents (expand-file-name \"t-data\" (file-name-directory (locate-library \"t-value\"))))\n\
          (buffer-string)))))\n(provide 't-user)\n").unwrap();
    // Siblings `.elc`: GNU would load compiled code, so Romacs does.
    for name in ["a/t-value.elc", "b/t-value.elc", "lib/t-user.elc"] { std::fs::write(root.join(name), "").unwrap(); }
    let output = Command::new(env!("CARGO_BIN_EXE_romacs-vm-gui"))
        .args(["-Q", "--batch", "-L"]).arg(&lib).arg("-L").arg(&current).args(["--eval", RELOAD])
        .env_clear().env("PATH", "/usr/bin:/bin").env("HOME", root).env("TMPDIR", root.join("tmp")).env("LANG", "C.UTF-8")
        .env("ROMACS_COMPILED_LISP", setting).env("ROMACS_COMPILED_LISP_STORE", root.join("store")).envs([world(root)])
        .envs(["ROMACS_RUNTIME_ROOT", "ROMACS_LISP_DIR", "LD_LIBRARY_PATH"].iter()
            .filter_map(|name| Some((name, std::env::var_os(name)?))))
        .output().unwrap();
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(output.status.success(), "{setting}: {stderr}");
    String::from_utf8(output.stdout).unwrap()
}

/// A library loaded again in one session is what its files say now: an
/// artifact taken before is not taken once a file its compile loaded, or
/// read, was edited, or the name it had leads to another.
#[test]
fn a_library_reloaded_after_its_inputs_changed_is_not_the_old_artifact() {
    let root = std::env::temp_dir().join(format!("romacs-reload-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    compiled_store::seed(&root.join("store"));
    for (setting, second) in [("off", "nil"), ("on", "t")] {
        let want: String = ["old \"old\"", "edited \"old\"", "edited \"edited\"", "linked \"edited\""]
            .map(|user| format!("({user}) nil\n({user}) {second}\n")).concat();
        assert_eq!(reload_session(&root, setting), want, "{setting}");
    }
    let _ = std::fs::remove_dir_all(&root);
}
