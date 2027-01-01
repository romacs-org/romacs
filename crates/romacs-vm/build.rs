use sha2::{Digest, Sha256};
use std::{env, fs, path::{Path, PathBuf}, process::Command};

#[path = "runtime_epoch_build.rs"]
mod runtime_epoch_build;

#[path = "build/registry.rs"]
mod registry;
use registry::{generate_primitives, generate_variable_sites, rust_files};

/// Add this checkout to the list, in the Cargo profile directory it is building into
/// (`target/PROFILE/romacs-build-trees`), of the trees built there. An executable in that
/// directory assumes the tree compiled into it only when the list names it (host.rs,
/// `in_build_target`); one carried into another build's directory finds another list.
fn name_build_tree(root: &Path, out: &Path) {
    let (Some(profile), Some(tree)) = (out.ancestors().nth(3), root.parent().and_then(Path::parent)) else { return };
    let (list, line) = (profile.join("romacs-build-trees"), tree.display().to_string());
    let known = fs::read_to_string(&list).unwrap_or_default();
    if !known.lines().any(|known| known == line) {
        fs::write(&list, format!("{known}{line}\n")).unwrap_or_else(|error| panic!("cannot write {}: {error}", list.display()));
    }
}

fn hash_inputs(root: &Path, files: &[PathBuf], hash: &mut Sha256) {
    println!("cargo:rerun-if-changed=src");
    for path in files {
        hash.update(path.strip_prefix(root).unwrap().to_string_lossy().as_bytes());
        hash_file(path, hash);
    }
    println!("cargo:rerun-if-changed=build");
    for path in rust_files(&root.join("build")) {
        hash_file(&path, hash);
    }
    for path in ["Cargo.toml", "build.rs", "runtime_epoch_build.rs", "../../Cargo.lock"] {
        hash_file(&root.join(path), hash);
    }
}

fn hash_file(path: &Path, hash: &mut Sha256) {
    println!("cargo:rerun-if-changed={}", path.display());
    let bytes = fs::read(path)
        .unwrap_or_else(|error| panic!("cannot read compiler identity input {}: {error}", path.display()));
    hash.update((bytes.len() as u64).to_le_bytes());
    hash.update(bytes);
}

/// The file PATH, or the files of the directory PATH, in order.
fn files_at(path: &Path) -> std::io::Result<Vec<PathBuf>> {
    if path.is_file() {
        return Ok(vec![path.to_owned()]);
    }
    let mut files = fs::read_dir(path)?.map(|entry| Ok(entry?.path())).collect::<std::io::Result<Vec<_>>>()?;
    files.retain(|path| path.is_file());
    files.sort();
    Ok(files)
}

/// Digest what the analysis of a tree-sitter query depends on besides its
/// text: the query compiler, the C runtime it reads grammars through, and
/// the grammars, as locked.
/// Decisions kept on disk (`src/treesit/query_store.rs`) hold while this does.
fn query_engine(root: &Path) -> std::io::Result<String> {
    let mut hash = Sha256::new();
    let mut files = rust_files(&root.join("src/treesit/query"));
    for source in ["romacs-grammars/Cargo.toml", "romacs-grammars/build.rs", "romacs-grammars/src",
                   "romacs-grammars/kotlin", "romacs-grammars/kotlin/tree_sitter", "vendor/tree-sitter/src",
                   "vendor/tree-sitter/include/tree_sitter", "vendor/tree-sitter/binding_rust"] {
        files.extend(files_at(&root.join("..").join(source))?);
    }
    for path in files {
        hash_file(&path, &mut hash);
    }
    let lock = fs::read_to_string(root.join("../../Cargo.lock"))?;
    for package in lock.split("[[package]]").filter(|package| {
        package.lines().any(|line| line.starts_with("name = ") && line.contains("tree-sitter"))
    }) {
        hash.update(package);
    }
    hash.update(env::var("TARGET").unwrap_or_default());
    Ok(data_encoding::HEXLOWER.encode(&hash.finalize()[..16]))
}

fn main() {
    let root = env::current_dir().unwrap();
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    name_build_tree(&root, &out);
    let files = rust_files(&root.join("src"));
    generate_primitives(&root, &out, &files);
    generate_variable_sites(&root, &out, &files);
    let engine = query_engine(&root).unwrap_or_else(|error| panic!("cannot digest the query compiler: {error}"));
    println!("cargo:rustc-env=ROMACS_QUERY_ENGINE={engine}");
    let mut hash = runtime_epoch_build::build_hash(&root.join("../.."));
    hash_inputs(&root, &files, &mut hash);
    let mut features: Vec<_> = env::vars()
        .filter(|(name, _)| {
            name.starts_with("CARGO_FEATURE_")
                || matches!(
                    name.as_str(),
                    "TARGET" | "CARGO_CFG_TARGET_ENDIAN" | "CARGO_CFG_TARGET_POINTER_WIDTH"
                )
        })
        .collect();
    features.sort();
    for (name, value) in features {
        hash.update(name.as_bytes());
        hash.update([0]);
        hash.update(value.as_bytes());
        hash.update([0]);
    }
    let rustc = Command::new(env::var_os("RUSTC").unwrap())
        .arg("-vV")
        .output()
        .unwrap();
    assert!(rustc.status.success());
    hash.update(rustc.stdout);
    let id = data_encoding::HEXLOWER.encode(&hash.finalize());
    println!("cargo:rustc-env=ROMACS_COMPILER_ID={id}");
}
