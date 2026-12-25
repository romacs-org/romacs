//! Every file of the Lisp tree compiles (`--compile-lisp-tree`, as an
//! installer runs it), but those `lisp_tree_compile_failures.txt` lists.
//! The installer and world build can load source when compilation fails.
//! This check compares the recorded diagnostics, lets no other file load as
//! source unless its own text asks for it, reports recovered libraries,
//! and lets a trunk recorder remove their rows. A row names its file where
//! it was; the check knows it as its library, wherever the tree keeps it.
#[cfg(target_os = "linux")]
#[path = "../../romacs-vm/tests/support/disk_tempdir.rs"]
mod disk_tempdir;
#[cfg(target_os = "linux")]
use disk_tempdir::disk_tempdir;
#[cfg(target_os = "linux")]
#[path = "support/lisp_tree.rs"]
mod lisp_tree;
use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;
#[cfg(target_os = "linux")]
use std::path::PathBuf;
#[cfg(target_os = "linux")]
use std::process::Command;

const BASELINE: &str = "crates/romacs-vm-gui/tests/lisp_tree_compile_failures.txt";
#[cfg(target_os = "linux")]
const KNOWN: &str = include_str!("lisp_tree_compile_failures.txt");

/// Compile processes at a time.
#[cfg(target_os = "linux")]
const JOBS: usize = 4;

/// The path and diagnostic on a baseline row.
fn entry(line: &str) -> Option<(&str, &str)> {
    let line = line.trim();
    if line.is_empty() || line.starts_with('#') {
        return None;
    }
    Some(line.split_once(": ").unwrap_or_else(|| panic!("{BASELINE}: expected PATH: diagnostic in {line:?}")))
}

/// The library of the file at PATH, as `load` finds it by name: its file
/// name, or quail/NAME for an input method, whose names repeat others'.
fn library(path: &str) -> &str {
    let start = path.rfind('/').map_or(0, |slash| slash + 1);
    let dir = &path[..start];
    if dir == "quail/" || dir.ends_with("/quail/") { &path[start - "quail/".len()..] } else { &path[start..] }
}

/// The diagnostics a baseline's ROWS record, by library.
fn known_rows(rows: &str) -> BTreeMap<&str, &str> {
    rows.lines().filter_map(entry).map(|(file, why)| (library(file), why)).collect()
}

#[cfg(target_os = "linux")]
fn known() -> BTreeMap<&'static str, &'static str> {
    known_rows(KNOWN)
}

/// The compiler may put a source line before a serialization diagnostic.
fn diagnostic(reason: &str) -> &str {
    reason.strip_prefix("line ").and_then(|rest| rest.split_once(": "))
        .filter(|(line, _)| !line.is_empty() && line.bytes().all(|byte| byte.is_ascii_digit()))
        .map_or(reason, |(_, reason)| reason)
}

/// The repository's runtime tree, by its true name: the summary names
/// files by theirs.
#[cfg(target_os = "linux")]
fn tree() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../..").canonicalize().unwrap()
}

/// Whether DIR, or a directory under it, holds a file of library NAME.
#[cfg(target_os = "linux")]
fn holds(dir: &Path, name: &str) -> bool {
    std::fs::read_dir(dir).into_iter().flatten().flatten().map(|entry| entry.path())
        .any(|path| if path.is_dir() { holds(&path, name) } else { library(&path.to_string_lossy()) == name })
}

/// The compiled-Lisp store the check keeps across runs, under the target
/// directory: an artifact is keyed by its source's content and the compile
/// world's identity, and holds only while its observed inputs do, so a run
/// compiles what changed since the last and decides the rest without a
/// compile process (`--compile-lisp-tree`).
#[cfg(target_os = "linux")]
fn kept_store() -> PathBuf {
    use std::os::unix::fs::DirBuilderExt;
    let store = Path::new(env!("CARGO_TARGET_TMPDIR")).join("lisp-tree-store");
    match std::fs::DirBuilder::new().mode(0o700).create(&store) {
        Err(e) if e.kind() != std::io::ErrorKind::AlreadyExists => panic!("{}: {e}", store.display()),
        _ => store,
    }
}

