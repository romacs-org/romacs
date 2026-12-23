//! Explicit path to `crates/romacs-vm` for VM-free source rules.
use std::path::{Path, PathBuf};

/// The `crates/romacs-vm` crate directory in this workspace.
pub fn vm_root() -> PathBuf {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../romacs-vm")
        .canonicalize()
        .expect("crates/romacs-vm beside romacs-vm-test-build");
    assert!(root.join("Cargo.toml").is_file(), "{}: missing Cargo.toml", root.display());
    root
}
