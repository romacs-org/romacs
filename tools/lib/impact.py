#!/usr/bin/env python3
"""What a change can reach: Rust and Python tests, live harnesses and Lisp.

  python3 -B tools/lib/impact.py select [--root ROOT] [--base REV] [--landing] [PATH...]
  python3 -B tools/lib/impact.py plan   [--root ROOT] [--base REV] [--landing] [PATH...]
  python3 -B tools/lib/impact.py nonincremental-tests [--root ROOT]

The one map from changed paths to what must run, for the small gate, the
train's tier 1 and dev-check (they import `select`; the command prints its
answer as JSON for shell callers; `plan' prints it as one run a package,
`runs'). Without PATHs it reads the paths the
checkout changes since its merge-base with REV (default beta), uncommitted
ones too.

The rule, by path:
  standalone tools in PYTHON_ONLY
      their Python suites (the python field of select). The plan command
      reports Rust runs only.
  crates/P/src/**, crates/P/build.rs, crates/P/Cargo.toml
      every test of P and of each workspace package that depends on P,
      directly or not, dev-dependencies too (`cargo metadata`). Within a
      crate's sources a module reaches no less: any module can change what a
      test of another observes.
  crates/P/tests/FILE.rs
      that file's tests, in the target that holds them (test_modules.py).
  crates/P/tests/support/S.rs
      the test files that name S (`#[path]', `include!'), directly or through
      another support file, and every test of a folded target whose main.rs
      includes it; every test of P when none does.
  crates/P/tests/all.rs, and any helper under tests/ where P has that list
      every test target of P (`all` and those apart). So does another crate's
      helper which the list or such a helper names.
  crates/P/tests/TARGET/main.rs of a folded target (test_modules.py)
      every test of that target.
  any other Rust file of a crate (an example)
      every test of the package and its dependents.
  any other file under a crate (fixtures, harness scripts)
      the Rust files that name it, and the harnesses that import it; when
      nothing names it, every test of its package.
  a tree outside the crates the tests read (lisp/, test/, etc/, ledger/,
  assets/)
      every test of packages that name that file or a parent or scan its
      corpus, and of their dependents. Runtime Lisp goes to the Lisp tier too.
  documentation (except ledger/*.org), tools/tests/,
  standalone benchmark suites under crates/romacs-vm-gui/harness/{perfbench,bench,keypath}/
      nothing.
  anything else (the workspace's manifests, the toolchain, the test tools)
      everything.
The structural rules (STRUCTURAL) run when any Rust package or test file is
reached, and a crate's own rules (CRATE_RULES) when it changed. A test of
PATH_GATED runs only for its paths (or its own file), though its package is
selected: the answer leaves it (`leave`), unless everything runs. A change
that reaches romacs-vm-gui's binary or the runtime tree it reads calls for
every standard harness (HARNESSES); HARNESS_RULES add others for their paths.

For a landing (--landing), whole-package checks cover the changed
packages and tree readers only. ERT suites run separately, so a
changed suite reaches only Rust readers naming it or scanning its directory.
Matching PATH_GATED tests run even outside the selected packages. Harnesses follow HARNESS_RULES
and changes to the harness scripts or their imports. The post-landing suite
covers dependent packages and the standard harnesses. Unmapped paths still
return everything for the caller to handle.
"""
import argparse
import fnmatch
import functools
import json
import os
import pathlib
import re
import subprocess
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from git_changes import changed  # noqa: E402
import test_modules  # noqa: E402

# The structural rules that only read sources, hosted in romacs-vm-test-build
# so running them never compiles romacs-vm.
SOURCE_RULES = tuple(f'romacs-vm-test-build::{name}' for name in (
    'fault_lazy_lint', 'host_boundary_lint', 'no_remote_references', 'quit_polls', 'reentry_sites', 'rooting_brand_rules'))
# The crates they read (`CRATES` of host_boundary_lint.rs), and their own.
SOURCE_RULE_CRATES = re.compile(
    r'^crates/romacs-(?:vm|face|layout-input|display-protocol|regex|agent-log|vm-test-build)/')

# The rules a change can break anywhere, which no path would select: what may
# run Lisp, what may hold a value across it, what each primitive declares,
# which derived files match. A few minutes at worst, of which
# compile_boundaries, the compile-fail fixtures of the rooting rules, is most.
STRUCTURAL = ('romacs-vm-test-build::reentry_sites', 'romacs-vm::compile_boundaries', 'romacs-vm-test-build::rooting_brand_rules',
              'romacs-vm-test-build::no_remote_references', 'romacs-vm::heap_boundary', 'romacs-vm::oclosure_boundary',
              'romacs-vm::gc_threads_forbidden', 'romacs-vm::primitive_registry', 'romacs-vm::production_registry',
              'romacs-vm-test-build::host_boundary_lint', 'romacs-vm-test-build::fault_lazy_lint', 'romacs-vm::primitive_gc_boundary',
              'romacs-vm-test-build::quit_polls')

# The structural rules whose compile-fail fixtures run the compiler: minutes
# when their inputs changed, where the rest take seconds once the test target
# is built. tools/dev-check leaves them to tools/gate.
SLOW_RULES = ('romacs-vm::compile_boundaries', 'romacs-vm::primitive_gc_boundary')

NONINCREMENTAL_TESTS = 'tools/lib/nonincremental_tests.txt'


def nonincremental_tests(root):
    """Read the exact Nextest (binary ID, test name) pairs the non-incremental build runs."""
    entries = {}
    path = pathlib.Path(root) / NONINCREMENTAL_TESTS
    for number, line in enumerate(path.read_text().splitlines(), 1):
        names, _, reason = line.partition('#')
        if not names.strip():
            continue
        match = re.fullmatch(r'([\w-]+(?:::[\w-]+)?)\s+(\w+(?:::\w+)*)', names.strip(), re.ASCII)
        if not match or not reason.strip() or match.groups() in entries:
            raise ValueError(f'{NONINCREMENTAL_TESTS}:{number}: expected a unique binary ID and test name followed by # reason')
        entries[match.groups()] = None
    return tuple(entries)


def selected_nonincremental(entries, answer):
    """The listed tests selected through a whole package or an integration test file."""
    def reached(binary, name):
        package, _, target = binary.partition('::')
        if target in test_modules.folded_targets(package):
            target = name.partition('::')[0]
        file = f'{package}::{target}'
        if file in answer.get('leave', ()):
            return False
        if binary in answer['files']:
            return True
        return answer['everything'] or package in answer['packages'] or (bool(target) and file in answer['files'])

    return tuple(entry for entry in entries if reached(*entry))


# A rule that scans one crate's sources, kept as a unit test of that crate:
# its package, and the nextest filter of the rule. It runs when the crate
# changes, so a small gate does not build every such crate's tests.
CRATE_TEST_MODULES = {'romacs-display-runtime': 'time_discipline_test'}
CRATE_RULES = {crate: f'package({crate}) & test(/(^|::){module}::/)'
               for crate, module in CRATE_TEST_MODULES.items()}

