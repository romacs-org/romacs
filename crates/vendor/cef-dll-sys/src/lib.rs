#![doc = include_str!("../README.md")]

#[allow(
    non_snake_case,
    non_camel_case_types,
    non_upper_case_globals,
    dead_code,
    clippy::all
)]
mod bindings;
pub use bindings::*;

#[cfg(not(all(
    any(target_os = "linux", target_os = "macos"),
    any(target_arch = "x86_64", target_arch = "aarch64")
)))]
compile_error!("Romacs carries the CEF bindings for x86-64 and aarch64 Linux and macOS only");

#[cfg(target_os = "macos")]
pub const FRAMEWORK_PATH: &str =
    "Chromium Embedded Framework.framework/Chromium Embedded Framework";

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
                "{target} carries a field added after 15100"
            );
            assert!(
                source.contains("size_of::<_cef_browser_host_t>() - 584usize"),
                "{target} does not assert the 15100 browser host size"
            );
        }
    }
}
