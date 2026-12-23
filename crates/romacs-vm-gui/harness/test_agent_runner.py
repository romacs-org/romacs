"""agent_runner: workflows one at a time or several at once, each in its own
base, process and session; their results in the order asked for, the files
Forge reads; a crash or a failed exit fails only its own workflow, and
nothing a workflow started outlives it."""
import atexit
import contextlib
import io
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import types
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import agent_runner  # noqa: E402


def alive(pid):
    try:
        return Path(f'/proc/{pid}/stat').read_text().rpartition(')')[2].split()[0] != 'Z'
    except (OSError, IndexError):
        return False


def until(predicate, seconds=30):
    deadline = time.time() + seconds
    while not predicate():
        if time.time() > deadline:
            return False
        time.sleep(0.02)
    return True


def sleeper(base, name, **options):
    """A process that would outlast the test, its pid in BASE/NAME."""
    pid = subprocess.Popen(['sleep', '300'], **options).pid
    (base / name).write_text(str(pid))
    return pid


def workflow(args, name, base):
    """A workflow for the tests: NAME says how it ends."""
    (base / 'ran').write_text(json.dumps({'pid': os.getpid(), 'started': time.time()}))
    if name in ('slow-a', 'slow-b'):
        peer = 'slow-b' if name == 'slow-a' else 'slow-a'
        if not until((base.parent / peer / 'ran').exists):
            return {'ok': False, 'error': 'peer did not start'}
    if name == 'wait-cleanup' and not until((base.parent / 'cleaning').exists):
        return {'ok': False, 'error': 'cleanup did not start'}
    if name == 'slow':
        time.sleep(1.0)
    if name == 'dies':
        # One process in its session, one detached (found by the sweep), then
        # the crash, once its sibling waits for it.
        sleeper(base, 'in-session')
        sleeper(base, 'detached', start_new_session=True)
        (base.parent / 'dying').write_text(str(os.getpid()))
        os._exit(3)
    if name == 'waits':
        dying = base.parent / 'dying'
        saw = until(dying.exists) and until(lambda: not alive(int(dying.read_text())))
        return {'ok': saw, 'outlived_the_crash': saw}
    if name == 'leaves':
        sleeper(base, 'in-session')
    if name == 'exits-3':
        # Its result written, its process then fails (a teardown's crash).
        atexit.register(os._exit, 3)
    if name == 'ok-none':
        return {'ok': None, 'base': str(base)}
    if name == 'ok-zero':
        return {'ok': 0, 'base': str(base)}
    if name == 'skipped':
        return {'ok': None, 'skipped': 'no user bus', 'base': str(base)}
    ran = json.loads((base / 'ran').read_text())
    (base / 'ran').write_text(json.dumps({**ran, 'ended': time.time()}))
    return {'ok': not name.startswith('bad'), 'base': str(base)}


def sweep(base):
    """What the tests mark: the detached processes a workflow names."""
    path = base / 'detached'
    pid = int(path.read_text()) if path.exists() else None
    if pid and alive(pid):
        os.kill(pid, signal.SIGKILL)
        until(lambda: not alive(pid))
        return [pid]
    return []


def agent_results(folder, expected):
    """Forge's reading of a run (projects/romacs/check): the failed
    workflows, or None without complete, consistent evidence."""
    try:
        summary = json.loads((folder / 'summary.json').read_text())
        report = json.loads((folder / 'report.json').read_text())
    except (OSError, ValueError, RecursionError):
        return None
    if not isinstance(summary, dict) or set(summary) != set(expected):
        return None
    if any(not isinstance(row, dict) or type(row.get('ok')) is not bool for row in summary.values()):
        return None
    failed = [name for name, row in summary.items() if not row['ok']]
    if report == {'status': 'FAIL' if failed else 'PASS', 'failed': failed}:
        return failed


