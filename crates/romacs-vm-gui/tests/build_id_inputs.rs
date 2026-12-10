//! What `ROMACS_BUILD_ID` hashes (`build_id.rs`, `build.rs`), over a workspace
//! of the test's own: an input's edit moves the id, and what is no input
//! does not.

#[path = "../build_id.rs"]
mod inputs;

use std::fs;
use std::path::Path;

/// The bytes the id hashes of WORKSPACE's files.
fn hashed(workspace: &Path) -> Vec<u8> {
    let mut bytes = Vec::new();
    inputs::feed(&inputs::sources(workspace).unwrap(), &mut |chunk| bytes.extend_from_slice(chunk)).unwrap();
    bytes
}

fn write(workspace: &Path, relative: &str, text: &str) {
    let path = workspace.join(relative);
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, text).unwrap();
}

/// A workspace whose one crate's build script reads `assets/icons` from its
/// package, as the icon font's does, and names the workspace's root.
fn workspace() -> (tempfile::TempDir, std::path::PathBuf) {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    write(&root, "Cargo.toml", "[workspace]\nmembers = [\"crates/icons\"]\n");
    write(&root, "Cargo.lock", "version = 4\n");
    write(&root, "crates/icons/Cargo.toml", "[package]\nname = \"icons\"\n");
    write(&root, "crates/icons/src/lib.rs", "");
    write(&root, "crates/icons/build.rs", "fn main() { let _ = (\"../../assets/icons\", \"../..\"); }\n");
    write(&root, "assets/icons/codepoints.txt", "e900 romacs\n");
    write(&root, "assets/icons/romacs.svg", "<svg/>\n");
    write(&root, "notes.txt", "no input\n");
    (dir, root)
}

/// romacs#293: a file under a directory a build script names, by a path
/// from its package, is an input; the directory is watched for new files.
#[test]
fn an_edit_under_a_directory_a_build_script_names_moves_the_id() {
    let (_dir, root) = workspace();
    let sources = inputs::sources(&root).unwrap();
    assert!(sources.watched.contains(&root.join("assets/icons")), "{:?}", sources.watched);
    let before = hashed(&root);
    write(&root, "assets/icons/codepoints.txt", "e901 romacs\n");
    let edited = hashed(&root);
    assert_ne!(before, edited, "codepoints.txt is an input");
    write(&root, "assets/icons/new.svg", "<svg/>\n");
    assert_ne!(edited, hashed(&root), "a new file there is an input");
}

/// This workspace's icon font sources, which the icon font's build script
/// names as `../../assets/icons`, are hashed, every file of them, and the
/// directory is watched.
#[test]
fn this_workspace_hashes_every_icon_source() {
    let workspace = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..").canonicalize().unwrap();
    let sources = inputs::sources(&workspace).unwrap();
    let icons = workspace.join("assets/icons");
    assert!(sources.watched.contains(&icons), "{icons:?} is not watched");
    let mut entries: Vec<_> = fs::read_dir(&icons).unwrap().map(|entry| entry.unwrap().path()).collect();
    entries.sort();
    assert!(entries.len() > 3, "{entries:?}");
    for path in entries.iter().filter(|path| path.extension().is_none_or(|e| e != "md")) {
        assert!(sources.files.iter().any(|(_, hashed)| hashed == path), "{path:?} is not hashed");
    }
}

/// The workspace's root, which `../..` names, is no directory input.
#[test]
fn the_workspace_a_build_script_names_is_no_input() {
    let (_dir, root) = workspace();
    let before = hashed(&root);
    write(&root, "notes.txt", "still no input\n");
    assert_eq!(before, hashed(&root));
    assert!(!inputs::sources(&root).unwrap().watched.contains(&root), "the root is not watched");
}
