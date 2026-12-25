#!/usr/bin/env python3
"""What make quick adds to the edit loop: the Rust tests that read bootstrap
Lisp, the VM's source-only rules, and the inventories a path can leave stale."""
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools/lib'))
import impact  # noqa: E402
import test_modules  # noqa: E402

SUBR, FILES = 'lisp/elisp/subr.el', 'lisp/files/files.el'
VM_SOURCE = 'crates/romacs-vm/src/gc.rs'
STARTUP = 'lisp/session/startup.el'
STARTUP_UI = ('lisp/ui/faces.el', 'lisp/ui/frame.el', 'lisp/ui/romacs-frame.el')
STARTUP_RUN = (['--lib'], 'test(/^startup::tests::/)')
SYNTAX = 'regexp::syntax::tests::standard_syntax_is_a_native_character_table'
BOOTSTRAP = ['bootstrap', 'bootstrap_descriptors', 'custom_bootstrap', 'ert_require_chain', 'gv_load_chain',
             'inline_load_chain', 'mapc_frontier', 'source_only_bootstrap_fixture', 'subrp_chain', 'symbol_with_pos',
             'thunk_bootstrap']


def metadata():
    """The checkout's folded packages and VM source-rule crate, without asking Cargo."""
    packages = []
    for name in ('romacs-vm', 'romacs-vm-gui', 'romacs-vm-test-build'):
        home = ROOT / 'crates' / name
        targets = [{'name': name, 'kind': ['lib'], 'test': True}]
        tests = test_modules.test_files(home / 'tests')
        if name in test_modules.PACKAGES:
            tests = [*test_modules.FOLDED[name], *test_modules.alone(ROOT, name), *test_modules.FRONTIERS.get(name, ())]
        targets += [{'name': test, 'kind': ['test'], 'test': True} for test in tests]
        packages.append({'id': name, 'name': name, 'manifest_path': str(home / 'Cargo.toml'),
                         'dependencies': [], 'targets': targets})
    return {'workspace_root': str(ROOT), 'workspace_members': [p['id'] for p in packages], 'packages': packages}


def quick_runs(*paths):
    """{package: (flags, filter)} of the edit loop's Rust runs for PATHS."""
    runs, missing = impact.quick_runs(paths, ROOT, metadata())
    assert not missing, missing
    return {package: (flags, rule) for package, flags, rule in runs}