/// `--compile-lisp-tree` over TREE into STORE, in the fresh private HOME
/// under ROOT: its summary.
#[cfg(target_os = "linux")]
fn compile_tree(tree: &Path, root: &Path, store: &Path) -> serde_json::Value {
    let home = root.join("home");
    for dir in ["config", "cache", "data", "state", "tmp"] {
        std::fs::create_dir_all(home.join(dir)).unwrap();
    }
    let output = Command::new(env!("CARGO_BIN_EXE_romacs-vm-gui"))
        .args(["--compile-lisp-tree", "--jobs", &JOBS.to_string()])
        .current_dir(tree)
        .env_clear().env("PATH", "/usr/bin:/bin").env("HOME", &home).env("XDG_CONFIG_HOME", home.join("config"))
        .env("XDG_CACHE_HOME", home.join("cache")).env("XDG_DATA_HOME", home.join("data"))
        .env("XDG_STATE_HOME", home.join("state")).env("TMPDIR", home.join("tmp")).env("LANG", "C.UTF-8")
        .env("ROMACS_RUNTIME_ROOT", tree)
        .env("ROMACS_COMPILED_LISP", "on").env("ROMACS_COMPILED_LISP_STORE", store)
        .envs(std::env::var_os("LD_LIBRARY_PATH").map(|v| ("LD_LIBRARY_PATH", v)))
        .output().unwrap();
    let stdout = String::from_utf8_lossy(&output.stdout);
    // Status 2: only files that failed to compile, which the summary lists.
    assert!(output.status.success() || output.status.code() == Some(2),
            "--compile-lisp-tree: {}\n{stdout}\n{}", output.status, String::from_utf8_lossy(&output.stderr));
    let line = stdout.lines().rev().find(|line| line.starts_with('{')).unwrap_or_else(|| panic!("no summary: {stdout}"));
    serde_json::from_str(line).unwrap()
}

/// Whether SOURCE, a file's text, itself asks to load as source for the reason
/// WHY its compile gives (romacs-compile.el `romacs-compile--source-reason`):
/// between the `-*-` of its first line (the second after a `#!`) or in the
/// Local Variables, closed by their `End:`, that no code follows.
fn asks_for_source(source: &str, why: &str) -> bool {
    let header = source.lines().find(|line| !line.starts_with("#!"))
        .and_then(|line| line.split("-*-").nth(1).filter(|_| line.matches("-*-").count() > 1));
    let no_code = |text: &str| text.lines().all(|line| line.trim().is_empty() || line.starts_with(';'));
    let locals = source.rsplit_once("\n;; Local Variables:").and_then(|(_, rest)| rest.split_once("\n;; End:"))
        .and_then(|(locals, after)| no_code(after).then_some(locals));
    let sets = |text: Option<&str>, name: &str| text.is_some_and(|text| text.split([';', '\n'])
        .filter_map(|entry| entry.split_once(':')).any(|(key, value)| (key.trim(), value.trim()) == (name, "t")));
    match why {
        "lexical-binding: nil" => !sets(header, "lexical-binding"),
        "no-byte-compile: t" => sets(header, "no-byte-compile") || sets(locals, "no-byte-compile"),
        _ => false,
    }
}

/// The failures in SUMMARY: the errors, and the source-only files with a known
/// error or whose text does not ask for it (`asks`, of a file and the reason).
fn errors(summary: &serde_json::Value, tree: &Path, known: &BTreeMap<&str, &str>, asks: impl Fn(&Path, &str) -> bool)
    -> BTreeMap<String, String> {
    let asks = &asks;
    ["errors", "source_only"].into_iter().flat_map(|kind| {
        summary[kind].as_array().unwrap().iter().filter_map(move |item| {
            let path = Path::new(item["file"].as_str().unwrap());
            let file = path.strip_prefix(tree).unwrap_or(path).to_string_lossy();
            let why = item["why"].as_str().unwrap();
            (kind == "errors" || known.contains_key(library(&file)) || !asks(path, why))
                .then(|| (file.into_owned(), why.to_owned()))
        })
    }).collect()
}

/// The new or changed compiler failures.
fn findings(errors: &BTreeMap<String, String>, known: &BTreeMap<&str, &str>) -> Vec<String> {
    errors.iter().filter_map(|(file, why)| match known.get(library(file)) {
        None => Some(format!("{file}: fails to compile: {why}; fix: make it compile")),
        Some(before) if *before != diagnostic(why) => {
            Some(format!("{file}: compiler failure changed from {before} to {why}; fix: make it compile"))
        }
        Some(_) => None,
    }).collect()
}

