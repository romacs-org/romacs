<p align="center">
  <a href="https://romacs.org/"><img src="https://raw.githubusercontent.com/romacs-org/.github/main/profile/romacs.svg" width="200" alt="Romacs"></a>
</p>

<h1 align="center">Romacs</h1>

<p align="center">An agent-native computing environment built on an Emacs Lisp machine written in Rust.</p>

<p align="center"><a href="#install"><strong>Install</strong></a> · <a href="https://romacs.org/about">About</a> · <a href="https://github.com/romacs-org/romacs/blob/master/doc/getting-started.org">Getting started</a> · <a href="https://github.com/romacs-org/romacs/blob/master/doc/benchmarks.md">Benchmarks</a></p>

[![Mozart (Hardstyle Remix) playing on YouTube in the Romacs browser beside a staged Codex chat about rewriting the Linux kernel as a Romacs extension](https://romacs.org/screenshots/mozart-boot.webp)](https://romacs.org/screenshots/mozart-boot.webp)

- Emacs Lisp VM written in Rust.
- Smalltalk-inspired world images.
- Persistent treaps with monoidal summaries and O(1) buffer snapshots.
- Parallel Lisp execution through isolated worker VMs.
- GPU rendering on a dedicated thread.
- Native agent orchestration across Codex, Claude and Antigravity.
- Programmable at runtime by you and your agents.

## Install

On Linux (x86_64 or aarch64), you'll need glibc 2.39 or newer and a Wayland
or X11 session. Install your GPU's Vulkan driver for hardware acceleration.

```sh
curl -fsSL https://romacs.org/install.sh | bash
```

Run `romacs` to start. If your shell can't find it, run `~/.local/bin/romacs`.

[Install, upgrade and uninstall](doc/getting-started.org) · [First session](doc/getting-started.org#your-first-session) ·
[Moving from GNU Emacs](doc/gnu-emacs.org) · [Report a bug](doc/getting-started.org#report-a-bug)

### Experimental macOS support

We test on Apple Silicon with macOS 15. To build from source, install
Xcode and its command line tools, [Homebrew](https://brew.sh/) and
[Rustup](https://rustup.rs/). Then run the following in a native arm64 shell.

```sh
brew install pkgconf fontconfig freetype
git clone https://github.com/romacs-org/romacs.git
cd romacs
rustup toolchain install
tools/build-release
tools/package-release romacs-aarch64-macos target/release dist
./dist/romacs-aarch64-macos/bin/romacs
```

The packaging step puts the Lisp runtime and fonts beside the binaries.
Keep `bin` and `share` together if you move the directory.

If a [release](https://github.com/romacs-org/romacs/releases) includes
`romacs-aarch64-macos.tar.gz`, you can use the archive instead.
The binaries are ad-hoc signed. Apple has not notarized them, so macOS
may block the first launch.

```sh
brew install fontconfig freetype
tar -xzf romacs-aarch64-macos.tar.gz
./romacs-aarch64-macos/bin/romacs
```

On Apple Silicon, Romacs supports warm restart, native startup images,
isolated Lisp workers and local file notifications. Workers start as
separate processes. Linux also supports forking preloaded workers and
running the embedded browser.

## Romacs 101

On the welcome screen, press `a` to start an agent session or `f` to open a file.
Choose your [editing style](doc/getting-started.org#editing-styles) with
`E` for Emacs (the default), `V` for Vim or `H` for Hybrid.

With the default bindings, `C-x C-a a` means Ctrl+x, Ctrl+a, then a on its own.

- Open a file with `C-x C-f` and save it with `C-x C-s`.
- Open the [agent board](doc/agents.org) with `C-x C-a a`, then press `c`
  to start a session. Choose a harness and ask your agent to show you around.
- Press `C-h k` followed by a key or key sequence to find out what it does.

## Development

On Linux, install the Rust toolchain specified in
[`rust-toolchain.toml`](rust-toolchain.toml) and the native dependencies
listed in [`nix/dependencies.nix`](nix/dependencies.nix).

Run `tools/romacs` from the repository root to build and start Romacs.
Use `tools/build-release` to build without launching it.

Branch from `master` and open pull requests against it. I test changes
locally on `beta` before they reach `master`.

[Architecture](ARCHITECTURE.md) · [Testing](doc/testing.md) · [Benchmarks](doc/benchmarks.md) ·
[Issues](https://github.com/romacs-org/romacs/issues) · [GNU Emacs and Romacs](NOTICE)
