# cef 151.0.0+151.3.11, as Romacs carries it

From crates.io (`tauri-apps/cef-rs`, Apache-2.0 OR MIT): safe Rust types
and the `wrap_*!` macros over `crates/vendor/cef-dll-sys`. The browser
helper (`crates/romacs-browser`) is its one user.

## What was kept

`src/lib.rs`, `rc.rs`, `string.rs`, `window_info.rs`,
the x86-64 and aarch64 Linux bindings
(`src/bindings/linux_gnu.rs`), the x86-64 and aarch64 macOS bindings
(`src/bindings/darwin.rs`) and `README.md`.
The published crate carries no licence text; its manifest, kept, names
Apache-2.0 OR MIT.

## Changes

- All optional features and unused upstream helper modules are gone: `args`,
  `wrapper/` (`message_router`, `resource_manager`, `zip_archive`, etc.),
  `sandbox`, `build-util` (cargo_metadata, clap, the `bundle-cef-app` binary,
  `build_util/`), `accelerated_osr` (wgpu, ash, the texture importers in
  `osr_texture_import/`), `dox`, `linux-x11`, and the macOS modules
  (`application_mac`, `library_loader`, `sandbox`).
- The bindings of the other four targets are gone; another target is a
  `compile_error!`. Upstream's `x86_64_unknown_linux_gnu.rs` and
  `aarch64_unknown_linux_gnu.rs` are identical, so one `linux_gnu.rs`
  serves both; so are `x86_64_apple_darwin.rs` and
  `aarch64_apple_darwin.rs`, so one `darwin.rs` serves both Macs. Linux
  and macOS differ in window handles, events, accelerated paint and the
  macOS library and sandbox entry points, scattered through the generated
  file, so the two are kept whole. The tests, which need a CEF
  (`src/string.rs`'s and the bindings module's), are gone.
- Cut to the API floor with `crates/vendor/cef-dll-sys`, on both
  systems: `BrowserSettings` has no `ax_viewport_collapse`, and
  `ImplBrowserHost` no `set_ax_viewport_collapse`. A unit test checks
  each bindings file for them.
