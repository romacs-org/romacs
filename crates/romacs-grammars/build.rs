//! Kotlin's corrected scanner (`kotlin/scanner.c`); the grammars themselves
//! are their crates'.
fn main() {
    println!("cargo:rerun-if-changed=kotlin");
    cc::Build::new()
        .std("c11")
        .include("kotlin")
        .warnings(false)
        .files(["kotlin/scanner.c", "kotlin/language.c"])
        .compile("romacs-kotlin-scanner");
}
