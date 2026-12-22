//! The vendored bindings' layouts are C's at the API floor.
//!
//! bindgen asserted every struct's size and every field's offset as it saw
//! them; this compiles each assertion as C against the target CEF headers
//! at API 15100 (`CEF_API_VERSION`), through the header bindgen read
//! (`crates/vendor/cef-dll-sys/wrapper.h`). Uses `ROMACS_TEST_CEF`
//! or the system headers. Reports `skipped:` without headers.

use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Command;

/// A distribution has include/ beside Release/. A system installation
/// splits the runtime and headers between lib/cef and include/cef.
fn headers(runtime: &Path) -> Option<PathBuf> {
    let root = runtime.ancestors().take(3).find(|path| path.ends_with("Release")).and_then(Path::parent);
    let system = runtime.parent()?.parent().filter(|_| runtime.ends_with("lib/cef")).map(|prefix| prefix.join("include/cef"));
    [Some(runtime), root, system.as_deref()].into_iter().flatten()
        .find(|dir| dir.join("include/cef_api_hash.h").is_file()).map(Path::to_owned)
}

/// Rust keywords bindgen renamed by appending `_`, as C names them.
fn c_field(name: &str) -> &str {
    match name {
        "str_" | "type_" => &name[..name.len() - 1],
        _ => name,
    }
}

fn c_type(name: &str) -> String { if name.starts_with('_') { format!("struct {name}") } else { name.to_owned() } }

/// One `_Static_assert` for each size and offset assertion in BINDINGS.
fn assertions(bindings: &str) -> Vec<String> {
    let mut out = Vec::new();
    for line in bindings.lines() {
        let Some(line) = line.find("[::std::mem::").map(|at| &line[at..]) else { continue };
        let Some((call, value)) = line.split_once(") - ").map(|(call, rest)| (call, rest.trim_end_matches("usize];"))) else { continue };
        if let Some(name) = call.strip_prefix("[::std::mem::size_of::<").and_then(|rest| rest.strip_suffix(">(")) {
            out.push(format!("_Static_assert(sizeof({}) == {value}, \"size of {name}\");", c_type(name)));
        } else if let Some((name, field)) = call.strip_prefix("[::std::mem::offset_of!(").and_then(|rest| rest.split_once(", ")) {
            out.push(format!("_Static_assert(offsetof({}, {}) == {value}, \"offset of {name}.{field}\");", c_type(name), c_field(field)));
        }
    }
    out
}

#[test]
fn every_layout_matches_c_at_the_floor() {
    let runtime = std::env::var_os("ROMACS_TEST_CEF").map_or_else(|| PathBuf::from("/usr/lib/cef"), PathBuf::from);
    let Some(headers) = headers(&runtime) else {
        let _ = writeln!(std::io::stderr(), "skipped: no CEF headers for {}", runtime.display());
        return;
    };
    let vendor = Path::new(env!("CARGO_MANIFEST_DIR")).join("../vendor/cef-dll-sys");
    let bindings = std::fs::read_to_string(vendor.join("src/bindings").join(env!("ROMACS_CEF_BINDINGS"))).expect("the bindings");
    let checks = assertions(&bindings);
    assert!(checks.len() > 1000, "found only {} layout assertions: has bindgen's form changed?", checks.len());
    let source = Path::new(env!("CARGO_TARGET_TMPDIR")).join("cef-layout.c");
    let wrapper = vendor.join("wrapper.h");
    std::fs::write(&source, format!("#include <stddef.h>\n#include \"{}\"\n{}\n", wrapper.display(), checks.join("\n"))).expect("the C source");
    let output = Command::new(std::env::var_os("CC").unwrap_or_else(|| "cc".into()))
        .args(["-fsyntax-only", "-std=c11", "-DCEF_API_VERSION=15100", "-I"])
        .arg(&headers)
        .arg(&source)
        .output()
        .expect("run the C compiler");
    let errors = String::from_utf8_lossy(&output.stderr);
    assert!(output.status.success(), "layouts that differ from C at API 15100:\n{errors}");
    println!("{} sizes and offsets in {} match {} at API 15100", checks.len(), env!("ROMACS_CEF_BINDINGS"), headers.display());
}

/// Inspect the executable itself. The staged helper needs libcef's
/// interposed close to find libc via `RTLD_NEXT`.
#[cfg(target_os = "linux")]
#[test]
fn the_helper_loads_its_neighbour_before_libc() {
    let output = Command::new("readelf").env("LC_ALL", "C")
        .args(["-dW", env!("CARGO_BIN_EXE_romacs-browser")]).output().expect("run readelf");
    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    let dynamic = String::from_utf8(output.stdout).expect("dynamic section");
    let mut needed = dynamic.lines().filter(|line| line.contains("(NEEDED)"));
    assert!(needed.any(|line| line.ends_with("[libcef.so]")), "{dynamic}");
    assert!(needed.any(|line| line.ends_with("[libc.so.6]")), "{dynamic}");
    let paths = dynamic.lines().find(|line| line.contains("(RUNPATH)") || line.contains("(RPATH)"))
        .and_then(|line| line.split_once('[')?.1.strip_suffix(']')).expect("helper search path");
    // Linker wrappers may append system paths. Never find the build stub.
    assert_eq!(paths.split(':').next(), Some("$ORIGIN"), "{dynamic}");
    let stub = Path::new(env!("ROMACS_BROWSER_STUB_LIBCEF"));
    assert!(!paths.split(':').any(|dir| Some(Path::new(dir)) == stub.parent()), "{dynamic}");
}
