#!/usr/bin/env python3
"""VM gate inventory, mirror, completion and receipt regressions; no Cargo build."""
import argparse
import contextlib
import importlib.machinery
import importlib.util
import io
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools/lib'))
import gate_evidence  # noqa: E402

loader = importlib.machinery.SourceFileLoader('gate', str(ROOT / 'tools/gate'))
spec = importlib.util.spec_from_loader('gate', loader)
assert spec is not None
gate = importlib.util.module_from_spec(spec)
loader.exec_module(gate)


class PinDiscovery(unittest.TestCase):
    def setUp(self):
        self.home = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.config = self.home / '.config/environment.d/40-romacs-pins.conf'
        self.config.parent.mkdir(parents=True)
        for tool in ('rust/cargo', 'rust/rustc', 'nextest/cargo-nextest', 'bin/wtype', 'bin/labwc',
                     'display/weston', 'display/Xvfb', 'display/xauth', 'display/xdpyinfo',
                     '.nix-profile/bin/sccache'):
            path = self.home / tool
            path.parent.mkdir(parents=True, exist_ok=True)
            path.symlink_to('/bin/true')
        pins = {'ROMACS_TOOLCHAIN_BIN': 'rust', 'ROMACS_NEXTEST_BIN': 'nextest',
                'ROMACS_TEST_LABWC': 'bin/labwc', 'ROMACS_DISPLAY_TOOLS': 'display',
                'ROMACS_GATE_FONTCONFIG': 'fonts.conf'}
        (self.home / 'fonts.conf').touch()
        self.config.write_text(''.join(f'{key}={self.home / name}\n' for key, name in pins.items())
                               + 'ROMACS_GATE_CACHE=/unrelated\nROMACS_TEST_WTYPE=$UNEXPANDED\n'
                               + '/usr/bin/touch was-executed\n')

    def probe(self, **overrides):
        script = """
import os, pathlib, runpy, shutil, sys
before = dict(os.environ)
gate = runpy.run_path(sys.argv[1])
assert dict(os.environ) == before
home = pathlib.Path.home()
assert gate['CACHE'] == home / '.cache/romacs-gate'
assert gate['env']()['ROMACS_TEST_LABWC'] == str(home / 'bin/labwc')
assert gate['WTYPE'] == str(home / 'bin/wtype')
gate['environment_identity'](home)
gate['prepare_shell']()
assert shutil.which('cargo') == str(home / 'rust/cargo')
assert shutil.which('cargo-nextest') == str(home / 'nextest/cargo-nextest')
"""
        return subprocess.run([sys.executable, '-IB', '-c', script, gate.__file__],
                              env=dict(HOME=str(self.home), PATH=str(self.home / 'bin'), **overrides),
                              cwd=self.home, text=True, capture_output=True)

    def test_stripped_shell_finds_known_paths_without_sourcing_shell_code(self):
        result = self.probe()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.home / 'was-executed').exists())

    def test_explicit_missing_pin_still_refuses_admission(self):
        result = self.probe(ROMACS_TOOLCHAIN_BIN=str(self.home / 'absent'))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('MissingTool: cargo', result.stderr)


