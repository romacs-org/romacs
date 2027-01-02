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
import threading
import time
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / 'tools/lib'), str(ROOT / 'tools/tests')]
import ert_files  # noqa: E402
import git_fixture  # noqa: E402
import python_tests  # noqa: E402

PACKAGES = {'romacs-vm': [], 'romacs-vm-gui': ['romacs-vm'], 'romacs-vm-test-build': [], 'romacs-json': [],
            'romacs-mcp': [], 'romacs-mail': []}
PROGRAMS = ('romacs-vm', 'romacs-vm-gui', 'romacs-mcp', 'romacs-mail')
LISP_TEST = 'test/romacs/lisp/thing-tests.el'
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
    ert = plant.get('ert')
    good = ert != 'fail'
    skip = ert == 'skip-one' and 'empty-tests.el' in pathlib.Path(args[-1]).read_text()
    if ert in ('silent', 'full'):
        sys.exit('No space left on device' if ert == 'full' else 0)
    for row in (dict(event='selected', names=['t']), dict(event='started', test='t'),
                dict(event='result', test='t', outcome='skipped' if skip else 'passed' if good else 'failed',
                     as_expected=good, defined_here=True, vacuous_void_function=[])):
        print('ERT-SCOREBOARD', json.dumps(row), flush=True)
        if ert == 'crash' and row['event'] == 'started':
            os.abort()
    extra = ', 1 skipped' if skip else ''
    print(f'Ran 1 tests, {int(good and not skip)} results as expected, {int(not good)} unexpected{extra} (now, 0.1 sec)')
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
        write(root, runner, (ROOT / runner).read_text())
    shutil.copy(ROOT / 'tools/test', root / 'tools/test')
    write(root, 'tools/fetch-test-fixtures', '')
    write(root, 'tools/romacs-lint', 'import sys\nprint("linted", *sys.argv[3:])\n')
    (root / 'tools/lib').symlink_to(ROOT / 'tools/lib')
    write(root, 'metadata.json', json.dumps(dict(target_directory=str(root / 'target'), packages=[
        dict(name=name, dependencies=[dict(name=use) for use in uses],
             targets=[*(dict(name=target, kind=['test']) for target in ('all', 'folded')),
                      *([dict(name=name, kind=['bin'])] if name in PROGRAMS else [dict(name=name, kind=['lib']), dict(name=f'{name}-own', kind=['test'])])])
        for name, uses in PACKAGES.items()])))


