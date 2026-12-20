//! Lists romacs-vm's test files for `modules!` and `gnu_modules!`
//! (src/lib.rs), as `list.rs` writes a package's lists. A file that boots
//! GNU's Lisp (it includes `gnu_lisp.rs` transitively) is a module of
//! `gnu`, whose executable restores that boot from a world; every other file
//! is a module of `all`.
//!
//! This is romacs-vm's test list, built here rather than by romacs-vm's own
//! build script: Cargo rebuilds a package's library whenever its build
//! script runs again, and a script that watches `tests/` runs again on every
//! edit under it. This package is a dev-dependency of romacs-vm, so such an
//! edit rebuilds romacs-vm's test units (its library compiled for its unit
//! tests among them), not the library the other packages and the binary
//! link.
use std::path::Path;

mod gnu;
mod list;

fn main() -> std::io::Result<()> {
    let tests = Path::new("../romacs-vm/tests");
    let mut files = Vec::new();
    for entry in std::fs::read_dir(tests.join("support"))? {
        let entry = entry?;
        let path = entry.path();
        if path.extension().is_some_and(|ext| ext == "rs") {
            let name = entry.file_name().to_string_lossy().into_owned();
            files.push((name, std::fs::read_to_string(path)?));
        }
    }
    let support = gnu::support(&files);
    list::write(tests, &["modules.rs", "gnu_modules.rs"], |source| {
        if support.iter().any(|file| gnu::includes(source, file)) {
            "gnu_modules.rs"
        } else {
            "modules.rs"
        }
    });
    Ok(())
}
