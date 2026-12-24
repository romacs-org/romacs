"""tools/lib/stage_usage.py: the figures survive a drop in memory, a missing
cgroup file and the end of the process that takes them."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

LIB = Path(__file__).resolve().parents[1] / 'lib'
sys.path.insert(0, str(LIB))
import stage_usage


class StageUsage(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.path = self.root / 'stages.json'

    def use(self, cpu, anon, total):
        (self.root / 'cpu.stat').write_text(f'usage_usec {cpu}\nuser_usec 1\n')
        (self.root / 'memory.stat').write_text(f'anon {anon}\nanon_thp 7\n')
        (self.root / 'memory.current').write_text(f'{total}\n')

    def wait_for(self, text):
        deadline = time.monotonic() + 20
        while not self.path.exists() or text not in self.path.read_text():
            self.assertLess(time.monotonic(), deadline, 'no sample was recorded')
            time.sleep(0.01)

    def test_a_stage_keeps_its_own_cpu_and_the_peak_a_sample_saw(self):
        reported = []
        stages = stage_usage.Stages(self.path, reported.append, self.root)
        self.use(5_000_000, 100, 200)
        with mock.patch.object(stage_usage, 'INTERVAL', 0.01), stages('build'):
            self.use(6_000_000, 2 << 30, 3 << 30)
            self.wait_for('"peak_anon_bytes": %d' % (2 << 30))
            self.wait_for('"peak_total_bytes": %d' % (3 << 30))
            self.use(9_000_000, 100, 200)
        with stages('tests'):
            pass
        build, tests = json.loads(self.path.read_text())
        self.assertEqual((build['cpu_seconds'], build['peak_anon_bytes'], build['peak_total_bytes']),
                         (4.0, 2 << 30, 3 << 30))
        self.assertEqual((tests['cpu_seconds'], tests['peak_anon_bytes']), (0.0, 100))
        self.assertIn('4s CPU, peak 2.0 GiB anonymous, 3.0 GiB total', reported[0])

    def test_figures_a_cgroup_does_not_give_are_null(self):
        self.use('', 'x', 'max')
        for cgroup in (self.root / 'absent', self.root):
            with self.subTest(cgroup=cgroup):
                with stage_usage.Stages(self.path, lambda line: None, cgroup)('build'):
                    pass
                build, = json.loads(self.path.read_text())
                self.assertEqual([build[name] for name in ('cpu_seconds', 'peak_anon_bytes', 'peak_total_bytes')],
                                 [None] * 3)
                self.assertTrue(build['ended'])

    def test_failed_writes_leave_the_stage_its_own_exception(self):
        directory = self.root / 'run'
        self.path = directory / 'stages.json'
        stages = stage_usage.Stages(self.path, lambda line: None, self.root)
        with mock.patch.object(stage_usage, 'INTERVAL', 0.01), \
             self.assertRaisesRegex(KeyError, 'from the stage'), stages('build'):
            directory.mkdir()  # The first write failed; a later sample succeeds.
            self.wait_for('"ended": false')
            directory.rename(self.root / 'gone')  # The last one fails too.
            raise KeyError('from the stage')

    def test_a_run_killed_in_a_stage_leaves_its_figures(self):
        self.use(0, 1, 2)
        self.path.write_text('')
        script = ('import pathlib, stage_usage, sys, time\n'
                  'stage_usage.INTERVAL = 0.01\n'
                  'root = pathlib.Path(sys.argv[1])\n'
                  'with stage_usage.Stages(root / "stages.json", print, root)("tests"):\n'
                  '    (root / "memory.current").write_text("9")\n'
                  '    time.sleep(60)\n')
        with subprocess.Popen([sys.executable, '-B', '-c', script, str(self.root)], cwd=LIB) as run:
            try:
                self.wait_for('"peak_total_bytes": 9')
            finally:
                run.terminate()
        tests, = json.loads(self.path.read_text())
        self.assertEqual((tests['ended'], tests['peak_total_bytes']), (False, 9))


if __name__ == '__main__':
    unittest.main()
