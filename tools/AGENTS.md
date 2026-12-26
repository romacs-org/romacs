# tools
Checks and runners for branches and builds.

## Boundary
- Commands live in `tools/`, shared rules in `tools/lib/`, tests in `tools/tests/`.
- `tools/lib/git_changes.py` lists paths since the merge base for a worktree
  or a frozen tree. Include both sides of renames.
- `tools/lib/impact.py` maps paths for the gate and dev-check to Python suites, Rust packages and
  tests, live harnesses, runtime Lisp and structural rules (`STRUCTURAL`,
  `SLOW_RULES`, `CRATE_RULES`, `HARNESSES`). Add a rule there with a case in
  `tools/tests/test_impact.py`. `python3 -B tools/lib/impact.py plan` shows the selection.
  Name in `SOURCE_ERT` the ERT files that test a Rust source or document.
- `tools/lib/test_modules.py` folds romacs-vm and romacs-vm-gui test files into
  `all`, or for the VM `counting` if they count allocations and `gnu` if they
  boot GNU Lisp. Other packages list theirs by hand, as
  `crates/romacs-layout/tests/all.rs`. `targets PACKAGE` lists targets.
- `tools/test`, to replace the gate, dev-check, dev-loop and `tools/test-ert`, is one thin script:
  Nextest and `.config/nextest.toml` do the Rust work. It takes whole crates and their dependents.
- `tools/gate` runs a frozen script outside the tree that imports nothing from `tools/lib/`.
- `tools/lib/tool_env.py` finds the tools for `tools/test`, the gate, dev-check,
  dev-loop and check-derived: explicit settings, `tools/agent-env --wait`, the fallback
  environment.d/40-romacs-pins.conf, PATH. A setting equal to that file's is
  the host default, not explicit. Importing the gate never asks Nix.

## Contracts
- A finding gives where, what and after `; fix:` how, on one line.
  `tools/romacs-lint` ignores line numbers and fixes when comparing findings.
- A stage that could not run leaves its check incomplete, never passed:
  `tools/dev-check` exits 2 for it, 1 for a failure.
- A check holds a branch to its merge-base with the trunk. The epoch stage of `tools/dev-check`
  checks the names of the runtime contract fragments in `etc/romacs-runtime-epoch.d`.
- What `impact.py` cannot place runs everything, and it says which path did.
  Within a crate's sources it selects the whole crate: a module-level guess
  can miss a test. The default also selects dependent crates.

## Tests
- `python3 tools/check-derived` runs the test files under `tools/tests/` that
  no Rust test already runs (`tools/lib/python_tests.py` says which).
- One file: `python3 -m unittest tools/tests/test_dev_check.py`.

## Traps
- Nextest refuses a whole filter over one `binary_id` no package has. Only a
  package with folded test targets (`all`, `gnu`, `counting`) is asked for them
  (`impact.test_file`).
- Use Git's NUL-delimited output (`-z`) when reusing paths to avoid Git quoting.

## Decisions
- `make quick` omits dependent crates but checks VM source rules and
  the Rust tests of bootstrap and startup Lisp. A standalone tool
  in `PYTHON_ONLY` reaches its Python suite in the small gate and dev-check.
- `tools/dev-check` runs `SOURCE_RULES` as its source-rules lint stage, `--no-tests` or not, then
  selected tests except `SLOW_RULES`. For everything it runs structural and non-incremental tests and
  exits 2 pending a full gate, which `--gate-run DIR` can supply on clean HEAD (see `doc/testing.md`).
- `tools/lib/nonincremental_tests.txt` lists Nextest cases that need non-incremental codegen.
- `tools/lib/nonincremental_harnesses.txt` lists live harnesses with instruction budgets.
  `tools/gate` does not run them. Run them on a `CARGO_INCREMENTAL=0` editor build.
- `tools/lib/nonincremental_ert.txt` lists ERT cases with instruction or runtime budgets.
  `make quick` runs them on its incremental editor. Confirm a failure there
  on one built with `CARGO_INCREMENTAL=0`.
- Prefer work (instructions, paints) in live harness verdicts because load stretches wall time.