# Expensive tests also run for their own files and in the full gate.
# A library name is unique on the load-path, wherever the tree keeps it.
LIBRARY = r'lisp/(?:[\w.+-]+/)*'
# legacy_prim/registry.rs numbers the primitives, and compiled Lisp holds the numbers.
COMPILER = (
    r'crates/romacs-vm/src/(?:compiled_lisp|compile|request_code|expand|macroexpand|'
    r'variable_definitions|capture|sealed|closure_key|legacy_prim/registry)(?:\.rs$|/)'
    rf'|{LIBRARY}(?:romacs-compile|macroexp|byte-run|bytecomp|cconv)\.el$')
INSTALL = (r'crates/romacs-vm/src/(?:compiled_lisp/|world/store(?:\.rs$|/))'
           r'|crates/romacs-vm-gui/src/(?:batch|main)\.rs$')
# End-to-end artifact tests also exercise load and input tracking, the
# compile world, zygote identity and the predicates for a loaded closure.
# Only COMPILER names Lisp here: other Lisp reaches ERT, not these tests.
COMPILED_LISP = re.compile(
    rf'^(?:{COMPILER}|{INSTALL}'
    r'|crates/romacs-vm/src/(?:world|loader|host/(?:env|isolate|record)|host_input|ir|function_codec|'
    r'frozen/code|vm_display|prim/leaf/(?:compiled_lisp|definitions|kind)|'
    r'prims/(?:compiled_lisp|symbol|lang))(?:\.rs$|/)'
    r'|crates/romacs-vm-gui/src/(?:world|cli|isolate_worker|loadup|lisp_layout|startup/runtime)(?:\.rs$|/))')
SCALING = re.compile(r'^crates/romacs-vm-gui/harness/(?:scaling/|scaling_live\.py$)')
# What the compiler, or a build script, makes a crate of.
NATIVE = re.compile(r'\.(?:rs|c|h|m)$|(?:^|/)Cargo\.(?:toml|lock)$|^(?:rust-toolchain\.toml|tools/check-macos)$|^\.cargo/')
# The serial batch scaling probes take 7–10 minutes. Landings run them for
# scaling harness, probe or test edits. The full gate and the post-landing
# suite still run them to catch regressions in the operations being measured.
PATH_GATED = {
    'romacs-vm-gui::scaling': SCALING,
    'romacs-vm-gui::lisp_tree_compiles': re.compile(rf'^(?:{COMPILER}|{INSTALL})'),
    'romacs-vm-gui::compiled_lisp_install': re.compile(rf'^(?:{INSTALL})'),
    **{f'romacs-vm-gui::compiled_lisp_{name}': COMPILED_LISP for name in (
        'copied_inputs', 'identity', 'no_world', 'open_code', 'own_verdict', 'passes', 'predicates', 'stats', 'store', 'world_key')},
}

STAGE_HARNESSES = ('display_stages', 'render_stages')

# The live harnesses a check runs for any change that reaches the editor
# (crates/romacs-vm-gui/harness/NAME_live.py, each taking --binary and --output).
HARNESSES = ('world', 'autoloads', 'completion', 'fontify', 'timers', 'popup', 'lines', 'find_file',
             'entry_prompts', 'requests', 'landing_anim', 'layout_journey', 'chrome', 'scaling', *STAGE_HARNESSES)
# More harnesses, each for the paths only it drives end to end.
HARNESS_RULES = (
    # The agent client end to end (sessions, selections and restarts, relays, tools),
    # its board a list (romacs-list.el), and its private compositor core (tools/lib/headless.py).
    (re.compile(rf'^(?:lisp/agents/.*\.el$|{LIBRARY}romacs-list\.el$|crates/romacs-mcp/'
                r'|crates/romacs-vm-gui/harness/(?:agent_live|fake_[a-z]+)\.py|tools/lib/headless\.py$)'), 'agent'),
    # A startup that fails holds its screen until the window is closed: the evaluator's end
    # (main.rs, exit.rs), the screen (loading.rs) and the Lisp errors it shows (startup.rs).
    (re.compile(r'^crates/romacs-vm-gui/src/(?:(?:main|exit)\.rs$|(?:loading|startup)(?:\.rs$|/))'), 'startup_failed'),
    (SCALING, 'scaling'),
    *((re.compile(r'^crates/romacs-vm-gui/harness/(?:display|render)_stages\.el$'), name) for name in STAGE_HARNESSES),
    (re.compile(r'^crates/romacs-display-runtime/src/render_thread/frame_cost\.rs$'), 'render_stages'),
    # The host's keys as Lisp reads them (VM2-GUI-KEYS): the native translation,
    # the display's key events, the GUI keys' fallbacks and terminal bytes.
    (re.compile(r'^(?:crates/romacs-vm-gui/src/native\.rs'
                r'|crates/romacs-display-runtime/src/render_thread/(?:input|window_events)\.rs'
                rf'|crates/romacs-vm/src/terminal/keys\.rs|{LIBRARY}romacs-editing\.el$'
                r'|crates/romacs-vm-gui/harness/gui_keys_live\.py)'), 'gui_keys'),
    # A working mark: moved by the render thread while the main VM is busy.
    (re.compile(rf'^(?:{LIBRARY}romacs-(?:working|film|animate)\.el$|crates/romacs-motion/src/'
                r'|crates/romacs-display-runtime/src/render_thread/playing\.rs'
                r'|crates/romacs-vm-gui/harness/working_live\.py)'), 'working'),
    # Lisp changed in a worktree loaded into a running session (romacs-live-update).
    (re.compile(r'^(?:lisp/session/live/romacs-live[^/]*\.el|crates/romacs-vm-gui/harness/live_update_live\.py)'),
     'live_update'),
    # A stalled disk beside live buffers: the host's file calls and their
    # meter, the primitives that make them, and what may park meanwhile.
    (re.compile(r'^(?:crates/romacs-vm/src/(?:host/(?:fs|store|blocking)(?:\.rs$|/)|park\.rs$|threaded/poll\.rs$'
                r'|prim/leaf/fileio(?:\.rs$|/)'
                r'|prims/(?:directory|fileio|filename|filesave|insert_file|savejourney|temp_file|write_pipe)\.rs$)'
                r'|crates/romacs-vm-gui/harness/slow_disk(?:_live)?\.py$)'), 'slow_disk'),
)
EDITOR = 'romacs-vm-gui'
HARNESS_DIR = 'crates/romacs-vm-gui/harness/'