class BootstrapReaders(unittest.TestCase):
    def test_bootstrap_lisp_runs_the_load_chains_and_startup(self):
        for path in (SUBR, FILES, 'lisp/elisp/cl-lib.el', 'lisp/elisp/cl-macs.el', 'lisp/elisp/cl-seq.el',
                     'lisp/elisp/pcase.el', 'lisp/config/widget.el'):
            with self.subTest(path=path):
                runs = quick_runs(path)
                self.assertEqual(runs.keys(), {'romacs-vm', 'romacs-vm-gui'})
                flags, rule = runs['romacs-vm']
                self.assertEqual(flags, ['--lib', '--test', 'all'] if path == SUBR else ['--test', 'all'])
                chains = f"binary_id(=romacs-vm::all) & test(/^({'|'.join(BOOTSTRAP)})::/)"
                self.assertEqual(rule, f'test(={SYNTAX}) | {chains}' if path == SUBR else chains)
                self.assertEqual(runs['romacs-vm-gui'], STARTUP_RUN)

    def test_startup_lisp_runs_the_startup_tests_alone(self):
        for path in (STARTUP, 'lisp/session/version.el', *STARTUP_UI):
            with self.subTest(path=path):
                self.assertEqual(quick_runs(path), {'romacs-vm-gui': STARTUP_RUN})

    def test_a_changed_editor_already_runs_the_startup_tests(self):
        editor = 'crates/romacs-vm-gui/src/startup.rs'
        self.assertEqual(quick_runs(editor, STARTUP), quick_runs(editor))

    def test_the_bootstrap_lists_name_what_the_tree_holds(self):
        self.assertEqual(sorted(impact.BOOTSTRAP_TESTS), BOOTSTRAP)
        folded = test_modules.package(ROOT, 'romacs-vm')[0]
        self.assertEqual({folded.get(name) for name in impact.BOOTSTRAP_TESTS}, {'all'})
        for path in (*impact.BOOTSTRAP_LISP, *impact.SOURCE_TESTS, STARTUP, *STARTUP_UI):
            self.assertTrue((ROOT / path).is_file(), path)
        self.assertLessEqual(impact.BOOTSTRAP_READERS.keys(), impact.BOOTSTRAP_LISP)
        package, module = impact.STARTUP_TESTS
        tests = ROOT / 'crates' / package / 'src' / (module.removesuffix('::').replace('::', '/') + '.rs')
        self.assertIn('#[test]', tests.read_text())
        for test in (test for tests in impact.SOURCE_TESTS.values() for test in tests):
            package, name = test.split('::')
            self.assertIn(name, test_modules.package(ROOT, package)[0])

    def test_bootstrap_lisp_holds_each_library_the_chains_name(self):
        named = set()
        for name in BOOTSTRAP:
            source = (ROOT / f'crates/romacs-vm/tests/{name}.rs').read_text()
            for listed in re.findall(r'for (?:file|name|\([^)]*\)) in \[(.*?)\] \{', source, re.S):
                named |= set(re.findall(r'"/?([a-z-]+)(?:\.el)?"', listed))
            named |= set(re.findall(r'library\(&root, "([a-z-]+)\.el"\)', source))
        self.assertGreater(len(named), 15)
        held = {Path(path).stem for path in impact.BOOTSTRAP_LISP}
        self.assertEqual({name for name in named if any((ROOT / 'lisp').rglob(f'{name}.el'))} - held, set())

    def test_the_primitive_registry_runs_the_artifact_payload_test(self):
        flags, rule = quick_runs('crates/romacs-vm/src/legacy_prim/registry.rs')['romacs-vm']
        self.assertEqual(flags, ['--lib', '--test', 'gnu'])
        self.assertIn('kind(lib)', rule)
        self.assertIn('binary_id(=romacs-vm::gnu) & test(/^(o7m_function_codec)::/)', rule)

    def test_frontier_filters_name_existing_tests(self):
        for target, test in test_modules.FRONTIERS['romacs-vm'].items():
            source = ROOT / 'crates/romacs-vm/tests' / (target + '.rs')
            self.assertRegex(source.read_text(), rf'(?m)^#\[test\]\n(?://.*\n)*fn {test}\(\)')

    def test_inventory_edit_keeps_vm_checks(self):
        for name in ('ert', 'harnesses'):
            path = f'tools/lib/nonincremental_{name}.txt'
            self.assertIn(f'tools/tests/test_nonincremental_{name}.py', impact.python_files([path], quick=True))
            other = {path, VM_SOURCE} - impact.QUICK_TOOLS.keys()
            self.assertEqual(quick_runs(*other), quick_runs(VM_SOURCE))

    def test_instruction_inventories(self):
        for path, suite in [('test/romacs/lisp/foo.el', 'ert'), ('tools/lib/nonincremental_ert.txt', 'ert'),
                            ('crates/romacs-vm-gui/harness/agent_live.py', 'harnesses')]:
            self.assertIn(f'tools/tests/test_nonincremental_{suite}.py', impact.python_files([path], quick=True))

    def test_a_reader_joins_the_other_runs_of_its_package(self):
        test = 'crates/romacs-vm/tests/quit_async.rs'
        flags, rule = quick_runs(SUBR, test)['romacs-vm']
        self.assertTrue({'--lib', '--test', 'all'} <= set(flags))
        self.assertIn('test(=', rule)
        self.assertIn('quit_async', rule)
        # The whole unit target already holds the reader.
        self.assertNotIn('test(=regexp::', quick_runs(SUBR, VM_SOURCE)['romacs-vm'][1])

    def test_each_reader_is_a_test_of_its_package(self):
        for path, readers in impact.BOOTSTRAP_READERS.items():
            self.assertTrue((ROOT / path).is_file(), path)
            for package, test in readers:
                with self.subTest(test=test):
                    module, name = test.split('::')[0], test.split('::')[-1]
                    home = ROOT / 'crates' / package / 'src'
                    files = [home / f'{module}.rs', *(home / module).rglob('*.rs')]
                    self.assertTrue(any(re.search(rf'#\[test\]\s+fn {name}\(', file.read_text())
                                        for file in files if file.is_file()))

    def test_other_lisp_reaches_no_rust_in_the_edit_loop(self):
        # dev-check drops the Lisp this leaves out before it asks for Rust runs.
        ordinary = {'lisp/editing/simple.el', 'lisp/ui/romacs-list.el', 'lisp/session/live/romacs-live.el',
                    'test/romacs/lisp/line-move-tests.el'}
        for path in ordinary:
            self.assertTrue((ROOT / path).is_file(), path)
        self.assertEqual(impact.quick_rust_lisp(ordinary | {SUBR, STARTUP, VM_SOURCE}), {SUBR, STARTUP})
        self.assertEqual(quick_runs('test/romacs/lisp/line-move-tests.el'), {})


