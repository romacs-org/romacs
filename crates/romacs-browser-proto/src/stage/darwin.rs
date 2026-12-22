//! macOS CEF framework discovery and `.app` / helper bundle staging.
//!
//! CEF on macOS loads its framework and spawns its subprocess helpers from
//! conventional bundle paths relative to the main app bundle. The native
//! Chromium renderer sandbox blocks `dlopen` through a symlink pointing
//! outside `Contents/Frameworks`, so the framework tree is copied in place
//! using [`std::fs::copy`] (which clones via `fclonefileat` on APFS) while
//! preserving valid internal relative symlinks and rejecting any escaping
//! symlink:
//!
//! ```text
//! romacs-browser.app/
//!   Contents/
//!     Info.plist
//!     MacOS/
//!       romacs-browser
//!     Frameworks/
//!       Chromium Embedded Framework.framework/
//!         Chromium Embedded Framework
//!         Libraries/libcef_sandbox.dylib
//!         Resources/icudtl.dat
//!       romacs-browser Helper.app/Contents/{Info.plist,MacOS/romacs-browser Helper}
//!       romacs-browser Helper (GPU).app/...
//!       romacs-browser Helper (Renderer).app/...
//!       romacs-browser Helper (Plugin).app/...
//!       romacs-browser Helper (Alerts).app/...
//! ```

use std::hash::{Hash, Hasher};
use std::io;
use std::path::{Component, Path, PathBuf};

use super::{HELPER, copy_helper, hash_meta, same_length};

/// Top-level macOS app bundle directory name.
pub const APP_BUNDLE: &str = "romacs-browser.app";
/// CEF framework bundle directory name under `Contents/Frameworks/`.
pub const FRAMEWORK: &str = "Chromium Embedded Framework.framework";
/// Main CEF dynamic library inside [`FRAMEWORK`].
pub const FRAMEWORK_BINARY: &str = "Chromium Embedded Framework";
/// CEF's sandbox dynamic library path relative to [`FRAMEWORK`].
pub const SANDBOX_DYLIB: &str = "Libraries/libcef_sandbox.dylib";
/// Bundle identifier for the main `romacs-browser.app` bundle.
pub const BUNDLE_ID: &str = "org.thanosapollo.romacs.browser";
/// `NSPrincipalClass` declared in staged `Info.plist` files.
pub const PRINCIPAL_CLASS: &str = "RomacsBrowserApplication";
/// Base executable and bundle prefix for macOS Chromium helper apps.
pub const HELPER_BASE_NAME: &str = "romacs-browser Helper";
/// Minimum macOS deployment target written to `LSMinimumSystemVersion`.
pub const MINIMUM_SYSTEM_VERSION: &str = "12.0";

/// One macOS helper `.app` bundle variant placed beside [`FRAMEWORK`] under
/// `Contents/Frameworks/`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct HelperVariant {
    /// Suffix appended to [`HELPER_BASE_NAME`], e.g. `""` or `" (GPU)"`.
    pub suffix: &'static str,
    /// Lowercase identifier component appended to `{BUNDLE_ID}.helper`, or
    /// empty for the unsuffixed base helper.
    pub id_suffix: &'static str,
}

impl HelperVariant {
    /// Executable and `CFBundleName` value, e.g. `romacs-browser Helper (GPU)`.
    #[must_use]
    pub fn executable_name(&self) -> String { format!("{HELPER_BASE_NAME}{}", self.suffix) }

    /// Bundle directory name, e.g. `romacs-browser Helper (GPU).app`.
    #[must_use]
    pub fn bundle_name(&self) -> String { format!("{HELPER_BASE_NAME}{}.app", self.suffix) }

    /// `CFBundleIdentifier` value for this helper variant.
    #[must_use]
    pub fn bundle_id(&self) -> String {
        if self.id_suffix.is_empty() {
            format!("{BUNDLE_ID}.helper")
        } else {
            format!("{BUNDLE_ID}.helper.{}", self.id_suffix)
        }
    }
}

/// Base helper and the suffixed variants Chromium launches beside it.
pub const HELPER_VARIANTS: &[HelperVariant] = &[
    HelperVariant { suffix: "", id_suffix: "" },
    HelperVariant { suffix: " (GPU)", id_suffix: "gpu" },
    HelperVariant { suffix: " (Renderer)", id_suffix: "renderer" },
    HelperVariant { suffix: " (Plugin)", id_suffix: "plugin" },
    HelperVariant { suffix: " (Alerts)", id_suffix: "alerts" },
];

/// Locate `Chromium Embedded Framework.framework` in `dir`, directly under
/// `dir`, or under `dir/Release/`.
pub(super) fn framework_at(dir: &Path) -> Option<PathBuf> {
    if is_framework(dir) {
        return Some(dir.to_path_buf());
    }
    let direct = dir.join(FRAMEWORK);
    if is_framework(&direct) {
        return Some(direct);
    }
    let release = dir.join("Release").join(FRAMEWORK);
    is_framework(&release).then_some(release)
}