# Trees outside the crates whose files tests read, and the runtime ones a
# session of the editor reads.
DATA = ('lisp', 'test', 'etc', 'ledger', 'assets')
RUNTIME = ('lisp', 'etc')
# Paths that change nothing a test runs.  The compatibility bar's runner
# (tools/compat, its libraries and journeys) runs only when a person asks.
# The CEF release tools (tools/cef/) are checked by their Python tests alone
# (tools/tests/test_cef_packaging.py).
QUIET = re.compile(
    r'^(?:doc/|tools/tests/|tools/cef/|crates/romacs-vm-gui/harness/(?:perfbench|bench|keypath|compat)/'
    r'|tools/compat$|tools/lib/compat_[a-z_]+\.py$|tools/romacs-headless$|tools/lib/headless_mcp\.py$'
    r'|.*\.md$|(?!ledger/).*\.org$)')


# Standalone commands with a Python test as their consumer. The old
# checkout entry may appear as a deletion. The packaged entry under
# crates/ is also read by Rust, and deliberately stays on the Rust path.
DESKTOP_TEST = 'tools/tests/test_install_desktop.py'
AGENTBENCH_TEST = 'crates/romacs-vm-gui/harness/agentbench/test_agentbench.py'
AGENT_RUNNER_TEST = 'crates/romacs-vm-gui/harness/test_agent_runner.py'
SCENE_HELPERS_TEST = 'crates/romacs-vm-gui/harness/test_scene_helpers.py'
INSTALL_TESTS = ('tools/tests/test_install.py', 'tools/tests/test_install_cef.py',
                 'tools/tests/test_install_lifecycle.py')
PYTHON_ONLY = {
    AGENTBENCH_TEST: (AGENTBENCH_TEST,),
    AGENT_RUNNER_TEST: (AGENT_RUNNER_TEST,),
    SCENE_HELPERS_TEST: (SCENE_HELPERS_TEST,),
    'tools/install-desktop': (DESKTOP_TEST,),
    'assets/romacs.desktop': (DESKTOP_TEST,),
    'tools/install.sh': (*INSTALL_TESTS, 'tools/tests/test_cef_packaging.py'),
    'tools/tests/install_helpers.py': INSTALL_TESTS,
    'tools/check-macos': ('tools/tests/test_check_macos.py',),
    'tools/dev-loop': ('tools/tests/dev_loop_test.py',),
    'tools/git-setup': ('tools/tests/test_git_setup.py',),
    'tools/lib/scaling_probes.py': ('tools/tests/test_scaling_probes.py',),
    'tools/slow-tests': ('tools/tests/test_slow_tests.py',),
    'tools/worktree-prune': ('tools/tests/test_worktree_prune.py',),
}
# The fast loop can test the gate itself without recursively running a gate.
# These paths still reach everything for acceptance.
QUICK_TOOLS = {
    'tools/lib/nonincremental_ert.txt': ('test_nonincremental_ert',),
    'tools/lib/nonincremental_harnesses.txt': ('test_nonincremental_harnesses',),
    'tools/lib/build_scope.py': ('test_smells', 'test_dev_check', 'test_check_macos'),
    'tools/lib/smells.py': ('test_smells', 'test_smells_functions'),
    'tools/lib/source_census.py': ('test_smells', 'test_smells_functions'),
    'tools/lib/state_census.py': ('test_smells_functions',),
    'Makefile': ('test_module_ert', 'test_gate_changed', 'test_gate_evidence'),
    'tools/test-ert': ('test_module_ert', 'test_impact'),
    'tools/romacs-lint': ('test_romacs_lint',),
    'tools/check-source-rules': ('test_quick_selection',),
    'tools/dev-check': ('test_dev_check', 'test_dev_receipt', 'test_quick_selection'),
    'tools/lib/gate_evidence.py': ('test_gate_evidence', 'test_dev_receipt'),
    'tools/gate': ('gate_test', 'gate_vm_test', 'test_gate_changed', 'test_gate_features', 'test_tool_env'),
    'tools/lib/tool_env.py': ('test_tool_env', 'test_dev_check', 'gate_vm_test', 'dev_loop_test'),
    'tools/lib/stage_usage.py': ('test_stage_usage', 'gate_test'),
    'tools/lib/cached_cc.py': ('test_cached_cc', 'gate_test'),
    'tools/lib/agents_md.py': ('test_agents_md',),
    'tools/lib/ert_report.py': ('test_ert_report', 'test_module_ert'),
    'tools/lib/romacs-real-ert-reporter.el': ('test_module_ert',),
    'tools/lib/ert_index.py': ('test_impact', 'test_module_ert'),
    'tools/lib/git_changes.py': ('test_smells', 'test_romacs_lint', 'test_gate_changed', 'test_dev_check', 'test_agents_md', 'test_impact'),
    'tools/lib/impact.py': ('test_impact', 'test_gate_changed', 'test_dev_check', 'test_gate_evidence', 'test_quick_selection'),
    'tools/lib/python_tests.py': ('test_python_tests',),
    'tools/lib/test_modules.py': ('test_test_modules', 'test_impact'),
}
# Python suites that judge paths by pattern, most of them the tree's layout, for the edit loop.
QUICK_LAYOUT = (
    (re.compile(r'^test/.*\.el$'), 'test_nonincremental_ert'),
    (re.compile(r'^crates/romacs-vm-gui/harness/.*_live\.py$'),
     'test_nonincremental_harnesses'),
    (re.compile(r'^lisp/'), 'test_lisp_layout'),
    (re.compile(r'^(?:ARCHITECTURE\.md|Cargo\.toml|crates/[^/]+/Cargo\.toml)$'), 'test_architecture_map'),
    (re.compile(r'^crates/romacs-vm(?:-gui)?/(?:Cargo\.toml|tests/all/standalone\.txt)$'), 'test_test_modules'),
    (re.compile(r'^crates/(?!romacs-vm(?:-gui)?/)[^/]+/tests/[^/]+\.rs$'), 'test_test_modules'),
    (re.compile(r'^(?:scripts/|tools/[^/]+\.py$)'), 'test_tools_layout'),
    (re.compile(r'^tools/cef/'), 'test_cef_packaging'),
    (re.compile(r'^tools/(?:compat$|lib/compat_)'), 'test_compat'),
    (re.compile(r'^tools/(?:romacs-headless|lib/headless_mcp\.py)$'), 'test_headless'),
)
# The source inventories dev-check compares with the tree, and what each reads.
QUICK_INVENTORIES = {
    'agents': re.compile(r'(?:^|/)AGENTS\.md$'),
    'epoch': re.compile(r'^etc/romacs-runtime-epoch\.d/'),
}
# The Lisp that romacs-vm's load chains (BOOTSTRAP_TESTS, modules of its `all`) load by
# name or through a `require', and the editor boots from. Every VM reads lisp/vm/, so
# that tree waits for the gate.
BOOTSTRAP_LISP = frozenset({
    'lisp/config/custom.el', 'lisp/config/widget.el',
    'lisp/elisp/backquote.el', 'lisp/elisp/byte-run.el', 'lisp/elisp/cl-lib.el', 'lisp/elisp/cl-loaddefs.el',
    'lisp/elisp/cl-macs.el', 'lisp/elisp/cl-seq.el', 'lisp/elisp/debug/debug-early.el', 'lisp/elisp/easy-mmode.el',
    'lisp/elisp/gv.el', 'lisp/elisp/inline.el', 'lisp/elisp/macroexp.el', 'lisp/elisp/pcase.el', 'lisp/elisp/rx.el',
    'lisp/elisp/subr.el', 'lisp/elisp/test/ert.el', 'lisp/elisp/thunk.el',
    'lisp/files/files.el', 'lisp/keys/bindings.el', 'lisp/keys/keymap.el',
})
BOOTSTRAP_TESTS = (
    'bootstrap', 'bootstrap_descriptors', 'custom_bootstrap', 'ert_require_chain', 'gv_load_chain', 'inline_load_chain',
    'mapc_frontier', 'source_only_bootstrap_fixture', 'subrp_chain', 'symbol_with_pos', 'thunk_bootstrap')
