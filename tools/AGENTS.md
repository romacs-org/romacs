# tools
Checks and runners for branches and builds.

## Boundary
- Commands live in `tools/`, shared rules in `tools/lib/`, tests in `tools/tests/`.
- `tools/lib/git_changes.py` lists paths since the merge base for a worktree
  or a frozen tree. Include both sides of renames.
- `tools/lib/impact.py` maps paths to Python suites, Rust packages and tests,
  live harnesses, runtime Lisp and structural rules (`STRUCTURAL`,
  `SLOW_RULES`, `CRATE_RULES`, `HARNESSES`). Add a rule there with a case in
  `tools/tests/test_impact.py`. `python3 -B tools/lib/impact.py plan` shows the selection.
  Name in `SOURCE_ERT` the ERT files that test a Rust source or document.
- `tools/lib/test_modules.py` folds romacs-vm and romacs-vm-gui test files into
  `all`, or for the VM `counting` if they count allocations and `gnu` if they
  boot GNU Lisp. Other packages list theirs by hand, as
  `crates/romacs-layout/tests/all.rs`. `targets PACKAGE` lists targets.
- `tools/test` handles builds and test runs. Nextest and `.config/nextest.toml`
  own Rust test execution. Dispatch `ert` and `preflight` to `ert_runner` and
  `preflight` in `tools/lib/` before run or memory setup. Each takes the
  arguments after the subcommand in `main(argv)`.
- `tools/lib/tool_env.py` looks for explicit settings, `tools/agent-env --wait`,
  the fallback environment.d/40-romacs-pins.conf and PATH in that order.
  A setting equal to that file's is the host default.

## Contracts
- Test, lint and check command entries drop `git_changes.REDIRECTORS`; library functions assume a clean environment.
- A finding gives where, what and after `; fix:` how, on one line.
  `tools/romacs-lint` ignores line numbers and fixes when comparing findings.
- A stage that could not run leaves its check incomplete (exit 2).
  Failures exit 1. See `doc/testing.md` for what each command checks.
- `tools/test preflight` checks the branch against its merge base with the
  trunk, including runtime fragment names in `etc/romacs-runtime-epoch.d`.
- `tools/test changed` and `tools/test full` require a clean commit.
  Keep the checkout fixed until the run ends.
- What `impact.py` cannot place runs everything, and it says which path did.
  Within a crate's sources it selects the whole crate: a module-level guess
  can miss a test. The default also selects dependent crates.

## Tests
- `python3 tools/check-derived` runs the test files under `tools/tests/` that
  no Rust test already runs (`tools/lib/python_tests.py` says which).
- For one file run `python3 -B -m unittest tools/tests/test_agents_md.py`.

## Traps
- Nextest refuses a whole filter over one `binary_id` no package has. Only a
  package with folded test targets (`all`, `gnu`, `counting`) is asked for them
  (`impact.test_file`).
- Use Git's NUL-delimited output (`-z`) when reusing paths to avoid Git quoting.

## Decisions
- Preflight checks affected `SOURCE_RULES` even with `--no-tests`.
- `tools/lib/nonincremental_tests.txt` lists Nextest cases that need non-incremental codegen.
- `tools/lib/nonincremental_harnesses.txt` and `tools/lib/nonincremental_ert.txt`
  list live harnesses and ERT cases with performance budgets. Judge them on
  a `CARGO_INCREMENTAL=0` editor build. Run required live harnesses separately.
- Prefer work (instructions, paints) in live harness verdicts because load stretches wall time.