@unittest.skipUnless(sys.platform == 'linux', 'the reaper and the display tools are Linux only')
class Runner(unittest.TestCase):
    def setUp(self):
        git_fixture.clear_redirectors(self)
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
            ROMACS_RUNTIME_ROOT='/none', LD_LIBRARY_PATH='/nix/lib', LIBRARY_PATH='/caller/lib', ROMACS_CEF_SEARCH_PATH='/caller/cef',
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
        out = self.root / (process.args[process.args.index('--result') + 1] if '--result' in process.args else 'target/test')
        result = json.loads((out / 'result.json').read_text())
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
        self.assertEqual(self.expression(), 'all() - package(romacs-gui-oracle)')
        call, = self.calls('nextest')
        self.assertIn('--test=all', call['args'])
        self.assertIn('--bins', self.calls('build')[1]['args'])  # The programs beside the editor.
        env = call['env']
        self.assertFalse({'DISPLAY', 'WAYLAND_DISPLAY', 'DBUS_SESSION_BUS_ADDRESS', 'ROMACS_RUNTIME_ROOT', 'LD_LIBRARY_PATH'} & env.keys())
        self.assertEqual([env[name] for name in ('ROMACS_NO_OWN_PAGES', 'ROMACS_BASE', 'LIBRARY_PATH', 'ROMACS_CEF_SEARCH_PATH')],
                         ['1', 'beta', '/caller/lib', '/caller/cef'])
        for name in ('HOME', 'XDG_RUNTIME_DIR', 'TMPDIR'):
            self.assertTrue(env[name].startswith(f'{self.root}/cache/rt-'), name)

    def test_worker_budget_reaches_the_build_and_tests(self):
        """A dedicated runner throttled like a shared host, or a shared host whose job limits were dropped."""
        cpus = 4 if hasattr(os, 'process_cpu_count') else os.cpu_count() or 1
        for settings, jobs, builds in ((dict(PYTHON_CPU_COUNT='4'), cpus, cpus),
                                       (dict(ROMACS_TEST_JOBS='2'), 2, 2),
                                       (dict(ROMACS_TEST_JOBS='3', CARGO_BUILD_JOBS='1'), 3, 1)):
            with self.subTest(settings=settings):
                self.run_test(0, 'only', 'all()', **settings)
                self.assertIn(f'--test-threads={jobs}', self.calls('nextest')[-1]['args'])
                self.assertEqual(self.calls('build')[-1]['env']['CARGO_BUILD_JOBS'], str(builds))
        process = self.start('full', ROMACS_TEST_JOBS='0')
        self.assertIn('ROMACS_TEST_JOBS', process.communicate(timeout=60)[0])
        self.assertEqual(process.returncode, 2)

    def test_a_failing_test_of_each_suite_fails_the_run_by_name(self):
        """A failure in one suite that another's success, or a later stage, hides."""
        write(self.root, 'tools/tests/test_plant.py', PYTHON_TEST % False)
        git(self.root, 'commit', '-am', 'plant')
        self.plant(rust=[*GREEN, ['romacs-vm', 'fails', 'test failure with exit code 101']], ert='fail', clippy=101)
        failed = {stage['stage']: stage['failed'] for stage in self.run_test(1, 'full')['stages']}
        self.assertEqual(failed['rust'], ['romacs-vm fails: test failure with exit code 101'])
        self.assertEqual(failed['ert'], ['test/romacs/lisp/thing-tests.el t'])
        self.assertEqual(failed['python'], ['tools/tests/test_plant.py'])
        self.assertEqual(len(failed['clippy']), 1)

    def scope(self, args):
        """The packages and named test targets of Cargo's ARGS, and whether they take the workspace."""
        named = {kind: sorted(arg.split('=')[1] for arg in args if arg.startswith(f'--{kind}=')) for kind in ('package', 'test')}
        return named['package'], named['test'], '--workspace' in args

    def test_only_builds_what_it_is_asked_for(self):
        """A named test that waits for every test of the workspace, or one that skips, or runs an old program, for want of a helper."""
        write(self.root, 'tools/tests/test_module_ert.py', 'import unittest\n')
        rules, json_ = 'romacs-vm-test-build', 'romacs-json'
        everything = ([], [json_, rules], True)
        for what, rust in (  # RUST: the packages, those of them with a test target of their own, the workspace.
                ([LISP_TEST], None),
                (['test(=foo)', '-p', rules], ([rules], [rules], False)),
                (['-p', rules, 'test(=foo)', LISP_TEST], ([rules], [rules], False)),
                (['test(=foo)', '-p', json_, f'--package={rules}', LISP_TEST], ([json_, rules], [json_, rules], False)),
                (['test(=foo)', '-p', 'romacs-mcp'], (['romacs-mcp'], [], False)),
                # The Rust test that runs a named Python file is asked for as well.
                (['test(=foo)', '-p', 'romacs-mcp', 'tools/tests/test_module_ert.py'], (['romacs-mcp', 'romacs-vm-gui'], [], False)),
                (['test(=foo)'], everything),
                (['package(romacs-json) | test(=foo)', LISP_TEST], everything),
                (['tools/tests/test_plant.py'], None)):
            with self.subTest(what=what):
                (self.root / 'calls.jsonl').write_text('')
                self.run_test(0, 'only', *what)
                builds = [call['args'] for call in self.calls('build')]
                cargo = [args for args in builds if args[0] == 'build']
                self.assertEqual(cargo, [] if what == ['tools/tests/test_plant.py'] else [
                    ['build', '--profile=gate', '--locked', '--offline', '--workspace', '--bins']])
                # The run itself, too: with other arguments than its build it would build again.
                nextest = [args for args in builds if args[0] != 'build'] + [call['args'] for call in self.calls('nextest')]
                self.assertEqual(len(nextest), 2 if rust else 0)
                for args in nextest:
                    packages, names, workspace = self.scope(args)
                    own = [name.removesuffix('-own') for name in names if name.endswith('-own')]
                    self.assertEqual((packages, own, workspace), rust)  # Cargo refuses a target no package has,
                    self.assertEqual('--lib' in args, bool(own))  # and `--lib' where none has a library.

    def test_only_runs_each_named_file_once_during_an_unrelated_deletion(self):
        """Overlapping globs double-count bodies, and a removed suite can block a different test entirely."""
        path = 'tools/tests/test_plant.py'
        result = self.run_test(0, 'only', LISP_TEST, './' + LISP_TEST, path, './' + path)
        self.assertEqual([(s['stage'], s['tests']) for s in result['stages']],
                         [('build', 0), ('ert', 1), ('python', 1)])
        (self.root / path).unlink()
        self.run_test(0, 'only', LISP_TEST)

    def test_only_rejects_an_owner_that_dropped_its_named_suite(self):
        """A renamed Rust host silently leaves the requested Python tests out."""
        name = 'crates/romacs-vm-gui/harness/test_perkey_ab.py'
        owner = self.root / python_tests.ELSEWHERE[name]
        owner.write_text(owner.read_text().replace(', "test_perkey_ab"', ''))
        result = self.run_test(2, 'only', name)
        self.assertIn(name, result['reason'])

    def test_a_package_limits_the_filters_and_not_the_tests_of_named_python_files(self):
        """A filter that also runs the tests of the package a named Python file brings in."""
        path, term = 'tools/tests/test_module_ert.py', '((binary_id(romacs-vm-gui::all)) & test(/^module_ert::/))'
        write(self.root, path, 'import unittest\n')
        for what, expression in (
                (['-p', 'romacs-json', 'all()', path], f'(package(=romacs-json)) & ((all())) + {term}'),
                (['-p', 'romacs-json', '-p', 'romacs-mcp', 'test(a)', 'test(b)'],
                 '(package(=romacs-json) + package(=romacs-mcp)) & ((test(a)) + (test(b)))'),
                (['all()', path], f'(all()) + {term}')):
            with self.subTest(what=what):
                (self.root / 'calls.jsonl').write_text('')
                self.run_test(0, 'only', *what)
                self.assertEqual(self.expression(), expression)

    def test_a_package_that_selects_nothing_is_refused(self):
        """A mistyped package, or one given where no Rust test is asked for, that ends green."""
        self.assertIn('romacs-typo', self.run_test(2, 'only', 'test(it)', '-p', 'romacs-typo')['reason'])
        for arguments in (['full', '-p', 'romacs-json'], ['only', LISP_TEST, '-p', 'romacs-json'], ['only', '-p', 'romacs-json']):
            process = self.start(*arguments)
            self.assertIn('--package', process.communicate(timeout=60)[0])
            self.assertEqual(process.returncode, 2)

    def test_a_crash_is_a_failed_test_beside_the_others(self):
        """A test that ends its process read as a broken run, which would hide the ordinary failures."""
        self.plant(rust=[['romacs-vm', 'fails', 'test failure with exit code 101'], ['romacs-vm', 'crashes', 'test abort']], ert='crash')
        _, rust, ert = self.run_test(1, 'only', 'all()', LISP_TEST)['stages']
        self.assertEqual([name.split(':')[0] for name in rust['failed']], ['romacs-vm fails', 'romacs-vm crashes'])
        self.assertEqual([name.split(':')[0] for name in ert['failed']], [f'{LISP_TEST} t'])

    def test_a_time_limit_is_a_failed_test_of_an_incomplete_run(self):
        """A hang that hides the other failures or the suites after it, or that reads as a judged run."""
        self.plant(rust=[['romacs-vm', 'fails', 'test failure with exit code 101'], ['romacs-vm', 'hangs', 'test timeout']])
        result = self.run_test(2, 'only', 'all()', LISP_TEST)
        self.assertEqual(len(result['stages'][1]['failed']), 2)
        self.assertEqual(result['reason'], 'rust: romacs-vm hangs: test timeout')
        self.assertEqual(result['stages'][2]['verdict'], 'passed')

    def test_an_ert_file_without_a_report_or_room_for_one_is_incomplete(self):
        """A host that says nothing, or whose disk is full, blamed on the Lisp."""
        for plant, why in (('silent', 'incomplete ERT report'), ('full', 'storage ran out')):
            with self.subTest(plant=plant):
                self.plant(rust=GREEN, ert=plant)
                result = self.run_test(2, 'only', LISP_TEST)
                self.assertIn(why, result['reason'])
                self.assertEqual(result['stages'][1]['failed'], [])

    def test_a_python_file_without_a_test_is_incomplete(self):
        for text in ('import unittest\n', "import unittest\nclass T(unittest.TestCase):\n    @unittest.skip('')\n    def test_it(self): 0\n"):
            write(self.root, 'tools/tests/test_plant.py', text)
            result = self.run_test(2, 'only', 'tools/tests/test_plant.py')
            self.assertIn('test_plant.py: no test ran', result['reason'])
            self.assertEqual(result['stages'][0]['failed'], [])

    def test_a_changed_package_without_a_matching_test_is_incomplete(self):
        write(self.root, 'crates/romacs-json/src/lib.rs', '// changed\n')
        self.plant(rust=[])
        self.assertIn('no Rust test matches', self.run_test(2, 'quick')['reason'])

    def test_a_changed_python_test_that_a_rust_test_runs_runs_there(self):
        """An edited test that neither suite takes."""
        path = 'tools/tests/test_module_ert.py'
        term = '((binary_id(romacs-vm-gui::all)) & test(/^module_ert::/))'
        write(self.root, path, 'import unittest  # changed\n')
        self.run_test(0, 'quick')
        self.assertTrue(self.expression().endswith(f')) + {term}'), self.expression())
        (self.root / 'calls.jsonl').unlink()
        self.assertEqual([stage['stage'] for stage in self.run_test(0, 'only', path)['stages']], ['build', 'rust'])
        self.assertEqual(self.expression(), term)

    def test_quick_runs_a_python_test_git_does_not_know_yet(self):
        """A new failing test that ends green until it is added."""
        (self.root / 'tools/tests/test_plant.py').unlink()
        write(self.root, 'tools/tests/test_new.py', PYTHON_TEST % False)
        self.assertEqual(self.run_test(1, 'quick')['stages'][0]['failed'], ['tools/tests/test_new.py'])

    def test_quick_reports_the_inner_commit_and_runs_its_changed_test_from_a_hook(self):
        outer = Path(self.enterContext(tempfile.TemporaryDirectory()))
        git(outer, 'init', '-b', 'beta')
        git(outer, 'commit', '--allow-empty', '-m', 'outer')
        sentinel = outer / 'mine'
        sentinel.write_text('staged')
        git(outer, 'add', 'mine')
        index = outer / '.git/index'
        before = index.read_bytes()
        write(self.root, 'tools/tests/test_new.py', PYTHON_TEST % False)
        result = self.run_test(1, 'quick', GIT_DIR=str(outer / '.git'), GIT_WORK_TREE=str(outer), GIT_INDEX_FILE=str(index))
        self.assertEqual([result['commit'], result['tree']], git_fixture.git(self.root, 'rev-parse', 'HEAD', 'HEAD^{tree}').split())
        self.assertTrue(result['dirty'])
        self.assertEqual(result['stages'][0]['failed'], ['tools/tests/test_new.py'])
        self.assertEqual((index.read_bytes(), sentinel.read_text()), (before, 'staged'))

    def test_results_kept_in_the_checkout_are_no_change_of_it(self):
        """A clean checkout refused, or every test reached, for the run's own files."""
        for mode in ('full', 'changed', 'quick'):
            with self.subTest(mode=mode):
                result = self.run_test(0, mode, '--result', 'results')
                self.assertFalse(result['dirty'])
                self.assertEqual([stage['stage'] for stage in result['stages']],
                                 ['build', 'rust', 'ert', 'python', 'clippy'] if mode == 'full' else ['python'])
                shutil.rmtree(self.root / 'results')

    def test_a_stop_while_the_run_cleans_up_is_never_green(self):
        write(self.root, 'bin/chmod', '#!/bin/sh\nkill -TERM $PPID\n')
        (self.root / 'bin/chmod').chmod(0o755)
        self.assertEqual(self.run_test(2, 'only', 'all()')['reason'], 'stopped by SIGTERM')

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
        git(self.root, 'commit', '-am', 'plant')
        result = self.run_test(2, 'full', ROMACS_SCCACHE='/none', ROMACS_TEST_LABWC='/none')
        for name in ('sccache', 'labwc', 'fixtures'):
            self.assertIn(name, result['reason'])

    def test_a_cancelled_run_is_incomplete_and_leaves_no_process(self):
        self.plant(rust=GREEN, hang=True)
        process, hanging, deadline = self.start('only', 'all()'), self.root / 'hanging', time.monotonic() + 60
        while not (hanging.exists() and hanging.read_text()) and time.monotonic() < deadline:
            time.sleep(0.05)
        result = self.root / 'target/test/result.json'
        before, second = result.read_text(), self.start('only', 'all()')
        self.assertIn('another run', second.communicate(timeout=60)[0])  # Its result is not another's to write.
        self.assertEqual((second.returncode, result.read_text()), (2, before))
        process.send_signal(signal.SIGTERM)
        self.assertEqual(self.finish(process, 2)['reason'], 'rust was stopped by SIGTERM')
        self.assertFalse(Path('/proc', hanging.read_text()).exists())

    def test_a_change_reaches_its_dependents_its_rules_and_its_lisp(self):
        """A selection that misses the source rules, on which no crate depends, or the ERT file of a library."""
        write(self.root, 'crates/romacs-vm/src/lib.rs', '// changed\n')
        write(self.root, 'lisp/thing.el', "(provide 'thing) ; changed\n")
        write(self.root, 'doc/a.org', '')
        result = self.run_test(2, 'changed')
        self.assertIn('commit the changes', result['reason'])
        self.assertEqual((result['dirty'], result['stages']), (True, []))
        git(self.root, 'checkout', '-b', 'lane')
        git(self.root, 'add', '.')
        git(self.root, 'commit', '-m', 'change')
        result = self.run_test(0, 'changed')
        self.assertFalse(result['dirty'])
        self.assertEqual(self.expression(), 'rdeps(/^(romacs-vm|romacs-vm-test-build)$/)')
        self.assertEqual([stage['stage'] for stage in result['stages']], ['build', 'rust', 'ert', 'python', 'clippy', 'romacs-lint'])
        clippy, = self.calls('clippy')
        self.assertEqual([arg for arg in clippy['args'] if arg.startswith('--package')], ['--package=romacs-vm', '--package=romacs-vm-gui'])

    def test_an_unrelated_ert_pass_cannot_cover_an_edited_suite_that_skips(self):
        """One edited suite loses all coverage while another still passes."""
        self.plant(ert='skip-one', rust=GREEN)
        path = 'test/romacs/lisp/empty-tests.el'
        write(self.root, path, '(ert-deftest empty () (skip-unless nil))\n')
        write(self.root, LISP_TEST, '(ert-deftest ordinary () (should t))\n')
        for args in (('quick',), ('only', path, LISP_TEST)):
            with self.subTest(args=args):
                result = self.run_test(2, *args)
                self.assertIn(path, result['reason'])
                self.assertEqual(result['stages'][-1]['tests'], 1)

    def test_gui_edits_reach_the_vm_panic_rule_without_all_vm_tests(self):
        write(self.root, 'crates/romacs-vm-gui/src/lib.rs', 'fn f() { let _ = std::panic::catch_unwind(|| ()); }')
        self.run_test(0, 'quick', 'HEAD')
        self.assertIn('panic_boundary', self.expression())
        self.assertIn('rdeps(/^(romacs-vm-gui)$/)', self.expression())

    def test_quick_leaves_out_the_display_and_slow_tests_and_says_so(self):
        write(self.root, 'crates/romacs-json/src/lib.rs', '// changed\n')
        result = self.run_test(0, 'quick', 'HEAD')
        self.assertTrue(self.expression().startswith('((rdeps(/^(romacs-json)$/)) - group(graphics) - ('))
        self.assertIn('batch_probes_scale_within_their_budgets', self.expression())
        self.assertEqual([stage['stage'] for stage in result['stages']], ['build', 'rust', 'clippy'])
        self.assertIn('not run', ' '.join(result['notes']))