# Unit tests, (PACKAGE, TEST), that read the text of one bootstrap file: forms cut out
# of it by name. Integration tests that only use a file as a sample (isolates_gnu,
# compiled_lisp_world_key) wait for the gate.
BOOTSTRAP_READERS = {
    'lisp/elisp/subr.el': (('romacs-vm', 'regexp::syntax::tests::standard_syntax_is_a_native_character_table'),),
}
# The Lisp that starts a session, and the headless unit tests that start one: a
# module, as its `::' says.
STARTUP_LISP = re.compile(r'^lisp/(?:session/[^/]+|ui/(?:faces|frame|romacs-frame))\.el$')
STARTUP_TESTS = ('romacs-vm-gui', 'startup::tests::')
# Rust sources, and the test files outside their unit tests that alone catch their usual break.
SOURCE_TESTS = {
    # Its order numbers the primitives a compiled artifact names.
    'crates/romacs-vm/src/legacy_prim/registry.rs': ('romacs-vm::o7m_function_codec',),
}


ERT_ROOTS = ('test/packages/', 'test/romacs/lisp/')
# Sources outside the Lisp tree, and the ERT files that test them. The edit
# loop adds those to the Rust tests the path selects.
VM = 'crates/romacs-vm/src/'
SOURCE_ERT = {source: tuple(f'test/romacs/lisp/{name}' for name in names) for source, names in {
    VM + 'expand.rs': ('backquote-native-tests.el',),
    VM + 'prims/backquote.rs': ('backquote-native-tests.el',),
    VM + 'prims/word_motion.rs': ('word-motion-tests.el', 'simple-word-kill-tests.el'),
    VM + 'prim/leaf/word_motion.rs': ('word-motion-tests.el', 'simple-word-kill-tests.el'),
    VM + 'prims/completion.rs': ('completion-native-tests.el',),
    VM + 'prim/leaf/completion.rs': ('completion-native-tests.el',),
    VM + 'prims/arith.rs': ('modulo-tests.el',),
    VM + 'prims/leaf_sequences.rs': ('value-order-tests.el',),
    VM + 'prims/value_order.rs': ('value-order-tests.el',),
    VM + 'prim/leaf/value_order.rs': ('value-order-tests.el',),
    VM + 'prims/fileio.rs': ('draft-files-tests.el',),
    VM + 'prims/filesave.rs': ('draft-files-tests.el',),
    'doc/themes.org': ('romacs-theme-author-tests.el',),
}.items()}


def quick_ert(paths):
    """The Lisp among PATHS and the suites SOURCE_ERT names for the rest."""
    lisp = {p for p in paths if p.endswith('.el') and p.startswith(('lisp/', *ERT_ROOTS))}
    return lisp.union(*(SOURCE_ERT.get(p, ()) for p in paths))


def quick_rust_lisp(paths):
    """The Lisp among PATHS that focused Rust tests judge in the edit loop."""
    return {path for path in paths if path in BOOTSTRAP_LISP or STARTUP_LISP.search(path)}


def quick_named(paths):
    """(unit tests, test files) the edit loop names for PATHS: [(PACKAGE, TEST)] and [PACKAGE::FILE]."""
    readers = {reader for path in paths for reader in BOOTSTRAP_READERS.get(path, ())}
    files = {file for path in paths for file in SOURCE_TESTS.get(path, ())}
    lisp = quick_rust_lisp(paths)
    if lisp:
        readers.add(STARTUP_TESTS)
    if lisp & BOOTSTRAP_LISP:
        files.update(f'romacs-vm::{name}' for name in BOOTSTRAP_TESTS)
    return sorted(readers), sorted(files)


def ert_patterns(module: str) -> list[str]:
    """Suite names used by both module and source selection."""
    patterns = [module + '-tests.el', module + '-*-tests.el']
    package, _, rest = module.partition('-')
    if rest:
        patterns += [f'{package}-test-{rest}.el', f'{package}-test-{rest}-*.el']
    return patterns


def ert_names(module, filenames):
    """Match the basename inventory once per pattern, preserving duplicate suite paths."""
    for pattern in ert_patterns(module):
        yield from fnmatch.filter(filenames, pattern)


def ert_suites(paths, lisp, tests, suites=None, *, transitive=False):
    """Follow test fixtures and literal dependencies, optionally through other libraries."""
    import ert_index
    paths = set(paths)
    if not paths:
        return {}
    indexed = {p: info for root in tests
               for p, info in ert_index.index_root(root, include_symbols=True).items()}
    if suites is None:
        suites = {p for p, info in indexed.items() if info.is_suite}
    helpers = indexed.keys() - suites
    sources = ert_index.index_root(lisp, include_symbols=False) if transitive else {}
    for p in paths - indexed.keys() - sources.keys():
        sources[p] = ert_index.scan_file(p, include_symbols=False)
    info = {**sources, **indexed}
    readers, refs = {}, {}
    # In direct mode a second edited library is a query, never a bridge.
    consumers = info if transitive else indexed
    for p, entry in consumers.items():
        for feature in entry.requires:
            readers.setdefault(feature, set()).add(p)
    wanted = {name for p in paths | helpers for name in info[p].definitions}
    for p, entry in indexed.items():
        for name in wanted & entry.symbols:
            refs.setdefault(name, set()).add(p)
    by_name = {}
    for suite in suites:
        by_name.setdefault(suite.name, []).append(suite)
    result = {}
    for path in paths:
        named = [p for name in ert_names(path.stem, by_name) for p in by_name[name]]
        result[path] = related_suites(path, named, helpers, info, readers, refs) & suites
    return result


def related_suites(path, named, helpers, info, readers, refs):
    seen = set()
    todo = [path, *named]
    while todo:
        current = todo.pop()
        if current in seen:
            continue
        seen.add(current)
        entry = info[current]
        for feature in entry.provides | {current.stem}:
            todo.extend(readers.get(feature, ()))
        if current == path or current in helpers:
            for name in entry.definitions:
                todo.extend(refs.get(name, ()))
    return seen


