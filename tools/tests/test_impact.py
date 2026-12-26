#!/usr/bin/env python3
"""tools/lib/impact.py: a change selects the tests and harnesses it can reach,
and everything when it cannot be mapped."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools/lib'))
import ert_index  # noqa: E402
import impact  # noqa: E402


def workspace(root):
    """A workspace like the repository's, small: romacs-vm, romacs-vm-gui on it,
    and romacs-display-runtime; romacs-vm's tests, one folded through a
    support file, romacs-vm-gui's harness and a fixture a test names."""
    files = {
        'Cargo.toml': '[workspace]\nmembers = ["crates/*"]\nresolver = "2"\n',
        'crates/romacs-vm/Cargo.toml': '[package]\nname = "romacs-vm"\nversion = "0.0.0"\nedition = "2021"\n',
        'crates/romacs-vm/src/lib.rs': '',
        'crates/romacs-vm/src/gc.rs': '#[test]\nfn collects() {}\n',
        'crates/romacs-vm/tests/all/standalone.txt': 'plain: runs in a child process\n',
        'crates/romacs-vm/tests/quit_async.rs': '',
        'crates/romacs-vm/tests/pane_header.rs': '#[path = "support/gui_probe.rs"]\nmod gui_probe;\n',
        'crates/romacs-vm/tests/support/gui_probe.rs': '#[path = "gnu_lisp.rs"]\nmod gnu_lisp;\n',
        'crates/romacs-vm/tests/support/gnu_lisp.rs': 'fn f() { root.join("lisp/session/x.el"); }\n',
        'crates/romacs-vm/tests/plain.rs': '',
        'crates/romacs-vm/tests/counted.rs': 'use crate::counting_alloc::measure;\n#[path = "support/gui_probe.rs"]\nmod gui_probe;\n',
        'crates/romacs-vm/tests/counting/main.rs': '//! See support/orphan.rs.\n#[path = "../support/counting_alloc.rs"]\nmod counting_alloc;\n',
        'crates/romacs-vm/tests/support/counting_alloc.rs': '',
        'crates/romacs-vm/tests/support/pinned_gnu.rs': '',
        'crates/romacs-vm/tests/filelock.rs': 'include!(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/support/pinned_gnu.rs"));\n',
        'crates/romacs-vm/tests/support/orphan.rs': '',
        'crates/romacs-vm-gui/Cargo.toml': '[package]\nname = "romacs-vm-gui"\nversion = "0.0.0"\nedition = "2021"\n'
                                           '[dependencies]\nromacs-vm = { path = "../romacs-vm" }\n'
                                           'romacs-display-runtime = { path = "../romacs-display-runtime" }\n',
        'crates/romacs-vm-gui/src/main.rs': 'fn main() {}\n',
        'crates/romacs-vm-gui/tests/all/standalone.txt': '',
        'crates/romacs-vm-test-build/Cargo.toml': '[package]\nname = "romacs-vm-test-build"\nversion = "0.0.0"\n'
                                                '[lib]\nproc-macro = true\n',
        'crates/romacs-vm-test-build/src/lib.rs': 'const LIST: &str = "standalone.txt";\n',
        **{f'crates/romacs-vm-test-build/tests/{name.partition("::")[2]}.rs': '' for name in impact.SOURCE_RULES},
        'crates/romacs-vm-gui-test-build/Cargo.toml': '[package]\nname = "romacs-vm-gui-test-build"\nversion = "0.0.0"\n'
                                                    '[lib]\nproc-macro = true\n',
        'crates/romacs-vm-gui-test-build/src/lib.rs': '//! Reads the standalone.txt list.\n',
        'crates/romacs-vm-gui/tests/scaling.rs': 'const H: &str = "harness/scaling_live.py";\n',
        'crates/romacs-vm-gui/tests/find_file.rs': '',
        'crates/romacs-vm-gui/tests/fixtures/sample.el': '',
        'crates/romacs-vm-gui/tests/samples.rs': 'const F: &str = "tests/fixtures/sample.el";\n',
        'crates/romacs-vm-gui/tests/lisp_tree_compiles.rs': 'const K: &str = include_str!("lisp_tree_compile_failures.txt");\n',
        'crates/romacs-vm-gui/tests/lisp_tree_compile_failures.txt': '',
        'crates/romacs-vm-gui/tests/compiled_lisp_install.rs': '',
        'crates/romacs-vm-gui/src/batch.rs': '',
        'crates/romacs-vm/src/world/store.rs': '',
        'crates/romacs-vm/src/world/store/keyed.rs': '',
        'crates/romacs-vm/src/compiled_lisp/tree.rs': '',
        'crates/romacs-vm/src/request_code.rs': '',
        'crates/romacs-vm/src/closure_key.rs': '',
        'crates/romacs-vm-gui/harness/live_oracle.py': '',
        **{impact.HARNESS_DIR + name: (ROOT / impact.HARNESS_DIR / name).read_text()
           for name in ('scaling_live.py', 'scaling_gui.py', 'test_scaling_live.py')},
        'crates/romacs-vm-gui/harness/world_live.py': 'from live_oracle import stop\n',
        'crates/romacs-vm-gui/harness/display_stages_live.py': '',
        'crates/romacs-vm-gui/harness/render_stages_live.py': 'import display_stages_live\n',
        'crates/romacs-vm-gui/harness/agent_live.py': '',
        'crates/romacs-vm-gui/harness/exit_live.py': '',
        'crates/romacs-vm-gui/harness/startup_failed_live.py': 'import exit_live\n',
        'crates/romacs-display-runtime/Cargo.toml': '[package]\nname = "romacs-display-runtime"\nversion = "0.0.0"\nedition = "2021"\n',
        'crates/romacs-display-runtime/src/lib.rs': 'const FIXTURE: &str = "test/data";\n',
    }
    for name, text in files.items():
        (root / name).parent.mkdir(parents=True, exist_ok=True)
        (root / name).write_text(text)
    return impact.metadata_of(root)


