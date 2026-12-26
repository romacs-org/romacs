"""Workspace gate selection and nonincremental tests."""
from argparse import Namespace
import json
import os
from pathlib import Path
import re
import runpy
import subprocess
import tempfile
import tomllib
import unittest
from unittest import mock

GATE = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'gate'), run_name='gate')


class GraphicsGroup(unittest.TestCase):
    def test_only_audited_gui_modules_bypass_graphics(self):
        config = tomllib.loads(GATE['test_groups'](1))
        group, = [rule for rule in config['profile']['default']['overrides']
                  if rule.get('test-group') == 'graphics']
        self.assertIn(f"& not ({GATE['BATCH']})", group['filter'])
        rules = re.findall(r'binary_id\(/([^/]+)/\) & test\(/([^/]+)/\)', GATE['BATCH'])

        def batch(binary, module):
            return any(re.search(target, binary) and re.search(pattern, module + '::probe')
                       for target, pattern in rules)

        for module in ('measure', 'startup', 'command', 'fonts', 'native', 'terminal'):
            self.assertTrue(batch('romacs-vm-gui', module), module)
            self.assertFalse(batch('romacs-vm-gui::all', module), module)
        for module in ('lisp_tree_compiles', 'compiled_lisp_install', 'compiled_lisp_store',
                       'world_build', 'batch_command_line', 'module_ert', 'oob_defaults', 'isolates_gnu', 'gnu_completion'):
            self.assertTrue(batch('romacs-vm-gui::all', module), module)
            self.assertFalse(batch('romacs-vm-gui', module), module)
        for binary in ('romacs-vm-gui', 'romacs-vm-gui::all'):
            for module in ('browser_service', 'responsive_input', 'native_frames', 'menus',
                           'display_smoke', 'world_build_display', 'scaling'):
                self.assertFalse(batch(binary, module), module)


class FeatureTests(unittest.TestCase):
    def test_unenabled_test_target_is_not_requested_explicitly_by_default(self):
        metadata = {'packages': [dict(id='pkg', name='pkg', targets=[
            dict(name='ordinary', kind=['test']),
            {'name': 'feature_test', 'kind': ['test'], 'required-features': ['opt-in']},
        ])]}
        self.assertEqual(GATE['test_targets'](metadata, {'pkg'}, {('pkg', 'folded')}),
                         ['--lib', '--bins', '--test', 'ordinary'])
        metadata['resolve'] = {'nodes': [dict(id='pkg', features=['opt-in'])]}
        self.assertEqual(GATE['test_targets'](metadata, {'pkg'}, {('pkg', 'folded')}),
                         ['--lib', '--bins', '--test', 'feature_test', '--test', 'ordinary'])