class FoldedMains(unittest.TestCase):
    def test_a_folded_targets_main_runs_the_whole_target(self):
        for package, targets in test_modules.FOLDED.items():
            for target in targets:
                with self.subTest(package=package, target=target):
                    self.assertEqual(quick_runs(f'crates/{package}/tests/{target}/main.rs'),
                                     {package: (['--test', target], f'binary_id(={package}::{target})')})

    def test_a_module_changed_beside_its_main_does_not_narrow_the_target(self):
        tests = 'crates/romacs-vm/tests/'
        self.assertEqual(quick_runs(tests + 'counting/main.rs', tests + 'insert_alloc.rs'),
                         {'romacs-vm': (['--test', 'counting'], 'binary_id(=romacs-vm::counting)')})


class LispOfOtherSources(unittest.TestCase):
    def test_each_source_adds_its_suites_and_keeps_its_rust_tests(self):
        for source, suites in impact.SOURCE_ERT.items():
            with self.subTest(source=source):
                for path in (source, *suites):
                    self.assertTrue((ROOT / path).is_file(), path)
                self.assertEqual(impact.quick_ert([source, 'README.md']), set(suites))
                if source.endswith('.rs'):
                    self.assertEqual(quick_runs(source), quick_runs(VM_SOURCE))

    def test_the_reviewed_sources_are_listed(self):
        for source, suite in (('crates/romacs-vm/src/prims/backquote.rs', 'backquote-native'),
                              ('crates/romacs-vm/src/expand.rs', 'backquote-native'),
                              ('crates/romacs-vm/src/prims/word_motion.rs', 'word-motion'),
                              ('doc/themes.org', 'romacs-theme-author')):
            self.assertIn(f'test/romacs/lisp/{suite}-tests.el', impact.quick_ert([source]))


class Deleted(unittest.TestCase):
    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        self.root = Path(home.name)
        for path, text in {'lisp/a/user.el': "(require 'my-lib)", 'lisp/a/other.el': "(require 'my-lib-more)\n;; not-my-lib.el",
                           'lisp/a/lazy.el': '(autoload \'f "my-lib")', 'test/romacs/lisp/my-lib-tests.el': '(f)',
                           'tools/caller': "run('tools/my-tool')", 'tools/near': 'my-tool-2 a-my-tool',
                           'tools/lib/reader.py': 'import os, my_module', 'README.md': 'my-tool my-lib.el',
                           'crates/p/tests/live.rs': 'load("p-test.el") // #[path = "shared.rs"]',
                           'tools/tests/test_user.py': 'import test_shared', 'tools/lib/map.py': "('test_named',)",
                           'crates/p/tests/all/standalone.txt': 'lone: owns its process',
                           impact.NONINCREMENTAL_TESTS: 'p::all folded::costs # why\np::lone wakes # why\nother::all gone::costs # why'}.items():
            (self.root / path).parent.mkdir(parents=True, exist_ok=True)
            (self.root / path).write_text(text + '\n')
        subprocess.run(['git', 'init', '-q', self.root], check=True)

    def test_a_deleted_path_gives_way_to_what_uses_it(self):
        for gone, users in (('lisp/a/my-lib.el', {'lisp/a/user.el', 'lisp/a/lazy.el', 'test/romacs/lisp/my-lib-tests.el'}),
                            ('tools/my-tool', {'tools/caller'}), ('tools/lib/my_module.py', {'tools/lib/reader.py'}),
                            ('crates/p/tests/p-test.el', {'crates/p/tests/live.rs'}),
                            ('crates/p/tests/shared.rs', {'crates/p/tests/live.rs'}),
                            ('tools/tests/test_shared.py', {'tools/tests/test_user.py'}),
                            ('tools/tests/test_named.py', {'tools/lib/map.py'}),
                            ('crates/p/tests/folded.rs', {impact.NONINCREMENTAL_TESTS}),
                            ('crates/p/tests/lone.rs', {'crates/p/tests/all/standalone.txt', impact.NONINCREMENTAL_TESTS})):
            with self.subTest(gone=gone):
                self.assertEqual(impact.settle_deleted([gone], self.root), (users, {gone}, []))

    def test_a_deleted_path_nothing_uses_is_named(self):
        gone = ['crates/p/tests/gone.rs', 'test/packages/x/x-test-gone.el', 'tools/tests/test_gone.py', 'tools/unused']
        self.assertEqual(impact.settle_deleted([*gone, 'tools/near'], self.root), ({'tools/near'}, set(gone), gone))

    def test_deleted_sources_and_data_keep_their_place_in_the_map(self):
        gone = {'crates/p/src/a.rs', 'Cargo.lock', 'etc/x.txt', 'lisp/x.json', 'doc/x.md', 'crates/p/tests/support/s.rs'}
        self.assertEqual(impact.settle_deleted(gone, self.root), (gone, gone, []))


