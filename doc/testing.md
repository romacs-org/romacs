# Testing Romacs

Run from the repository root in the prepared environment. The
[root instructions](../AGENTS.md) cover working on a branch and landing it.

Romacs owes GNU Emacs no match: a test states what Romacs, its packages and
agents need. No test starts GNU. Some older ones still compare with its
recorded answers. They are being removed, so add none and do not repair one to
keep the match.

## Choose a check

| Change | While editing | Final combined tree |
| --- | --- | --- |
| Rust | A named test, then `make gate-small` | `make gate-full` |
| Lisp | `make quick`, `make check-MODULE` or a named test | `make check` |
| Source rules and Python | `tools/check-source-rules` or the affected test module | `python3 tools/check-derived` |
| Documentation only | Check references and examples | `python3 tools/lib/agents_md.py check` for instructions |

`make quick` selects changed-crate unit targets, affected test files, Python
suites, runtime Lisp lint and focused ERT suites. It checks affected source
inventories and VM source rules. Changes to the Lisp the bootstrap
tests load, such as `subr.el`, `pcase.el` or `cl-lib.el`, also run those and
the startup tests in Rust, and changes to the Lisp that starts a session, such as
`startup.el` or `faces.el`, the startup tests. Both may need a build.
Rust builds incrementally with the `stage` profile. Tests that measure
instructions, stack or machine code need the gate build, so quick leaves
them out and says so. It runs a package in that build when you change one of
their integration test files. Run those your change affects as below.
Other Lisp edits stay on the Lisp and Python path. For a stacked branch pass
`BASE=REV` to quick or gate-small. [The impact map](../tools/lib/impact.py) decides what a path
can reach. An unmapped path can require the full gate. No matches give no
evidence. After an edit that can reach everything, such as the root
`Cargo.toml`, or `Cargo.lock` without a crate's manifest, quick still tests
the changed crates but ends incomplete: other crates may be affected.
Beside a crate's manifest it takes the lock file to record that change
alone. A crate no unit test can judge runs its test files in their place.

## Rust

Use `--lib` for library tests, `--bin NAME` for a binary's unit tests and
`--test FILE` for `crates/PACKAGE/tests/FILE.rs`. In romacs-vm,
romacs-vm-gui and any crate with a `tests/all.rs`, such as romacs-layout, use
`--test all -- FILE::` instead. These examples run one
layout test, check the heap boundary and list matching cases.

```sh
cargo test --profile gate --locked --offline -p romacs-layout --lib -- \
  differential_tests::a_rejected_header_cannot_erase_the_last_valid_header --exact
cargo test --profile gate --locked --offline -p romacs-vm --test all -- heap_boundary::
python3 tools/dev-loop romacs-vm --test all -E 'test(heap_boundary)' --list
```

Cargo matches part of a name by default. From the [architecture map](../ARCHITECTURE.md),
take the crate and the test name. For example, to find the completion test
and then run it by its full name, use

```sh
cargo test --profile gate --locked --offline -p romacs-core --lib -- a_stale_pass_stops --list
cargo test --profile gate --locked --offline -p romacs-core --lib -- fzf::tests::a_stale_pass_stops --exact
```

Check the result says one test passed. A filter that matched nothing can
also exit successfully.

Every Nextest run writes its tests' times to `target/nextest/default/junit.xml`,
over the last run's. `python3 tools/slow-tests` says when that was, ranks the
tests and lists those over 10 s that state no reason. To rank another run,
name its JUnit file or a gate run's directory. State one above the test as
`// SLOW: reason`. It reports and fails nothing, as load stretches wall time.

Omit `--test` on dev-loop to select library tests. It uses `dev-fast` by default, keeps
`CARGO_TARGET_DIR` and accepts `--jobs` and `--threads`. Both `dev-fast` and
`stage` rebuild incrementally. Use `--profile stage` for tests too slow in
`dev-fast`, such as compute-heavy loading tests: it compiles as
`gate` does. It leaves out the tests in `tools/lib/nonincremental_tests.txt`,
which only a `--profile gate` build judges. Landing does not run them, so run
those your change affects before submitting.

