# cef-dll-sys 151.0.0+151.3.11, as Romacs carries it

From crates.io (`tauri-apps/cef-rs`, Apache-2.0 OR MIT): the raw bindgen
bindings to CEF's C API that `crates/vendor/cef` wraps. The browser helper
(`crates/romacs-browser`) is its one user, and links the user's libcef
itself.

## What was kept

`src/lib.rs`, the x86-64 and aarch64 Linux bindings
(`src/bindings/linux_gnu.rs`), the x86-64 and aarch64 macOS bindings
(`src/bindings/darwin.rs`), `FRAMEWORK_PATH` on macOS, `README.md`, and
`wrapper.h`, the header bindgen read, which the layout test compiles against.
The published crate carries no licence text; its manifest, kept, names
Apache-2.0 OR MIT.

## Changes

- No build script. Upstream's downloads CEF from a CDN, builds the C++
  wrapper with CMake and copies about 380 MiB of runtime beside the target;
  its `download-cef`, `cmake`, `anyhow` and `serde_json` build dependencies
  and the `links` key are gone, and so are `get_cef_dir` and the `dox` and
  `sandbox` features. The crate links nothing.
- The bindings of the other four targets are gone; another target is a
  `compile_error!`. Upstream's `x86_64_unknown_linux_gnu.rs` and
  `aarch64_unknown_linux_gnu.rs` differ only on `wchar_t` (`c_int` vs
  `c_uint`), so one `linux_gnu.rs` serves both. Upstream's
  `x86_64_apple_darwin.rs` and `aarch64_apple_darwin.rs` are identical
  (`wchar_t` is `c_int` on both), so one `darwin.rs` serves both. Nothing
  links the framework: loading it and resolving its symbols is the
  helper's job. `cef_load_library`, `cef_unload_library`,
  `cef_scoped_library_loader_*` and `cef_sandbox_*` come from CEF's C++
  wrapper and sandbox libraries, which upstream built and this crate does
  not, so they have no provider until the helper supplies one. The tests,
  which need a CEF, are gone.
- Cut to the API floor, 15100, where the helper checks libcef's hash, on
  Linux and macOS alike. The bindings were generated with the experimental
  API, which adds
  `_cef_browser_host_t::set_ax_viewport_collapse` (8 bytes more than C at
  15100) and `_cef_browser_settings_t::ax_viewport_collapse`. Both fields
  and their layout assertions are removed. With them gone, all 1832 sizes
  and offsets bindgen asserts match the C headers at 15100
  (`crates/romacs-browser/tests/layout.rs`); before, exactly those two
  failed. `darwin.rs` loses the same two fields and assertions (its
  browser host is 584 bytes, as on Linux); a unit test checks every
  bindings file. The constants (`CEF_API_VERSION_LAST` is 15101) are upstream's: the helper names 15100.