#[cfg(target_os = "linux")]
fn recording(tree: &Path) -> bool {
    if std::env::var_os("ROMACS_RECORD_LISP_COMPILE_FAILURES").as_deref() != Some("1".as_ref()) {
        return false;
    }
    if std::env::var_os("ROMACS_TRUNK_JOB").as_deref() == Some("1".as_ref()) {
        return true;
    }
    let git_root = std::env::var_os("ROMACS_VACUITY_GIT_ROOT");
    let checkout = git_root.as_deref().map_or(tree, Path::new);
    let branch = Command::new("git").current_dir(checkout).args(["symbolic-ref", "--quiet", "--short", "HEAD"])
        .env_remove("GIT_DIR").env_remove("GIT_WORK_TREE").env_remove("GIT_INDEX_FILE")
        .output().unwrap();
    assert!(branch.status.success() && branch.stdout == b"beta\n",
            "recording Lisp compile failures requires beta or ROMACS_TRUNK_JOB=1");
    true
}

fn retained(baseline: &str, errors: &BTreeMap<String, String>) -> String {
    let failing: BTreeSet<&str> = errors.keys().map(|file| library(file)).collect();
    baseline.split_inclusive('\n').filter(|line| entry(line).is_none_or(|(file, _)| failing.contains(library(file)))).collect()
}

#[cfg(target_os = "linux")]
fn record_fixes(path: &Path, baseline: &str, errors: &BTreeMap<String, String>) {
    let updated = retained(baseline, errors);
    if updated == baseline {
        return;
    }
    assert_eq!(std::fs::read_to_string(path).unwrap(), baseline, "{BASELINE} changed during the check");
    let draft = path.with_extension(format!("tmp-{}", std::process::id()));
    std::fs::write(&draft, updated).and_then(|()| std::fs::rename(&draft, path)).unwrap_or_else(|error| {
        let _ = std::fs::remove_file(draft);
        panic!("{}: {error}", path.display());
    });
}

// Linux's: world images are written from the world arena, which macOS does not have (src/world/arena.rs).
#[cfg(target_os = "linux")]
#[test]
fn every_file_of_the_lisp_tree_compiles_but_the_known_failures() {
    let tree = tree();
    let record = recording(&tree);
    let temp = disk_tempdir("tree-compile-");
    let root = temp.path().to_path_buf();
    let summary = compile_tree(&tree, &root, &kept_store());
    let empty = |field: &str| summary[field].as_array().is_none_or(Vec::is_empty);
    assert!(empty("failed") && empty("lost"), "files without a usable artifact: {summary}");
    // Every file of the tree was reached and came to one end.
    let count = |field: &str| summary[field].as_u64().or_else(|| summary[field].as_array().map(|a| a.len() as u64)).unwrap();
    let ends: u64 = ["compiled", "compiled_before", "source_only", "errors"].into_iter().map(count).sum();
    assert_eq!(count("files"), lisp_tree::inventory(&tree).len() as u64, "the run did not reach every file of the tree: {summary}");
    assert_eq!(ends, count("files"), "a file without an outcome: {summary}");
    // An unchanged tree's artifacts all hold already in the kept store.
    assert!(count("compiled") + count("compiled_before") > 1000, "the tree's files load as source: {summary}");
    let known = known();
    let errors = errors(&summary, &tree, &known, |file, why| {
        asks_for_source(&String::from_utf8_lossy(&std::fs::read(file).unwrap()), why)
    });
    let found = findings(&errors, &known);
    assert!(found.is_empty(), "{} of {} files:\n{}", found.len(), summary["files"], found.join("\n"));
    let failing: BTreeSet<&str> = errors.keys().map(|file| library(file)).collect();
    for (file, _) in KNOWN.lines().filter_map(entry).filter(|(file, _)| !failing.contains(library(file))) {
        let state = if tree.join(file).is_file() || holds(&tree.join("lisp"), library(file)) { "compiles now" } else { "removed from the tree" };
        eprintln!("{file}: {state}");
    }
    if record {
        record_fixes(&tree.join(BASELINE), KNOWN, &errors);
    }
}

#[test]
fn a_known_library_compiling_again_passes() {
    let listed = known_rows("lisp/a.el: old reason\nlisp/b.el: old reason\n");
    let errors = BTreeMap::from([("lisp/a.el".into(), "line 90: old reason".into())]);
    assert!(findings(&errors, &listed).is_empty());
}

#[test]
fn a_known_library_failing_differently_fails() {
    let listed = known_rows("lisp/a.el: old reason\n");
    let errors = BTreeMap::from([("lisp/a.el".into(), "new reason".into())]);
    assert!(!findings(&errors, &listed).is_empty());
}