class FocusERT(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.lisp = self.root / 'lisp'
        self.tests = self.root / 'test'
        self.cache = self.root / 'cache'
        self.lisp.mkdir()
        self.tests.mkdir()
        self.enterContext(patch.dict(os.environ, {'ROMACS_ERT_INDEX_CACHE': str(self.cache)}))

    def test_feature_alias_cycle_load_and_support(self):
        source = self.lisp / 'core.el'
        source.write_text("(provide 'alias)")
        (self.lisp / 'api.el').write_text("(require 'cycle) (require 'alias) (provide 'public)")
        (self.lisp / 'cycle.el').write_text("(require 'public)")
        helper = self.tests / 'helper.el'
        helper.write_text('(load "dir/api.el")')
        suite = self.tests / 'client-tests.el'
        suite.write_text("(require 'helper)")
        other = self.tests / 'other-tests.el'
        other.write_text("(require 'unrelated)")
        mapping = impact.ert_suites([source, helper, other], self.lisp, [self.tests], {suite, other}, transitive=True)
        self.assertEqual(mapping, {source: {suite}, helper: {suite}, other: {other}})

    def test_direct_uses_definitions_and_helpers_but_not_indirect_libraries(self):
        source = self.lisp / 'core.el'
        source.write_text("(defun answer () 42) (provide 'alias)")
        (self.lisp / 'api.el').write_text("(require 'alias)")
        (self.tests / 'helper.el').write_text("(require 'alias)")
        direct, via_helper, indirect = [self.tests / f'{name}.el' for name in ('one', 'two', 'three')]
        direct.write_text("(should (= (answer) 42))")
        via_helper.write_text("(require 'helper)")
        indirect.write_text("(require 'api)")
        suites = {direct, via_helper, indirect}
        self.assertEqual(impact.ert_suites([source], self.lisp, [self.tests], suites),
                         {source: {direct, via_helper}})

    def test_other_inputs_do_not_turn_on_transitive_selection(self):
        core = self.lisp / 'core.el'
        core.write_text("(provide 'core)")
        api = self.lisp / 'api.el'
        api.write_text("(require 'core) (provide 'api)")
        suite = self.tests / 'consumer-tests.el'
        suite.write_text("(require 'api) (ert-deftest consumer () t)")
        args = ([core, api], self.lisp, [self.tests])
        self.assertEqual(impact.ert_suites(*args), {core: set(), api: {suite}})
        self.assertEqual(impact.ert_suites(*args, transitive=True), {core: {suite}, api: {suite}})

    def test_unmatched_and_conventional_names(self):
        source = self.lisp / 'package-thing.el'
        source.touch()
        orphan = self.lisp / 'orphan.el'
        orphan.touch()
        suites = {self.tests / name for name in ('package-thing-tests.el', 'package-test-thing-more.el')}
        for suite in suites:
            suite.touch()
        self.assertEqual(impact.ert_suites([source, orphan], self.lisp, [self.tests], suites),
                         {source: suites, orphan: set()})

    def test_named_suites_with_the_same_basename_are_both_selected(self):
        source = self.lisp / 'widget.el'
        source.touch()
        files = {self.tests / folder / 'widget-tests.el' for folder in ('nested', 'other')}
        for suite in files:
            suite.parent.mkdir()
            suite.write_text(f'(ert-deftest {suite.parent.name} () t)')
        self.assertEqual(impact.ert_suites([source], self.lisp, [self.tests]), {source: files})

    def test_discovers_suites_when_suites_is_none(self):
        source = self.lisp / 'widget.el'
        source.write_text("(defun widget-go () 1)\n(provide 'widget)\n")
        real_suite = self.tests / 'real-tests.el'
        real_suite.write_text("(require 'widget)\n(ert-deftest widget-ok () (should (widget-go)))\n")
        fake_comment = self.tests / 'fake-comment.el'
        fake_comment.write_text("; (ert-deftest fake () t)\n(require 'widget)\n")
        fake_string = self.tests / 'fake-string.el'
        fake_string.write_text('(defconst doc "(ert-deftest fake () t)")\n(require \'widget)\n')
        fake_quote = self.tests / 'fake-quote.el'
        fake_quote.write_text("(defconst form '(ert-deftest fake () t))\n(require 'widget)\n")
        self.assertEqual(impact.ert_suites([source], self.lisp, [self.tests], None),
                         {source: {real_suite}})

    def test_references_flow_through_test_helpers(self):
        core = self.lisp / 'evil-core.el'
        core.write_text("(defun evil-change-state () t)\n(provide 'evil-core)\n")
        helper = self.tests / 'evil-test-helpers.el'
        helper.write_text("(require 'evil)\n(defun evil-test-buffer () (evil-change-state))\n(provide 'evil-test-helpers)\n")
        suite = self.tests / 'evil-editing-tests.el'
        suite.write_text("(require 'evil-test-helpers)\n(ert-deftest evil-edit () (evil-test-buffer))\n")
        unrelated = self.tests / 'other-tests.el'
        unrelated.write_text("(ert-deftest other () (should t))\n")
        self.assertEqual(impact.ert_suites([core], self.lisp, [self.tests], None),
                         {core: {suite}})

    def test_suite_to_suite_dependents_and_exported_helpers(self):
        base = self.tests / 'base-tests.el'
        base.write_text("(defun base-tests--fixture () 1)\n(ert-deftest base-one () (should t))\n(provide 'base-tests)\n")
        via_req = self.tests / 'via-req-tests.el'
        via_req.write_text("(require 'base-tests)\n(ert-deftest req-one () (should t))\n(provide 'via-req-tests)\n")
        downstream = self.tests / 'downstream-tests.el'
        downstream.write_text('(load "via-req-tests" nil t)\n(ert-deftest down-one () (should t))\n')
        via_helper = self.tests / 'via-helper-tests.el'
        via_helper.write_text("(ert-deftest helper-user () (should (= (base-tests--fixture) 1)))\n(provide 'via-helper-tests)\n")
        downstream_helper = self.tests / 'downstream-helper-tests.el'
        downstream_helper.write_text("(require 'via-helper-tests)\n(ert-deftest dh () (should t))\n")
        unrelated = self.tests / 'unrelated-tests.el'
        unrelated.write_text("(ert-deftest u () (should t))\n")
        self.assertEqual(impact.ert_suites([base], self.lisp, [self.tests], None),
                         {base: {base, via_req, downstream, via_helper, downstream_helper}})

    def test_avoids_false_definitions_and_prose_references(self):
        source = self.lisp / 'checker.el'
        source.write_text('\n'.join([
            "(defvar forward-only-var)",
            "(defconst forms '(defun t () nil))",
            "(defconst more (quote (defun quoted-fn () nil)))",
            "(defmacro tmpl (name) `(defun ,name () nil) `(defun backquoted-fn () nil))",
            ";; example: (defun comment-fn () nil)",
            '(defconst msg "bad (defvar string-var 1)")',
            "(evil-define-command nil () nil)",
            "(defvar values nil)",
            "(defun real-checker-fn () 1)",
        ]) + '\n')
        false_hit = self.tests / 'false-hit-tests.el'
        false_hit.write_text('\n'.join([
            ";; mentions values and comment-fn in comments",
            '(ert-deftest prose-only ()',
            '  "Checks values and string-var in docstring."',
            '  (should (list t nil \'quoted-fn \'backquoted-fn \'comment-fn \'string-var \'forward-only-var)))',
        ]) + '\n')
        code_values = self.tests / 'code-values-tests.el'
        code_values.write_text("(ert-deftest uses-values () (should (null values)))\n")
        real_hit = self.tests / 'real-hit-tests.el'
        real_hit.write_text("(ert-deftest uses-real () (should (= (real-checker-fn) 1)))\n")
        self.assertEqual(impact.ert_suites([source], self.lisp, [self.tests], None),
                         {source: {code_values, real_hit}})

    def test_pcase_patterns_are_not_calls_or_definitions(self):
        facts = ert_index.scan_source("""
          (elisp-scope-define-macro-analyzer (defun ert-deftest) nil)
          (pcase head
            ('quote (provide 'from-branch))
            ('cl-defstruct (let* ((x nil)) x))
            ('load "loaded")
            ('ert-deftest 'example))
          (require (quote (not-a-symbol)))
          (provide (quote real-feature))
        """)
        self.assertFalse(facts.is_suite)
        self.assertFalse(facts.definitions)
        self.assertFalse(facts.requires)
        self.assertEqual(facts.provides, {'real-feature', 'from-branch'})

    def test_commands_in_quoted_key_bindings_are_references(self):
        source = self.lisp / 'editor.el'
        source.write_text('(defun bind-me () nil)')
        suite = self.tests / 'keys-tests.el'
        suite.write_text("""(ert-deftest keys () (check-bindings '(("DEL" . bind-me))))""")
        self.assertEqual(impact.ert_suites([source], self.lisp, [self.tests]), {source: {suite}})

    def test_common_literal_loads(self):
        files = {name: self.lisp / f'{name}.el' for name in
                 ('plain', 'expanded', 'located', 'concated', 'joined', 'reqfile', 'libload')}
        for p in files.values():
            p.write_text(";; library\n")
        cases = {
            'plain': '(load "dir/plain.el" nil t)',
            'expanded': '(load (expand-file-name "sub/expanded.el" dir) nil t)',
            'located': '(load (locate-library "located.el") nil t t)',
            'concated': '(load (concat dir "/concated.el") nil t)',
            'joined': '(load (file-name-concat dir "sub" "joined.el") nil t)',
            'reqfile': '(require \'some-alias "dir/reqfile.el")',
            'libload': '(load-library "libload")',
        }
        expected = {}
        for name, form in cases.items():
            suite = self.tests / f's-{name}.el'
            suite.write_text(f"{form}\n(ert-deftest t-{name} () (should t))\n")
            expected[files[name]] = {suite}
        # Dynamic suffix-only concat must not match an empty stem.
        dyn = self.tests / 's-dyn.el'
        dyn.write_text('(load (concat base ".el") nil t)\n(ert-deftest t-dyn () (should t))\n')
        self.assertEqual(impact.ert_suites(files.values(), self.lisp, [self.tests], None), expected)

    def test_cache_warm_reuse_and_invalidation(self):
        source = self.lisp / 'alpha.el'
        source.write_text("(defun alpha-fn () 1)\n(provide 'alpha)\n")
        suite_a = self.tests / 'a-tests.el'
        suite_a.write_text("(require 'alpha)\n(ert-deftest a-ok () (should t))\n")
        suite_b = self.tests / 'b-tests.el'
        suite_b.write_text("(ert-deftest b-ok () (should t))\n")

        # Cold run populates cache.
        self.assertEqual(impact.ert_suites([source], self.lisp, [self.tests], None), {source: {suite_a}})
        cache_files = list(self.cache.glob('*.json'))
        self.assertTrue(cache_files)

        # Warm run reuses cached test entries without re-scanning test files.
        with patch.object(ert_index, 'scan_file', wraps=ert_index.scan_file) as spy:
            self.assertEqual(impact.ert_suites([source], self.lisp, [self.tests], None), {source: {suite_a}})
            scanned = [call.args[0] for call in spy.call_args_list]
            self.assertEqual(scanned, [source])

        # Edit existing test file -> invalidates immediately.
        suite_b.write_text("(require 'alpha)\n(ert-deftest b-ok () (should t))\n")
        self.assertEqual(impact.ert_suites([source], self.lisp, [self.tests], None), {source: {suite_a, suite_b}})

        # Same-tick, same-byte-length overwrite must not serve stale data.
        fresh = self.tests / 'fresh-tests.el'
        fresh.write_text("(require 'alpha)\n(ert-deftest f-ok () (should t))\n")
        self.assertIn(fresh, impact.ert_suites([source], self.lisp, [self.tests], None)[source])
        fresh.write_text("(require 'other)\n(ert-deftest f-ok () (should t))\n")
        self.assertNotIn(fresh, impact.ert_suites([source], self.lisp, [self.tests], None)[source])

        # Addition and deletion of test files are reflected immediately.
        added = self.tests / 'added-tests.el'
        added.write_text("(ert-deftest added-ok () (should (alpha-fn)))\n")
        self.assertEqual(impact.ert_suites([source], self.lisp, [self.tests], None),
                         {source: {suite_a, suite_b, added}})
        added.unlink()
        self.assertEqual(impact.ert_suites([source], self.lisp, [self.tests], None),
                         {source: {suite_a, suite_b}})

        # Corrupt cache file falls back cleanly and rebuilds.
        for cf in self.cache.glob('*.json'):
            cf.write_text('{not valid json')
        self.assertEqual(impact.ert_suites([source], self.lisp, [self.tests], None),
                         {source: {suite_a, suite_b}})

        # Disabled cache still computes accurate results without writing files.
        for cf in cache_files:
            cf.unlink()
        with patch.dict(os.environ, {'ROMACS_ERT_INDEX_CACHE': 'off'}):
            self.assertEqual(impact.ert_suites([source], self.lisp, [self.tests], None),
                             {source: {suite_a, suite_b}})
        self.assertFalse(list(self.cache.iterdir()))


class QuickTools(unittest.TestCase):
    def test_makefile_quick_checks_include_the_receipt_environment(self):
        self.assertEqual(impact.python_files(['Makefile'], quick=True), [
            'tools/tests/test_gate_changed.py', 'tools/tests/test_gate_evidence.py',
            'tools/tests/test_module_ert.py'])


class Native(unittest.TestCase):
    def test_what_a_mac_compiles_differently_is_native(self):
        for name in ('crates/romacs-vm/src/host/darwin.rs', 'crates/romacs-browser/src/bin/romacs-browser/application.m',
                     'crates/romacs-vm/Cargo.toml', 'Cargo.lock', 'rust-toolchain.toml', '.cargo/config.toml', 'tools/check-macos'):
            with self.subTest(name=name):
                self.assertRegex(name, impact.NATIVE)
        for name in ('lisp/browser/romacs-browser.el', 'README.md', 'tools/dev-check', 'crates/romacs-vm/AGENTS.md'):
            with self.subTest(name=name):
                self.assertNotRegex(name, impact.NATIVE)


class Select(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = Path(tempfile.mkdtemp())
        cls.metadata = workspace(cls.root)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.root)

    def select(self, *paths, **options):
        return impact.select(paths, self.root, self.metadata, **options)

    def test_desktop_change_reaches_its_python_suite_without_rust(self):
        names = ['assets/romacs.desktop', 'tools/install-desktop', 'README.md',
                 'tools/tests/test_install_desktop.py']
        answer = self.select(*names)
        self.assertEqual(answer['filter'], '')
        self.assertEqual(answer['python'], ['tools/tests/test_install_desktop.py'])
        mixed = self.select(*names, 'crates/romacs-vm/src/gc.rs')
        self.assertEqual(mixed['python'], answer['python'])
        self.assertEqual(mixed['filter'], self.select('crates/romacs-vm/src/gc.rs')['filter'])
        self.assertTrue(self.select(*names, 'tools/unmapped')['everything'])
        self.assertTrue(self.select('crates/romacs-display-runtime/assets/romacs.desktop')['filter'])

    def test_standalone_tools_only_reach_their_python_suite(self):
        for tool, suite in (('check-macos', 'check_macos'), ('worktree-prune', 'worktree_prune'), ('lib/scaling_probes.py', 'scaling_probes')):
            answer = self.select('tools/' + tool)
            self.assertEqual((answer['filter'], answer['harnesses']), ('', {}))
            self.assertEqual(answer['python'], [f'tools/tests/test_{suite}.py'])

    def test_lint_runner_has_a_quick_suite_only(self):
        self.assertEqual(impact.python_files(['tools/romacs-lint'], quick=True), ['tools/tests/test_romacs_lint.py'])
        self.assertTrue(self.select('tools/romacs-lint')['everything'])

    def test_a_change_to_the_build_cap_runs_the_suites_of_its_callers(self):
        self.assertEqual(impact.python_files(['tools/lib/build_scope.py'], quick=True), [
            'tools/tests/test_check_macos.py', 'tools/tests/test_dev_check.py', 'tools/tests/test_smells.py'])

    def test_a_change_to_git_queries_runs_their_callers_in_the_edit_loop(self):
        paths = ['tools/lib/git_changes.py']
        self.assertEqual(impact.python_files(paths, quick=True), [
            'tools/tests/test_agents_md.py', 'tools/tests/test_dev_check.py',
            'tools/tests/test_gate_changed.py', 'tools/tests/test_impact.py',
            'tools/tests/test_romacs_lint.py', 'tools/tests/test_smells.py'])
        self.assertTrue(self.select(*paths)['everything'])

    def test_install_checks_both_consumers_and_host_tests_use_their_owner(self):
        installer = ['tools/tests/test_install.py', 'tools/tests/test_install_cef.py',
                     'tools/tests/test_install_lifecycle.py']
        self.assertEqual(impact.python_files(['tools/install.sh']), ['tools/tests/test_cef_packaging.py', *installer])
        self.assertEqual(impact.python_files(['tools/tests/install_helpers.py']), installer)
        paths = impact.quick_paths(['crates/romacs-vm-gui/harness/test_find_file_live.py'])
        self.assertEqual(paths, {'crates/romacs-vm-gui/tests/find_file.rs'})
        self.assertFalse(impact.python_files(paths, quick=True))

    def test_the_ert_report_and_its_observer_have_quick_suites(self):
        self.assertEqual(impact.python_files(['tools/lib/ert_report.py'], quick=True),
                         ['tools/tests/test_ert_report.py', 'tools/tests/test_module_ert.py'])
        self.assertEqual(impact.python_files(['tools/lib/romacs-real-ert-reporter.el'], quick=True),
                         ['tools/tests/test_module_ert.py'])

    def test_the_source_rules_are_reached_by_every_crate_they_read(self):
        lint = (ROOT / 'crates/romacs-vm-test-build/tests/host_boundary_lint.rs').read_text()
        crates = re.findall(r'"(crates/[^"]+)"', lint.partition('const CRATES')[2].partition('];')[0])
        self.assertIn('crates/romacs-vm', crates)
        for crate in [*crates, 'crates/romacs-vm-test-build']:
            self.assertTrue(impact.source_rules_needed([f'{crate}/src/lib.rs']), crate)
        self.assertFalse(impact.source_rules_needed(['crates/romacs-vm/AGENTS.md', 'crates/romacs-vm-gui/src/main.rs',
                                                     'lisp/vm/x.el', 'doc/testing.md']))

    def test_every_mapped_suite_exists(self):
        named = {f'tools/tests/{name}.py' for names in impact.QUICK_TOOLS.values() for name in names}
        named.update(f'tools/tests/{name}.py' for _, name in impact.QUICK_LAYOUT)
        named.update(suite for suites in impact.PYTHON_ONLY.values() for suite in suites)
        self.assertEqual([path for path in sorted(named) if not (ROOT / path).is_file()], [])

    def test_quick_uses_direct_targets_and_keeps_unmapped_paths_visible(self):
        paths = ['crates/romacs-vm/src/gc.rs', 'crates/romacs-vm-gui/tests/scaling.rs']
        plan, missing = impact.quick_runs(paths, self.root, self.metadata)
        self.assertEqual(missing, [])
        names = sorted(rule.partition('::')[2] for rule in impact.SOURCE_RULES)
        rule_flags = [flag for name in names for flag in ('--test', name)]
        rule_filter = ' | '.join(f'binary_id(=romacs-vm-test-build::{name})' for name in names)
        self.assertEqual(plan, [('romacs-vm', ['--lib'], 'all()'),
                                ('romacs-vm-gui', ['--test', 'all'], 'binary_id(=romacs-vm-gui::all) & test(/^(scaling)::/)'),
                                ('romacs-vm-test-build', rule_flags, rule_filter)])

    def test_quick_runs_the_changed_crates_beside_the_workspaces_cargo_files(self):
        crate = ['crates/romacs-vm/Cargo.toml', 'crates/romacs-vm/src/gc.rs']
        plan, _ = impact.quick_runs(crate, self.root, self.metadata)
        self.assertIn('romacs-vm', [package for package, _, _ in plan])
        for extra, missing in ((['Cargo.lock'], []), (['Cargo.toml'], ['Cargo.toml']), (['Cargo.lock', 'Cargo.toml'], ['Cargo.toml'])):
            with self.subTest(extra=extra):
                self.assertEqual(impact.quick_runs(crate + extra, self.root, self.metadata), (plan, missing))
        # Without its crate's manifest the lock file moved another dependency.
        self.assertEqual(impact.quick_runs(crate[1:] + ['Cargo.lock'], self.root, self.metadata), (plan, ['Cargo.lock']))
        self.assertEqual(impact.quick_runs(['Cargo.lock'], self.root, self.metadata), ([], ['Cargo.lock']))
        # So does any other path that reaches everything.
        self.assertEqual(impact.quick_runs([*crate, '.github/workflows/pr.yml'], self.root, self.metadata),
                         (plan, ['.github/workflows/pr.yml']))

    def test_quick_runs_the_test_files_where_no_unit_test_can_judge(self):
        with tempfile.TemporaryDirectory() as home:
            root = Path(home)
            for path, text in {'src/lib.rs': '#[test]\nfn t() {}\n', 'src/bin/helper/main.rs': '', 'src/bin/helper/page.rs': ''}.items():
                (root / 'crates/web' / path).parent.mkdir(parents=True, exist_ok=True)
                (root / 'crates/web' / path).write_text(text)
            targets = [{'name': 'web', 'kind': ['lib'], 'test': True, 'src_path': str(root / 'crates/web/src/lib.rs')},
                       {'name': 'helper', 'kind': ['bin'], 'test': False, 'src_path': str(root / 'crates/web/src/bin/helper/main.rs')},
                       {'name': 'drive', 'kind': ['test'], 'test': True, 'src_path': str(root / 'crates/web/tests/drive.rs')}]
            package = {'id': 'web', 'name': 'web', 'manifest_path': str(root / 'crates/web/Cargo.toml'), 'dependencies': [], 'targets': targets}
            metadata = {'workspace_root': home, 'workspace_members': ['web'], 'packages': [package]}
            # No VM in this workspace to hold the structural rules.
            self.enterContext(patch.object(impact, 'STRUCTURAL', ()))
            whole = [('web', ['--tests'], 'all()')]
            self.assertEqual(impact.quick_runs(['crates/web/src/bin/helper/page.rs'], root, metadata), (whole, []))
            self.assertEqual(impact.quick_runs(['crates/web/src/lib.rs'], root, metadata), ([('web', ['--lib'], 'all()')], []))
            (root / 'crates/web/src/lib.rs').write_text('')
            self.assertEqual(impact.quick_runs(['crates/web/src/lib.rs'], root, metadata), (whole, []))
            package['targets'] = targets[:1]
            self.assertEqual(impact.quick_runs(['crates/web/src/lib.rs'], root, metadata), ([], ['web']))

    def test_quick_rename_uses_only_the_live_folded_module(self):
        gone = 'crates/romacs-vm/tests/previous.rs'
        self.assertEqual(impact.quick_runs([gone], self.root, self.metadata), ([], []))
        live = 'crates/romacs-vm/tests/quit_async.rs'
        plan, missing = impact.quick_runs([gone, live], self.root, self.metadata)
        self.assertEqual(missing, [])
        self.assertEqual(plan, [('romacs-vm', ['--test', 'all'],
                                 'binary_id(=romacs-vm::all) & test(/^(quit_async)::/)')])
        other = 'crates/romacs-vm-gui/tests/previous.rs'
        self.assertEqual(impact.quick_runs([live, other], self.root, self.metadata), (plan, []))

    def test_quick_builds_only_the_targets_it_names(self):
        names = ['crates/romacs-vm/' + path for path in
                 ('src/request_code.rs', 'tests/quit_async.rs', 'tests/pane_header.rs', 'tests/plain.rs')]
        plan, missing = impact.quick_runs(names, self.root, self.metadata)
        self.assertEqual(missing, [])
        by_package = {package: (flags, rule) for package, flags, rule in plan}
        self.assertEqual(set(by_package), {'romacs-vm', 'romacs-vm-test-build'})
        flags, rule = by_package['romacs-vm']
        self.assertEqual(flags, ['--lib', '--test', 'all', '--test', 'gnu', '--test', 'plain'])
        for term in ('kind(lib)', '::all)', '::gnu)', '::plain)', 'quit_async', 'pane_header'):
            self.assertIn(term, rule)
        self.assertNotIn('lisp_tree_compiles', rule)
        for name in impact.SOURCE_RULES:
            self.assertIn(f'binary_id(={name})', by_package['romacs-vm-test-build'][1])

    def test_a_crates_source_reaches_its_tests_and_its_dependents(self):
        found = self.select('crates/romacs-vm/src/gc.rs')
        self.assertEqual(set(found['packages']), {'romacs-vm', 'romacs-vm-gui'})
        self.assertIn('package(romacs-vm-gui)', found['filter'])
        self.assertNotIn('romacs-display-runtime', found['filter'].replace('time_discipline', ''))

    def test_a_crate_nothing_depends_on_reaches_only_itself(self):
        found = self.select('crates/romacs-vm-test-build/src/lib.rs')
        self.assertEqual(set(found['packages']), {'romacs-vm-test-build'})
        self.assertEqual(found['harnesses'], {})

    def test_a_changed_crate_runs_its_structural_rule(self):
        found = self.select('crates/romacs-display-runtime/src/lib.rs')
        self.assertIn(impact.CRATE_RULES['romacs-display-runtime'], found['filter'])

    def test_a_change_the_editor_reaches_calls_for_every_standard_harness(self):
        found = self.select('crates/romacs-vm/src/gc.rs')
        self.assertEqual(set(found['harnesses']), set(impact.HARNESSES))

    def test_display_and_render_stages_are_selected_together(self):
        stages = {'display_stages', 'render_stages'}
        for path in ('lisp/agents/romacs-agent-chat.el', 'lisp/ui/romacs-list.el',
                     'crates/romacs-display-runtime/src/lib.rs', 'Cargo.lock',
                     'crates/romacs-vm-gui/harness/display_stages_live.py',
                     'crates/romacs-vm-gui/harness/render_stages_live.py'):
            with self.subTest(path):
                self.assertEqual(stages & self.select(path)['harnesses'].keys(), stages)
        for path in ('doc/x.org', 'crates/romacs-vm/tests/quit_async.rs',
                     'crates/romacs-vm-gui/harness/live_oracle.py'):
            with self.subTest(path):
                self.assertFalse(stages & self.select(path)['harnesses'].keys())

    def test_a_test_file_reaches_its_tests_alone(self):
        found = self.select('crates/romacs-vm/tests/quit_async.rs')
        self.assertEqual((found['packages'], set(found['files'])), ({}, {'romacs-vm::quit_async'}))
        self.assertIn(impact.test_file('romacs-vm::quit_async', self.root), found['filter'])

    def test_deleted_test_files_are_omitted_from_selection_and_runs(self):
        gone = 'crates/romacs-vm/tests/previous.rs'
        alone = self.select(gone, landing=True)
        self.assertEqual((alone['packages'], alone['files'], alone['filter']), ({}, {}, ''))
        self.assertEqual(impact.runs(alone, self.root), [])
        mixed = self.select(gone, 'crates/romacs-vm/tests/quit_async.rs', landing=True)
        self.assertEqual((mixed['packages'], set(mixed['files'])), ({}, {'romacs-vm::quit_async'}))
        self.assertNotIn('previous', mixed['filter'])
        (package, flags, terms), = impact.runs(mixed, self.root, structural=False)
        self.assertEqual((package, flags), ('romacs-vm', ['--test', 'all']))
        self.assertIn(impact.test_file('romacs-vm::quit_async', self.root), terms)
        self.assertNotIn('previous', terms)
        unfolded = self.select('crates/romacs-display-runtime/tests/previous.rs', landing=True)
        self.assertEqual((unfolded['files'], unfolded['filter'], impact.runs(unfolded, self.root)), ({}, '', []))

    def test_a_file_that_counts_and_the_allocator_it_uses_run_in_counting(self):
        for name, quick, rest in (
                ('counted.rs', 'binary_id(=romacs-vm::counting) & test(/^(counted)::/)', impact.test_file('romacs-vm::counted', self.root)),
                ('support/counting_alloc.rs', 'binary_id(=romacs-vm::counting)', 'binary_id(romacs-vm::counting)'),
                ('counting/main.rs', 'binary_id(=romacs-vm::counting)', 'binary_id(romacs-vm::counting)')):
            path = f'crates/romacs-vm/tests/{name}'
            self.assertEqual(impact.quick_runs([path], self.root, self.metadata), ([('romacs-vm', ['--test', 'counting'], quick)], []))
            for kwargs in ({}, {'direct': True}, {'landing': True}):
                with self.subTest(path=path, **kwargs):
                    self.assertEqual(impact.runs(self.select(path, **kwargs), self.root, structural=False),
                                     [('romacs-vm', ['--test', 'counting'], rest)])

    def test_a_test_file_is_named_in_the_targets_that_can_hold_it_only(self):
        self.assertEqual(impact.test_file('romacs-vm-gui::samples', self.root),
                         '((binary_id(romacs-vm-gui::all)) & test(/^samples::/))')
        self.assertIn('binary_id(romacs-vm::gnu)', impact.test_file('romacs-vm::pane_header', self.root))
        self.assertEqual(impact.test_file('romacs-vm::plain', self.root), 'binary_id(romacs-vm::plain)')
        self.assertEqual(impact.test_file('romacs-display-runtime::x', self.root), 'binary_id(romacs-display-runtime::x)')

    def test_a_filter_names_only_binaries_cargo_builds(self):
        # Nextest exits 94 on a filter naming any other, and a landing's names many files.
        built = {f'{package["name"]}::{target["name"]}' for package in impact.metadata_of(ROOT)['packages']
                 for target in package['targets'] if 'test' in target['kind']}
        files = [f'{name}::{file}' for name, home in impact.test_modules.folding(ROOT).items()
                 for file in impact.test_modules.test_files(ROOT / home / 'tests')]
        named = {binary for file in (*files, *impact.STRUCTURAL)
                 for binary in re.findall(r'binary_id\(([^)]+)\)', impact.test_file(file, ROOT))}
        self.assertEqual(named - built, set())

    def test_a_handwritten_list_holds_its_files_tests(self):
        path = 'crates/romacs-layout/tests/blocks.rs'
        metadata = impact.metadata_of(ROOT)
        rule = '((binary_id(romacs-layout::all)) & test(/^blocks::/))'
        self.assertIn(('romacs-layout', ['--tests'], rule), impact.runs(impact.select([path], ROOT, metadata), ROOT))
        self.assertEqual(impact.quick_runs([path], ROOT, metadata)[0],
                         [('romacs-layout', ['--test', 'all'], 'binary_id(=romacs-layout::all) & test(/^(blocks)::/)')])

    def assert_runs_whole(self, path, root, metadata, package):
        """Every mode runs the whole `all` target of PACKAGE for PATH."""
        whole = f'binary_id({package}::all)'
        for kwargs in ({}, {'direct': True}, {'landing': True}):
            with self.subTest(path=path, **kwargs):
                found = {name: rule for name, _, rule in impact.runs(impact.select([path], root, metadata, **kwargs), root)}
                self.assertIn(whole, found.get(package, '').split(' | '))
        with self.subTest(path=path, mode='quick'):
            quick = {name: (flags, rule) for name, flags, rule in impact.quick_runs([path], root, metadata)[0]}
            self.assertEqual(quick.get(package), (['--test', 'all'], f'binary_id(={package}::all)'))

    def test_a_handwritten_list_and_its_helpers_run_the_whole_target(self):
        metadata = impact.metadata_of(ROOT)
        for path in ('all.rs', 'support/mod.rs', 'support/deep/helper.rs', 'support/scene.json', 'blocks/helper.rs'):
            self.assert_runs_whole(f'crates/romacs-layout/tests/{path}', ROOT, metadata, 'romacs-layout')
        # Another crate's helper, which the list declares for its modules.
        self.assert_runs_whole('crates/romacs-vm/tests/support/own_test.rs', ROOT, metadata, 'romacs-layout')

    def test_a_helper_the_list_and_a_file_both_include_runs_the_whole_target(self):
        tests = self.root / 'crates/romacs-display-runtime/tests'
        include = '#[path = "../../romacs-vm/tests/support/twin.rs"]\nmod twin;\n'
        for name, text in (('all.rs', 'mod user;\n' + include), ('user.rs', include)):
            (tests / name).parent.mkdir(exist_ok=True)
            (tests / name).write_text(text)
            self.addCleanup((tests / name).unlink)
        metadata = json.loads(json.dumps(self.metadata))
        package = next(p for p in metadata['packages'] if p['name'] == 'romacs-display-runtime')
        package['targets'].append({'name': 'all', 'kind': ['test'], 'test': True})
        self.assert_runs_whole('crates/romacs-vm/tests/support/twin.rs', self.root, metadata, 'romacs-display-runtime')
        # A folded package's own helper still reaches another crate that includes it.
        other = self.root / 'crates/romacs-vm-gui/tests/shared_user.rs'
        other.write_text('#[path = "../../romacs-display-runtime/tests/support/shared.rs"]\nmod shared;\n')
        self.addCleanup(other.unlink)
        found = impact.select(['crates/romacs-display-runtime/tests/support/shared.rs'], self.root, metadata)
        self.assertEqual(set(found['files']), {'romacs-display-runtime::all', 'romacs-vm-gui::shared_user'})

    def test_a_standalone_list_reaches_only_its_own_package(self):
        found = self.select('crates/romacs-vm/tests/all/standalone.txt')
        self.assertEqual(set(found['packages']), {'romacs-vm'})
        runs = {package: flags for package, flags, _ in impact.runs(found, self.root)}
        self.assertEqual(runs['romacs-vm'], ['--lib', '--bins', '--test', 'all', '--test', 'gnu', '--test', 'counting', '--test', 'plain'])

    def test_a_support_file_reaches_the_tests_that_include_it_through_another(self):
        found = self.select('crates/romacs-vm/tests/support/gnu_lisp.rs')
        self.assertEqual(set(found['files']), {'romacs-vm::counted', 'romacs-vm::pane_header'})

    def test_a_support_file_included_by_include_reaches_its_includers(self):
        self.assertEqual(set(self.select('crates/romacs-vm/tests/support/pinned_gnu.rs')['files']), {'romacs-vm::filelock'})

    def test_a_support_file_no_test_names_reaches_its_whole_package(self):
        self.assertIn('romacs-vm', self.select('crates/romacs-vm/tests/support/orphan.rs')['packages'])

    def test_a_support_file_included_across_crates_reaches_its_consumer(self):
        src_consumer = self.root / 'crates/romacs-vm-gui/src/measure_twin.rs'
        test_consumer = self.root / 'crates/romacs-vm-gui/tests/twin_user.rs'
        orphan_consumer = self.root / 'crates/romacs-vm-gui/tests/orphan_user.rs'
        src_consumer.write_text('#[path = "../../../romacs-vm/tests/support/twin.rs"]\nmod twin;\n')
        test_consumer.write_text('#[path = "../../../romacs-vm/tests/support/twin.rs"]\nmod twin;\n')
        orphan_consumer.write_text('#[path = "../../../romacs-vm/tests/support/orphan.rs"]\nmod orphan;\n')
        for path in (src_consumer, test_consumer, orphan_consumer):
            self.addCleanup(path.unlink)
        for kwargs in ({}, {'direct': True}, {'landing': True}):
            found = self.select('crates/romacs-vm/tests/support/twin.rs', **kwargs)
            self.assertIn('romacs-vm-gui', found['packages'], kwargs)
        # No local test names orphan.rs: a cross-crate consumer must not drop the owning-package fallback.
        orphan = self.select('crates/romacs-vm/tests/support/orphan.rs')
        self.assertIn('romacs-vm', orphan['packages'])
        self.assertIn('romacs-vm-gui', orphan['packages'])
        self.assertIn('romacs-vm-gui::orphan_user', orphan['files'])
        # Real workspace check: transitive cross-crate support helper still reaches romacs-brand & romacs-face.
        real = impact.select(['crates/romacs-compile-fail/tests/support/compiler.rs'], ROOT, impact.metadata_of(ROOT))
        self.assertTrue({'romacs-compile-fail', 'romacs-brand', 'romacs-face'} <= set(real['packages']))

    def test_runs_give_one_run_a_package_with_its_own_terms(self):
        runs = impact.runs(self.select('crates/romacs-vm-gui/src/main.rs', 'crates/romacs-vm/tests/quit_async.rs'), self.root)
        found = {package: (flags, terms) for package, flags, terms in runs}
        # main.rs dispatches the tree compiles, which run; the scaling check is left out.
        gated = impact.test_file('romacs-vm-gui::scaling', self.root)
        self.assertEqual(found['romacs-vm-gui'], (['--lib', '--bins', '--test', 'all'], f'(package(romacs-vm-gui)) & not ({gated})'))
        self.assertIn(impact.test_file('romacs-vm::quit_async', self.root), found['romacs-vm'][1])
        self.assertNotIn('romacs-vm-gui', found['romacs-vm'][1])
        self.assertIsNone(impact.runs(self.select('Cargo.lock'), self.root))

    def test_a_package_without_folded_targets_runs_its_test_targets(self):
        # --lib refuses a package that has no library (romacs-relay); --tests takes what it has.
        runs = {package: flags for package, flags, _ in impact.runs(self.select('crates/romacs-display-runtime/src/lib.rs'), self.root)}
        self.assertEqual(runs['romacs-display-runtime'], ['--tests'])

    def test_runs_can_leave_rules_out(self):
        slow = impact.test_file('romacs-vm::compile_boundaries', self.root)
        # A package the change does not reach directly still runs structural rules when another
        # Rust test is reached: a rule left is not named.
        quick = {package: terms for package, _, terms in
                 impact.runs(self.select('crates/romacs-vm-gui/tests/samples.rs'), self.root,
                             leave=('romacs-vm::compile_boundaries',))}
        self.assertNotIn(slow, quick['romacs-vm'])
        self.assertIn(impact.test_file('romacs-vm::heap_boundary', self.root), quick['romacs-vm'])
        self.assertIn(impact.test_file('romacs-vm-test-build::reentry_sites', self.root), quick['romacs-vm-test-build'])
        # A package it reaches runs whole, less the rule left.
        whole = {package: terms for package, _, terms in
                 impact.runs(self.select('crates/romacs-vm/src/gc.rs'), self.root, leave=('romacs-vm::compile_boundaries',))}
        self.assertEqual(whole['romacs-vm'], f'(package(romacs-vm)) & not ({slow})')

    def test_a_fixture_reaches_the_tests_that_name_it(self):
        self.assertEqual(set(self.select('crates/romacs-vm-gui/tests/fixtures/sample.el')['files']),
                         {'romacs-vm-gui::samples'})

    def test_runtime_lisp_reaches_its_readers_the_editor_and_the_lisp_tier(self):
        found = self.select('lisp/session/x.el')
        self.assertEqual(set(found['packages']), {'romacs-vm', 'romacs-vm-gui'})
        self.assertEqual(found['lisp'], ['lisp/session/x.el'])
        self.assertEqual(set(found['harnesses']), set(impact.HARNESSES))

    def test_select_indexes_all_data_paths_once_per_call(self):
        paths = ('lisp/z.el', 'test/data/b.el', 'lisp/session/x.el', 'test/a.el')
        dirs, _ = impact.workspace(self.metadata)

        def packages():
            sources = Mock(wraps=impact.rust_sources(self.root, dirs))
            with patch.object(impact, 'rust_sources', return_value=sources):
                found = self.select(*paths, landing=True)
            self.assertEqual(found['lisp'], sorted(paths))
            self.assertEqual(sources.items.call_count, 1)
            return found['packages']

        first = packages()
        self.assertEqual(first['romacs-vm'], 'reads lisp/ (lisp/session/x.el)')
        self.assertEqual(first['romacs-display-runtime'], 'reads test/ (test/data/b.el)')
        reader = self.root / 'crates/romacs-vm/tests/support/gnu_lisp.rs'
        self.addCleanup(reader.write_text, reader.read_text())
        reader.write_text('')
        self.assertNotIn('romacs-vm', packages())

    def test_dynamic_corpora_also_keep_direct_readers(self):
        metadata = impact.metadata_of(ROOT)
        self.enterContext(patch.object(impact, 'rust_sources', return_value={
            'crates/romacs-logo/src/lib.rs': 'include_str!("../../../assets/wordmark.svg")'}))
        for path, readers in (('assets/other.svg', {'romacs-imaging'}),
                              ('assets/wordmark.svg', {'romacs-imaging', 'romacs-logo'})):
            with self.subTest(path):
                self.assertEqual(set(impact.select([path], ROOT, metadata, landing=True)['packages']), readers)

    def test_readers_match_repository_paths_and_directory_boundaries(self):
        self.assertEqual(set(impact.data_paths('join("../../lisp") join("../etc")')), {'lisp', 'etc'})
        for literal, path in (('"etc/rgb.txt"', 'etc/rgb.txt'), ('"etc/images"', 'etc/images/a.svg'),
                              ('join("etc").join("images")', 'etc/images/a.svg'),
                              ('"../../etc/charsets/x.map"', 'etc/charsets/x.map'),
                              ('"lisp/editing/simple.el"', 'lisp/editing/simple.el'),
                              ('"test/bench/data/a.png"', 'test/bench/data/a.png'),
                              ('"assets/fonts/font-{style}.ttf"', 'assets/fonts/a.ttf')):
            source = literal + ' "/etc/passwd" "/etc/hosts" "/etc/ssl/a" "/etc/group"'
            with self.subTest(literal), patch.object(impact, 'rust_sources', return_value={
                    'crates/romacs-vm/src/lib.rs': source}):
                self.assertIn('romacs-vm', self.select(path, landing=True)['packages'])
                for other in ('etc/romacs-runtime-epoch.d/x', 'etc/images2/a.svg', 'lisp/other.el', 'test/bench/b.png'):
                    self.assertNotIn('romacs-vm', self.select(other, landing=True)['packages'])

    def test_mapped_inputs_only_reach_their_rust_tests(self):
        result = self.select(impact.HARNESS_DIR + 'test_find_file_live.py', landing=True)
        self.assertFalse(result['everything'] or result['packages'])
        self.assertEqual(set(result['files']), {'romacs-vm-gui::find_file'})
        metadata = impact.metadata_of(ROOT)
        scene = impact.select([impact.HARNESS_DIR + 'scene_helpers.py'], ROOT, metadata, landing=True)
        self.assertIn('romacs-vm-gui::find_file', scene['files'])
        self.assertFalse(scene['packages'])
        find_file = impact.select([impact.HARNESS_DIR + 'find_file_live.py'], ROOT, metadata, landing=True)
        self.assertEqual(set(find_file['files']), {'romacs-vm-gui::find_file'})
        self.assertFalse(find_file['packages'])
        for test in (impact.AGENT_RUNNER_TEST, impact.SCENE_HELPERS_TEST):
            only = self.select(test, landing=True)
            self.assertEqual(only['python'], [test])
            self.assertFalse(only['packages'] or only['files'])

    def test_scaling_and_codegen_obey_the_same_gate(self):
        entries = (('romacs-vm-gui::all', 'scaling::batch'), ('romacs-vm-gui::scaling', 'batch'), ('romacs-vm-gui', 'unit'))
        for path in (impact.HARNESS_DIR + 'scaling/probes/undo.el', impact.HARNESS_DIR + 'scaling_live.py',
                     'crates/romacs-vm-gui/tests/scaling.rs'):
            found = self.select(path, landing=True)
            self.assertFalse(found['everything'])
            self.assertEqual(set(self.select(path)['files']), {'romacs-vm-gui::scaling'})
            self.assertEqual(impact.selected_nonincremental(entries, found), entries[:2])
            if not path.endswith('.rs'):
                self.assertIn('scaling', found['harnesses'])
        self.assertEqual(impact.selected_nonincremental(entries, self.select('lisp/session/x.el')), entries[2:])
        self.assertEqual(impact.selected_nonincremental(entries, self.select('Cargo.lock')), entries)

    def test_compiled_lisp_owners_and_split_compiler(self):
        tests = {'romacs-vm-gui::' + p.stem for p in (ROOT / 'crates/romacs-vm-gui/tests').glob('compiled_lisp_*.rs')}
        tests.remove('romacs-vm-gui::compiled_lisp_install')
        self.assertTrue(tests <= impact.PATH_GATED.keys())
        for path in ('expand/flow.rs', 'expand/places.rs', 'compile.rs', 'loader/file.rs', 'world/store/keyed.rs',
                     'world/arena.rs', 'compiled_lisp/identity.rs',
                     'host/env.rs', 'host/isolate.rs',
                     'prim/leaf/compiled_lisp.rs', 'prims/compiled_lisp.rs', 'prim/leaf/kind.rs', 'vm_display.rs'):
            found = self.select('crates/romacs-vm/src/' + path, landing=True)
            self.assertTrue(tests <= found['files'].keys(), path)
            if path.startswith('expand/'):
                self.assertIn('romacs-vm-gui::lisp_tree_compiles', found['files'])
        for name in ('lisp_layout.rs', 'startup/runtime.rs'):
            self.assertTrue(tests.isdisjoint(self.select('crates/romacs-vm-gui/src/' + name)['leave']))
        for name in ('prelude', 'isolate-worker', 'subr', 'romacs-commands', 'help-fns'):
            self.assertFalse(any(rx.match(f'lisp/vm/{name}.el') for rx in impact.PATH_GATED.values()), name)

    def test_the_primitive_registry_reaches_the_artifacts_that_hold_its_ordinals(self):
        registry = 'crates/romacs-vm/src/legacy_prim/registry.rs'
        self.assertTrue((ROOT / registry).is_file())
        artifacts = {'romacs-vm-gui::lisp_tree_compiles'} | {
            test for test in impact.PATH_GATED if '::compiled_lisp_' in test and not test.endswith('_install')}
        landing = self.select(registry, landing=True)
        self.assertIn('romacs-vm', landing['packages'])
        self.assertLessEqual(artifacts, landing['files'].keys())
        for found in (landing, self.select(registry)):
            self.assertTrue((artifacts | {'romacs-vm::o7m_function_codec'}).isdisjoint(found['leave']))

    def test_a_gated_test_runs_only_for_its_paths(self):
        gated, install = 'romacs-vm-gui::lisp_tree_compiles', 'romacs-vm-gui::compiled_lisp_install'
        terms = ' | '.join(impact.test_file(test, self.root) for test in sorted(impact.PATH_GATED))
        for path in ('lisp/session/x.el', 'crates/romacs-vm/src/gc.rs'):
            with self.subTest(path):
                found = self.select(path)
                self.assertIn('romacs-vm-gui', found['packages'])
                self.assertEqual(found['leave'], sorted(impact.PATH_GATED))
                self.assertIn(f'not ({terms})', found['filter'])
                gui = {package: terms for package, _, terms in impact.runs(found, self.root)}['romacs-vm-gui']
                self.assertTrue(gui.endswith(f'& not ({terms})'), gui)
        for path in ('crates/romacs-vm/src/compiled_lisp/tree.rs', 'crates/romacs-vm/src/request_code.rs',
                     'crates/romacs-vm/src/closure_key.rs', 'lisp/elisp/compiler/romacs-compile.el',
                     'lisp/elisp/macroexp.el', 'crates/romacs-vm-gui/tests/lisp_tree_compile_failures.txt',
                     'crates/romacs-vm-gui/tests/lisp_tree_compiles.rs'):
            self.assertNotIn(gated, self.select(path)['leave'], path)
        # Both trees' compiles run for the installer: the store, the world store, batch.rs and main.rs.
        for path in ('crates/romacs-vm/src/compiled_lisp/tree.rs', 'crates/romacs-vm/src/world/store.rs',
                     'crates/romacs-vm/src/world/store/keyed.rs',
                     'crates/romacs-vm-gui/src/batch.rs', 'crates/romacs-vm-gui/src/main.rs'):
            self.assertFalse({gated, install} & set(self.select(path)['leave']), path)
        self.assertNotIn(install, self.select('crates/romacs-vm-gui/tests/compiled_lisp_install.rs')['leave'])
        self.assertEqual(self.select('crates/romacs-vm/src/compiled_lisp/tree.rs')['leave'], ['romacs-vm-gui::scaling'])
        self.assertEqual(self.select('lisp/elisp/macroexp.el')['leave'], [install, 'romacs-vm-gui::scaling'])
        self.assertEqual(self.select('lisp/session/x.el', 'Cargo.lock')['leave'], [], 'everything runs it')
        for paths in (['lisp/session/x.el'], ['lisp/session/x.el', 'crates/romacs-vm/src/request_code.rs']):
            self.assertEqual(impact.select(iter(paths), self.root, self.metadata), self.select(*paths))

    def test_a_rule_adds_its_harness(self):
        self.assertIn('agent', self.select('crates/romacs-vm-gui/harness/agent_live.py')['harnesses'])
        self.assertIn('startup_failed', self.select('crates/romacs-vm-gui/src/loading.rs')['harnesses'])
        self.assertIn('startup_failed', self.select('crates/romacs-vm-gui/harness/exit_live.py')['harnesses'])
        self.assertNotIn('startup_failed', self.select('crates/romacs-vm-gui/src/fonts.rs')['harnesses'])
        self.assertIn('live_update', self.select('lisp/session/live/romacs-live.el')['harnesses'])
        self.assertIn('live_update', self.select('crates/romacs-vm-gui/harness/live_update_live.py')['harnesses'])
        for path in ('src/host/fs.rs', 'src/host/fs/output.rs', 'src/host/blocking.rs', 'src/park.rs',
                     'src/prims/directory.rs', 'src/prim/leaf/fileio/stream.rs'):
            self.assertIn('slow_disk', self.select(f'crates/romacs-vm/{path}')['harnesses'], path)
        self.assertIn('slow_disk', self.select('crates/romacs-vm-gui/harness/slow_disk.py')['harnesses'])
        self.assertNotIn('slow_disk', self.select('crates/romacs-vm/src/parked.rs')['harnesses'])
        self.assertIn('agent', self.select('lisp/agents/service/romacs-agent-service-peer.el')['harnesses'])
        self.assertIn('agent', self.select('lisp/ui/romacs-list.el')['harnesses'])
        # A rule naming one library holds wherever the tree keeps it, and for that library alone.
        self.assertIn('gui_keys', self.select('lisp/text/romacs-editing.el')['harnesses'])
        self.assertIn('working', self.select('lisp/editing/romacs-animate.el')['harnesses'])
        self.assertNotIn('working', self.select('lisp/ui/romacs-animate-extra.el')['harnesses'])
        self.assertNotIn('agent', self.select('lisp/ui/romacs-listing.el')['harnesses'])
        headless = self.select('tools/lib/headless.py')
        self.assertFalse(headless['everything'])
        self.assertIn('agent', headless['harnesses'])
        self.assertEqual(headless['packages'], {})

    def test_documentation_and_standalone_benchmarks_reach_no_rust_tests(self):
        for paths in ((), ('doc/x.org', 'AGENTS.md', 'README.md', 'tools/tests/test_x.py',
                           'crates/romacs-vm-gui/harness/perfbench/readme.py',
                           'crates/romacs-vm-gui/harness/bench/bench.py',
                           'crates/romacs-vm-gui/harness/keypath/measure.py',
                           'tools/compat', 'tools/lib/compat_ert.py',
                           'tools/romacs-headless', 'tools/lib/headless_mcp.py',
                           'crates/romacs-vm-gui/harness/compat/journeys_live.py'),
                      ('tools/cef/build-cef.sh', 'tools/cef/package-cef.sh', 'tools/cef/widevine.py')):
            for landing in (False, True):
                with self.subTest(paths=paths, landing=landing):
                    found = self.select(*paths, landing=landing)
                    self.assertEqual((found['packages'], found['files'], found['harnesses'],
                                      found['packages_to_build'], found['filter']), ({}, {}, {}, [], ''))
                    self.assertEqual(impact.runs(found, self.root), [])
        # A caller (dev-check's everything fallback) can still ask for structural rules explicitly.
        structural = {package for package, _, _ in impact.runs(self.select('doc/x.org'), self.root, structural=True)}
        self.assertEqual(structural, {b.split('::')[0] for b in impact.STRUCTURAL})

    def test_scaling_driver_reaches_only_live_harnesses(self):
        found = self.select(impact.HARNESS_DIR + 'scaling_gui.py', landing=True)
        self.assertEqual((set(found['harnesses']), found['filter']), ({'scaling'}, ''))

    def test_live_oracle_reaches_scaling_without_batch_probes(self):
        for landing in (False, True):
            with self.subTest(landing=landing):
                found = self.select('crates/romacs-vm-gui/harness/live_oracle.py', landing=landing)
                self.assertEqual((found['packages'], found['files'], found['packages_to_build'], found['filter']),
                                 ({}, {}, [], ''))
                self.assertEqual(set(found['harnesses']), {'scaling', 'world'})
                self.assertEqual(impact.runs(found, self.root), [])

    def test_what_cannot_be_mapped_runs_everything(self):
        for path in ('Cargo.lock', 'tools/gate', 'tools/lib/gate_evidence.py', 'tools/lib/impact.py', 'tools/lib/ert_index.py', 'rust-toolchain.toml'):
            with self.subTest(path):
                found = self.select('crates/romacs-vm/tests/quit_async.rs', path)
                self.assertEqual((found['everything'], found['filter'], found['reasons']), (True, None, [path]))
        self.assertEqual(impact.python_files(['tools/lib/gate_evidence.py'], quick=True),
                         ['tools/tests/test_dev_receipt.py', 'tools/tests/test_gate_evidence.py'])
        self.assertEqual(impact.python_files(['tools/lib/stage_usage.py'], quick=True),
                         ['tools/tests/gate_test.py', 'tools/tests/test_stage_usage.py'])
        self.assertEqual(impact.python_files(['tools/lib/ert_index.py'], quick=True),
                         ['tools/tests/test_impact.py', 'tools/tests/test_module_ert.py'])

    def test_the_command_prints_the_same_answer(self):
        found = subprocess.run([sys.executable, '-B', str(ROOT / 'tools/lib/impact.py'), 'select', '--root',
                                str(self.root), 'crates/romacs-vm/tests/quit_async.rs'],
                               capture_output=True, text=True, check=True).stdout
        self.assertIn('"romacs-vm::quit_async"', found)

    def test_default_and_explicit_non_landing_keep_the_same_json_bytes(self):
        # Digests of the selector's JSON, including field order and whitespace.
        cases = {
            'crates/romacs-vm/src/gc.rs': '27acc4bcb2a2d0bae2af382c422b6b6ac8b26e5eb19d95353c8f0b8403503d5f',
            'lisp/vm/insdel.el': '9e08ea2db049722a5e199579fdf3a8d282238026f1ddc766b0371db3a9dde7ca',
            'crates/romacs-vm-gui/src/loading.rs': '356b6effce2b3d8e89c149c19ec7da82598a396ebe9188a82c23b1207f6881aa',
            'crates/romacs-vm-gui/harness/live_oracle.py': '85add523a815d87a0618cb009358b603d3f6ccf2fe3bd5d3393ecb92ec65af0b',
            'lisp/emacs-lisp/macroexp.el': '1b637305a9e219286ca205b5105b849ce9feee3f40ebff1d5882dedf97b04cd0',
            'crates/romacs-vm/src/compiled_lisp/tree.rs': '7884711f6fd5d12dfa1f2710b1876f4d4142517e8caed36ef23ef700f0e52338',
        }
        for path, digest in cases.items():
            with self.subTest(path):
                default = json.dumps(self.select(path), indent=1) + '\n'
                explicit = json.dumps(self.select(path, landing=False), indent=1) + '\n'
                self.assertEqual(explicit, default)
                self.assertEqual(hashlib.sha256(default.encode()).hexdigest(), digest)

    def test_landing_crate_source_selects_only_its_package(self):
        found = self.select('crates/romacs-vm/src/gc.rs', landing=True)
        self.assertEqual((set(found['packages']), found['files'], found['harnesses']), ({'romacs-vm'}, {}, {}))

    def test_landing_keeps_runtime_lisp_readers_and_editor(self):
        found = self.select('lisp/session/x.el', landing=True)
        self.assertEqual(set(found['packages']), {'romacs-vm', 'romacs-vm-gui'})
        self.assertEqual(found['lisp'], ['lisp/session/x.el'])
        self.assertEqual(found['harnesses'], {})

    def test_landing_ert_suite_keeps_its_lisp_run_and_only_related_rust(self):
        for suite in ('test/romacs/lisp/edit-tests.el', 'test/packages/foo/edit-tests.el',
                      'test/packages/gnosis/gnosis-test-weak.el', 'test/romacs/lisp/data/helper.el'):
            found = self.select(suite, 'crates/romacs-vm/tests/quit_async.rs', landing=True)
            self.assertEqual(found['lisp'], [suite])
            self.assertEqual(found['packages'], {})
            self.assertEqual(set(found['files']), {'romacs-vm::quit_async'})
            self.assertNotIn('romacs-display-runtime', self.select(suite)['packages'])

    def test_ert_basename_and_directory_readers_in_both_modes(self):
        suite = 'test/romacs/lisp/edit-tests.el'
        for source in ('"../test/romacs/lisp/edit-tests.el"', 'root.join("test")', '"test/"', '"edit-tests.el"',
                       'root.join("test/romacs/lisp")', '"test/romacs/lisp/ed{name}-tests.el"', '"test/romacs/{name}"',
                       '"gnosis-test-weak.el"', '"test/packages/gnosis/"'):
            path = 'test/packages/gnosis/gnosis-test-weak.el' if 'gnosis' in source else suite
            with self.subTest(source), patch.object(impact, 'rust_sources', return_value={
                    'crates/romacs-vm/src/lib.rs': source}):
                self.assertEqual(self.select(path, landing=True)['packages'], {'romacs-vm': f'reads test/ ({path})'})
                self.assertIn('romacs-vm', self.select(path)['packages'])

    def test_partial_runs_build_only_the_targets_holding_selected_tests(self):
        def flags(*files):
            paths = [f'crates/romacs-vm/tests/{file}.rs' for file in files]
            result, = impact.runs(self.select(*paths), self.root, structural=False)
            return result[1]

        self.assertEqual(flags('quit_async', 'filelock'), ['--test', 'all'])
        self.assertEqual(flags('pane_header', 'plain'), ['--test', 'gnu', '--test', 'plain'])
        unknown = {'everything': False, 'packages': {}, 'files': {'romacs-vm::unknown': 'synthetic'}}
        self.assertEqual(impact.runs(unknown, self.root, structural=False)[0][1],
                         impact.test_modules.targets(self.root, 'romacs-vm'))
        with patch.object(impact, 'STRUCTURAL', ('romacs-vm::quit_async',)):
            runs = impact.runs(self.select('crates/romacs-vm-gui/tests/samples.rs'), self.root)
            self.assertEqual([flags for _, flags, _ in runs], [['--test', 'all'], ['--test', 'all']])

    def test_landing_tree_reader_does_not_select_its_dependents(self):
        found = self.select('test/data', landing=True)
        self.assertEqual(set(found['packages']), {'romacs-display-runtime'})

    def test_landing_harnesses_follow_rules_and_script_users(self):
        for path, expected in (
            ('crates/romacs-vm-gui/src/loading.rs', {'startup_failed'}),
            ('crates/romacs-vm-gui/src/loading/screen.rs', {'startup_failed'}),
            ('crates/romacs-vm-gui/src/startup/phases.rs', {'startup_failed'}),
            ('crates/romacs-vm-gui/harness/render_stages.el', {'display_stages', 'render_stages'}),
            ('crates/romacs-vm-gui/harness/display_stages.el', {'display_stages', 'render_stages'}),
            ('crates/romacs-display-runtime/src/render_thread/frame_cost.rs', {'render_stages'}),
            ('crates/romacs-vm-gui/harness/live_oracle.py', {'scaling', 'world'}),
            ('crates/romacs-vm-gui/harness/render_stages_live.py', {'display_stages', 'render_stages'}),
        ):
            with self.subTest(path):
                self.assertEqual(set(self.select(path, landing=True)['harnesses']), expected)

    def test_landing_keeps_gated_tests_for_matching_paths(self):
        install = 'romacs-vm-gui::compiled_lisp_install'
        lisp = self.select('lisp/emacs-lisp/macroexp.el', landing=True)
        self.assertEqual(lisp['leave'], [install, 'romacs-vm-gui::scaling'])
        rust = self.select('crates/romacs-vm/src/compiled_lisp/tree.rs', landing=True)
        self.assertEqual(set(rust['packages']), {'romacs-vm'})
        expected = sorted(set(impact.PATH_GATED) - {'romacs-vm-gui::scaling'})
        self.assertEqual(sorted(rust['files']), expected)
        self.assertIn('romacs-vm-gui', rust['packages_to_build'])
        self.assertEqual(rust['leave'], [])
        runs = {package: terms for package, _, terms in impact.runs(rust, self.root)}
        terms = ' | '.join(impact.test_file(test, self.root) for test in expected)
        self.assertIn(terms, rust['filter'])
        self.assertEqual(runs['romacs-vm-gui'], terms)

    def test_landing_everything_keeps_the_original_answer(self):
        paths = ('Cargo.toml', 'lisp/ui/romacs-list.el')
        found = self.select(*paths, landing=True)
        self.assertTrue(found['everything'])
        self.assertEqual(found['reasons'], ['Cargo.toml'])
        self.assertEqual(found, self.select(*paths))
        self.assertIsNone(impact.runs(found, self.root))

    def test_both_commands_accept_landing(self):
        path = 'crates/romacs-vm/src/compiled_lisp/tree.rs'
        for command in ('select', 'plan'):
            with self.subTest(command):
                found = subprocess.run([sys.executable, '-B', str(ROOT / 'tools/lib/impact.py'), command,
                                        '--landing', '--root', str(self.root), path],
                                       capture_output=True, text=True, check=True).stdout
                answer = self.select(path, landing=True)
                expected = answer if command == 'select' else impact.runs(answer, self.root)
                self.assertEqual(found, json.dumps(expected, indent=1) + '\n')


if __name__ == '__main__':
    unittest.main()