class WorkspaceInventory(unittest.TestCase):
    def test_all_members_are_partitioned_without_duplicates(self):
        names = ['romacs-vm', 'romacs-layout', 'new-support-crate']
        metadata = {'workspace_members': names, 'packages': [dict(id=n, name=n) for n in names]
                    + [dict(id='external', name='external')]}
        suites = gate.workspace_suites(metadata)
        self.assertEqual(suites, {'vm': ['new-support-crate', 'romacs-vm'],
                                 'display': ['romacs-layout']})
        self.assertEqual(sorted(sum(suites.values(), [])), sorted(names))

    def test_new_suites_are_not_excluded(self):
        names = ['romacs-vm', 'romacs-display-runtime',
                 'romacs-renderer-wgpu', 'new-vm-tests']
        metadata = {'workspace_members': names, 'packages': [dict(id=n, name=n) for n in names]}
        suites = gate.workspace_suites(metadata)
        self.assertEqual(set(sum(suites.values(), [])), set(names))
        self.assertIn('new-vm-tests', suites['vm'])

    def test_the_capture_oracle_runs_only_when_a_selection_names_it(self):
        names = ['romacs-vm', 'romacs-layout', 'romacs-gui-oracle']
        metadata = {'workspace_members': names, 'packages': [dict(id=n, name=n) for n in names]}
        self.assertEqual(gate.workspace_suites(metadata), {'vm': ['romacs-vm'], 'display': ['romacs-layout']})
        for scoped in ('package(romacs-vm)',
                       'package(=romacs-vm) & test(selected)',
                       'binary_id(=romacs-vm-gui::bin/romacs-vm-gui) | package(romacs-layout)',
                       '(binary_id(romacs-vm::all) | binary_id(romacs-vm::gnu) | binary_id(romacs-vm::counting)) & test(/foo|bar/)'):
            self.assertEqual(gate.workspace_suites(metadata, scoped)['display'], ['romacs-layout'], scoped)
        for expr in ('package(romacs-gui-oracle)', gate.EVERY_CRATE,
                     'test(=validates_omega_hello_on_gnu_and_romacs)',
                     'binary(=oracle)', 'package(/gui-oracle$/)',
                     'package(romacs-vm) & test(x) or package(romacs-gui-oracle)',
                     'package(romacs-vm) + package(romacs-gui-oracle)'):
            self.assertEqual(gate.workspace_suites(metadata, expr)['display'],
                             ['romacs-gui-oracle', 'romacs-layout'], expr)
        # Focused `all()' and `(all())' both select every crate, including ON_DEMAND;
        # only mode='full' omits ON_DEMAND for `all()'.
        self.assertEqual(gate.workspace_suites(metadata, 'all()', mode='full')['display'], ['romacs-layout'])
        for expr in ('all()', '(all())'):
            self.assertEqual(gate.workspace_suites(metadata, expr, mode='focused')['display'],
                             ['romacs-gui-oracle', 'romacs-layout'], expr)

    def test_a_full_receipt_does_not_stand_for_the_capture_oracle(self):
        full = {'mode': 'full', 'expr': 'all()'}
        self.assertTrue(gate.covers(full, 'full', 'all()'))
        self.assertTrue(gate.covers(full, 'focused', 'package(romacs-vm) & test(selected)'))
        self.assertTrue(gate.covers(full, 'changed', 'binary_id(=romacs-vm-gui::bin/romacs-vm-gui)'))
        for expr in ('package(romacs-gui-oracle)', gate.EVERY_CRATE,
                     'test(=validates_omega_hello_on_gnu_and_romacs)',
                     'binary(=oracle)', 'package(/gui-oracle$/)',
                     'test(selected)',
                     'package(romacs-vm) & test(x) or package(romacs-gui-oracle)'):
            self.assertFalse(gate.covers(full, 'focused', expr), expr)
        oracle = 'package(romacs-gui-oracle)'
        self.assertFalse(gate.covers(full, 'changed', oracle))
        self.assertTrue(gate.covers({'mode': 'changed', 'expr': oracle}, 'changed', oracle))

    def test_no_crate_run_on_demand_shares_code_with_the_workspace(self):
        # Otherwise a change elsewhere could break it, and a full gate would not say.
        crates = {path.parent.name: gate.tomllib.loads(path.read_text()) for path in (ROOT / 'crates').glob('*/Cargo.toml')}

        def uses(manifest):
            tables = [manifest, *manifest.get('target', {}).values()]
            return {name for table in tables for kind in ('dependencies', 'dev-dependencies', 'build-dependencies')
                    for name in table.get(kind, {})}
        self.assertLess(gate.ON_DEMAND, crates.keys())
        for name, manifest in crates.items():
            self.assertFalse(uses(manifest) & (crates.keys() if name in gate.ON_DEMAND else gate.ON_DEMAND), name)

    def test_missing_vm_is_refused(self):
        with self.assertRaises(ValueError):
            gate.workspace_suites({'workspace_members': [], 'packages': []})

    def test_unknown_member_is_refused(self):
        with self.assertRaises(ValueError):
            gate.workspace_suites({'workspace_members': ['missing'], 'packages': []})