class Run(unittest.TestCase):
    def run_all(self, names, jobs, out=None):
        out = out or Path(self.enterContext(tempfile.TemporaryDirectory())) / 'out'
        printed = io.StringIO()
        with contextlib.redirect_stdout(printed):
            status = agent_runner.run(names, workflow, sweep, types.SimpleNamespace(jobs=jobs), out)
        lines = [line.partition(' ') for line in printed.getvalue().splitlines()]
        summary = json.loads((out / 'summary.json').read_text())
        self.assertEqual(list(summary), names)
        self.assertEqual({name: json.loads(payload) for name, _, payload in lines}, summary)
        self.assertEqual(json.loads((out / 'report.json').read_text()), agent_runner.report(summary))
        self.assertEqual(agent_results(out, names), [n for n in names if not summary[n]['ok']])
        return status, out, summary

    def ran(self, out, name):
        return json.loads((out / name / 'ran').read_text())

    def pid(self, out, name, what):
        return int((out / name / what).read_text())

    def test_one_at_a_time_in_order_each_in_its_own_base_and_process(self):
        names = ['slow', 'bad', 'good']
        status, out, summary = self.run_all(names, 1)
        self.assertEqual(status, 1)
        self.assertEqual({name: row.get('base') for name, row in summary.items()}, {n: str(out / n) for n in names})
        self.assertEqual(agent_runner.report(summary), {'status': 'FAIL', 'failed': ['bad']})
        runs = [self.ran(out, name) for name in names]
        self.assertTrue(all(a['ended'] <= b['started'] for a, b in zip(runs, runs[1:])), 'each after the last')
        pids = {r['pid'] for r in runs}
        self.assertEqual(len(pids), len(names))
        self.assertNotIn(os.getpid(), pids)

    def test_several_at_once_keep_the_order_asked_for(self):
        names = ['slow-a', 'slow-b', 'bad', 'good']
        status, out, summary = self.run_all(names, 2)
        self.assertEqual(status, 1)
        self.assertEqual(agent_runner.report(summary), {'status': 'FAIL', 'failed': ['bad']})
        a, b = self.ran(out, 'slow-a'), self.ran(out, 'slow-b')
        self.assertLess(max(a['started'], b['started']), min(a['ended'], b['ended']), 'the slow two overlapped')

    def test_a_crash_fails_only_its_workflow_and_leaves_nothing(self):
        names = ['waits', 'dies', 'good']
        status, out, summary = self.run_all(names, 3)
        self.assertEqual(status, 1)
        # Its sibling ran on past the crash and passed.
        self.assertEqual(summary['waits'], {'ok': True, 'outlived_the_crash': True})
        self.assertIs(summary['good']['ok'], True)
        dies = summary['dies']
        self.assertIs(dies['ok'], False)
        self.assertIn('exit code 3', dies['error'])
        in_session, detached = self.pid(out, 'dies', 'in-session'), self.pid(out, 'dies', 'detached')
        self.assertEqual(sorted(dies['outlived']), sorted([in_session, detached]))
        self.assertFalse(alive(in_session) or alive(detached), 'nothing it started outlives run()')

    def test_a_failed_exit_fails_its_workflow_whatever_it_wrote(self):
        status, out, summary = self.run_all(['exits-3', 'good'], 2)
        self.assertEqual(status, 1)
        self.assertEqual(summary['exits-3'], {'ok': False, 'base': str(out / 'exits-3'), 'exit_code': 3})
        self.assertEqual(agent_runner.report(summary), {'status': 'FAIL', 'failed': ['exits-3']})

    def test_a_workflow_starting_while_another_is_cleaned_up(self):
        # The first to end is held in its cleanup, unreaped, while the next
        # starts in the freed place; both end cleanly, nothing left.
        out = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'out'
        real, held = agent_runner.end_group, []

        def end_group(pgid):
            if pgid == self.ran(out, 'good')['pid']:
                held.append(time.time())
                (out / 'cleaning').touch()
                until((out / 'during-cleanup' / 'ran').exists)
                held.append(time.time())
            return real(pgid)

        with mock.patch.object(agent_runner, 'end_group', end_group):
            status, out, summary = self.run_all(['good', 'wait-cleanup', 'during-cleanup'], 2, out)
        self.assertEqual(status, 0, summary)
        self.assertTrue(all(row['ok'] and 'outlived' not in row for row in summary.values()), summary)
        started = self.ran(out, 'during-cleanup')['started']
        self.assertLess(held[0], started)
        self.assertLess(started, held[1])
        self.assertFalse(any(alive(self.ran(out, name)['pid']) for name in summary))

    def test_a_workflow_named_twice_is_refused(self):
        out = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'out'
        with self.assertRaisesRegex(ValueError, 'good'):
            agent_runner.run(['good', 'slow', 'good'], workflow, sweep, types.SimpleNamespace(jobs=2), out)
        self.assertFalse(out.exists())

    def test_a_process_left_behind_fails_its_workflow(self):
        status, out, summary = self.run_all(['leaves', 'good'], 2)
        self.assertEqual(status, 1)
        left = self.pid(out, 'leaves', 'in-session')
        self.assertEqual(summary['leaves']['outlived'], [left])
        self.assertIs(summary['leaves']['ok'], False)
        self.assertFalse(alive(left))
        self.assertNotIn('outlived', summary['good'])

    def test_non_boolean_ok_fails_while_explicit_skip_passes(self):
        status, _, summary = self.run_all(['ok-none', 'ok-zero', 'good'], 2)
        self.assertEqual(status, 1)
        self.assertIs(summary['ok-none']['ok'], False)
        self.assertIs(summary['ok-zero']['ok'], False)
        self.assertEqual(agent_runner.report(summary), {'status': 'FAIL', 'failed': ['ok-none', 'ok-zero']})
        out = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'skip'
        with contextlib.redirect_stdout(io.StringIO()):
            skip_status = agent_runner.run(['skipped', 'good'], workflow, sweep, types.SimpleNamespace(jobs=2), out)
        skip_summary = json.loads((out / 'summary.json').read_text())
        self.assertEqual(skip_status, 0)
        self.assertIsNone(skip_summary['skipped']['ok'])
        self.assertEqual(json.loads((out / 'report.json').read_text()),
                         {'status': 'PASS', 'failed': [], 'skipped': ['skipped']})
        self.assertEqual(agent_runner.report({'bad': {'ok': []}, 'raw': 'nope'}),
                         {'status': 'FAIL', 'failed': ['bad', 'raw']})
        self.assertEqual(agent_runner.report({'bare': {'skipped': 'bus'}}),
                         {'status': 'FAIL', 'failed': [], 'skipped': ['bare']})

    def test_a_run_that_only_skipped_did_not_pass(self):
        out = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'out'
        with contextlib.redirect_stdout(io.StringIO()):
            status = agent_runner.run(['skipped'], workflow, sweep, types.SimpleNamespace(jobs=1), out)
        self.assertEqual(status, 1)
        self.assertEqual(json.loads((out / 'report.json').read_text()),
                         {'status': 'FAIL', 'failed': [], 'skipped': ['skipped']})

    def test_all_passing(self):
        for jobs in (1, 3):
            status, out, _ = self.run_all(['good', 'slow'], jobs)
            self.assertEqual(status, 0)
            self.assertEqual(json.loads((out / 'report.json').read_text()), {'status': 'PASS', 'failed': []})

    def test_an_output_directory_must_be_new(self):
        out = Path(self.enterContext(tempfile.TemporaryDirectory()))
        with self.assertRaises(FileExistsError):
            agent_runner.run(['good'], workflow, sweep, types.SimpleNamespace(jobs=1), out)

    def test_jobs_from_the_environment(self):
        saved = os.environ.pop('ROMACS_AGENT_JOBS', None)
        try:
            self.assertEqual(agent_runner.default_jobs(), 2)
            os.environ['ROMACS_AGENT_JOBS'] = '1'
            self.assertEqual(agent_runner.default_jobs(), 1)
        finally:
            os.environ.pop('ROMACS_AGENT_JOBS', None)
            if saved is not None:
                os.environ['ROMACS_AGENT_JOBS'] = saved


if __name__ == '__main__':
    unittest.main()