class NonincrementalGate(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.src = self.root / 'source'
        self.target = self.root / 'target'
        self.run_dir = self.root / 'run'
        self.enterContext(mock.patch.dict(os.environ, {'CARGO_TARGET_DIR': str(self.target),
                                                       'CARGO_HOME': str(self.root / 'cargo')}))
        self.enterContext(mock.patch.dict(GATE['inner'].__globals__, {
            'CACHE': self.root / 'cache', 'SHORT': self.root / 'scratch', 'SCCACHE': '/usr/bin/env',
            'environment_identity': lambda *_: ('fixture', {}, {}),
            'test_groups': lambda _: '',  # Nextest refuses groups whose packages the fixture lacks.
            'frozen_module': lambda _, name: GATE['frozen_module'](Path(__file__).resolve().parents[2], name),
        }))
        self.write('Cargo.toml', '[workspace]\nmembers=["vm", "helper"]\nresolver="2"\n'
                   '[profile.gate]\ninherits="test"\n')
        self.write('vm/Cargo.toml', '[package]\nname="romacs-vm"\nversion="0.1.0"\nedition="2024"\n'
                   '[features]\nl1=[]\n[dependencies]\nhelper={path="../helper"}\n'
                   '[[test]]\nname="substrate"\nrequired-features=["l1"]\n')
        self.write('helper/Cargo.toml', '[package]\nname="helper"\nversion="0.1.0"\nedition="2024"\n')
        self.write('vm/src/main.rs', 'fn main() {}\n')
        self.write('vm/tests/substrate.rs', '#[test] fn feature_only() { panic!("feature test ran"); }\n')
        tools = Path(__file__).resolve().parents[1]
        for name in ('impact.py', 'git_changes.py'):
            self.write(f'tools/lib/{name}', (tools / 'lib' / name).read_text())
        self.write('tools/lib/test_modules.py', 'if __name__ == "__main__": print("romacs-vm folded")\n')
        self.write('tools/lib/nonincremental_tests.txt',
                   'romacs-vm::default cost # instruction budget\n')
        self.write('vm/tests/default.rs',
                   '#[test] fn default_test() {}\n'
                   '#[test] fn cost() {\n'
                   '    assert_eq!(option_env!("CARGO_INCREMENTAL"), Some("0"));\n'
                   '    assert!(std::env::current_exe().unwrap().to_str().unwrap()\n'
                   '            .contains("/target/gate/"));\n'
                   '}\n')
        self.write('helper/src/lib.rs',
                   '#[test] fn cost() { assert_eq!(option_env!("CARGO_INCREMENTAL"), Some("0")); }\n')
        self.git('init', '-q')
        self.lock()

    def lock(self):
        subprocess.run(['cargo', 'generate-lockfile', '--offline'], cwd=self.src,
                       env=GATE['env'](self.src), check=True, capture_output=True)

    def write(self, name, text):
        path = self.src / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def git(self, *args):
        return subprocess.check_output(['git', '-c', 'user.email=test@example.invalid',
                                        '-c', 'user.name=Fixture', '-c', 'commit.gpgsign=false', *args],
                                       cwd=self.src, text=True).strip()

    def run_gate(self, expr, mode='focused', repeat=1):
        self.git('add', '.')
        self.git('commit', '-qm', 'fixture', '--allow-empty')
        args = Namespace(worktree=str(self.src), run_dir=str(self.run_dir), group='fixture',
                         tree=self.git('rev-parse', 'HEAD^{tree}'), mode=mode,
                         expr=expr, threads=1, display_threads=1, repeat=repeat, require=[])
        rc = GATE['inner'](args)
        return rc, json.loads((self.run_dir / 'receipt.json').read_text())


    def test_exact_case_runs_nonincrementally_in_default_target_once(self):
        rc, receipt = self.run_gate('test(=default_test) | test(=cost)')
        self.assertEqual(rc, 0, receipt)
        self.assertEqual(receipt['selected'], {'vm': 3})
        self.assertEqual(receipt['passed'], ['helper::helper$cost', 'romacs-vm::default$cost',
                                             'romacs-vm::default$default_test'])
        self.assertFalse(self.target.with_name('target-nonincremental').exists())

    def assert_no_nonincremental_build(self, expr, mode='focused'):
        rc, receipt = self.run_gate(expr, mode)
        self.assertEqual(rc, 0, receipt)
        self.assertNotIn('nonincremental', receipt['suites'])
        self.assertFalse(self.target.with_name('target-nonincremental').exists())

    def test_focused_filter_can_miss_every_listed_test(self):
        self.assert_no_nonincremental_build('test(=default_test)')

    def test_nightly_exact_exclusion_skips_the_nonincremental_build(self):
        self.assert_no_nonincremental_build(
            'all() & not (binary_id(=romacs-vm::default) & test(=cost))', 'full')

    def assert_unresolved_entries(self, expr, *entries):
        rc, receipt = self.run_gate(expr, 'full')
        self.assertEqual(rc, 1, receipt)
        self.assertFalse(receipt['complete'], receipt)
        self.assertIn('tools/lib/nonincremental_tests.txt', receipt['reason'])
        for entry in entries:
            self.assertIn(entry, receipt['reason'])
        self.assertFalse((self.run_dir / 'vm.jsonl').exists())

    def test_stale_entries_are_rejected_even_when_excluded(self):
        entries = ('romacs-vm::default old_cost', 'romacs-vm::default moved_cost')
        self.write('tools/lib/nonincremental_tests.txt',
                   ''.join(f'{entry} # instruction budget\n' for entry in entries))
        self.assert_unresolved_entries(
            'all() & not (binary_id(=romacs-vm::default) | binary_id(=romacs-vm::substrate))', *entries)

    def test_a_feature_only_entry_is_rejected_before_any_test_runs(self):
        entry = 'romacs-vm::substrate feature_only'
        self.write('tools/lib/nonincremental_tests.txt', f'{entry} # instruction budget\n')
        self.assert_unresolved_entries('binary_id(=romacs-vm::substrate) & test(=feature_only)', entry)
        receipt = json.loads((self.run_dir / 'receipt.json').read_text())
        self.assertIn('feature-only', receipt['reason'].lower())

    def test_filtered_full_can_select_only_cost_tests(self):
        rc, receipt = self.run_gate('binary_id(=romacs-vm::default) & test(=cost)', 'full')
        self.assertEqual(rc, 0, receipt)
        self.assertEqual(receipt['selected'], {'vm': 1})
        self.assertEqual(receipt['tier'], 1)
        self.assertFalse(self.target.with_name('target-nonincremental').exists())

    def test_filtered_full_rejects_a_filter_that_selects_nothing(self):
        rc, receipt = self.run_gate('test(=absent)', 'full')
        self.assertEqual(rc, 1, receipt)
        self.assertTrue(receipt['complete'], receipt)
        self.assertEqual(receipt['reason'], 'no tests matched the filter')

    def test_one_run_of_both_suites_keeps_their_records_apart(self):
        # Nextest's own events: a change of their names or order would misplace them.
        self.write('Cargo.toml', (self.src / 'Cargo.toml').read_text().replace('"helper"]', '"helper", "face"]'))
        self.write('face/Cargo.toml', '[package]\nname="romacs-face"\nversion="0.1.0"\nedition="2024"\n')
        self.write('face/src/lib.rs', '#[test] fn draws() {}\n')
        self.lock()
        for expr, mode, selected in (('all()', 'full', {'vm': 3, 'display': 1}),
                                     ('test(=draws)', 'focused', {'vm': 0, 'display': 1}),
                                     ('test(=default_test)', 'focused', {'vm': 1, 'display': 0})):
            with self.subTest(expr=expr):
                rc, receipt = self.run_gate(expr, mode)
                self.assertEqual(rc, 0, receipt)
                self.assertEqual(receipt['selected'], selected)
                for suite, count in selected.items():
                    events = [json.loads(line) for line in (self.run_dir / f'{suite}.jsonl').read_text().splitlines()]
                    self.assertEqual(sum(e['type'] == 'test' and e['event'] == 'ok' for e in events), count)

    def test_a_stress_run_of_every_kind_of_binary_is_complete(self):
        # Nextest's own iteration numbers and binary kinds, with an ignored test among them.
        self.write('vm/src/main.rs', 'fn main() {}\n#[test] fn starts() {}\n')
        self.write('vm/tests/default.rs', '#[test] fn cost() {}\n#[test] #[ignore] fn left() { panic!(); }\n')
        rc, receipt = self.run_gate('all()', repeat=2)
        self.assertEqual(rc, 0, receipt)
        self.assertEqual(receipt['selected'], {'vm': 6})
        self.assertEqual(receipt['passed'], ['helper::helper$cost', 'romacs-vm::default$cost', 'romacs-vm::romacs-vm$starts'])

    def test_unfiltered_full_counts_cost_tests_in_their_original_suite(self):
        self.write('helper/src/lib.rs', '')
        source = (self.src / 'vm/tests/default.rs').read_text()
        self.write('vm/tests/default.rs', source.replace('#[test] fn default_test() {}\n', ''))
        rc, receipt = self.run_gate('all()', 'full')
        self.assertEqual(rc, 0, receipt)
        self.assertEqual(receipt['selected'], {'vm': 1})
        self.assertEqual(receipt['tier'], 2)

    def test_an_ignored_folded_test_resolves_without_being_selected(self):
        self.write('vm/tests/folded.rs', '#[test] #[ignore] fn ignored_cost() { panic!(); }\n')
        self.write('vm/tests/all.rs', '#[path = "folded.rs"] mod folded;\n')
        self.write('tools/lib/nonincremental_tests.txt',
                   'romacs-vm::all folded::ignored_cost # instruction budget\n')
        self.assert_no_nonincremental_build('test(=default_test)')

    def test_failing_nonincremental_case_turns_the_gate_red(self):
        self.write('vm/tests/default.rs', '#[test] fn cost() { panic!("measured regression"); }\n')
        rc, receipt = self.run_gate('binary_id(=romacs-vm::default)')
        self.assertEqual(rc, 1)
        self.assertTrue(receipt['complete'], receipt)
        self.assertEqual(receipt['outcomes']['vm']['failed'], 1)
        self.assertEqual((self.run_dir / 'failures.txt').read_text(), 'romacs-vm::default$cost\n')


if __name__ == '__main__':
    unittest.main()