# What the map places by where a path was, though it is gone: compiled and
# crate sources, and the data trees the tests read whole.
GONE_IN_PLACE = re.compile(rf'{NATIVE.pattern}|{QUIET.pattern}|^crates/[^/]+/src/|^(?:etc|ledger|assets)/|^lisp/.*(?<!\.el)$')


def users_of(gone, root):
    """The files under ROOT that still use the deleted path GONE: those that
    name it, require or import it, and the suites named for a library."""
    path = pathlib.PurePosixPath(gone)
    file, stem = (re.sub(r'([][.+*?(){}^$|\\])', r'\\\1', name) for name in (path.name, path.stem))
    terms = [rf'(^|[^[:alnum:]_.-]){file}($|[^[:alnum:]_-])']
    if path.suffix == '.el':
        terms += [rf"\(require +'{stem}($|[ )])", rf'\((load|load-library|autoload|declare-function) [^"]*"{stem}"']
    elif path.suffix == '.py':
        terms += [rf'^ *(import|from) +([[:alnum:]_, ]+, *)?{stem}($|[^[:alnum:]_])', rf"'{stem}'"]
    command = ['git', 'grep', '--untracked', '-lzE', *(arg for term in terms for arg in ('-e', term)),
               '--', '.', *(f':(exclude){docs}' for docs in ('*.md', '*.org', 'ledger'))]
    done = subprocess.run(command, cwd=root, capture_output=True, text=True)
    if done.returncode > 1:
        raise RuntimeError(f'git grep: {done.stderr.strip()}')
    found = {name for name in done.stdout.split('\0') if name}
    if test := re.fullmatch(r'(crates/[^/]+)/tests/([^/]+)\.rs', gone):
        package = test[1].removeprefix('crates/')
        found |= {listing for listing, entry in ((f'{test[1]}/tests/all/standalone.txt', f'{test[2]}:'),
                                                 (f'{test[1]}/tests/all.rs', f'(?:pub )?mod {test[2]};'),
                                                 (NONINCREMENTAL_TESTS, rf'{package}::(?:{test[2]} |\S+ {test[2]}::)'))
                  if (file := pathlib.Path(root) / listing).is_file()
                  and re.search(f'(?m)^{entry}', file.read_text())}
    if gone.startswith('lisp/') and path.suffix == '.el':
        suites = [p for d in ERT_ROOTS for p in (pathlib.Path(root) / d).rglob('*.el')]
        named = set(ert_names(path.stem, [p.name for p in suites]))
        found |= {str(p.relative_to(root)) for p in suites if p.name in named}
    return found


def settle_deleted(paths, root):
    """(PATHS with each deleted one replaced by what still uses it, the
    deleted paths, those of them nothing uses). A test file is no compiled
    source or document here: another test can import it."""
    import python_tests
    kept, deleted, unused = set(), set(), []
    for path in sorted(paths):
        if os.path.lexists(pathlib.Path(root) / path):
            kept.add(path)
            continue
        deleted.add(path)
        test = re.fullmatch(r'crates/[^/]+/tests/[^/]+\.rs', path) or python_tests.NAME.search(path)
        if not test and GONE_IN_PLACE.search(path):
            kept.add(path)
        elif found := users_of(path, root):
            kept |= found
        else:
            unused.append(path)
    return kept, deleted, unused


def quick_paths(paths):
    """Run host-dependent Python suites through the tests which supply their
    binaries."""
    import python_tests
    return {python_tests.ELSEWHERE.get(path, path) for path in paths}


def python_files(paths, quick=False):
    """The suites to run directly with python_tests.py, once each."""
    files = {test for path in paths for test in PYTHON_ONLY.get(path, ())}
    files.update(test for group in PYTHON_ONLY.values() for test in group if test in paths)
    if quick:
        for path in paths:
            files.update(f'tools/tests/{test}.py' for test in QUICK_TOOLS.get(path, ()))
            files.update(f'tools/tests/{test}.py' for rx, test in QUICK_LAYOUT if rx.match(path))
            if re.fullmatch(r'tools/tests/(test[_-].+|.+_test)\.py', path):
                files.add(path)
    return sorted(files)


def quick_inventories(paths):
    """The QUICK_INVENTORIES that PATHS can leave stale."""
    return [name for name, rx in QUICK_INVENTORIES.items() if any(map(rx.search, paths))]


def rust_needed(paths):
    return any(path not in PYTHON_ONLY and not QUIET.search(path) for path in quick_paths(paths))


def source_rules_needed(paths):
    """Whether PATHS can break a source rule."""
    return any(SOURCE_RULE_CRATES.match(path) and not QUIET.search(path) for path in paths)


def workspace(metadata):
    """{package: its directory relative to the root} and {package: the
    packages that depend on it, directly or not}, from `cargo metadata`."""
    members = set(metadata['workspace_members'])
    root = pathlib.Path(metadata['workspace_root'])
    packages = [p for p in metadata['packages'] if p['id'] in members]
    dirs = {p['name']: str(pathlib.Path(p['manifest_path']).parent.relative_to(root)) for p in packages}
    users = {name: set() for name in dirs}
    for p in packages:
        for dep in p['dependencies']:
            if dep['name'] in users and dep['name'] != p['name']:
                users[dep['name']].add(p['name'])
    reach = {}
    for name in dirs:
        seen, todo = {name}, [name]
        while todo:
            for user in users[todo.pop()]:
                if user not in seen:
                    seen.add(user)
                    todo.append(user)
        reach[name] = seen
    return dirs, reach


def test_file(binary, root):
    """Nextest filter for the tests of BINARY, `PACKAGE::FILE`: a whole test
    target of that name or, for a file that a package of ROOT folds, its module
    in the target that holds it (test_modules.py). Nextest refuses a filter
    naming a binary no package has, as a folded file's own would be."""
    package, file = binary.split('::')
    if package not in test_modules.folding(root) or file in test_modules.test_targets(root, package):
        return f'binary_id({binary})'
    folded = ' | '.join(f'binary_id({package}::{target})' for target in test_modules.folded_targets(package))
    return f'(({folded}) & test(/^{file}::/))'


def rust_sources(root, dirs):
    """{path: text} of every Rust file under the packages' directories."""
    return {str(path.relative_to(root)): path.read_text(errors='replace')
            for d in dirs.values() for path in (root / d).rglob('*.rs') if 'target' not in path.parts}


