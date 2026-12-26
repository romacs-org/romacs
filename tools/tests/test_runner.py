"""tools/test on a small checkout of its own, whose Cargo, Nextest and Romacs are stubs that do what plant.json says."""
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import signal
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools/lib'))
import python_tests  # noqa: E402

PACKAGES = {'romacs-vm': [], 'romacs-vm-gui': ['romacs-vm'], 'romacs-vm-test-build': [], 'romacs-json': []}
GREEN = [['romacs-vm', 'works', None]]
# Every command of a run comes here by the name of the program it asked for.
STUB = '''#!%s
import json, os, pathlib, signal, sys, time
bin = pathlib.Path(sys.argv[0]).resolve().parent
root, name, args = bin.parent, pathlib.Path(sys.argv[0]).name, sys.argv[1:]
plant = json.loads((root / 'plant.json').read_text())
if name == 'romacs-vm-gui':
    if '--world-build' in args:
        store = pathlib.Path(os.environ['ROMACS_WORLD_STORE'])
        store.mkdir(parents=True, exist_ok=True)
        (store / 'w.rwi').touch()
        sys.exit()
    if plant.get('ert') == 'crash':
        os.abort()
    good = plant.get('ert') != 'fail'
    for row in (dict(event='selected', names=['t']), dict(event='started', test='t'),
                dict(event='result', test='t', outcome='passed' if good else 'failed', as_expected=good, vacuous_void_function=[])):
        print('ERT-SCOREBOARD', json.dumps(row))
    print(f'Ran 1 tests, {int(good)} results as expected, {int(not good)} unexpected (now, 0.1 sec)')
    print('ERT-SCOREBOARD', json.dumps(dict(event='done')))
    sys.exit(not good)
step = 'build' if args[0] == 'build' or '--no-run' in args else args[0]
if step != 'metadata':
    with open(root / 'calls.jsonl', 'a') as calls:
        calls.write(json.dumps(dict(step=step, args=args, env=dict(os.environ))) + '\\n')
if step == 'metadata':
    print((root / 'metadata.json').read_text())
elif step == 'build':
    host = root / 'target/gate/romacs-vm-gui'
    host.parent.mkdir(parents=True, exist_ok=True)
    if '--no-run' not in args and not host.exists():
        host.symlink_to(bin / 'cargo')
        host.unlink()
        host.write_text((bin / 'cargo').read_text().replace("bin.parent, ", "bin.parents[1], "))
        host.chmod(0o755)
    sys.exit(plant.get('build', 0))
elif step == 'nextest':
    if 'hang' in plant:
        (root / 'hanging').write_text(str(os.getpid()))
        time.sleep(600)
    if 'signal' in plant:
        os.kill(os.getpid(), plant['signal'])
    report = root / 'target/nextest/default/junit.xml'
    report.parent.mkdir(parents=True, exist_ok=True)
    cases = ''.join(f'<testcase classname="{c}" name="{n}">' + (f'<failure type="{t}"/>' if t else '') + '</testcase>'
                    for c, n, t in plant['rust'])
    if not plant.get('no report'):
        report.write_text(f'<testsuites><testsuite>{cases}</testsuite></testsuites>')
    sys.exit(plant.get('exit', 100 if any(t for _, _, t in plant['rust']) else 0 if plant['rust'] else 4))
else:
    sys.exit(plant.get(step, 0))
''' % sys.executable
PYTHON_TEST = 'import unittest\nclass T(unittest.TestCase):\n    def test_it(self): self.assertTrue(%s)\n'


def load(root=ROOT):
    """ROOT's tools/test as a module."""
    loader = importlib.machinery.SourceFileLoader('romacs_test', str(root / 'tools/test'))
    tool = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
    loader.exec_module(tool)
    return tool


def git(root, *arguments):
    subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@localhost', '-c', 'commit.gpgsign=false', *arguments],
                   cwd=root, check=True, capture_output=True)


def write(root, name, text):
    (root / name).parent.mkdir(parents=True, exist_ok=True)
    (root / name).write_text(text)