In romacs-vm and romacs-vm-gui integration files build together
(`autotests = false`). A test from `tests/FILE.rs` is `FILE::TEST_NAME` in
`all`. In the VM it is in `counting` if it counts allocations, or in `gnu` if
it boots GNU Lisp. Each package's
`tests/all/standalone.txt` lists exceptions and reasons, and its `Cargo.toml`
declares a target for each. A self-invoking VM
test uses [own_test.rs](../crates/romacs-vm/tests/support/own_test.rs).
Other packages fold with a handwritten `tests/all.rs`, as romacs-layout does:
a new test file adds its `mod FILE;` there.
Run `python3 tools/lib/test_modules.py targets PACKAGE` for the Cargo flags.

`python3 tools/check-derived` rejects any rustc or Clippy warning across the
workspace. The root `Cargo.toml` turns on `clippy::pedantic` less a few lints,
and every package inherits that. This applies to tests, examples and
build scripts too. Run `python3 tools/lib/smells.py report` to see distinct
diagnostics by crate and lint.

Linux pull requests run Clippy twice. The first pass checks the programs
as built for use. The second includes tests, which enable the VM's
`test-hooks` feature and replace some of the first pass's code.
To run both locally, use

```sh
cargo clippy --locked --offline --workspace -- -D warnings
cargo clippy --locked --offline --workspace --all-targets -- -D warnings
```

## Lisp

Point `ROMACS_TEST_BINARY` at a prebuilt host or use the gate build in
`CARGO_TARGET_DIR`. Without `ROMACS_TEST_BINARY`, `make quick` builds this
tree's own host incrementally, which does nothing after a Lisp edit. It also
does so when native source changed, whatever host you name. Reuse a
host for Lisp edits. The ERT command uses the current
checkout's Lisp and runtime files even when launched from another installation.
Check new lint findings with
`python3 tools/romacs-lint FILE ...`. Use `--all` for existing findings or
`--binary` to choose a host.

- For the Lisp diff since the merge base with `beta`, use `make quick` or
  `python3 tools/test-ert --changed` for ERT alone. The latter accepts
  `--base REV`. Both include untracked files. To focus on one source, use
  `python3 tools/test-ert --related lisp/agents/chat/romacs-agent-log-attach.el`.
  Repeat `--related` to combine inputs. Add `--plan` to print the files without
  starting a host. The ERT diff covers `lisp/`, `test/packages/` and
  `test/romacs/lisp/`.
- A suite edit runs its tests and suites that load it as a fixture. For just
  one file, use `--file`. For libraries, focused ERT looks for matching
  suite names, literal requires and loads, test helpers and references to
  definition names. Add `--transitive` to follow literal requires and loads
  through other libraries. These are hints. Dynamic calls and removed
  definitions can be missed, and shared names can add matches.
- Focused plans reuse parsed test files across worktrees. The cache under
  `$XDG_CACHE_HOME/romacs/ert-index` (default `~/.cache/romacs/ert-index`)
  checks source contents on every run. Set `ROMACS_ERT_INDEX_CACHE=off` to
  bypass it or set the variable to a private cache directory.
- Focused runs require a non-skipped test in each edited suite and at least
  one in the related suites for each edited library or helper. Missing,
  unmatched and entirely skipped or filtered inputs make the run incomplete
  (runner exit 2). Other suites still run and failures take precedence (exit 1).
  Keep `make check` for acceptance.
- For a single ERT case, pass the file and test name to the runner, for example
  `python3 tools/test-ert --file test/romacs/lisp/process-read-tests.el --selector '(member process-read-carries-an-unfinished-character)'`.
- For a suite run `make check-list` to find modules. Run one with
  `make check-MODULE`. The selectors are `SELECTOR=` and `TEST_FILES=`.
  Set `JOBS=` and `EMACS_TEST_TIMEOUT=` (seconds per file) to bound work.
  Each file starts a fresh process with a private HOME. Pass `--logs DIR`
  to `tools/test-ert` to keep individual logs. Its summary names each test
  that used over a second of CPU in its own process. The broader targets are
  `make check`, `make check-expensive` and `make check-all`.
- Check the runner with `make check-runner`, which needs a built Romacs as the
  ERT command does. The gate runs that suite through
  `crates/romacs-vm-gui/tests/module_ert.rs`. Check the ERT report parser with
  `python3 -m unittest discover -s tools/tests -p test_ert_report.py`.

## Resources and evidence

Use `python3 tools/gate --help` to select resource bounds. The gate's job runs
in `romacs-build.slice`, capped at 20 GiB (`--mem`) without swap. Running out
of memory stops the job and leaves the run incomplete. `stages.json` in the run
directory records the wall and CPU time and the peak memory of the build and of
the tests, up to the stop if one came. Use
`python3 tools/gate focused 'EXPR'` for a Nextest filter and
`python3 tools/gate full` for acceptance. The gate freezes the submitted tree
and binds receipts to it. Use `--staged` to check just the index.

