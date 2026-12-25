//! Lists romacs-vm's test files for `modules!`, `gnu_modules!` and
//! `counting_modules!` (src/lib.rs), as `list.rs` writes a package's lists. A
//! file that counts allocations (it uses `crate::counting_alloc`) is a module
//! of `counting`, whose allocator counts them. Any other that boots GNU's Lisp
//! (it includes `gnu_lisp.rs` transitively) is a module of `gnu`, whose
//! executable restores that boot from a world. The rest are modules of `all`.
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
    list::write(tests, &["modules.rs", "gnu_modules.rs", "counting_modules.rs"], |source| match gnu::target(source, &support) {
        "counting" => "counting_modules.rs",
        "gnu" => "gnu_modules.rs",
        _ => "modules.rs",
    });
    Ok(())
}