class SourceRules(unittest.TestCase):
    def test_a_vm_source_edit_runs_each_rule_without_romacs_vm(self):
        runs = quick_runs(VM_SOURCE)
        self.assertEqual(runs['romacs-vm'], (['--lib'], 'all()'))
        flags, rule = runs['romacs-vm-test-build']
        named = [name.partition('::')[2] for name in impact.SOURCE_RULES]
        self.assertTrue({'host_boundary_lint', 'no_remote_references'} <= set(named))
        self.assertEqual(flags, [flag for name in sorted(named) for flag in ('--test', name)])
        for name in named:
            self.assertIn(f'binary_id(=romacs-vm-test-build::{name})', rule)
        self.assertNotIn('romacs-vm::all', rule)

    def test_any_change_under_rule_tests_runs_all_six_rules(self):
        named = sorted(name.partition('::')[2] for name in impact.SOURCE_RULES)
        expected_flags = [flag for name in named for flag in ('--test', name)]
        for path in (
            'crates/romacs-vm-test-build/tests/no_remote_references.rs',
            'crates/romacs-vm-test-build/tests/support/vm_root.rs',
        ):
            with self.subTest(path=path):
                flags, rule = quick_runs(path)['romacs-vm-test-build']
                for flag_pair in zip(expected_flags[0::2], expected_flags[1::2]):
                    self.assertIn(list(flag_pair), [flags[i:i + 2] for i in range(len(flags) - 1)])
                for name in named:
                    self.assertIn(f'binary_id(=romacs-vm-test-build::{name})', rule)

        # The crate's own code has no unit test, so all its test files run.
        for path in ('src/lib.rs', 'tests/host_boundary_fixtures/src/live.rs'):
            self.assertEqual(quick_runs('crates/romacs-vm-test-build/' + path), {'romacs-vm-test-build': (['--tests'], 'all()')})

    def test_other_edits_run_no_rule(self):
        self.assertNotIn('host_boundary_lint', str(quick_runs('crates/romacs-vm/tests/quit_async.rs', SUBR)))
        self.assertNotIn('romacs-vm', quick_runs('crates/romacs-vm-gui/src/startup.rs'))

    def test_the_rules_are_structural_and_need_no_vm(self):
        self.assertTrue(set(impact.SOURCE_RULES) <= set(impact.STRUCTURAL) - set(impact.SLOW_RULES))
        for name in impact.SOURCE_RULES:
            package, target = name.split('::')
            self.assertEqual(package, 'romacs-vm-test-build')
            text = (ROOT / 'crates' / package / 'tests' / f'{target}.rs').read_text()
            self.assertNotRegex(text, r'(?m)^\s*use romacs_vm\b', name)

    def test_check_source_rules_command_runs_every_rule_without_romacs_vm(self):
        out = subprocess.check_output([sys.executable, '-B', str(ROOT / 'tools/check-source-rules'), '--list'],
                                      cwd=ROOT, text=True).strip()
        self.assertIn('-p romacs-vm-test-build', out)
        self.assertNotIn('romacs-vm ', out)
        for name in impact.SOURCE_RULES:
            self.assertIn(f'--test {name.partition("::")[2]}', out)


class Inventories(unittest.TestCase):
    def test_function_checker_runs_both_smell_suites(self):
        self.assertEqual(impact.python_files(["tools/lib/smells.py"], quick=True),
                         ["tools/tests/test_smells.py", "tools/tests/test_smells_functions.py"])

    def test_each_inventory_runs_for_what_it_reads(self):
        for path, stages in ((SUBR, []), ('AGENTS.md', ['agents']),
                             ('crates/romacs-vm/AGENTS.md', ['agents']), ('etc/romacs-runtime-epoch.d/2026-12-22-x', ['epoch']),
                             ('README.md', []), (VM_SOURCE, []), ('test/romacs/lisp/line-move-tests.el', [])):
            with self.subTest(path=path):
                self.assertEqual(impact.quick_inventories([path]), stages)

    def test_layout_suites_run_for_the_paths_they_judge(self):
        for path, suite in ((SUBR, 'lisp_layout'), ('lisp/bundled.json', 'lisp_layout'), ('ARCHITECTURE.md', 'architecture_map'),
                            ('crates/romacs-new/Cargo.toml', 'architecture_map'),
                            ('crates/romacs-vm/tests/all/standalone.txt', 'test_modules'), ('tools/new.py', 'tools_layout')):
            with self.subTest(path=path):
                self.assertEqual(impact.python_files([path], quick=True), [f'tools/tests/test_{suite}.py'])
                self.assertEqual(impact.python_files([path]), [], 'a landing keeps its own selection')
        self.assertEqual(impact.python_files(['README.md', VM_SOURCE], quick=True), [])


if __name__ == '__main__':
    unittest.main()