def includers(support, sources, tests_dir):
    """The test files of TESTS_DIR that include SUPPORT (a path under it),
    directly or through another support file: those that name its file, by
    `#[path]', `include!' or any other way. And the folded targets whose
    main.rs includes it for all its modules. Each by its name."""
    wanted, found, files = {support}, set(), [p for p in sources if p.startswith(tests_dir)]
    mains, targets = [p for p in files if re.fullmatch(r'[^/]+/main\.rs', p[len(tests_dir):])], set()
    while wanted:
        name = pathlib.PurePosixPath(wanted.pop()).name
        targets |= {pathlib.PurePosixPath(p).parent.name for p in mains
                    if test_modules.includes(sources[p], f'../support/{name}')}
        for path in files:
            if path not in found and name in sources[path]:
                found.add(path)
                if '/support/' in path:
                    wanted.add(path)
    return targets | {pathlib.PurePosixPath(p).stem for p in found
                      if '/support/' not in p and p.count('/') == tests_dir.count('/')}


def cross_includers(support, sources, tests_dir, by_dir):
    """Cross-crate Rust files outside TESTS_DIR that include SUPPORT via a path
    naming `PACKAGE/tests/support/NAME.rs`."""
    qualified = support.split('/', 1)[1] if '/' in support else support
    return sorted(path for path, text in sources.items()
                  if not path.startswith(tests_dir) and qualified in text and owner_of(path, by_dir)[0])


def harness_importers(changed, root, *, exclude=()):
    """Module stems under HARNESS_DIR that are CHANGED or transitively import it."""
    harness = root / HARNESS_DIR
    modules = {p.stem: p.read_text(errors='replace') for p in harness.glob('*.py')}
    wanted, found = {pathlib.PurePosixPath(changed).stem}, set()
    while wanted:
        name = wanted.pop()
        found.add(name)
        pattern = re.compile(rf'^\s*(?:import\s+{re.escape(name)}\b|from\s+{re.escape(name)}\s+import\b)', re.M)
        wanted |= {m for m, text in modules.items() if m not in found and (m, name) not in exclude and pattern.search(text)}
    return found


def harness_users(changed, root):
    """The live harnesses (HARNESSES and the rules' names) whose script is
    CHANGED (a module of HARNESS_DIR) or imports it, directly or not.
    The stage harnesses measure shared scenarios, so either selects both."""
    found = harness_importers(changed, root)
    names = set(HARNESSES) | {name for _, name in HARNESS_RULES}
    users = {m[:-len('_live')] for m in found if m.endswith('_live') and m[:-len('_live')] in names}
    return users.union(STAGE_HARNESSES) if users.intersection(STAGE_HARNESSES) else users


def harness_rust_tests(changed, root):
    """Rust test paths (python_tests.ELSEWHERE) owning harness test modules that import CHANGED."""
    import python_tests
    # scaling.rs runs the verdicts and --mode batch. Only live sessions open a GUI.
    modules = harness_importers(changed, root, exclude={('scaling_live', 'scaling_gui')})
    return sorted({python_tests.ELSEWHERE[f'{HARNESS_DIR}{m}.py']
                   for m in modules if f'{HARNESS_DIR}{m}.py' in python_tests.ELSEWHERE})


# The SVG extent test walks these directories recursively and lists no input.
CORPUS_READERS = {
    'romacs-imaging': re.compile(r'^(?:etc|assets|crates/romacs-display-runtime/icons)/.*\.svg$'),
}

# Also cover include_bytes!("../../..."), concat!(env!(...), "/../../...")
# and formatted workspace roots. A leading slash alone is a system path.
DATA_ROOT = r'(?:/?(?:\.\.?/)+|\{root\}/)?(' + '|'.join(DATA) + r')'
DATA_PATH = re.compile(r'"' + DATA_ROOT + r'/([\w.+/-]*)(["{\\])')
DATA_JOIN = re.compile(r'join\("' + DATA_ROOT + r'"\)((?:\.join\("[\w.+/-]+"\))*)')
SUITE_NAME = re.compile(r'(?<![\w.+/-])(?:test/[\w.+/-]+/)?[\w.+-]+-(?:tests|test-[\w.+-]+)\.el\b')


def data_paths(text):
    """Index directories for dynamic filenames, full paths for literals."""
    for tree, joins in DATA_JOIN.findall(text):
        yield '/'.join([tree, *re.findall(r'"([^"]+)"', joins)]).rstrip('/')
    for tree, tail, end in DATA_PATH.findall(text):
        if end == '{':
            tail = tail.rpartition('/')[0]
        yield f'{tree}/{tail}'.rstrip('/')
    if '-tests.el' in text or '-test-' in text:
        yield from SUITE_NAME.findall(text)


def parents(path):
    while path:
        yield path
        path = path.rpartition('/')[0]


def suite_readers(path):
    """Rust can also name a suite by basename alone."""
    yield path.rpartition('/')[2]
    yield from parents(path)


def owner_of(path, by_dir):
    return next(((name, d) for name, d in by_dir if path.startswith(d + '/')), (None, None))


def live_test_targets(metadata):
    members = set(metadata['workspace_members'])
    return {p['name']: {t['name'] for t in p.get('targets', ()) if 'test' in t['kind']}
            for p in metadata['packages'] if p['id'] in members}