/// Whether DIR holds what every start needs: the library, its ICU data and
/// the sandbox each subprocess loads. `cef_framework` in tools/install.sh
/// asks the same.
fn is_framework(dir: &Path) -> bool {
    [FRAMEWORK_BINARY, "Resources/icudtl.dat", SANDBOX_DYLIB].iter().all(|file| dir.join(file).is_file())
}

pub(super) fn staged_macos_dir(stage_dir: &Path) -> PathBuf {
    stage_dir.join(APP_BUNDLE).join("Contents").join("MacOS")
}

/// Pure `Info.plist` content for the main helper bundle and subprocess
/// helper bundles.
#[must_use]
pub(super) fn plist(executable: &str, bundle_id: &str) -> String {
    format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
         <!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \
         \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n\
         <plist version=\"1.0\">\n\
         <dict>\n\
         <key>CFBundleExecutable</key><string>{executable}</string>\n\
         <key>CFBundleIdentifier</key><string>{bundle_id}</string>\n\
         <key>CFBundleName</key><string>{executable}</string>\n\
         <key>CFBundlePackageType</key><string>APPL</string>\n\
         <key>CFBundleVersion</key><string>1</string>\n\
         <key>LSMinimumSystemVersion</key><string>{MINIMUM_SYSTEM_VERSION}</string>\n\
         <key>NSPrincipalClass</key><string>{PRINCIPAL_CLASS}</string>\n\
         <key>LSUIElement</key><true/>\n\
         </dict>\n\
         </plist>\n"
    )
}

/// Metadata-only fingerprint of the framework tree and bundle constants:
/// detects in-place file edits, atomic replacements, additions, removals,
/// and symlink retargeting without reading file contents.
pub(super) fn hash_framework(framework: &Path, hasher: &mut impl Hasher) -> io::Result<()> {
    "darwin-bundle-v2".hash(hasher);
    PRINCIPAL_CLASS.hash(hasher);
    BUNDLE_ID.hash(hasher);
    HELPER_BASE_NAME.hash(hasher);
    for variant in HELPER_VARIANTS {
        variant.suffix.hash(hasher);
        variant.id_suffix.hash(hasher);
    }
    let resolved = std::fs::canonicalize(framework)?;
    resolved.hash(hasher);
    hash_tree(&resolved, hasher)
}

fn hash_tree(dir: &Path, hasher: &mut impl Hasher) -> io::Result<()> {
    std::fs::metadata(dir)?.modified()?.hash(hasher);
    let mut entries = std::fs::read_dir(dir)?
        .map(|entry| entry.map(|entry| (entry.file_name(), entry.path())))
        .collect::<io::Result<Vec<_>>>()?;
    entries.sort_by(|a, b| a.0.cmp(&b.0));
    entries.len().hash(hasher);
    for (name, path) in entries {
        name.hash(hasher);
        let meta = std::fs::symlink_metadata(&path)?;
        let kind = meta.file_type();
        if kind.is_symlink() {
            2_u8.hash(hasher);
            std::fs::read_link(&path)?.hash(hasher);
        } else if kind.is_dir() {
            1_u8.hash(hasher);
            hash_tree(&path, hasher)?;
        } else {
            0_u8.hash(hasher);
            hash_meta(&meta, hasher)?;
        }
    }
    Ok(())
}

/// Populate `partial` with `romacs-browser.app`, a real in-place copy of
/// `Chromium Embedded Framework.framework`, and every helper `.app` variant.
pub(super) fn stage_bundle(framework: &Path, helper: &Path, partial: &Path) -> io::Result<()> {
    let contents = partial.join(APP_BUNDLE).join("Contents");
    let macos = contents.join("MacOS");
    let frameworks = contents.join("Frameworks");
    std::fs::create_dir_all(&macos)?;
    std::fs::create_dir_all(&frameworks)?;
    std::fs::write(contents.join("Info.plist"), plist(HELPER, BUNDLE_ID))?;
    copy_helper(helper, &macos.join(HELPER))?;
    let canonical_root = std::fs::canonicalize(framework)?;
    copy_framework_tree(&canonical_root, &canonical_root, Path::new(""), &frameworks.join(FRAMEWORK))?;
    for variant in HELPER_VARIANTS {
        stage_helper(helper, &frameworks, variant)?;
    }
    Ok(())
}