class ErtOutcome(unittest.TestCase):
    def test_a_hang_or_a_crash_keeps_the_failures_before_it(self):
        """A file's ordinary failures hidden by the test that ended its host."""
        rows = (dict(event='selected', names=['bad', 'good', 'last']), dict(event='started', test='bad'),
                dict(event='result', test='bad', outcome='failed', as_expected=False, vacuous_void_function=[]),
                dict(event='started', test='good'),
                dict(event='result', test='good', outcome='passed', as_expected=True, vacuous_void_function=[]),
                dict(event='started', test='last'))
        output = ''.join(f'ERT-SCOREBOARD {json.dumps(row)}\n' for row in rows)
        for status, reason in (('timeout', 'no result within 600s'), ('incomplete', ert_files.CRASHED)):
            with self.subTest(status=status):
                ran, failed, unjudged = ert_files.outcome(ROOT, dict(path=ROOT / 'a.el', status=status, reason=reason, output=output))
                self.assertEqual((ran, failed), (2, ['a.el bad', f'a.el last: {reason}']))
                self.assertEqual(unjudged, [f'a.el last: {reason}'] if status == 'timeout' else [])


class InProcess(unittest.TestCase):
    """What only a moment inside the runner shows."""

    def setUp(self):
        self.tool = load()
        self.run = self.tool.Run('only', Path(self.enterContext(tempfile.TemporaryDirectory())), 'none')

    def judged(self, reason=None):
        return self.tool.judge(self.run.result['stages'], reason, self.run.cancelled)

    def test_git_redirectors_are_gone_before_early_dispatch(self):
        for mode, module in [('preflight', 'preflight'), ('ert', 'ert_runner')]:
            with self.subTest(mode=mode), mock.patch.object(sys, 'argv', ['tools/test', mode]), \
                    mock.patch.dict(os.environ, dict.fromkeys(git_fixture.REDIRECTORS, '/elsewhere')), \
                    mock.patch(f'{module}.main', side_effect=lambda _: set(git_fixture.REDIRECTORS) & os.environ.keys()):
                self.assertEqual(self.tool.main(), set())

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
        self.run.stage('rust', lambda: (1, [], []))
        self.assertEqual(self.judged(), ('passed', 0, None))
        self.run.stop(signal.SIGINT, None)
        self.assertEqual(self.judged(), ('incomplete', 2, 'stopped by SIGINT'))

    def test_a_kill_for_memory_is_incomplete_though_the_tests_passed(self):
        with mock.patch.object(self.tool, 'oom_kills', side_effect=[0, 1]), self.assertRaisesRegex(RuntimeError, 'out of memory'):
            self.run.stage('rust', lambda: (1, [], []))

    def test_a_failed_measurement_is_never_green_and_hides_no_failure(self):
        """An unread count of kills taken for none, or put in the place of a failure or of a stage's own reason."""
        with mock.patch.object(self.tool, 'oom_kills', return_value=None):
            with self.assertRaisesRegex(RuntimeError, 'its own reason'):
                self.run.stage('ert', mock.Mock(side_effect=RuntimeError('its own reason')))
            self.run.stage('rust', lambda: (2, ['one'], []))
        self.assertEqual(self.run.result['stages'][1]['failed'], ['one'])
        self.assertEqual(self.judged()[:2], ('incomplete', 2))
        self.assertIn('its cgroup does not say', self.judged()[2])

    def test_kills_are_unknown_only_where_something_counts_them(self):
        """A failed read taken for no kill, or a host without the accounting for a failed read."""
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        with mock.patch.object(self.tool.stage_usage, 'CGROUPS', root), \
             mock.patch.object(self.tool.stage_usage, 'cgroup_path', return_value=root / 'job') as path:
            self.assertEqual(self.tool.oom_kills(), 0)  # No cgroup v2.
            write(root, 'cgroup.controllers', 'cpu memory\n')
            self.assertIsNone(self.tool.oom_kills())
            write(root, 'job/cgroup.controllers', 'cpu\n')
            self.assertEqual(self.tool.oom_kills(), 0)
            write(root, 'job/cgroup.controllers', 'cpu memory\n')
            self.assertIsNone(self.tool.oom_kills())
            for text, count in (('oom 1\noom_kill 3\n', 3), ('oom_kill x\n', None)):
                write(root, 'job/memory.events', text)
                self.assertEqual(self.tool.oom_kills(), count)
            path.return_value = None
            self.assertIsNone(self.tool.oom_kills())
            path.return_value = root  # The host's own root counts none.
            self.assertEqual(self.tool.oom_kills(), 0)

    def test_swap_is_reported_and_never_hidden(self):
        """A run whose caller's limit allows swap that ran out of memory onto the disk and says nothing."""
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        for text, peak, said in ((None, None, None), ('0\n', 0, None), ('4096\n', 4096, '4.0 KiB'), ('1\n', 1, '1 B'),
                                 (f'{5 << 19}\n', 5 << 19, '2.5 MiB'), (f'{3 << 29}\n', 3 << 29, '1.5 GiB'), (f'{1 << 41}\n', 1 << 41, '2048.0 GiB')):
            with self.subTest(text=text), mock.patch.object(self.tool.stage_usage, 'cgroup_path', return_value=root):
                if text:
                    write(root, 'memory.swap.peak', text)
                self.run.result['notes'] = ['another']
                self.run.end(None)
                result = json.loads((self.run.out / 'result.json').read_text())
                self.assertEqual(result['cgroup_peak_swap_bytes'], peak)
                self.assertEqual([note for note in result['notes'] if 'swap' in note],
                                 [f"warning: the cgroup used up to {said} of swap, in this run or before it"] if said else [])
                self.assertIn('another', result['notes'])

    def test_the_python_stage_takes_only_whole_results_that_fit_the_exit(self):
        """A hang, an empty file or a lost report that ends green, or a hang that no longer counts as a failure."""
        def rows(*ends):
            return [python_tests.Row(f'{number}.py', ok, 0.0, '', tests, why) for number, (ok, tests, why) in enumerate(ends)]
        late, empty = python_tests.LATE, python_tests.EMPTY
        for code, given, expected in (
                (0, rows((True, 3, None)), (3, [], [])), (1, rows((True, 3, None), (False, 2, None)), (5, ['1.py'], [])),
                (1, rows((False, 0, empty)), (0, [], [f'0.py: {empty}'])),
                (1, rows((True, 3, None), (False, 0, late)), (3, ['1.py'], [f'1.py: {late}'])),
                (2, rows((None, 0, python_tests.UNSTARTED)), (0, [], [f'0.py: {python_tests.UNSTARTED}'])),
                (0, rows((False, 2, None)), None), (-9, rows((True, 3, None)), None), (0, rows(), None), (0, None, None)):
            def call(command, log):
                log.write_text('')
                if given is not None:
                    (self.run.out / 'python.json').write_text(json.dumps([row._asdict() for row in given]))
                return code
            files = [row.path for row in given or ()] or ['0.py']
            with self.subTest(code=code, given=given), mock.patch.object(self.run, 'call', call):
                if expected:
                    self.assertEqual(self.run.python(files), expected)
                else:
                    self.assertRaisesRegex(RuntimeError, 'ended with exit', self.run.python, files)

    def test_the_report_has_one_run_at_a_time(self):
        """A run that reads the report of another in its checkout."""
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        other, order = self.tool.Run('only', self.run.out, 'none'), []

        def second():
            with other.report() as report:
                order.append(('second', report.exists()))
        with mock.patch.object(self.tool, 'ROOT', root):
            with self.run.report() as report:
                thread = threading.Thread(target=second)
                thread.start()
                report.write_text('first')
                thread.join(0.5)
                order.append(('first', report.read_text()))
            thread.join(30)
            self.assertEqual(order, [('first', 'first'), ('second', False)])
            with self.run.report() as report:
                report.write_text('first')
                other.stop(signal.SIGTERM, None)
                with self.assertRaisesRegex(RuntimeError, 'stopped'):
                    second()  # A stopped run waits for nothing, and touches nothing that is not its own.
                self.assertEqual(report.read_text(), 'first')

    def test_nothing_run_is_incomplete(self):
        self.assertEqual(self.judged(), ('incomplete', 2, 'nothing to run'))
        self.run.stage('ert', lambda: (0, [], []))
        self.assertEqual(self.judged(), ('incomplete', 2, 'ert: no test ran'))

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

    def test_crate_inputs_reach_readers_outside_the_dependency_graph(self):
        for paths, readers in (
                (['crates/romacs-vm-gui/harness/fixtures/images/anim.gif'],
                 {'romacs-imaging'}),
                (['crates/romacs-display-runtime/icons/toolbar/undo.svg'],
                 {'romacs-imaging'}),
                (['crates/romacs-display-runtime/assets/window-icon.svg',
                  'crates/romacs-vm/tests/fixtures/tls/server.pem',
                  'crates/romacs-vm/tests/support/own_test.rs',
                  'crates/romacs-vm-test-build/list.rs'],
                 {'romacs-logo', 'romacs-browser', 'romacs-font', 'romacs-vm-gui-test-build'})):
            for quick in (False, True):
                with self.subTest(paths=paths, quick=quick):
                    packages, _, _ = self.tool.reached(paths, quick)
                    self.assertLessEqual(readers | {path.split('/')[1] for path in paths}, packages)
                    self.assertNotIn('romacs-attach', packages)  # Its own unrelated anim.gif.

    def test_what_no_rule_places_reaches_everything(self):
        """A build or data file whose change selects no test."""
        for path in ('Cargo.lock', '.config/nextest.toml', 'crates/romacs-json/Cargo.toml', 'crates/vendor/mupdf/build.rs', 'etc/a', 'lisp/bundled.json', 'tools/test',
                     'test/romacs/lisp/romacs-browser-resources/stub-helper.py'):
            self.assertIsNone(self.tool.reached([path, 'doc/testing.md'], False)[0], path)
        self.assertEqual(self.tool.reached(['doc/testing.md', 'tools/tests/test_runner.py'], False)[:2], (set(), {}))
        packages, lisp, _ = self.tool.reached(['lisp/vc/vc.el', 'crates/romacs-json/src/lib.rs'], False)
        self.assertEqual(packages, {'romacs-vm', 'romacs-json'})
        self.assertIn(ROOT / 'test/romacs/lisp/vc-blame-tests.el', lisp[ROOT / 'lisp/vc/vc.el'])


if __name__ == '__main__':
    unittest.main()
