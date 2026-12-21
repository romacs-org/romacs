#![doc = include_str!("../README.md")]

pub mod rc;
pub mod string;
pub mod window_info;

#[rustfmt::skip]
mod bindings;
pub use bindings::*;

pub use rc::Rc as _;

pub use cef_dll_sys as sys;

#[cfg(not(all(
    any(target_os = "linux", target_os = "macos"),
    any(target_arch = "x86_64", target_arch = "aarch64")
)))]
compile_error!("Romacs carries the CEF bindings for x86-64 and aarch64 Linux and macOS only");

pub const SEEK_SET: i32 = 0;
pub const SEEK_CUR: i32 = 1;
pub const SEEK_END: i32 = 2;

#[cfg(test)]
mod tests {
    const BINDINGS: [(&str, &str); 2] = [
        ("linux_gnu", include_str!("bindings/linux_gnu.rs")),
        ("darwin", include_str!("bindings/darwin.rs")),
    ];

    #[test]
    fn every_target_is_cut_to_api_15100() {
        for (target, source) in BINDINGS {
            assert!(
                !source.contains("ax_viewport_collapse"),
                "{target} wraps a field or method added after 15100"
            );
        }
    }
}