#[test]
fn a_new_compiler_failure_fails() {
    let listed = known_rows("lisp/a.el: (error \"x\")\n");
    let errors = BTreeMap::from([("lisp/a.el".into(), "(error \"x\")".into()),
                                 ("lisp/b.el".into(), "(error \"x\")".into())]);
    assert_eq!(findings(&errors, &listed),
               ["lisp/b.el: fails to compile: (error \"x\"); fix: make it compile"]);
}

#[test]
fn an_existing_failure_switching_to_source_only_still_fails() {
    let listed = known_rows("lisp/a.el: old reason\n");
    let summary = serde_json::json!({"errors": [], "source_only": [
        {"file": "/tree/lisp/a.el", "why": "no-byte-compile"},
        {"file": "/tree/lisp/b.el", "why": "no-byte-compile"}
    ]});
    let measured = errors(&summary, Path::new("/tree"), &listed, |_, _| true);
    assert_eq!(findings(&measured, &listed),
               ["lisp/a.el: compiler failure changed from old reason to no-byte-compile; fix: make it compile"]);
}

#[test]
fn a_file_asks_for_source_in_its_header_or_its_closing_local_variables() {
    let plain = ";;; a.el -*- lexical-binding: t -*-\n";
    let locals = |end: &str| format!("{plain}(code)\n;; Local Variables:\n;; no-byte-compile: t\n{end}");
    for asking in [";;; b.el -*- no-byte-compile: t; lexical-binding:t -*-\n", "#!/bin/romacs\n;; -*- no-byte-compile: t -*-\n",
                   &locals(";; End:\n\n;;; a.el ends here\n")] {
        assert!(asks_for_source(asking, "no-byte-compile: t"), "{asking}");
    }
    for quiet in [plain, &locals(""), &locals(";; End:\n(more-code)\n"),
                  ";;; -*- not-no-byte-compile: t; no-byte-compile: this; -*-\n", ";;; b.el -*- no-byte-compile: t\n",
                  // Libraries that write the cookie elsewhere: autoinsert.el, bytecomp.el.
                  &format!("{plain}(insert \";;; Directory Local Variables  -*- no-byte-compile: t; -*-\\n\")\n"),
                  &format!("{plain}(defvar a nil \"\n\\;; Local Variables:\\n;; no-byte-compile: t\\n;; End:\")\n")] {
        assert!(!asks_for_source(quiet, "no-byte-compile: t"), "{quiet}");
    }
    assert!(asks_for_source(";;; c.el\n", "lexical-binding: nil") && !asks_for_source(plain, "lexical-binding: nil"));
    assert!(!asks_for_source(plain, "line 3: a constant that cannot be serialised: hash table"));
}

#[test]
fn a_file_that_does_not_ask_for_source_may_not_load_as_source() {
    let summary = serde_json::json!({"errors": [], "source_only": [
        {"file": "/tree/lisp/a.el", "why": "no-byte-compile: t"},
        {"file": "/tree/lisp/b.el", "why": "no-byte-compile: t"}
    ]});
    let measured = errors(&summary, Path::new("/tree"), &BTreeMap::new(), |file, _| file.ends_with("b.el"));
    assert_eq!(measured.keys().collect::<Vec<_>>(), ["lisp/a.el"]);
}

#[test]
fn a_known_library_is_known_wherever_the_tree_keeps_it() {
    let baseline = "lisp/language/ethiopic.el: (error \"x\")\nlisp/leim/quail/ethiopic.el: (error \"y\")\n";
    let listed = known_rows(baseline);
    let summary = serde_json::json!({"errors": [], "source_only": [
        {"file": "/tree/lisp/international/locales/ethiopic.el", "why": "(error \"x\")"},
        {"file": "/tree/lisp/international/quail/ethiopic.el", "why": "line 3: (error \"y\")"}
    ]});
    let measured = errors(&summary, Path::new("/tree"), &listed, |_, _| true);
    assert_eq!(measured.len(), 2, "{measured:?}");
    assert!(findings(&measured, &listed).is_empty());
    assert_eq!(retained(baseline, &measured), baseline);
}

#[test]
fn trunk_recording_drops_only_repaired_rows() {
    let baseline = "# known failures\nlisp/a.el: old reason\nlisp/b.el: still broken\n";
    let mut measured = BTreeMap::from([("lisp/a.el".into(), "old reason".into()),
                                       ("lisp/b.el".into(), "still broken".into())]);
    assert_eq!(retained(baseline, &measured), baseline);
    measured.remove("lisp/a.el");
    assert_eq!(retained(baseline, &measured), "# known failures\nlisp/b.el: still broken\n");
}
