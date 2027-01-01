//! romacs-vm's test sources made when its tests build, so none is committed:
//! `modules!()`, `gnu_modules!()` and `counting_modules!()`, the module lists
//! of the `all`, `gnu` and `counting` targets (build.rs lists them).

#![forbid(unsafe_code)]

#[cfg(test)]
#[path = "../gnu.rs"]
mod gnu;

/// The module declarations LISTED for the macro NAME, which takes no INPUT.
fn list(name: &str, input: &proc_macro::TokenStream, listed: &str) -> proc_macro::TokenStream {
    assert!(input.is_empty(), "{name}!() takes no arguments");
    listed.parse().expect("build.rs writes Rust")
}

/// Each `tests/FILE.rs` of romacs-vm that is a module of `all` (build.rs:
/// not standalone, booting GNU's Lisp or counting allocations), as the module
/// `FILE` (`#[path = "../FILE.rs"] mod FILE;`).
///
/// # Panics
///
/// When given arguments: it takes none.
#[proc_macro]
pub fn modules(input: proc_macro::TokenStream) -> proc_macro::TokenStream {
    list("modules", &input, include_str!(concat!(env!("OUT_DIR"), "/modules.rs")))
}

/// Each `tests/FILE.rs` of romacs-vm that boots GNU's Lisp and counts no
/// allocations (build.rs), as the module `FILE`: the `gnu` target's.
///
/// # Panics
///
/// When given arguments: it takes none.
#[proc_macro]
pub fn gnu_modules(input: proc_macro::TokenStream) -> proc_macro::TokenStream {
    list("gnu_modules", &input, include_str!(concat!(env!("OUT_DIR"), "/gnu_modules.rs")))
}

/// Each `tests/FILE.rs` of romacs-vm that counts allocations (build.rs), as
/// the module `FILE`: the `counting` target's.
///
/// # Panics
///
/// When given arguments: it takes none.
#[proc_macro]
pub fn counting_modules(input: proc_macro::TokenStream) -> proc_macro::TokenStream {
    list("counting_modules", &input, include_str!(concat!(env!("OUT_DIR"), "/counting_modules.rs")))
}