def select(paths, root, metadata, landing=False, *, direct=False):
    """What a change to PATHS (relative to ROOT) can reach. A dict:
    everything (bool) and reasons; packages and files ({name: why}: every
    test of a package, the tests of a file `PACKAGE::FILE`); harnesses
    ({name: why}); lisp (the runtime Lisp paths, the Lisp tier's); filter, a
    nextest expression, '' when no Rust test is reached, None when everything
    runs; packages_to_build. DIRECT limits source changes to the owning
    package for the edit loop."""
    root = pathlib.Path(root)
    dirs, reach = workspace(metadata)
    by_dir = sorted(dirs.items(), key=lambda kv: -len(kv[1]))
    test_targets = live_test_targets(metadata)
    sources = None
    packages, files, harnesses, reasons, lisp = {}, {}, {}, [], []

    def whole(package, why):
        for name in (package,) if landing or direct else sorted(reach[package]):
            packages.setdefault(name, why if name == package else f'depends on {package} ({why})')

    by_hand = test_modules.listed(root)

    def every_target(package, why):
        for target in test_modules.test_targets(root, package):
            files.setdefault(f'{package}::{target}', why)

    def user_of(user, why):
        """Reach what the Rust file USER is compiled into: a test file, the
        targets a listed package's helpers are shared by, or its whole package."""
        package, home = owner_of(user, by_dir)
        rest = user[len(home) + 1:]
        if test := re.fullmatch(r'tests/([^/]+)\.rs', rest):
            files.setdefault(f'{package}::{test[1]}', why)
        elif package in by_hand and rest.startswith('tests/'):
            every_target(package, why)
        else:
            whole(package, why)

    def other_crates(helper, home):
        """Reach the other crates' files that include HELPER of the package at HOME."""
        nonlocal sources
        sources = sources or rust_sources(root, dirs)
        for user in cross_includers(helper, sources, f'{home}/tests/', by_dir):
            user_of(user, f'includes {helper}')

    @functools.cache
    def readers():
        nonlocal sources
        sources = sources or rust_sources(root, dirs)
        index = {}
        for source, text in sources.items():
            keys = set(data_paths(text))
            if keys:
                package = owner_of(source, by_dir)[0]
                for key in keys:
                    index.setdefault(key, set()).add(package)
        return index

    # Keep corpus ownership even when a Python test maps to its Rust host.
    paths = set(paths)
    for reader, pattern in CORPUS_READERS.items():
        match = min(filter(pattern.match, paths), default=None)
        if match and reader in dirs:
            whole(reader, f'reads {match.partition("/")[0]}/ ({match})')
    paths = sorted(quick_paths(paths))
    for path in paths:
        if path in PYTHON_ONLY or QUIET.search(path):
            continue
        matched_rule = False
        for rx, name in HARNESS_RULES:
            if rx.match(path):
                harnesses.setdefault(name, path)
                matched_rule = True
        package, pdir = owner_of(path, by_dir)
        top = path.split('/', 1)[0]
        if package:
            rest = path[len(pdir) + 1:]
            if package in by_hand and re.fullmatch(r'tests/(?:all\.rs|support/.+|.+/[^/]+\.rs)', rest):
                every_target(package, f'{rest} changed')
                other_crates(path, pdir)
            elif (main := re.fullmatch(r'tests/([^/]+)/main\.rs', rest)) and main[1] in test_modules.FOLDED.get(package, ()):
                files.setdefault(f'{package}::{main[1]}', f'{rest} changed')
            elif rest.startswith('src/') or rest in ('build.rs', 'Cargo.toml') or \
                    (rest.endswith('.rs') and not re.fullmatch(r'tests/(?:support/)?[^/]+\.rs', rest)):
                whole(package, f'{rest} changed')
            elif rest == 'tests/all/standalone.txt' and package in test_modules.PACKAGES:
                packages.setdefault(package, f'{rest} changed')
            elif re.fullmatch(r'tests/[^/]+\.rs', rest):
                stem = pathlib.PurePosixPath(rest).stem
                if stem in test_targets.get(package, ()) or (root / path).is_file():
                    files.setdefault(f'{package}::{stem}', f'{rest} changed')
            elif re.fullmatch(r'tests/support/[^/]+\.rs', rest):
                sources = sources or rust_sources(root, dirs)
                users = includers(path, sources, f'{pdir}/tests/')
                for user in sorted(users):
                    files.setdefault(f'{package}::{user}', f'includes {rest}')
                other_crates(path, pdir)
                if not users:
                    whole(package, f'{rest}: no test file names it')
            else:
                sources = sources or rust_sources(root, dirs)
                name = pathlib.PurePosixPath(path).name
                named = sorted(p for p, text in sources.items() if name in text)
                used = harness_users(path, root) if path.startswith(HARNESS_DIR) and path.endswith('.py') else set()
                named = sorted(set(named) | (set(harness_rust_tests(path, root))
                                             if path.startswith(HARNESS_DIR) and path.endswith('.py') else set()))
                for harness in sorted(used):
                    harnesses.setdefault(harness, f'{path} changed')
                for user in named:
                    user_of(user, f'{user} names {name}')
                if not named and not used and not (matched_rule and path.startswith(HARNESS_DIR)):
                    whole(package, f'{rest}: nothing names it')
        elif top in DATA and '/' in path:
            if top == 'lisp' or path.endswith('.el'):
                lisp.append(path)
            suite = path.startswith(ERT_ROOTS) and path.endswith('.el')
            keys = suite_readers(path) if suite else parents(path)
            for reader in sorted({pkg for key in keys for pkg in readers().get(key, ())}):
                whole(reader, f'reads {top}/ ({path})')
            if top in RUNTIME:
                packages.setdefault(EDITOR, f'its sessions read {top}/ ({path})')
        elif matched_rule and path.startswith('tools/'):
            continue
        else:
            reasons.append(path)
    python = python_files(paths)
    extra = {'python': python} if python else {}
    if reasons:
        return {**extra, 'everything': True, 'reasons': reasons, 'packages': {}, 'files': {}, 'lisp': lisp, 'filter': None,
                'harnesses': {name: 'everything runs' for name in HARNESSES} | harnesses,
                'packages_to_build': sorted(dirs), 'leave': []}
    leave = []
    for test, rx in sorted(PATH_GATED.items()):
        whole_package = test.split('::')[0] in packages
        if test in files or (direct and not whole_package):
            continue
        matching = next((path for path in paths if rx.match(path)), None)
        if whole_package and matching is None:
            leave.append(test)
        elif not whole_package and matching is not None:
            files[test] = f'gated by {matching}'
    if not landing and EDITOR in packages:
        for name in HARNESSES:
            harnesses.setdefault(name, f'{EDITOR}: {packages[EDITOR]}')
    has_rust = bool(packages or files)
    rules = ([test_file(binary, root) for binary in STRUCTURAL] if has_rust else []) + \
            [rule for crate, rule in sorted(CRATE_RULES.items()) if crate in packages]
    terms = [f'package({name})' for name in sorted(packages)] + \
            [test_file(f, root) for f in sorted(files) if f.split('::')[0] not in packages] + rules
    left = ' | '.join(test_file(test, root) for test in leave)
    build = ({name for name in packages} | {f.split('::')[0] for f in files} |
             ({b.split('::')[0] for b in STRUCTURAL} if has_rust else set()))
    joined = ' | '.join(terms)
    return {**extra, 'everything': False, 'reasons': [], 'packages': packages, 'files': files, 'harnesses': harnesses,
            'lisp': lisp, 'filter': f'({joined}) & not ({left})' if leave else joined,
            'packages_to_build': sorted(build), 'leave': leave}


def runs(answer, root, leave=(), structural=None):
    """ANSWER (select's, including landing) as one run a package: [(package, cargo target flags,
    nextest filter)], for a caller that runs each package alone; None when
    everything runs. A package's filter keeps the terms that name it. LEAVE
    are test files, `PACKAGE::FILE` (as SLOW_RULES), that no run takes, though
    the answer reaches them, with the answer's own (`PATH_GATED`): a
    package's filter then ends `& not (...)`. STRUCTURAL defaults to whether
    ANSWER reaches any Rust package or test file."""
    if answer['everything']:
        return None
    if structural is None:
        structural = bool(answer['packages'] or answer['files'])
    leave = set(leave) | set(answer.get('leave', []))
    terms = {}
    for name in answer['packages']:
        terms.setdefault(name, []).append(f'package({name})')
    extra = set(STRUCTURAL) if structural else set()
    selected = (set(answer['files']) | extra) - leave
    for name in sorted(selected):
        package = name.split('::')[0]
        if package not in answer['packages']:
            terms.setdefault(package, []).append(test_file(name, root))
    for crate, rule in CRATE_RULES.items():
        if crate in answer['packages']:
            terms[crate].append(rule)
    for package in terms:
        left = [test_file(name, root) for name in sorted(leave) if name.split('::')[0] == package]
        if left and package in answer['packages']:
            terms[package] = [f'({" | ".join(terms[package])}) & not ({" | ".join(left)})']
    def flags(package):
        if package in test_modules.PACKAGES:
            if package not in answer['packages']:
                names = {key.split('::')[1] for key in selected if key.startswith(package + '::')}
                return test_modules.targets(root, package, names)
            return test_modules.targets(root, package)
        # Every target that has tests, the library and binaries among them
        # where the package has them: --lib refuses a package with none.
        return ['--tests']
    return [(package, flags(package), ' | '.join(found)) for package, found in sorted(terms.items())]