def populate(root):
    """A checkout of PACKAGES at ROOT with one Lisp library, its ERT file and one Python test."""
    for name, uses in PACKAGES.items():
        write(root, f'crates/{name}/Cargo.toml', f'[package]\nname = "{name}"\n')
        write(root, f'crates/{name}/src/lib.rs', '')
    for name in ('romacs-vm', 'romacs-vm-gui'):
        write(root, f'crates/{name}/tests/all/standalone.txt', '')
        write(root, f'crates/{name}/tests/folded.rs', '')
        (root / f'crates/{name}/tests/support').mkdir()
    write(root, 'crates/romacs-test-fonts/fixtures.json', '{"files": []}')
    write(root, '.config/nextest.toml', (ROOT / '.config/nextest.toml').read_text())
    write(root, '.gitignore', '/target\n/bin\n/*.json*\n/hanging\n/cache\n/config\n__pycache__\n')
    write(root, 'lisp/bundled.json', '{"directories": [], "packages": "packages"}')
    write(root, 'lisp/thing.el', "(provide 'thing)\n")
    write(root, 'test/romacs/lisp/thing-tests.el', "(require 'thing)\n(ert-deftest t1 () (should t))\n")
    (root / 'test/packages').mkdir()
    write(root, 'tools/tests/test_plant.py', PYTHON_TEST % True)
    for path, runner in python_tests.ELSEWHERE.items():
        write(root, path, 'import unittest\n')
        write(root, runner, f'// {Path(path).stem}\n' + ((root / runner).read_text() if (root / runner).is_file() else ''))
    for name in ('test', 'test-ert'):
        shutil.copy(ROOT / 'tools' / name, root / 'tools' / name)
    write(root, 'tools/fetch-test-fixtures', '')
    write(root, 'tools/romacs-lint', 'import sys\nprint("linted", *sys.argv[3:])\n')
    (root / 'tools/lib').symlink_to(ROOT / 'tools/lib')
    write(root, 'metadata.json', json.dumps(dict(target_directory=str(root / 'target'), packages=[
        dict(name=name, dependencies=[dict(name=use) for use in uses],
             targets=[dict(name=target, kind=['test']) for target in ('all', 'folded')])
        for name, uses in PACKAGES.items()])))


