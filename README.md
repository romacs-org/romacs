<p align="center">
  <a href="https://romacs.org/"><img src="https://raw.githubusercontent.com/romacs-org/.github/main/profile/romacs.svg" width="128" alt="Romacs"></a>
</p>

<h1 align="center">Romacs</h1>

<p align="center"><strong>The Everything Program</strong></p>

<p align="center">A programmable personal computing environment in the tradition of Lisp machines, Smalltalk and Emacs.</p>

<p align="center">
  <a href="https://latchkey.dev/open-source?utm_source=oss-badge"><img src="https://raw.githubusercontent.com/latchkey-dev/badges/main/latchkey-open-source-badge.png" alt="Latchkey Open Source Program" height="28"></a>
</p>

> [!WARNING]
> **Romacs is not a replacement for GNU Emacs.** It feels like Emacs because I like Emacs. Your config and packages may not work here.
>
> The plan is to never leave. If a computer can do it, I want to do it in Romacs, whether that's simulating a galaxy, exploring a brain scan or playing Doom. Write it in any language and use Elisp as the glue. It also edits text, if you're into that.

<p align="center"><a href="#install"><strong>Install</strong></a> · <a href="https://romacs.org/about">About</a> · <a href="https://romacs.org/extensions">Extensions</a> · <a href="etc/manual.org">Manual</a> · <a href="doc/benchmarks.md">Benchmarks</a></p>

Romacs comes with a Chromium-based browser, a mail client, a PDF and EPUB reader, terminals, Org and a board for your coding agents. They all live in one Lisp session. If you don't like how one of them behaves, change its Lisp while it's running or ask an agent to do it.

[![Mozart (Hardstyle Remix) playing on YouTube in the Romacs browser beside a staged Codex chat about rewriting the Linux kernel as a Romacs extension](https://romacs.org/screenshots/mozart-boot.webp)](https://romacs.org/screenshots/mozart-boot.webp)

## Agents

Codex, Claude Code and Antigravity run as chats in Romacs. They can use the same browser, mail, documents and terminals as you.

An agent hacking on Romacs can restart it into the build it just made and carry on with the same conversation. Your windows, unsaved edits and undo history come back too. If the new build won't start, you get the old one back.

Agents can also hand work to each other. Have Claude Code write a patch and Codex review it, then follow both from the [agent board](etc/manual.org#agents).

## Elisp as glue

Write an extension in whatever language suits the job and connect it to Romacs with Elisp.

[![Freedoom running in a Romacs buffer](https://romacs.org/screenshots/romacs-doom.png)](https://romacs.org/screenshots/romacs-doom.png)

[Doom](https://github.com/romacs-org/romacs-doom) is a C program drawing into a buffer. The controls are Elisp, so you can rebind them in the middle of a fight.

[Jabber](https://github.com/romacs-org/romacs-jabber) keeps your XMPP connections alive in Elixir. The roster and chat buffers are Elisp. Whatever stupid thing you evaluate in `*scratch*`, you stay connected.

Here's [the protocol](doc/external-surfaces.org) for drawing into a buffer, in case you want to beat me to `M-x elden-ring`.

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

[Install, upgrade and uninstall](doc/getting-started.org) · [First steps](etc/tutorial.org) ·
[Settings](etc/manual.org#settings) · [Report a bug](etc/manual.org#reporting-a-bug)

### Experimental macOS support

Apple Silicon only. See the
[installation guide](doc/getting-started.org#install-on-apple-silicon-experimental).

## Romacs 101

On the welcome screen, press `a` to start an agent session or `f` to open a file.
Choose your [editing style](etc/manual.org#vim-keys) with
`E` for Emacs (the default), `V` for Vim or `H` for Hybrid.

With the default bindings, `C-x C-a a` means Ctrl+x, Ctrl+a, then a on its own.

- Open a file with `C-x C-f` and save it with `C-x C-s`.
- Open the [agent board](etc/manual.org#agents) with `C-x C-a a`, then press `c`
  to start a session. Choose a harness and ask your agent to show you around.
- Press `C-h k` followed by a key or key sequence to find out what it does.
- Practise the keys in the tutorial with `C-h t` and read the [manual](etc/manual.org) with `C-h r`. `C-h i` lists it with the guides and man pages on your system.

## Development

On Linux, install the Rust toolchain specified in
[`rust-toolchain.toml`](rust-toolchain.toml) and the native dependencies
listed in [`nix/dependencies.nix`](nix/dependencies.nix).

Run `tools/romacs` from the repository root to build and start Romacs.
Use `tools/build-release` to build without launching it.

Please read [Contributing to Romacs](CONTRIBUTING.org) and agree on the
change with me in an issue before opening a pull request.

For agreed changes, branch from `master` and target `master`.
I test changes locally on `beta` before they reach `master`.

[Architecture](ARCHITECTURE.md) · [Testing](doc/testing.md) · [Benchmarks](doc/benchmarks.md) ·
[Issues](https://github.com/romacs-org/romacs/issues) · [GNU Emacs and Romacs](NOTICE)