/// Whether `STAGE_DIR` holds what [`stage_bundle`] makes of FRAMEWORK and
/// HELPER: every entry, each file as long as its source.
pub(super) fn intact(framework: &Path, helper: &Path, stage_dir: &Path) -> io::Result<bool> {
    let contents = stage_dir.join(APP_BUNDLE).join("Contents");
    let frameworks = contents.join("Frameworks");
    let bundle = |contents: &Path, name: &str, id: &str| -> io::Result<bool> {
        let described = std::fs::read(contents.join("Info.plist")).is_ok_and(|text| text == plist(name, id).as_bytes());
        Ok(described && same_length(helper, &contents.join("MacOS").join(name))?)
    };
    if !bundle(&contents, HELPER, BUNDLE_ID)? {
        return Ok(false);
    }
    for variant in HELPER_VARIANTS {
        let contents = frameworks.join(variant.bundle_name()).join("Contents");
        if !bundle(&contents, &variant.executable_name(), &variant.bundle_id())? {
            return Ok(false);
        }
    }
    copied(&std::fs::canonicalize(framework)?, &frameworks.join(FRAMEWORK))
}

/// Whether DST holds a copy of every entry of the tree SRC.
fn copied(src: &Path, dst: &Path) -> io::Result<bool> {
    for entry in std::fs::read_dir(src)? {
        let entry = entry?;
        let (from, to) = (entry.path(), dst.join(entry.file_name()));
        let kind = entry.file_type()?;
        let same = if kind.is_symlink() {
            std::fs::read_link(&to).is_ok_and(|target| std::fs::read_link(&from).is_ok_and(|source| source == target))
        } else if kind.is_dir() {
            copied(&from, &to)?
        } else {
            same_length(&from, &to)?
        };
        if !same {
            return Ok(false);
        }
    }
    Ok(dst.is_dir())
}

fn copy_framework_tree(
    canonical_root: &Path,
    src_dir: &Path,
    rel_dir: &Path,
    dst_dir: &Path,
) -> io::Result<()> {
    std::fs::create_dir_all(dst_dir)?;
    for entry in std::fs::read_dir(src_dir)? {
        let entry = entry?;
        let name = entry.file_name();
        let src = entry.path();
        let rel = rel_dir.join(&name);
        let dst = dst_dir.join(&name);
        let kind = std::fs::symlink_metadata(&src)?.file_type();
        if kind.is_symlink() {
            let target = std::fs::read_link(&src)?;
            validate_relative_link(canonical_root, src_dir, rel_dir, &target)?;
            std::os::unix::fs::symlink(&target, &dst)?;
        } else if kind.is_dir() {
            copy_framework_tree(canonical_root, &src, &rel, &dst)?;
        } else if kind.is_file() {
            std::fs::copy(&src, &dst)?;
        } else {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("unsupported entry in CEF framework: {}", rel.display()),
            ));
        }
    }
    Ok(())
}

fn validate_relative_link(
    canonical_root: &Path,
    src_dir: &Path,
    rel_dir: &Path,
    target: &Path,
) -> io::Result<()> {
    check_lexical_containment(rel_dir, target)?;
    check_resolved_containment(canonical_root, src_dir, target)
}

fn check_lexical_containment(rel_dir: &Path, target: &Path) -> io::Result<()> {
    if target.as_os_str().is_empty() || target.is_absolute() {
        return Err(escaping_link(target));
    }
    let mut depth = rel_dir.components().filter(|c| matches!(c, Component::Normal(_))).count();
    for component in target.components() {
        match component {
            Component::CurDir => {}
            Component::Normal(_) => depth += 1,
            Component::ParentDir => depth = depth.checked_sub(1).ok_or_else(|| escaping_link(target))?,
            Component::RootDir | Component::Prefix(_) => return Err(escaping_link(target)),
        }
    }
    Ok(())
}

fn check_resolved_containment(
    canonical_root: &Path,
    src_dir: &Path,
    target: &Path,
) -> io::Result<()> {
    let mut cur = src_dir.to_path_buf();
    for component in target.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                cur.push("..");
                verify_if_present(&cur, canonical_root, target)?;
            }
            Component::Normal(part) => {
                cur.push(part);
                verify_if_present(&cur, canonical_root, target)?;
            }
            Component::RootDir | Component::Prefix(_) => return Err(escaping_link(target)),
        }
    }
    Ok(())
}

fn verify_if_present(path: &Path, canonical_root: &Path, target: &Path) -> io::Result<()> {
    match std::fs::canonicalize(path) {
        Ok(resolved) if resolved.starts_with(canonical_root) => Ok(()),
        Ok(_) => Err(escaping_link(target)),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(err),
    }
}

fn escaping_link(target: &Path) -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidData,
        format!("CEF framework symlink escapes bundle: {}", target.display()),
    )
}

fn stage_helper(helper: &Path, frameworks_dir: &Path, variant: &HelperVariant) -> io::Result<()> {
    let name = variant.executable_name();
    let contents = frameworks_dir.join(variant.bundle_name()).join("Contents");
    let macos = contents.join("MacOS");
    std::fs::create_dir_all(&macos)?;
    std::fs::write(contents.join("Info.plist"), plist(&name, &variant.bundle_id()))?;
    copy_helper(helper, &macos.join(&name))
}