@unittest.skipUnless(sys.platform == 'linux', 'the reaper and the display tools are Linux only')
class Runner(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        populate(self.root)
        self.plant(rust=GREEN)
        tools = {name: self.root / 'bin' / name for name in (
            'cargo', 'rustc', 'cargo-clippy', 'cargo-nextest', 'sccache', 'weston', 'Xvfb', 'xauth', 'xdpyinfo', 'labwc', 'wtype')}
        for path in tools.values():
            write(self.root, path, STUB)
            path.chmod(0o755)
        write(self.root, 'bin/fonts.conf', '')
        # Every pin, so that no run asks Nix, and no session: no scope is asked for either.
        self.env = dict(
            PATH=os.environ['PATH'], HOME=str(self.root / 'cache'), XDG_CACHE_HOME=str(self.root / 'cache'),
            XDG_CONFIG_HOME=str(self.root / 'config'), DISPLAY=':99', WAYLAND_DISPLAY='none', DBUS_SESSION_BUS_ADDRESS='none',
            ROMACS_RUNTIME_ROOT='/none', LD_LIBRARY_PATH='/caller/lib', ROMACS_CEF_SEARCH_PATH='/caller/cef',
            **{name: str(self.root / 'bin') for name in ('ROMACS_TOOLCHAIN_BIN', 'ROMACS_NEXTEST_BIN', 'ROMACS_DISPLAY_TOOLS')},
            ROMACS_TEST_LABWC=str(tools['labwc']), ROMACS_TEST_WTYPE=str(tools['wtype']), ROMACS_SCCACHE=str(tools['sccache']),
            ROMACS_GATE_FONTCONFIG=str(self.root / 'bin/fonts.conf'))
        git(self.root, 'init', '-b', 'beta')
        git(self.root, 'add', '.')
        git(self.root, 'commit', '-m', 'fixture')

    def plant(self, **what):
        write(self.root, 'plant.json', json.dumps(what))

    def start(self, *arguments, **settings):
        return subprocess.Popen([sys.executable, self.root / 'tools/test', *arguments], cwd=self.root, text=True,
                                env=dict(self.env, **settings), stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

    def finish(self, process, code):
        """The result.json of PROCESS, which must exit with CODE and say so."""
        output = process.communicate(timeout=120)[0]
        result = json.loads((self.root / 'target/test/result.json').read_text())
        self.assertEqual((process.returncode, result['exit'], result['verdict']),
                         (code, code, ('passed', 'failed', 'incomplete')[code]), output)
        self.assertEqual(bool(result['reason']), code == 2, output)  # Every incomplete end says why.
        self.assertEqual(list((self.root / 'cache').glob('rt-*')), [])
        return result

    def run_test(self, code, *arguments, **settings):
        return self.finish(self.start(*arguments, **settings), code)

    def calls(self, step):
        rows = [json.loads(line) for line in (self.root / 'calls.jsonl').read_text().splitlines()]
        return [row for row in rows if row['step'] == step]

    def expression(self):
        call, = self.calls('nextest')
        return call['args'][call['args'].index('-E') + 1]

    def test_a_full_run_passes_every_suite_in_an_environment_of_its_own(self):
        """A suite left out of a green run, or a session's display let in to the tests."""
        result = self.run_test(0, 'full')
        self.assertEqual([(stage['stage'], stage['verdict'], stage['tests']) for stage in result['stages']],
                         [('build', 'passed', 0), ('rust', 'passed', 1), ('ert', 'passed', 1), ('python', 'passed', 1),
                          ('clippy', 'passed', 0)])
        self.assertRegex(result['commit'] + result['tree'], '^[0-9a-f]{80}$')
        self.assertFalse(result['dirty'])
        self.assertEqual(self.expression(), 'all()')
        call, = self.calls('nextest')
        self.assertIn('--test=all', call['args'])
        self.assertIn('--bins', self.calls('build')[1]['args'])  # The programs beside the editor.
        env = call['env']
        self.assertFalse({'DISPLAY', 'WAYLAND_DISPLAY', 'DBUS_SESSION_BUS_ADDRESS', 'ROMACS_RUNTIME_ROOT'} & env.keys())
        self.assertEqual([env[name] for name in ('ROMACS_NO_OWN_PAGES', 'ROMACS_BASE', 'LD_LIBRARY_PATH', 'ROMACS_CEF_SEARCH_PATH')],
                         ['1', 'beta', '/caller/lib', '/caller/cef'])
        for name in ('HOME', 'XDG_RUNTIME_DIR', 'TMPDIR'):
            self.assertTrue(env[name].startswith(f'{self.root}/cache/rt-'), name)

    def test_a_failing_test_of_each_suite_fails_the_run_by_name(self):
        """A failure in one suite that another's success, or a later stage, hides."""
        write(self.root, 'tools/tests/test_plant.py', PYTHON_TEST % False)
        self.plant(rust=[*GREEN, ['romacs-vm', 'fails', 'test failure with exit code 101']], ert='fail', clippy=101)
        failed = {stage['stage']: stage['failed'] for stage in self.run_test(1, 'full')['stages']}
        self.assertEqual(failed['rust'], ['romacs-vm fails: test failure with exit code 101'])
        self.assertEqual(failed['ert'], ['test/romacs/lisp/thing-tests.el t'])
        self.assertEqual(failed['python'], ['tools/tests/test_plant.py'])
        self.assertEqual(len(failed['clippy']), 1)

    def test_a_crash_and_a_hang_are_failed_tests_beside_the_others(self):
        """A test that ends its process read as a broken run, which would hide the ordinary failures."""
        self.plant(rust=[['romacs-vm', 'fails', 'test failure with exit code 101'], ['romacs-vm', 'crashes', 'test abort'],
                         ['romacs-vm', 'hangs', 'test timeout']], ert='crash')
        _, rust, ert = self.run_test(1, 'only', 'all()', 'test/romacs/lisp/thing-tests.el')['stages']
        self.assertEqual([name.split(':')[0] for name in rust['failed']], ['romacs-vm fails', 'romacs-vm crashes', 'romacs-vm hangs'])
        self.assertEqual(len(ert['failed']), 1)
        self.assertIn('thing-tests.el', ert['failed'][0])

    def test_a_run_without_results_is_incomplete(self):
        """A mistyped name, a killed Nextest, a missing report or a failure without a name that ends green."""
        for plant, reason in ((dict(rust=[]), 'no Rust test matches'), (dict(rust=GREEN, signal=signal.SIGKILL), 'exit -9'),
                              ({'rust': GREEN, 'no report': True}, 'report: False'), (dict(rust=GREEN, exit=100), 'names no test')):
            with self.subTest(reason=reason):
                self.plant(**plant)
                self.assertIn(reason, self.run_test(2, 'only', 'test(it)')['reason'])

    def test_a_failed_build_fails_and_runs_nothing(self):
        self.plant(rust=GREEN, build=101)
        for mode in (['compile'], ['full']):
            self.assertEqual([stage['stage'] for stage in self.run_test(1, *mode)['stages']], ['build'])
        self.plant(rust=GREEN)
        self.assertEqual([stage['stage'] for stage in self.run_test(0, 'compile')['stages']], ['build'])

    def test_everything_missing_is_named_at_once(self):
        write(self.root, 'tools/fetch-test-fixtures', 'raise SystemExit(1)')
        result = self.run_test(2, 'full', ROMACS_SCCACHE='/none', ROMACS_TEST_LABWC='/none')
        for name in ('sccache', 'labwc', 'fixtures'):
            self.assertIn(name, result['reason'])

    def test_a_cancelled_run_is_incomplete_and_leaves_no_process(self):
        self.plant(rust=GREEN, hang=True)
        process, hanging, deadline = self.start('only', 'all()'), self.root / 'hanging', time.monotonic() + 60
        while not (hanging.exists() and hanging.read_text()) and time.monotonic() < deadline:
            time.sleep(0.05)
        process.send_signal(signal.SIGTERM)
        self.assertEqual(self.finish(process, 2)['reason'], 'rust was stopped by SIGTERM')
        self.assertFalse(Path('/proc', hanging.read_text()).exists())

    def test_a_change_reaches_its_dependents_its_rules_and_its_lisp(self):
        """A selection that misses the source rules, on which no crate depends, or the ERT file of a library."""
        write(self.root, 'crates/romacs-vm/src/lib.rs', '// changed\n')
        write(self.root, 'lisp/thing.el', "(provide 'thing) ; changed\n")
        write(self.root, 'doc/a.org', '')
        result = self.run_test(0, 'changed')  # Before a commit, which the result says.
        self.assertTrue(result['dirty'])
        self.assertEqual(self.expression(), 'rdeps(/^(romacs-vm|romacs-vm-test-build)$/)')
        self.assertEqual([stage['stage'] for stage in result['stages']], ['build', 'rust', 'ert', 'python', 'clippy', 'romacs-lint'])
        clippy, = self.calls('clippy')
        self.assertEqual([arg for arg in clippy['args'] if arg.startswith('--package')], ['--package=romacs-vm', '--package=romacs-vm-gui'])

    def test_quick_leaves_out_the_display_and_slow_tests_and_says_so(self):
        write(self.root, 'crates/romacs-json/src/lib.rs', '// changed\n')
        result = self.run_test(0, 'quick', 'HEAD')
        self.assertTrue(self.expression().startswith('(rdeps(/^(romacs-json)$/)) - group(graphics) - ('))
        self.assertIn('batch_probes_scale_within_their_budgets', self.expression())
        self.assertEqual([stage['stage'] for stage in result['stages']], ['build', 'rust', 'clippy'])
        self.assertIn('not run', result['notes'][-1])


class InProcess(unittest.TestCase):
    """What only a moment inside the runner shows."""

    def setUp(self):
        self.tool = load()
        self.run = self.tool.Run('only', Path(self.enterContext(tempfile.TemporaryDirectory())), 'none')

    def judged(self, reason=None):
        return self.tool.judge('only', self.run.result['stages'], reason, self.run.cancelled)

    def test_a_cancel_while_a_command_starts_is_never_green(self):
        spawn = subprocess.Popen

        def cancelled_spawn(*arguments, **options):
            process = spawn(*arguments, **options)
            self.run.stop(signal.SIGTERM, None)
            return process
        began = time.monotonic()
        with mock.patch.object(self.tool.subprocess, 'Popen', cancelled_spawn), self.assertRaisesRegex(RuntimeError, 'SIGTERM'):
            self.run.stage('rust', self.run.check, 'it', ['sleep', '60'])
        self.assertLess(time.monotonic() - began, 30)
        self.assertEqual(self.judged()[:2], ('incomplete', 2))

    def test_a_cancel_after_the_last_stage_is_never_green(self):
        self.run.stage('rust', lambda: (1, []))
        self.assertEqual(self.judged(), ('passed', 0, None))
        self.run.stop(signal.SIGINT, None)
        self.assertEqual(self.judged(), ('incomplete', 2, 'stopped by SIGINT'))

    def test_a_kill_for_memory_is_incomplete_though_the_tests_passed(self):
        with mock.patch.object(self.tool, 'counter', side_effect=[0, 1]), self.assertRaisesRegex(RuntimeError, 'out of memory'):
            self.run.stage('rust', lambda: (1, []))

    def test_a_failed_measurement_is_never_green_and_hides_no_failure(self):
        """An unread count of kills taken for none, or put in the place of a failure or of a stage's own reason."""
        with mock.patch.object(self.tool.stage_usage, 'counter', return_value=None), \
             mock.patch.object(self.tool.Path, 'exists', return_value=True):
            with self.assertRaisesRegex(RuntimeError, 'does not say'):
                self.run.stage('rust', lambda: (1, []))
            with self.assertRaisesRegex(RuntimeError, 'its own reason'):
                self.run.stage('ert', mock.Mock(side_effect=RuntimeError('its own reason')))
            self.run.stage('python', lambda: (2, ['one']))
        self.assertEqual(self.judged(), ('failed', 1, None))

    def test_nothing_run_is_incomplete(self):
        self.run.stage('ert', lambda: (0, []))
        self.assertEqual(self.judged(), ('incomplete', 2, 'no test ran'))

    def test_a_scope_is_started_once_and_only_without_a_limit(self):
        """A second scope, which would leave the limit the caller set."""
        for capped, available, started in ((True, True, False), (False, False, False), (False, True, True)):
            with self.subTest(capped=capped, available=available), mock.patch.dict(os.environ), \
                 mock.patch.multiple(self.tool.build_scope, memory_capped=lambda: capped, scope_available=lambda env: available), \
                 mock.patch.object(self.tool.subprocess, 'run', return_value=mock.Mock(returncode=0)), \
                 mock.patch.object(self.tool.os, 'execvp') as execute:
                os.environ.pop('ROMACS_TEST_SCOPE', None)
                self.tool.limit_memory('14G')
                self.assertEqual(execute.called, started)
                if started:
                    for setting in ('MemoryMax=14G', 'MemorySwapMax=0', 'OOMPolicy=continue', '--slice=romacs-build.slice'):
                        self.assertIn(setting, execute.call_args[0][1])
                    execute.reset_mock()
                    self.tool.limit_memory('14G')
                    execute.assert_not_called()

    def test_what_no_rule_places_reaches_everything(self):
        """A build or data file whose change selects no test."""
        for path in ('Cargo.lock', '.config/nextest.toml', 'crates/vendor/mupdf/build.rs', 'etc/a', 'lisp/bundled.json', 'tools/test',
                     'test/romacs/lisp/romacs-browser-resources/stub-helper.py'):
            self.assertIsNone(self.tool.reached([path, 'doc/testing.md'], False)[0], path)
        self.assertEqual(self.tool.reached(['doc/testing.md', 'tools/tests/gate_test.py'], False)[:2], (set(), []))
        packages, lisp, _ = self.tool.reached(['lisp/vc/vc.el', 'crates/romacs-json/src/lib.rs'], False)
        self.assertEqual(packages, {'romacs-vm', 'romacs-json'})
        self.assertIn(ROOT / 'test/romacs/lisp/vc-blame-tests.el', lisp)


if __name__ == '__main__':
    unittest.main()
