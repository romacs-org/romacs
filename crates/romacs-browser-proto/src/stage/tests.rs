use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use super::darwin::{
    APP_BUNDLE, BUNDLE_ID, FRAMEWORK, FRAMEWORK_BINARY, HELPER_VARIANTS, MINIMUM_SYSTEM_VERSION,
    PRINCIPAL_CLASS, SANDBOX_DYLIB,
};
use super::{HELPER, Runtime, find, stage};

fn write_file(path: &Path, bytes: &[u8]) {
    std::fs::create_dir_all(path.parent().expect("parent")).expect("create parent");
    std::fs::write(path, bytes).expect("write file");
}

fn write_exec(path: &Path, bytes: &[u8]) {
    write_file(path, bytes);
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).expect("chmod");
}

fn scratch(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("romacs-browser-stage-darwin-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("create scratch");
    dir
}

fn make_framework(framework_dir: &Path) {
    write_exec(&framework_dir.join(FRAMEWORK_BINARY), b"fake-cef-dylib");
    write_file(&framework_dir.join("Resources/icudtl.dat"), b"fake-icu");
    write_file(&framework_dir.join("Resources/en.lproj/locale.pak"), b"fake-locale");
    write_exec(&framework_dir.join(SANDBOX_DYLIB), b"fake-sandbox-dylib");
    write_exec(&framework_dir.join("Libraries/libEGL.dylib"), b"fake-egl");
    std::os::unix::fs::symlink("libEGL.dylib", framework_dir.join("Libraries/libEGL.1.dylib")).expect("rel link");
    write_file(&framework_dir.join("Versions/A/Data.bin"), b"version-a");
    std::os::unix::fs::symlink("A", framework_dir.join("Versions/Current")).expect("current link");
    std::fs::create_dir_all(framework_dir.join("Sub")).expect("sub dir");
    std::os::unix::fs::symlink("../Versions/Current/Data.bin", framework_dir.join("Sub/data_link")).expect("nested rel link");
}

fn no_partials(stage_root: &Path) {
    if !stage_root.exists() {
        return;
    }
    let partials: Vec<_> = std::fs::read_dir(stage_root)
        .expect("read stage root")
        .filter_map(Result::ok)
        .filter(|e| e.file_name().to_string_lossy().starts_with('.'))
        .collect();
    assert!(partials.is_empty(), "leftover partial directories: {partials:?}");
}

#[test]
fn macos_framework_discovery_finds_direct_nested_and_release_layouts() {
    let root = scratch("discover");
    let direct = root.join("direct").join(FRAMEWORK);
    let nested_parent = root.join("nested");
    let nested_fw = nested_parent.join(FRAMEWORK);
    let dist = root.join("cef_binary_151_macosarm64_minimal");
    let dist_fw = dist.join("Release").join(FRAMEWORK);
    make_framework(&direct);
    make_framework(&nested_fw);
    make_framework(&dist_fw);

    let missing_bin = root.join("missing-bin").join(FRAMEWORK);
    write_file(&missing_bin.join("Resources/icudtl.dat"), b"icu-only");
    let missing_icu = root.join("missing-icu").join(FRAMEWORK);
    write_file(&missing_icu.join(FRAMEWORK_BINARY), b"bin-only");
    let dir_bin = root.join("dir-bin").join(FRAMEWORK);
    std::fs::create_dir_all(dir_bin.join(FRAMEWORK_BINARY)).expect("dir bin");
    write_file(&dir_bin.join("Resources/icudtl.dat"), b"icu");
    let missing_sandbox = root.join("missing-sandbox").join(FRAMEWORK);
    make_framework(&missing_sandbox);
    std::fs::remove_file(missing_sandbox.join(SANDBOX_DYLIB)).expect("no sandbox");
    let empty = root.join("empty");
    std::fs::create_dir_all(&empty).expect("empty");

    let found = find(&[
        empty,
        missing_sandbox,
        missing_bin,
        missing_icu,
        dir_bin,
        root.join("nonexistent"),
        direct.clone(),
        nested_parent,
        dist,
    ]);
    assert_eq!(
        found,
        vec![
            Runtime::Framework(direct.clone()),
            Runtime::Framework(nested_fw.clone()),
            Runtime::Framework(dist_fw.clone()),
        ]
    );
    assert_eq!(found[0].library_dir(), direct.as_path());
    assert_eq!(found[1].library_dir(), nested_fw.as_path());
    assert_eq!(found[2].library_dir(), dist_fw.as_path());
    std::fs::remove_dir_all(root).expect("cleanup");
}

#[test]
fn macos_framework_stages_app_and_all_helper_bundles_with_copied_framework() {
    let root = scratch("bundle");
    let dist = root.join("cef_dist");
    let fw = dist.join("Release").join(FRAMEWORK);
    make_framework(&fw);
    let helper = root.join("bin").join(HELPER);
    let helper_bytes = b"#!/bin/sh\n# synthetic romacs-browser binary\n";
    write_file(&helper, helper_bytes);

    let runtime = Runtime::at(&dist).expect("framework runtime");
    let stage_root = root.join("stage");
    let staged = stage(&runtime, &helper, &stage_root).expect("staged");

    assert!(staged.ends_with(Path::new(APP_BUNDLE).join("Contents").join("MacOS")));
    let main_exe = staged.join(HELPER);
    let main_meta = main_exe.symlink_metadata().expect("main exe");
    assert!(main_meta.file_type().is_file(), "main executable is a copy, not a symlink");
    assert_eq!(main_meta.permissions().mode() & 0o777, 0o755);
    assert_eq!(std::fs::read(&main_exe).expect("read main exe"), helper_bytes);

    let contents = staged.parent().expect("Contents");
    let main_plist = std::fs::read_to_string(contents.join("Info.plist")).expect("main plist");
    assert!(main_plist.contains(&format!("<key>CFBundleExecutable</key><string>{HELPER}</string>")));
    assert!(main_plist.contains(&format!("<key>CFBundleIdentifier</key><string>{BUNDLE_ID}</string>")));
    assert!(main_plist.contains(&format!("<key>CFBundleName</key><string>{HELPER}</string>")));
    assert!(main_plist.contains("<key>CFBundlePackageType</key><string>APPL</string>"));
    assert!(main_plist.contains(&format!("<key>LSMinimumSystemVersion</key><string>{MINIMUM_SYSTEM_VERSION}</string>")));
    assert!(main_plist.contains(&format!("<key>NSPrincipalClass</key><string>{PRINCIPAL_CLASS}</string>")));
    assert!(main_plist.contains("<key>LSUIElement</key><true/>"));

    let rel_fw = staged.join("../Frameworks").join(FRAMEWORK);
    assert!(rel_fw.symlink_metadata().expect("fw dir").file_type().is_dir(), "framework is copied as a real directory, not symlinked");
    for rel_file in [FRAMEWORK_BINARY, SANDBOX_DYLIB, "Libraries/libEGL.dylib", "Resources/icudtl.dat", "Resources/en.lproj/locale.pak"] {
        let meta = rel_fw.join(rel_file).symlink_metadata().expect(rel_file);
        assert!(meta.file_type().is_file(), "{rel_file} is a real copied file");
    }
    assert_eq!(rel_fw.join(FRAMEWORK_BINARY).symlink_metadata().expect("fw bin").permissions().mode() & 0o111, 0o111);
    assert_eq!(rel_fw.join(SANDBOX_DYLIB).symlink_metadata().expect("sandbox").permissions().mode() & 0o111, 0o111);
    assert_eq!(std::fs::read(rel_fw.join(FRAMEWORK_BINARY)).expect("fw bin"), b"fake-cef-dylib");
    assert_eq!(std::fs::read(rel_fw.join(SANDBOX_DYLIB)).expect("sandbox"), b"fake-sandbox-dylib");
    assert_eq!(std::fs::read(rel_fw.join("Resources/icudtl.dat")).expect("icu"), b"fake-icu");

    // Nested relative symlinks are preserved and resolve inside the staged framework.
    assert_eq!(std::fs::read_link(rel_fw.join("Libraries/libEGL.1.dylib")).expect("egl link"), Path::new("libEGL.dylib"));
    assert_eq!(std::fs::read_link(rel_fw.join("Versions/Current")).expect("current link"), Path::new("A"));
    assert_eq!(std::fs::read_link(rel_fw.join("Sub/data_link")).expect("nested link"), Path::new("../Versions/Current/Data.bin"));
    assert_eq!(std::fs::read(rel_fw.join("Sub/data_link")).expect("read nested link"), b"version-a");

    let frameworks = contents.join("Frameworks");
    let expected_bundles = [
        ("romacs-browser Helper.app", "romacs-browser Helper", "org.thanosapollo.romacs.browser.helper"),
        ("romacs-browser Helper (GPU).app", "romacs-browser Helper (GPU)", "org.thanosapollo.romacs.browser.helper.gpu"),
        ("romacs-browser Helper (Renderer).app", "romacs-browser Helper (Renderer)", "org.thanosapollo.romacs.browser.helper.renderer"),
        ("romacs-browser Helper (Plugin).app", "romacs-browser Helper (Plugin)", "org.thanosapollo.romacs.browser.helper.plugin"),
        ("romacs-browser Helper (Alerts).app", "romacs-browser Helper (Alerts)", "org.thanosapollo.romacs.browser.helper.alerts"),
    ];
    assert_eq!(HELPER_VARIANTS.len(), expected_bundles.len());
    for (bundle, exe_name, bundle_id) in expected_bundles {
        let helper_contents = frameworks.join(bundle).join("Contents");
        let helper_macos = helper_contents.join("MacOS");
        let helper_exe = helper_macos.join(exe_name);
        let meta = helper_exe.symlink_metadata().expect("helper exe");
        assert!(meta.file_type().is_file(), "{exe_name} is a copy, not a symlink");
        assert_eq!(meta.permissions().mode() & 0o777, 0o755);
        assert_eq!(std::fs::read(&helper_exe).expect("read helper exe"), helper_bytes);

        let helper_plist = std::fs::read_to_string(helper_contents.join("Info.plist")).expect("helper plist");
        assert!(helper_plist.contains(&format!("<key>CFBundleExecutable</key><string>{exe_name}</string>")));
        assert!(helper_plist.contains(&format!("<key>CFBundleIdentifier</key><string>{bundle_id}</string>")));
        assert!(helper_plist.contains(&format!("<key>CFBundleName</key><string>{exe_name}</string>")));
        assert!(helper_plist.contains(&format!("<key>NSPrincipalClass</key><string>{PRINCIPAL_CLASS}</string>")));
        assert!(helper_plist.contains("<key>LSUIElement</key><true/>"));

        let from_helper_fw = helper_macos.join("../../..").join(FRAMEWORK);
        assert!(from_helper_fw.join(FRAMEWORK_BINARY).is_file());
        assert!(from_helper_fw.join(SANDBOX_DYLIB).is_file());
    }

    assert_eq!(*stage(&runtime, &helper, &stage_root).expect("reuse"), *staged);
    no_partials(&stage_root);
    std::fs::remove_dir_all(root).expect("cleanup");
}

#[test]
fn macos_stage_rejects_escaping_and_absolute_symlinks() {
    let root = scratch("escape");
    let outside = root.join("outside.dylib");
    write_file(&outside, b"outside");
    let helper = root.join("bin").join(HELPER);
    write_file(&helper, b"helper");

    // 1. Absolute symlink inside framework.
    let abs_fw = root.join("abs").join(FRAMEWORK);
    make_framework(&abs_fw);
    std::os::unix::fs::symlink(&outside, abs_fw.join("Libraries/abs.dylib")).expect("abs link");
    let abs_stage = root.join("stage-abs");
    let err = stage(&Runtime::at(&abs_fw).expect("rt"), &helper, &abs_stage).expect_err("reject absolute link");
    assert_eq!(err.kind(), std::io::ErrorKind::InvalidData);
    no_partials(&abs_stage);

    // 2. Relative symlink escaping framework root via `..`.
    let rel_fw = root.join("rel").join(FRAMEWORK);
    make_framework(&rel_fw);
    std::os::unix::fs::symlink("../../../outside.dylib", rel_fw.join("Libraries/escape.dylib")).expect("escape link");
    let rel_stage = root.join("stage-rel");
    let err = stage(&Runtime::at(&rel_fw).expect("rt"), &helper, &rel_stage).expect_err("reject escaping link");
    assert_eq!(err.kind(), std::io::ErrorKind::InvalidData);
    no_partials(&rel_stage);

    // 3. Chained symlink escaping through a root-pointing symlink (`Sub/root -> ..`, `Sub/hop -> root/../outside`).
    let hop_fw = root.join("hop").join(FRAMEWORK);
    make_framework(&hop_fw);
    std::os::unix::fs::symlink("..", hop_fw.join("Sub/root")).expect("root link");
    std::os::unix::fs::symlink("root/../outside.dylib", hop_fw.join("Sub/hop")).expect("hop link");
    let hop_stage = root.join("stage-hop");
    let err = stage(&Runtime::at(&hop_fw).expect("rt"), &helper, &hop_stage).expect_err("reject chained escape");
    assert_eq!(err.kind(), std::io::ErrorKind::InvalidData);
    no_partials(&hop_stage);

    // 4. Symlink loop inside framework.
    let loop_fw = root.join("loop").join(FRAMEWORK);
    make_framework(&loop_fw);
    std::os::unix::fs::symlink("b", loop_fw.join("Libraries/a")).expect("a->b");
    std::os::unix::fs::symlink("a", loop_fw.join("Libraries/b")).expect("b->a");
    let loop_stage = root.join("stage-loop");
    assert!(stage(&Runtime::at(&loop_fw).expect("rt"), &helper, &loop_stage).is_err());
    no_partials(&loop_stage);

    std::fs::remove_dir_all(root).expect("cleanup");
}

#[test]
fn macos_stage_invalidates_on_in_place_framework_and_helper_changes() {
    let root = scratch("invalidate");
    let fw = root.join(FRAMEWORK);
    make_framework(&fw);
    let helper = root.join("bin").join(HELPER);
    write_file(&helper, b"helper-v1");
    let stage_root = root.join("stage");
    let runtime = Runtime::at(&fw).expect("runtime");

    let initial = stage(&runtime, &helper, &stage_root).expect("initial");

    // In-place overwrite with identical length and bumped mtime (no sleep).
    let sandbox = fw.join(SANDBOX_DYLIB);
    std::fs::write(&sandbox, b"FAKE-SANDBOX-DYLIB").expect("overwrite sandbox");
    let future = SystemTime::now() + Duration::from_secs(10);
    std::fs::OpenOptions::new().write(true).open(&sandbox).expect("open").set_modified(future).expect("set_modified");
    let after_sandbox = stage(&runtime, &helper, &stage_root).expect("after sandbox");
    assert_ne!(*after_sandbox, *initial, "in-place sandbox overwrite triggers restage");
    assert_eq!(std::fs::read(after_sandbox.join("../Frameworks").join(FRAMEWORK).join(SANDBOX_DYLIB)).expect("read"), b"FAKE-SANDBOX-DYLIB");

    // Atomic same-length replacement (new inode) of a nested dylib.
    let egl_tmp = fw.join("Libraries/.libEGL.tmp");
    write_exec(&egl_tmp, b"FAKE-EGL");
    std::fs::rename(&egl_tmp, fw.join("Libraries/libEGL.dylib")).expect("atomic replace");
    let after_egl = stage(&runtime, &helper, &stage_root).expect("after egl");
    assert_ne!(*after_egl, *after_sandbox, "atomic dylib replacement triggers restage");
    assert_eq!(std::fs::read(after_egl.join("../Frameworks").join(FRAMEWORK).join("Libraries/libEGL.dylib")).expect("read"), b"FAKE-EGL");

    // Nested resource addition.
    write_file(&fw.join("Resources/en.lproj/extra.pak"), b"pak");
    let after_resource = stage(&runtime, &helper, &stage_root).expect("after resource");
    assert_ne!(*after_resource, *after_egl, "nested resource addition triggers restage");

    // Internal relative symlink retargeting.
    write_file(&fw.join("Versions/B/Data.bin"), b"version-b");
    std::fs::remove_file(fw.join("Versions/Current")).expect("rm link");
    std::os::unix::fs::symlink("B", fw.join("Versions/Current")).expect("repoint link");
    let after_link = stage(&runtime, &helper, &stage_root).expect("after link");
    assert_ne!(*after_link, *after_resource, "repointed internal symlink triggers restage");
    assert_eq!(std::fs::read(after_link.join("../Frameworks").join(FRAMEWORK).join("Sub/data_link")).expect("read"), b"version-b");

    // Main framework binary update.
    write_exec(&fw.join(FRAMEWORK_BINARY), b"fake-cef-dylib-upgraded");
    let after_fw_bin = stage(&runtime, &helper, &stage_root).expect("after fw bin");
    assert_ne!(*after_fw_bin, *after_link, "framework dylib update triggers restage");

    // Helper binary update.
    write_file(&helper, b"helper-v2-longer");
    let after_helper = stage(&runtime, &helper, &stage_root).expect("after helper");
    assert_ne!(*after_helper, *after_fw_bin, "helper binary update triggers restage");

    std::fs::remove_dir_all(root).expect("cleanup");
}

#[test]
fn macos_stage_handles_symlinked_framework_and_concurrent_calls() {
    let root = scratch("concurrent");
    let real_fw = root.join("real").join(FRAMEWORK);
    make_framework(&real_fw);
    let link_parent = root.join("link");
    std::fs::create_dir_all(&link_parent).expect("link parent");
    std::os::unix::fs::symlink(&real_fw, link_parent.join(FRAMEWORK)).expect("symlink fw");

    let helper = root.join("bin").join(HELPER);
    write_file(&helper, b"helper");
    let stage_root = root.join("stage");
    let runtime = Runtime::at(&link_parent).expect("symlinked runtime");

    let handles: Vec<_> = (0..4)
        .map(|_| {
            let (rt, h, sr) = (runtime.clone(), helper.clone(), stage_root.clone());
            std::thread::spawn(move || stage(&rt, &h, &sr).expect("concurrent stage"))
        })
        .collect();
    let paths: Vec<_> = handles.into_iter().map(|h| h.join().expect("thread")).collect();
    for path in &paths {
        assert_eq!(**path, *paths[0]);
        assert!(path.join(HELPER).is_file());
        let staged_fw = path.join("../Frameworks").join(FRAMEWORK);
        assert!(staged_fw.symlink_metadata().expect("staged fw").file_type().is_dir(), "copied as real dir even from symlinked source");
    }
    no_partials(&stage_root);
    std::fs::remove_dir_all(root).expect("cleanup");
}

#[test]
fn macos_stage_cleans_up_partial_directory_on_failure() {
    let root = scratch("cleanup");
    let fw = root.join(FRAMEWORK);
    make_framework(&fw);
    let stage_root = root.join("stage");
    let runtime = Runtime::at(&fw).expect("runtime");

    // Missing helper fails before creating a partial dir.
    let missing_helper = root.join("bin/missing-helper");
    assert!(stage(&runtime, &missing_helper, &stage_root).is_err());

    // Directory as helper passes `key()` and fails inside `populate()`.
    let dir_helper = root.join("bin/not-a-file");
    std::fs::create_dir_all(&dir_helper).expect("dir helper");
    assert!(stage(&runtime, &dir_helper, &stage_root).is_err());

    let entries: Vec<_> = std::fs::read_dir(&stage_root).expect("read stage root").collect();
    assert!(entries.is_empty(), "failed stage leaves no partial directories");
    std::fs::remove_dir_all(root).expect("cleanup");
}

/// macOS empties a temporary directory file by file: whatever of a stage
/// went, or was cut short, the next start makes the stage whole again.
#[test]
fn macos_stage_repairs_whatever_is_missing_or_cut_short() {
    let root = scratch("repair");
    let fw = root.join(FRAMEWORK);
    make_framework(&fw);
    let helper = root.join("bin").join(HELPER);
    write_file(&helper, b"helper");
    let (stage_root, runtime) = (root.join("stage"), Runtime::at(&fw).expect("runtime"));
    let staged = stage(&runtime, &helper, &stage_root).expect("initial");
    let contents = staged.parent().expect("Contents").to_path_buf();
    let framework = contents.join("Frameworks").join(FRAMEWORK);
    let gpu = contents.join("Frameworks/romacs-browser Helper (GPU).app/Contents");
    let kept = staged.join("kept");
    for damaged in [
        framework.join(FRAMEWORK_BINARY), framework.join(SANDBOX_DYLIB), framework.join("Resources/en.lproj/locale.pak"),
        framework.join("Versions/Current"), gpu.join("Info.plist"), gpu.join("MacOS/romacs-browser Helper (GPU)"),
        contents.join("Info.plist"), staged.join(HELPER),
    ] {
        write_file(&kept, b"of the old stage");
        std::fs::remove_file(&damaged).expect("damage");
        let again = stage(&runtime, &helper, &stage_root).expect("repair");
        assert_eq!(*again, *staged);
        assert!(damaged.symlink_metadata().is_ok(), "{} is back", damaged.display());
        assert!(!kept.exists(), "made anew, not patched");
    }
    std::fs::write(framework.join(FRAMEWORK_BINARY), b"cut").expect("truncate");
    std::fs::remove_dir_all(framework.join("Sub")).expect("a directory goes");
    drop(stage(&runtime, &helper, &stage_root).expect("repair"));
    assert_eq!(std::fs::read(framework.join(FRAMEWORK_BINARY)).expect("read"), b"fake-cef-dylib");
    assert!(framework.join("Sub/data_link").exists());

    write_file(&kept, b"of the whole stage");
    drop(stage(&runtime, &helper, &stage_root).expect("reuse"));
    assert!(kept.exists(), "a whole stage is kept");
    no_partials(&stage_root);
    std::fs::remove_dir_all(root).expect("cleanup");
}

#[test]
fn linux_stage_repairs_a_lost_link_or_helper() {
    let root = scratch("repair-linux");
    let cef = root.join("cef");
    for name in ["libcef.so", "icudtl.dat", "locales/en.pak"] {
        write_file(&cef.join(name), b"cef");
    }
    let helper = root.join("bin").join(HELPER);
    write_file(&helper, b"helper");
    let (stage_root, runtime) = (root.join("stage"), Runtime::Flat(cef.clone()));
    let staged = stage(&runtime, &helper, &stage_root).expect("initial");
    for name in ["icudtl.dat", "locales", HELPER] {
        std::fs::remove_file(staged.join(name)).expect("damage");
        assert_eq!(*stage(&runtime, &helper, &stage_root).expect("repair"), *staged);
        assert!(staged.join(name).exists(), "{name} is back");
    }
    std::fs::remove_dir_all(root).expect("cleanup");
}

/// A stage goes once no session leases it: never a running session's, nor
/// one an older build named, whose session holds no lease.
#[test]
fn another_builds_stage_goes_with_its_last_lease() {
    let root = scratch("sweep");
    let fw = root.join(FRAMEWORK);
    make_framework(&fw);
    let helper = root.join("bin").join(HELPER);
    write_file(&helper, b"helper-v1");
    let (stage_root, runtime) = (root.join("stage"), Runtime::at(&fw).expect("runtime"));
    let older = stage_root.join("0123456789abcdef");
    std::fs::create_dir_all(&older).expect("an older build's stage");
    let first = stage(&runtime, &helper, &stage_root).expect("v1");
    let first_dir = first.to_path_buf();
    write_file(&helper, b"helper-v2-longer");
    let second = stage(&runtime, &helper, &stage_root).expect("v2");
    assert!(first_dir.join(HELPER).exists(), "leased");
    drop(first);
    let again = stage(&runtime, &helper, &stage_root).expect("v2 again");
    assert!(!first_dir.exists(), "swept");
    assert!(second.join(HELPER).exists() && again.join(HELPER).exists() && older.exists());
    assert_eq!(leases(&stage_root), 1, "and its lease");
    std::fs::remove_dir_all(root).expect("cleanup");
}

fn leases(stage_root: &Path) -> usize {
    std::fs::read_dir(stage_root).expect("read stage root").flatten()
        .filter(|entry| entry.path().extension().is_some_and(|extension| extension == "lease")).count()
}

/// A session's lease holds through another's repair of the same stage, and
/// after that other session has gone.
#[test]
fn a_repair_by_another_session_keeps_the_first_ones_lease() {
    let root = scratch("repair-lease");
    let fw = root.join(FRAMEWORK);
    make_framework(&fw);
    let helper = root.join("bin").join(HELPER);
    write_file(&helper, b"helper-v1");
    let (stage_root, runtime) = (root.join("stage"), Runtime::at(&fw).expect("runtime"));
    let first = stage(&runtime, &helper, &stage_root).expect("A");
    std::fs::remove_file(first.join(HELPER)).expect("damage");
    let second = stage(&runtime, &helper, &stage_root).expect("B repairs");
    assert_eq!(*second, *first);
    drop(second);
    write_file(&helper, b"helper-v2-longer");
    let other = stage(&runtime, &helper, &stage_root).expect("C stages another build");
    assert!(first.join(HELPER).exists(), "A's stage survives");
    let kept = first.to_path_buf();
    drop(first);
    drop(stage(&runtime, &helper, &stage_root).expect("C again"));
    assert!(!kept.exists() && other.join(HELPER).exists(), "until A goes");
    std::fs::remove_dir_all(root).expect("cleanup");
}