class Scheduling(unittest.TestCase):
    def test_graphics_limit_applies_by_default(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            gate.nextest_options(root, 1)
            config = gate.tomllib.loads((root / 'nextest.toml').read_text())
        self.assertEqual(config['test-groups']['graphics']['max-threads'], 1)
        group, = [rule for rule in config['profile']['default']['overrides'] if rule.get('test-group') == 'graphics']
        for name in gate.DISPLAY_PACKAGES:
            self.assertIn(name, group['filter'])
        self.assertIn(f'& not ({gate.BATCH})', group['filter'])

    def test_the_checkout_and_the_gate_share_threads_and_groups(self):
        with tempfile.TemporaryDirectory() as tmp:
            gate.nextest_options(pathlib.Path(tmp))
            written = gate.tomllib.loads((pathlib.Path(tmp) / 'nextest.toml').read_text())
        checkout = gate.tomllib.loads((ROOT / '.config/nextest.toml').read_text())
        for config in (written, checkout):
            self.assertEqual(config['profile']['default']['test-threads'], 8)
            self.assertEqual(config['test-groups'], {'graphics': {'max-threads': 4}, 'browser': {'max-threads': 2}})
            self.assertIn({'filter': 'binary_id(/^romacs-browser::helper$/)', 'test-group': 'browser'},
                          config['profile']['default']['overrides'])
        self.assertEqual(written['profile']['default']['overrides'], checkout['profile']['default']['overrides'])

    def test_default_jobs_fit_the_memory_of_host_and_job(self):
        for cpus, host, cap, jobs in ((32, 8, 20, 8), (32, 16, 20, 16), (32, 46, 20, 20), (32, 128, 20, 20),
                                      (32, 128, 64, 24), (32, 46, 4, 4), (32, 46, 1, 2), (32, None, 20, 20),
                                      (32, None, None, 24), (16, 16, 20, 12), (8, 8, 20, 6), (2, 8, 20, 2)):
            with self.subTest(cpus=cpus, host=host, cap=cap), \
                 mock.patch.object(gate, 'host_ram_gib', return_value=host), \
                 mock.patch.object(gate.os, 'cpu_count', return_value=cpus):
                self.assertEqual(gate.default_jobs(cap), jobs)

    def test_host_memory_falls_back_to_meminfo_then_to_unknown(self):
        self.assertGreater(gate.host_ram_gib(), 0)
        with mock.patch.object(gate.os, 'sysconf', side_effect=ValueError):
            with mock.patch.object(gate.pathlib.Path, 'read_text', return_value='MemTotal:       16777216 kB\n'):
                self.assertEqual(gate.host_ram_gib(), 16)
            with mock.patch.object(gate.pathlib.Path, 'read_text', side_effect=FileNotFoundError):
                self.assertIsNone(gate.host_ram_gib())

    def test_every_scaling_shard_has_its_time_threads_and_priority(self):
        # The names scaling.rs defines, against every rule that names them: a
        # rule that misses one leaves it 300 s, one thread or the graphics limit.
        tests = (ROOT / 'crates/romacs-vm-gui/tests/scaling.rs').read_text()
        names = ['scaling::' + name for name in re.findall(r'\bbatch_probes_scale_within_their_budgets_\d+\b', tests)]
        self.assertEqual(len(set(names)), 4)
        listed = (ROOT / gate.NONINCREMENTAL_TESTS).read_text()
        with tempfile.TemporaryDirectory() as tmp:
            gate.nextest_options(pathlib.Path(tmp), 1)
            texts = {'gate': (pathlib.Path(tmp) / 'nextest.toml').read_text(),
                     'checkout': (ROOT / '.config/nextest.toml').read_text()}
        batch = [test for binary, test in re.findall(r'binary_id\(/([^/]+)/\) & test\(/([^/]+)/\)', gate.BATCH)
                 if re.search(binary, 'romacs-vm-gui::all')]
        for name in names:
            self.assertIn(f'romacs-vm-gui::all {name}  #', listed)
            self.assertTrue(any(re.search(rule, name) for rule in batch), name)
            for where, text in texts.items():
                with self.subTest(name=name, where=where):
                    found = {}
                    for rule in gate.tomllib.loads(text)['profile']['default']['overrides']:
                        alone = re.fullmatch(r'test\(/((?:[^/]|\\/)+)/\)', rule['filter'])
                        if alone and re.search(alone[1], name):
                            found = {**rule, **found}
                    self.assertEqual((found['slow-timeout']['period'], found['threads-required']), ('3600s', 2))
                    self.assertEqual(found.get('priority'), 50)

    def test_the_longest_tests_start_first(self):
        # A rule that misses one starts it last, holding slots empty until enough are free.
        sources = ROOT / 'crates/romacs-vm-gui/tests'
        rules = gate.tomllib.loads(gate.test_groups(1))['profile']['default']['overrides']
        first, = [rule['filter'] for rule in rules if rule.get('priority') == 50]
        pattern = re.fullmatch(r'test\(/(.+)/\)', first)[1]
        for module, name in (('lisp_tree_compiles', 'every_file_of_the_lisp_tree_compiles_but_the_known_failures'),
                             ('compiled_lisp_install', 'an_installers_tree_compile_keys_by_the_world_its_first_compile_built'),
                             ('module_ert', 'the_module_ert_runner_passes_its_suite')):
            self.assertIn(f'fn {name}()', (sources / f'{module}.rs').read_text())
            self.assertRegex(f'{module}::{name}', pattern)

    def test_headless_sessions_and_timers_bypass_graphics(self):
        rules = re.findall(r'binary_id\((?:/([^/]+)/|=([^)]+))\) & test\(/([^/]+)/\)', gate.BATCH)

        def batch(binary, name):
            return any((re.search(pattern, binary) if pattern else exact == binary) and re.search(test, name)
                       for pattern, exact, test in rules)
        for module in ('compile_lisp_exit', 'compile_parent', 'compiled_lisp_no_world', 'installed_source_directory',
                       'late_special_eval', 'locale_startup', 'loadup_errors_shown'):
            self.assertTrue(batch('romacs-vm-gui::all', module + '::probe'), module)
        # The timers are modules of the program, not of its library.
        self.assertTrue(batch('romacs-vm-gui::bin/romacs-vm-gui', 'timers::tests::probe'))
        self.assertFalse(batch('romacs-vm-gui::bin/romacs-vm-gui', 'frame_tests::probe'))


class Completion(unittest.TestCase):
    def event(self, name='crate::binary$test', result='ok'):
        return dict(type='test', name=name, event=result)

    def test_selected_test_cannot_disappear(self):
        self.assertTrue(gate.test_completion_errors([], set(), {'crate::binary$test'}, 1))

    def test_unlisted_result_is_refused(self):
        self.assertTrue(gate.test_completion_errors([self.event()], set(), set(), 1))

    def test_duplicate_result_is_refused(self):
        self.assertTrue(gate.test_completion_errors([self.event(), self.event()], set(),
                                                   {'crate::binary$test'}, 1))

    def test_one_result_per_selected_test(self):
        self.assertEqual(gate.test_completion_errors([self.event()], set(),
                                                    {'crate::binary$test'}, 1), [])

    def test_started_without_terminal_is_refused(self):
        self.assertTrue(gate.test_completion_errors([self.event(result='started')], set(),
                                                   {'crate::binary$test'}, 1))

    def test_ignored_inventory_needs_no_body_result(self):
        self.assertEqual(gate.test_completion_errors([], {'crate::binary$test'}, set(), 1), [])

    def test_stress_iterations_are_distinct(self):
        events = [self.event(f'crate::binary@stress-{i}$test') for i in range(2)]
        self.assertEqual(gate.test_completion_errors(events, set(), {'crate::binary$test'}, 2), [])
        self.assertTrue(gate.test_completion_errors(events[:1], set(), {'crate::binary$test'}, 2))


def happened(event, *names):
    return [dict(type='test', event=event, name=name) for name in names]


def binary_event(event, name, **stress):
    package, _, binary = name.partition('$')[0].partition('::')
    return dict(type='suite', event=event, nextest=dict(crate=package, test_binary=binary, kind='lib', **stress))


class OnePool(unittest.TestCase):
    """One Nextest run of both suites, from its events to the receipt; Cargo and Nextest are stubbed."""
    VM, OTHER, DRAW = 'romacs-vm::romacs_vm$reads', 'romacs-json::romacs_json$parses', 'romacs-face::romacs_face$draws'
    ALL = (VM, OTHER, DRAW)
    SUITES = {'vm': ['romacs-json', 'romacs-vm'], 'display': ['romacs-face']}

    def setUp(self):
        self.root = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(mock.patch.dict(os.environ, {}))  # inner sets the captured Git root.
        load = gate.frozen_module
        self.enterContext(mock.patch.multiple(
            gate, CACHE=self.root / 'cache', SHORT=self.root / 'ng', sh=self.metadata, sync=mock.DEFAULT,
            out=mock.Mock(return_value=b''), cargo_flags=lambda src: [], digest=lambda path: 'identity',
            environment_identity=lambda *a: ('fp', {'build': {'CARGO_INCREMENTAL': gate_evidence.NONINCREMENTAL}}, {}),
            frozen_module=lambda src, name: load(ROOT, name)))
        gate.mirror('pool').mkdir(parents=True)

    def metadata(self, *cmd, **kw):
        if cmd[:2] == ('cargo', 'metadata'):
            names = sum(self.SUITES.values(), [])
            json.dump({'workspace_members': names, 'packages': [dict(id=n, name=n) for n in names]}, kw['stdout'])

    def run_gate(self, events, mode='full', listed=ALL, repeat=1, rc=0, ignored=()):
        """(the receipt, Nextest's run command, the gate's output) of a run whose
        Nextest lists the tests LISTED, those of IGNORED as ignored, and says
        EVENTS, a string being a line as it is."""
        commands = []

        def call(cmd, **kw):
            suites = {name.partition('$')[0]: dict(
                {'package-name': name.partition('::')[0], 'binary-name': name.partition('$')[0].partition('::')[2]}, kind='lib',
                testcases={name.partition('$')[2]: {'ignored': name in ignored, 'filter-match': {'status': 'matches'}}})
                for name in listed}
            binaries = {name: {'binary-id': name} for names in self.SUITES.values() for name in names}
            json.dump({'rust-suites': suites} if '--binaries-metadata' in cmd else {'rust-binaries': binaries}, kw['stdout'])
            return 0

        def popen(cmd, **kw):
            commands.append(cmd)
            kw['stdout'].write(''.join((event if isinstance(event, str) else json.dumps(event)) + '\n' for event in events))
            kw['stderr'].write('Summary [fixture] complete\n')
            return mock.Mock(wait=mock.Mock(return_value=rc))

        self.run_dir = pathlib.Path(tempfile.mkdtemp(dir=self.root))
        args = argparse.Namespace(worktree=str(self.root), run_dir=str(self.run_dir), tree='tree', group='pool', mode=mode,
                                  expr='all()' if mode == 'full' else 'test(x)', threads=3, display_threads=1,
                                  repeat=repeat, require=[])
        with mock.patch.object(gate.subprocess, 'call', call), mock.patch.object(gate.subprocess, 'Popen', popen), \
             contextlib.redirect_stdout(io.StringIO()) as output:
            code = gate.inner(args)
        receipt = json.loads((self.run_dir / 'receipt.json').read_text())
        self.assertEqual(code, 0 if receipt['verdict'] == 'GREEN' else 1)
        command, = commands
        return receipt, command, output.getvalue()

    def recorded(self):
        """The names in each .jsonl record of the run directory."""
        return {path.name: [json.loads(line)['name'] for line in path.read_text().splitlines()]
                for path in self.run_dir.glob('*.jsonl')}

    def test_each_suite_records_its_own_tests_of_the_one_run(self):
        events = happened('started', *self.ALL) + happened('ok', self.DRAW, self.VM, self.OTHER)
        receipt, _, output = self.run_gate(events)
        self.assertEqual(receipt['verdict'], 'GREEN', output)
        self.assertEqual(receipt['selected'], {'vm': 2, 'display': 1})
        self.assertEqual({suite: (n['started'], n['ok']) for suite, n in receipt['outcomes'].items()},
                         {'vm': (2, 2), 'display': (1, 1)})
        # tools/slow-tests reads every .jsonl here: another would count its tests twice.
        self.assertEqual(self.recorded(), {'vm.jsonl': [self.VM, self.OTHER] * 2, 'display.jsonl': [self.DRAW] * 2})
        self.assertEqual(gate_evidence.full_run(receipt, self.SUITES), set(self.ALL))

    def test_every_mode_runs_in_all_the_slots_with_graphics_bounded(self):
        for mode in ('full', 'focused', 'changed'):
            with self.subTest(mode=mode):
                _, command, _ = self.run_gate(happened('ok', *self.ALL), mode)
                self.assertEqual(command[command.index('--test-threads') + 1], '4')
                config = gate.tomllib.loads(pathlib.Path(command[command.index('--config-file') + 1]).read_text())
                self.assertEqual(config['test-groups'], {'graphics': {'max-threads': 1}, 'browser': {'max-threads': 2}})

    def test_a_lost_result_of_either_suite_is_incomplete(self):
        for lost in self.ALL:
            with self.subTest(lost=lost):
                events = happened('started', *self.ALL) + happened('ok', *(name for name in self.ALL if name != lost))
                receipt, _, output = self.run_gate(events)
                self.assertEqual((receipt['verdict'], receipt['complete']), ('RED', False))
                self.assertIn(f'incomplete: {lost}: expected 1 results, received 0', output)

    def test_an_event_of_a_package_in_no_suite_fails_the_run(self):
        # Nextest lists the stray too, so only its suite is unknown.
        stray = 'stray::stray$runs'
        for event in (*happened('ok', stray), binary_event('ok', stray)):
            with self.subTest(event=event):
                receipt, _, _ = self.run_gate(happened('ok', *self.ALL) + [event],
                                              listed=(*self.ALL, *([stray] if event['type'] == 'test' else [])))
                self.assertEqual((receipt['verdict'], receipt['complete']), ('RED', False))
                self.assertEqual(receipt['reason'], 'test event of a package in no suite: stray')

    def test_a_failure_in_either_suite_is_counted_there(self):
        for failed, suite in ((self.VM, 'vm'), (self.DRAW, 'display')):
            with self.subTest(suite=suite):
                events = happened('failed', failed) + happened('ok', *(name for name in self.ALL if name != failed))
                receipt, _, output = self.run_gate(events, rc=100)
                self.assertEqual((receipt['verdict'], receipt['complete']), ('RED', True))
                self.assertEqual({s: n['failed'] for s, n in receipt['outcomes'].items()},
                                 {s: int(s == suite) for s in self.SUITES})
                self.assertIn(f'gate: FAIL {failed}\n', output)

    def test_only_a_full_run_needs_tests_of_both_suites(self):
        for ran, selected in (((self.VM, self.OTHER), {'vm': 2, 'display': 0}), ((self.DRAW,), {'vm': 0, 'display': 1})):
            for mode, verdict in (('full', 'RED'), ('focused', 'GREEN')):
                with self.subTest(ran=ran, mode=mode):
                    receipt, _, _ = self.run_gate(happened('ok', *ran), mode, listed=ran)
                    self.assertEqual((receipt['verdict'], receipt['complete']), (verdict, True))
                    self.assertEqual(receipt['selected'], selected)
                    self.assertEqual(receipt['reason'],
                                     'a workspace suite selected no tests' if mode == 'full' else None)
                    self.assertEqual({name: len(names) for name, names in self.recorded().items()},
                                     {f'{suite}.jsonl': count for suite, count in selected.items()})

    def assert_incomplete(self, receipt, reason='test execution incomplete (see tests.log)'):
        self.assertEqual((receipt['verdict'], receipt['complete'], receipt['reason']), ('RED', False, reason))
        self.assertTrue((self.run_dir / 'tests.events').is_file(), 'the evidence of the failure is gone')

    def test_every_line_of_the_run_is_an_event_the_gate_knows(self):
        passed = happened('ok', *self.ALL)
        for line in ('"type":"test","event":"ok"}', '[]', 'null', '{"type":"test"', '{"type":"bench","name":"romacs-vm::a$b"}',
                     json.dumps(dict(type='test', event='leaked', name=self.VM))):
            with self.subTest(line=line):
                receipt, _, _ = self.run_gate([*passed, line])
                self.assert_incomplete(receipt, f'invalid test event: {line}')
        receipt, _, _ = self.run_gate([*passed, ' ' + json.dumps(happened('ok', 'stray::stray$runs')[0])])
        self.assert_incomplete(receipt, 'test event of a package in no suite: stray')

    def test_an_event_after_blanks_is_counted(self):
        receipt, _, _ = self.run_gate(['', *(f'  {json.dumps(event)}' for event in happened('ok', *self.ALL))])
        self.assertEqual((receipt['verdict'], receipt['selected']), ('GREEN', {'vm': 2, 'display': 1}))
        self.assertFalse((self.run_dir / 'tests.events').exists())

    def test_an_incomplete_run_keeps_its_events(self):
        receipt, _, _ = self.run_gate(happened('ok', self.VM, self.OTHER))
        self.assert_incomplete(receipt)

    def test_a_result_of_an_ignored_test_is_no_selected_test(self):
        ran = happened('ok', self.VM, self.OTHER)
        for event in ('ok', 'failed', 'timeout'):
            with self.subTest(event=event):
                receipt, _, output = self.run_gate(
                    ran + happened('started', self.DRAW) + happened(event, self.DRAW), ignored=(self.DRAW,), rc=0 if event == 'ok' else 100)
                self.assert_incomplete(receipt)
                self.assertIn(f'{self.DRAW}: result absent from selected inventory', output)
                with self.assertRaises(ValueError):
                    gate_evidence.full_run(receipt, self.SUITES)
        receipt, _, _ = self.run_gate(ran + happened('started', self.DRAW) + happened('ignored', self.DRAW), 'focused', ignored=(self.DRAW,))
        self.assertEqual((receipt['verdict'], receipt['outcomes']['display']['ignored']), ('GREEN', 1))

    def stress(self, indices=(0, 1), unfinished=()):
        """The receipt of two iterations numbered INDICES, without the suite records of UNFINISHED's binaries."""
        results = [event for name in self.ALL for i in indices for event in happened('ok', name.replace('$', f'@stress-{i}$'))]
        finished = [binary_event('ok', name, stress_index=i, stress_total=2)
                    for name in self.ALL if name not in unfinished for i in (0, 1)]
        return self.run_gate(results + finished, 'focused', repeat=2)[0]

    def test_every_selected_binary_finishes_every_stress_iteration(self):
        self.assertEqual(self.stress()['verdict'], 'GREEN')
        for name in self.ALL:  # romacs-json's binary has another of its suite beside it
            with self.subTest(unfinished=name):
                self.assert_incomplete(self.stress(unfinished=(name,)))

    def test_stress_results_are_of_the_iterations_asked_for(self):
        for indices in ((2, 3), (0, 2), (1, 2), (0, 0)):
            with self.subTest(indices=indices):
                self.assert_incomplete(self.stress(indices))


class Projection(unittest.TestCase):
    def test_real_rsync_removes_previous_runtime_artifacts(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            source, dest = root / 'source', root / 'dest'
            source.mkdir()
            (source / 'Cargo.toml').write_text('workspace')
            (dest / 'lisp').mkdir(parents=True)
            (dest / 'lisp/old.elc').write_bytes(b'obsolete')
            gate.sync(source, dest)
            self.assertEqual(gate.mirror_files(source), gate.mirror_files(dest))
            self.assertFalse((dest / 'lisp').exists())
            self.assertEqual((dest / 'Cargo.toml').read_text(), 'workspace')


class Receipts(unittest.TestCase):
    def setUp(self):
        self.enterContext(mock.patch.dict(os.environ, {}))  # inner sets the captured Git root.

    def test_full_writes_green_receipt_with_exact_passed_test(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            cache = root / 'cache'
            cache.mkdir()
            args = argparse.Namespace(worktree=str(root), run_dir=str(root / 'run'),
                                      tree='frozen-tree', group='nocore', mode='full',
                                      expr='all()', threads=1, display_threads=1,
                                      repeat=1, require=['romacs-vm::romacs_vm$probe'])

            def completed(src, run_dir, expr, threads, run, t0, suites, repeat, mode='full'):
                suites['vm'] = ['romacs-vm']
                suites['display'] = ['romacs-face']
                (run_dir / 'vm.jsonl').write_text(json.dumps(dict(
                    type='test', event='ok', name='romacs-vm::romacs_vm$probe')) + '\n')
                (run_dir / 'display.jsonl').write_text(json.dumps(dict(
                    type='test', event='ok', name='romacs-face::romacs_face$probe')) + '\n')
                return []

            with mock.patch.object(gate, 'CACHE', cache), \
                 mock.patch.object(gate, 'out', return_value=b''), \
                 mock.patch.object(gate, 'sh'), mock.patch.object(gate, 'sync'), \
                 mock.patch.object(gate, 'environment_identity', return_value=('fp', {}, {})), \
                 mock.patch.object(gate, 'build_and_run', side_effect=completed), \
                 mock.patch.object(gate, 'digest', return_value='identity'), \
                 contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(gate.inner(args), 0)
            receipt = json.loads((root / 'run/receipt.json').read_text())
            self.assertEqual(receipt['tree'], 'frozen-tree')
            self.assertEqual(receipt['verdict'], 'GREEN')
            self.assertTrue(receipt['complete'])
            self.assertEqual(receipt['passed'], ['romacs-face::romacs_face$probe', *args.require])
            self.assertEqual(receipt['selected'], {'vm': 1, 'display': 1})
            self.assertEqual(receipt['outcomes']['display']['ok'], 1)

    def test_incomplete_build_preserves_failure_reason_in_receipt(self):
        for failure in ('combined build failed (exit 42)', None):
            with self.subTest(failure=failure), tempfile.TemporaryDirectory() as directory:
                root = pathlib.Path(directory)
                cache = root / 'cache'
                cache.mkdir()
                args = argparse.Namespace(worktree=str(root), run_dir=str(root / 'run'),
                                          tree='frozen-tree', group='nocore', mode='full',
                                          expr='all()', threads=1, display_threads=1,
                                          repeat=1, require=[])
                def incomplete(src, run_dir, *args):
                    if failure:
                        (run_dir / 'failure-reason.txt').write_text(failure)
                    return None
                with mock.patch.object(gate, 'CACHE', cache), \
                     mock.patch.object(gate, 'out', return_value=b''), \
                     mock.patch.object(gate, 'sh'), mock.patch.object(gate, 'sync'), \
                     mock.patch.object(gate, 'environment_identity', return_value=('fp', {}, {})), \
                     mock.patch.object(gate, 'build_and_run', side_effect=incomplete), \
                     mock.patch.object(gate, 'digest', return_value='identity'), \
                     contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(gate.inner(args), 1)
                receipt = json.loads((root / 'run/receipt.json').read_text())
                self.assertFalse(receipt['complete'])
                self.assertEqual(receipt['reason'], failure or 'build/test execution incomplete')

    def test_failed_input_still_writes_red_receipt_with_tree(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            cache = root / 'cache'
            cache.mkdir()
            args = argparse.Namespace(worktree=str(root), run_dir=str(root / 'run'),
                                      tree='frozen-tree', group='nocore', mode='full',
                                      expr='all()', threads=1, display_threads=1,
                                      repeat=1, require=[])
            with mock.patch.object(gate, 'CACHE', cache), \
                 mock.patch.object(gate, 'out', side_effect=ValueError('bad input')), \
                 mock.patch.object(gate, 'digest', return_value='identity'), \
                 contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(gate.inner(args), 1)
            receipt = json.loads((root / 'run/receipt.json').read_text())
            self.assertEqual(receipt['tree'], 'frozen-tree')
            self.assertEqual(receipt['verdict'], 'RED')
            self.assertEqual(receipt['schema'], 2)
            self.assertFalse(receipt['complete'])
            self.assertNotIn('runtime_key', receipt)
            self.assertNotIn('lisp', receipt)

    def test_retired_modes_and_overlay_option_are_rejected(self):
        for args in [['runtime', 'build'], ['runtime-build'], ['packages'], ['oracle-live'],
                     ['baseline'], ['--lisp-source', 'focused', 'all()']]:
            with self.subTest(args=args):
                result = subprocess.run(['python3', str(pathlib.Path(__file__).resolve().parents[1] / 'gate'), *args],
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 2)


if __name__ == '__main__':
    unittest.main()
