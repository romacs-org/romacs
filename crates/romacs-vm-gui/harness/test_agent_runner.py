"""agent_runner: workflows one at a time or several at once, each in its own
base, their results in the order asked for, and the files Forge reads."""
import contextlib
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import time
import types
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import agent_runner  # noqa: E402


def workflow(args, name, base):
    """A workflow for the tests: NAME says how it ends."""
    base.mkdir()
    started = time.time()
    if name.startswith('slow'):
        time.sleep(1.0)
    if name == 'dies':
        os._exit(3)
    (base / 'ran').write_text(json.dumps({'pid': os.getpid(), 'started': started, 'ended': time.time()}))
    return {'ok': not name.startswith('bad'), 'base': str(base)}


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
    def run_all(self, names, jobs):
        out = Path(self.enterContext(tempfile.TemporaryDirectory()))
        printed = io.StringIO()
        with contextlib.redirect_stdout(printed):
            status = agent_runner.run(names, workflow, types.SimpleNamespace(jobs=jobs), out)
        lines = [line.partition(' ') for line in printed.getvalue().splitlines()]
        return status, out, {name: json.loads(payload) for name, _, payload in lines}

    def ran(self, out, name):
        return json.loads((out / name / 'ran').read_text())

    def test_one_at_a_time_in_order_each_in_its_own_base(self):
        names = ['slow', 'bad', 'good']
        status, out, printed = self.run_all(names, 1)
        self.assertEqual(status, 1)
        summary = json.loads((out / 'summary.json').read_text())
        self.assertEqual(list(summary), names)
        self.assertEqual(printed, summary)
        self.assertEqual({name: row['base'] for name, row in summary.items()}, {n: str(out / n) for n in names})
        self.assertEqual(json.loads((out / 'report.json').read_text()), {'status': 'FAIL', 'failed': ['bad']})
        self.assertEqual(agent_results(out, names), ['bad'])
        # Each after the last, in this process.
        runs = [self.ran(out, name) for name in names]
        self.assertTrue(all(a['ended'] <= b['started'] for a, b in zip(runs, runs[1:])))
        self.assertEqual({r['pid'] for r in runs}, {os.getpid()})

    def test_several_at_once_keep_the_order_asked_for(self):
        names = ['slow-a', 'slow-b', 'bad', 'good']
        status, out, printed = self.run_all(names, 2)
        self.assertEqual(status, 1)
        summary = json.loads((out / 'summary.json').read_text())
        self.assertEqual(list(summary), names)
        self.assertEqual(printed, summary)
        # The quick ones end first, and print as they end.
        self.assertEqual(json.loads((out / 'report.json').read_text()), {'status': 'FAIL', 'failed': ['bad']})
        self.assertEqual(agent_results(out, names), ['bad'])
        a, b = self.ran(out, 'slow-a'), self.ran(out, 'slow-b')
        self.assertLess(max(a['started'], b['started']), min(a['ended'], b['ended']), 'the slow two overlapped')
        pids = {self.ran(out, name)['pid'] for name in names}
        self.assertEqual(len(pids), len(names), 'each in a process of its own')
        self.assertNotIn(os.getpid(), pids)

    def test_a_process_that_dies_fails_its_workflow(self):
        # Its pool is broken then: workflows still pending fail with it.
        names = ['good', 'dies', 'slow']
        status, out, printed = self.run_all(names, 2)
        self.assertEqual(status, 1)
        summary = json.loads((out / 'summary.json').read_text())
        self.assertEqual(list(summary), names)
        self.assertIs(summary['dies']['ok'], False)
        self.assertIn('error', summary['dies'])
        self.assertIs(summary['good']['ok'], True)
        self.assertEqual(agent_results(out, names), [n for n in names if not summary[n]['ok']])

    def test_all_passing(self):
        for jobs in (1, 3):
            status, out, _ = self.run_all(['good', 'slow'], jobs)
            self.assertEqual(status, 0)
            self.assertEqual(json.loads((out / 'report.json').read_text()), {'status': 'PASS', 'failed': []})
            self.assertEqual(agent_results(out, ['good', 'slow']), [])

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
