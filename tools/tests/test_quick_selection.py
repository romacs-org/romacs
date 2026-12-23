#!/usr/bin/env python3
"""What make quick adds to the edit loop: the Rust tests that read bootstrap
Lisp, the VM's source-only rules, and the inventories a path can leave stale."""
from pathlib import Path
import re
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools/lib'))
import impact  # noqa: E402

SUBR, FILES = 'lisp/elisp/subr.el', 'lisp/files/files.el'
VM_SOURCE = 'crates/romacs-vm/src/gc.rs'


def metadata():
    """The checkout's folded packages and VM source-rule crate, without asking Cargo."""
    packages = []
    for name in ('romacs-vm', 'romacs-vm-gui', 'romacs-vm-test-build'):
        home = ROOT / 'crates' / name
        targets = [{'name': name, 'kind': ['lib'], 'test': True}]
        targets += [{'name': path.stem, 'kind': ['test'], 'test': True} for path in sorted((home / 'tests').glob('*.rs'))]
        packages.append({'id': name, 'name': name, 'manifest_path': str(home / 'Cargo.toml'),
                         'dependencies': [], 'targets': targets})
    return {'workspace_root': str(ROOT), 'workspace_members': [p['id'] for p in packages], 'packages': packages}


def quick_runs(*paths):
    """{package: (flags, filter)} of the edit loop's Rust runs for PATHS."""
    runs, missing = impact.quick_runs(paths, ROOT, metadata())
    assert not missing, missing
    return {package: (flags, rule) for package, flags, rule in runs}


class BootstrapReaders(unittest.TestCase):
    def test_frontier_checks_cover_the_failed_batch(self):
        for path in (SUBR, FILES):
            flags, rule = quick_runs(path)['romacs-vm']
            self.assertIn('test(=file_name_handlers_match_gnu)', rule)
            self.assertIn('test(=subr_cold_frontier_is_pinned)', rule)
            for name in ('bootstrap_descriptors', 'custom_bootstrap', 'ert_require_chain', 'real_ert_load'):
                self.assertIn(name, flags)
                self.assertIn('romacs-vm::' + name, rule)
            self.assertNotIn('all', flags)

    def test_frontier_filters_name_existing_tests(self):
        for target, test in impact.FRONTIERS.items():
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

    def test_bootstrap_lisp_runs_its_named_readers_alone(self):
        for path in (SUBR, FILES):
            with self.subTest(path=path):
                wanted = {'romacs-vm': []}
                for package, test in impact.BOOTSTRAP_READERS[path]:
                    wanted.setdefault(package, []).append(test)
                runs = quick_runs(path)
                self.assertEqual(runs.keys(), wanted.keys())
                for package, (flags, rule) in runs.items():
                    self.assertEqual('--lib' in flags, bool(wanted[package]))
                    self.assertEqual(sorted(re.findall(r'test\(=([^)]*::[^)]+)\)', rule)), sorted(wanted[package]))
                    self.assertNotIn('kind(', rule)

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
        self.assertFalse({'lisp/editing/simple.el', 'test/romacs/lisp/line-move-tests.el'} & impact.BOOTSTRAP_READERS.keys())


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
            'crates/romacs-vm-test-build/tests/host_boundary_fixtures/src/live.rs',
            'crates/romacs-vm-test-build/tests/support/vm_root.rs',
        ):
            with self.subTest(path=path):
                flags, rule = quick_runs(path)['romacs-vm-test-build']
                for flag_pair in zip(expected_flags[0::2], expected_flags[1::2]):
                    self.assertIn(list(flag_pair), [flags[i:i + 2] for i in range(len(flags) - 1)])
                for name in named:
                    self.assertIn(f'binary_id(=romacs-vm-test-build::{name})', rule)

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
        import subprocess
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
        for path, stages in ((SUBR, ['gaps']), ('ledger/defun-gaps/x', ['gaps']), ('AGENTS.md', ['agents']),
                             ('crates/romacs-vm/AGENTS.md', ['agents']), ('etc/romacs-runtime-epoch.d/2026-12-22-x', ['epoch']),
                             ('README.md', []), (VM_SOURCE, []), ('test/romacs/lisp/line-move-tests.el', [])):
            with self.subTest(path=path):
                self.assertEqual(impact.quick_inventories([path]), stages)

    def test_layout_suites_run_for_the_paths_they_judge(self):
        for path, suite in ((SUBR, 'lisp_layout'), ('lisp/bundled.json', 'lisp_layout'), ('ARCHITECTURE.md', 'architecture_map'),
                            ('crates/romacs-new/Cargo.toml', 'architecture_map'), ('tools/new.py', 'tools_layout')):
            with self.subTest(path=path):
                self.assertEqual(impact.python_files([path], quick=True), [f'tools/tests/test_{suite}.py'])
                self.assertEqual(impact.python_files([path]), [], 'a landing keeps its own selection')
        self.assertEqual(impact.python_files(['README.md', VM_SOURCE], quick=True), [])


if __name__ == '__main__':
    unittest.main()