def without_units(package, paths, root):
    """Whether no unit test can judge PATHS in PACKAGE: it has none, or they are
    in a program that turns its own off."""
    source = pathlib.Path(package['manifest_path']).parent / 'src'
    if source.is_dir() and not any('#[test]' in file.read_text() for file in source.rglob('*.rs')):
        return True
    off = [pathlib.Path(t['src_path']).parent for t in package['targets'] if 'bin' in t['kind'] and not t['test']]
    return any(home in (pathlib.Path(root) / path).parents for home in off for path in paths)


def quick_units(targets, whole, readers, blind):
    """(cargo flags, filter terms) of a package's unit tests: every one of its
    TARGETS when WHOLE, else the library's named READERS, a module where one ends
    in `::`. When BLIND to the change (`without_units`), its test files in their place."""
    if not whole:
        terms = [f'test(/^{test}/)' if test.endswith('::') else f'test(={test})' for test in readers or ()]
        return (['--lib'] if terms else []), terms
    if blind:
        return (['--tests'], ['all()']) if any('test' in t['kind'] for t in targets) else ([], [])
    kinds = {kind for t in targets if t['test'] for kind in t['kind']}
    flags = ['--lib'] if kinds & {'lib', 'proc-macro', 'rlib'} else []
    flags += ['--bins'] if 'bin' in kinds else []
    return flags, ['kind(lib) | kind(bin) | kind(proc-macro)'] if flags else []


def quick_files(root, package, targets, names):
    """(cargo flags, filter terms) of PACKAGE's live test files among NAMES, in
    their folded targets, the source rules in their own."""
    folded = test_modules.package(root, package)[0] if names and package in test_modules.folding(root) else {}
    live = {t['name'] for t in targets if 'test' in t['kind']}
    homes = {}
    for name in sorted(names):
        if name in folded or name in live:
            homes.setdefault(folded.get(name, name), []).append(name)
    flags, terms = [], []
    for target, held in sorted(homes.items()):
        flags += ['--test', target]
        modules = f" & test(/^({'|'.join(held)})::/)" if target not in held else ''
        terms.append(f'binary_id(={package}::{target}){modules}')
    return flags, terms


def quick_select(paths, root, metadata):
    """`select`'s answer for the edit loop, and the paths it leaves unjudged, which
    reach everything. Beside a crate's changed manifest the lock file is taken
    to record that crate's change alone."""
    named = quick_rust_lisp(paths)
    paths = [path for path in paths if path not in named]
    answer = select(paths, root, metadata, direct=True)
    unjudged = set(answer['reasons'])
    if not unjudged:
        return answer, []
    if any(re.fullmatch(r'crates/[^/]+/Cargo\.toml', path) for path in paths):
        unjudged.discard('Cargo.lock')
    return select([path for path in paths if path not in answer['reasons']], root, metadata, direct=True), sorted(unjudged)


def quick_runs(paths, root, metadata):
    """Return (focused runs, packages and paths without a focused target).
    Select unit targets of directly changed crates, directly reached test
    files, the tests named for bootstrap and startup Lisp and for a source
    (`quick_named`) and, when romacs-vm or the VM source-rule tests changed, all
    SOURCE_RULES. No downstream expansion."""
    answer, unjudged = quick_select(paths, root, metadata)
    members = {p['name']: p for p in metadata['packages'] if p['id'] in metadata['workspace_members']}
    targets = {name: package['targets'] for name, package in members.items()}
    readers, files = {}, {}
    named_units, named_files = quick_named(paths)
    for package, test in named_units:
        readers.setdefault(package, []).append(test)
    rule_tests = any(path.startswith('crates/romacs-vm-test-build/tests/') for path in paths)
    rules = SOURCE_RULES if 'romacs-vm' in answer['packages'] or rule_tests else ()
    for key in [*answer['files'], *named_files, *rules]:
        package, name = key.split('::')
        files.setdefault(package, set()).add(name)
    runs, missing = [], []
    for package in sorted(answer['packages'].keys() | files.keys() | readers.keys()):
        whole = package in answer['packages']
        blind = whole and without_units(members[package], paths, root)
        units, unit_terms = quick_units(targets[package], whole, readers.get(package), blind)
        tests, test_terms = ([], []) if blind else \
            quick_files(root, package, targets[package], files.get(package, ()))
        if units or tests:
            everything = whole and not tests
            runs.append((package, units + tests, 'all()' if everything else ' | '.join(unit_terms + test_terms)))
        else:
            missing.append(package)
    return runs, missing + unjudged


def quick_exact(paths, root, metadata, entries):
    """Packages whose directly reached test files hold one of the ENTRIES that
    only a non-incremental build can judge."""
    answer, _ = quick_select(paths, root, metadata)
    reached = selected_nonincremental(entries, {**answer, 'everything': False, 'packages': {}})
    return {binary.partition('::')[0] for binary, _ in reached}


def metadata_of(root):
    """`cargo metadata --no-deps` of the workspace at ROOT: its packages and
    their declared dependencies, which is all `select` reads."""
    return json.loads(subprocess.run(['cargo', 'metadata', '--no-deps', '--format-version', '1', '--offline'],
                                     cwd=root, capture_output=True, text=True, check=True).stdout)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('command', choices=('select', 'plan', 'nonincremental-tests'))
    parser.add_argument('paths', nargs='*')
    parser.add_argument('--root', type=pathlib.Path, default=pathlib.Path(__file__).resolve().parents[2])
    parser.add_argument('--base', default='beta')
    parser.add_argument('--landing', action='store_true', help='select checks for a landing')
    args = parser.parse_args()
    if args.command == 'nonincremental-tests':
        try:
            print(json.dumps(nonincremental_tests(args.root)))
        except (OSError, ValueError) as error:
            parser.exit(1, f'{error}\n')
        return 0
    paths = args.paths or changed(args.root, args.base)
    answer = select(paths, args.root, metadata_of(args.root), landing=args.landing)
    print(json.dumps(answer if args.command == 'select' else runs(answer, args.root), indent=1))
    return 0


if __name__ == '__main__':
    sys.exit(main())
