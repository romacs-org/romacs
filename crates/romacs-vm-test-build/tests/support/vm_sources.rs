//! Rust sources for checks that inspect the whole VM, named relative to `crates/romacs-vm/src`.
#[path = "source_files.rs"]
mod source_files;
#[path = "vm_root.rs"]
mod vm_root;
pub use vm_root::vm_root;

pub fn sources() -> Vec<(String, String)> {
    let src = vm_root().join("src");
    source_files::under(&src, Some("rs")).into_iter().map(|path| {
        let name = path.strip_prefix(&src).unwrap().to_string_lossy().into_owned();
        (name, std::fs::read_to_string(path).unwrap())
    }).collect()
}
