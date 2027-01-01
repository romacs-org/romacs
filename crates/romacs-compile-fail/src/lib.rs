//! Checks that the compiler refuses a program, without building anything
//! again: a test runs rustc on the very libraries it was itself linked with.
//!
//! Only the rustc compiling a test knows which files those are, among the
//! copies of a library (other features, other profiles, older builds) that
//! lie together in Cargo's directory. A macro runs inside that rustc, so
//! `command!()` writes down its command line. In `tests/support`,
//! `compiler.rs` makes a command of it again and `refuses.rs` compares
//! diagnostics. A proc-macro package exports no functions, so tests mount
//! those files with `#[path]`.

#![forbid(unsafe_code)]

/// The path and then the arguments of the rustc compiling this, as a
/// `&[&str]`.
///
/// # Panics
///
/// When given arguments, or when rustc cannot name itself or its arguments.
#[proc_macro]
pub fn command(input: proc_macro::TokenStream) -> proc_macro::TokenStream {
    assert!(input.is_empty(), "command!() takes no arguments");
    let rustc = std::env::current_exe().unwrap_or_else(|error| panic!("rustc's own path: {error}"));
    let words: Vec<String> = std::iter::once(rustc.display().to_string()).chain(std::env::args().skip(1)).collect();
    format!("&{words:?}").parse().unwrap_or_else(|error| panic!("rustc's command line as Rust: {error}"))
}
