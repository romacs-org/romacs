<p align="center">
  <a href="https://romacs.org/"><img src="https://raw.githubusercontent.com/romacs-org/.github/main/profile/romacs.svg" width="128" alt="Romacs"></a>
</p>

<h1 align="center">Romacs</h1>

<p align="center"><strong>The Everything Program</strong></p>

<p align="center">A programmable personal computing environment in the tradition of Lisp machines, Smalltalk and Emacs.</p>

<p align="center"><a href="#install"><strong>Install</strong></a> · <a href="https://romacs.org/about">About</a> · <a href="https://romacs.org/extensions">Extensions</a> · <a href="doc/getting-started.org">Getting started</a> · <a href="doc/benchmarks.md">Benchmarks</a></p>

Romacs is an Emacs Lisp machine written in Rust. Your browser, mail, documents, terminals, editor and agents share one programmable environment. You can ask an agent to change how any of them works while you use it.

**As agents get better at programming, they get better at building the computer you want.**

[![Mozart (Hardstyle Remix) playing on YouTube in the Romacs browser beside a staged Codex chat about rewriting the Linux kernel as a Romacs extension](https://romacs.org/screenshots/mozart-boot.webp)](https://romacs.org/screenshots/mozart-boot.webp)

## Agents

**An agent can rebuild Romacs, restart into the new build and resume the same conversation with your workspace intact.**

Romacs provides the tools. You choose the harness.

Codex, Claude Code and Antigravity can operate your applications, inspect the running Lisp machine and extend it while you work.

Agents can delegate across harnesses, work in parallel, review each other's changes and wake each other up instead of you.

The [agent board](doc/agents.org) lets you follow their work and intervene in any session.

## Extensions

Write applications in any language and use Emacs Lisp to connect them to Romacs.

[![Freedoom running in a Romacs buffer](https://romacs.org/screenshots/romacs-doom.png)](https://romacs.org/screenshots/romacs-doom.png)

The [Doom engine](https://github.com/romacs-org/romacs-doom) runs in C. You can redefine its controls in Lisp while playing. [Jabber](https://github.com/romacs-org/romacs-jabber) uses Elixir to maintain the XMPP connection while you change the chat interface in Lisp.

## Under the hood

- Emacs Lisp virtual machine written in Rust.
- Smalltalk-inspired world images.
- Persistent treaps with monoidal summaries and O(1) buffer snapshots.
- Isolated worker VMs run pure Lisp in parallel over immutable snapshots.
- GPU rendering on a dedicated thread.
- [Out-of-process services](CONTRACT.md) for applications written in other languages.

[Architecture](ARCHITECTURE.md) · [Benchmarks](doc/benchmarks.md) · [Back to the Future](https://thanosapollo.org/posts/romacs-back-to-the-future/)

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

Experimental Mac support starts after v0.3.1. We test on Apple Silicon
with macOS 15. Check **About This Mac** in the Apple menu for an M-series
chip. Intel Macs are unsupported.

Once the latest release includes `romacs-aarch64-macos.tar.gz`, install
[Homebrew](https://brew.sh/) if needed. Open a new Terminal window and run
the following command to install Romacs with web browsing and media playback.

```sh
curl -fsSL https://romacs.org/install.sh | bash -s -- --with-cef --with-mpv
```

In Finder press **Shift-Command-G**, enter `~/Applications`, press Return
and double-click **Romacs**. You can also run `~/.local/bin/romacs` in
Terminal. The first launch prepares a startup image. Press **Command-O**
to open a file, **Command-S** to save and **Command-Q** to quit.

Romacs needs Homebrew's `fontconfig` and `freetype` to start. If they are
missing, the installer offers to install them and stops if you decline.
For audio and video, `--with-mpv` installs Homebrew’s `mpv` formula.
Use `--no-mpv` to skip it. Uninstalling Romacs leaves Homebrew packages in place.

The installer verifies and installs the Chromium Embedded Framework (CEF)
in your user data directory. Use `--no-cef` to skip it. The Mac release
includes the browser helper and displays its frames with Metal.

To build from source, install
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
separate processes. Linux can also fork preloaded workers.

For a manual installation with the browser, download the Apple Silicon build of Chromium Embedded Framework (CEF) 158
and add the directory containing `Chromium Embedded Framework.framework`
to `romacs-browser-cef-path`.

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