All tests share `--threads` plus `--display-threads` slots of one Nextest run.
At most `--display-threads` graphics tests and two browser tests run at once:
keep graphics serial with `--display-threads 1`. Count compiler
jobs and each test's internal workers as well as outer concurrency. Check
selection and cost before a broad run. Separate build time, bootstrap and
body execution before raising limits or adding workers or caches.

In `tools/dev-check`, `--threads` controls VM and support tests (default 8).
Display packages run one test at a time, but `--quick` runs the unit tests of
`romacs-vm-gui`, which open no display, with those workers too. Use
`--threads 1` to serialize every package. The batch scaling test always
runs four sessions side by side and takes four Nextest threads.

Its source-rules stage runs the rules of `tools/check-source-rules` when a crate
they read changes, even with `--no-tests`: they read Rust sources and build one
small crate without dependencies, so they count as a lint. The tests stage does
not repeat them. On Linux the stage and the workspace Clippy of
`tools/check-derived` run in `romacs-build.slice` under a 14 GiB cap with 4 GiB
of swap, unless a cap already holds, and with four compiler jobs.
`ROMACS_CLIPPY_MEM` and `ROMACS_CLIPPY_JOBS` change that.

Its macos stage runs `tools/check-macos`, which type-checks the macOS side from
Linux when a change touches Rust or its build. It downloads Rust's macOS
library once, by the digest pinned in the script: a toolchain bump adds one.
Only a Mac runs that code. `tools/ci/browser-session HOST` is the browser's
session tests alike on both systems, on the CEF `ROMACS_TEST_CEF` names if set.

For a clean, committed candidate needing full acceptance, run the full gate
first and pass its printed run directory to the development check.

```sh
python3 tools/gate --display-threads 1 full
python3 tools/dev-check --gate-run DIR
```

Keep the same checkout and environment. If the gate used `--group NAME`,
pass `--gate-group NAME`. Leave `EMACS_TEST_TIMEOUT` unset for both commands
or provide the same value to both. For lint use `--binary HOST` to avoid changing
`ROMACS_TEST_BINARY` between commands.

Reuse covers the Rust stage only. The full workspace build unifies dependency
features across packages, which can differ from building one package alone.
Use ordinary `dev-check` to exercise individual package builds. A missing,
incompatible or insufficient receipt leaves the stage incomplete (exit 2)
without starting a fallback build. Source checks and selected Python tests
still run. Check ERT and required live harnesses separately.

For scaling run
`python3 crates/romacs-vm-gui/harness/scaling_live.py --binary BINARY --output OUTPUT`.
Choose `--mode batch` or `--mode gui` and `--only NAME ...`. With a frame-pointer
build, `--record` captures call graphs for overruns. The gate's `scaling`
test runs the batch probes.

For the keys of a layout that writes no Latin letters run
`python3 crates/romacs-vm-gui/harness/layout_keys_live.py --binary BINARY --output OUTPUT`
and again with `--display x11`. It types a real `us,gr` keyboard and needs
`xkbcli` and `Xwayland`.

Lisp that reads state, waits and then writes it can lose what another turn
wrote meanwhile. Add its two operations as a pair to
`crates/romacs-vm-gui/harness/turn_stress/pairs.el` and run
`python3 crates/romacs-vm-gui/harness/turn_stress_live.py --pair NAME`. It lets
the second in at each wait of the first and wants the result of running them
one after the other. `--load FILE` plants the defect the pair must catch.
Better, leave no wait between the read and the write and mark the pair
`atomic`: `romacs-mcp-write-private` replaces a file without one,
`make-temp-file` does not.

A small state machine with pure transitions is better searched than sampled:
`crates/romacs-core/src/claims/model.rs` visits every state a few turns can
reach and compares each call with a plain description of its meaning.

Report selected, started and terminal results separately, including setup
refusals, assertion failures, timeouts and abnormal exits. SIGKILL alone
does not establish OOM. Reuse evidence only with identical relevant source,
binary, environment and check inputs. Record their identities and the
boundary exercised. A deliberate behavior change or better test can replace
an old test or reference answer. Record the reason and any remaining
compatibility limit. Fix missing dependencies and runtime failures first.
Never pin a source line number in a test. Identify declarations and forms
by their file and text.
