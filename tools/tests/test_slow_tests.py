"""tools/slow-tests: a test over the budget is listed until it states a reason,
from either kind of record, and no wall time fails the tool."""
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / 'tools/slow-tests'
sys.dont_write_bytecode = True
loader = SourceFileLoader('slow_tests', str(TOOL))
slow = module_from_spec(spec_from_loader(loader.name, loader))
loader.exec_module(slow)

JUNIT = '''<?xml version="1.0"?><testsuites><testsuite name="romacs-vm::all">
<testcase name="a::quick" time="0.5"/><testcase name="a::slow" time="42.0"/>
<testcase name="a::left" time="0"><skipped/></testcase></testsuite></testsuites>'''
GATE = '''{"type":"suite","event":"started","test_count":2}
{"type":"test","event":"started","name":"romacs-vm::all$a::slow"}
{"type":"test","event":"failed","name":"romacs-vm::all$a::quick","exec_time":0.5}
{"type":"test","event":"ok","name":"romacs-vm::all$a::slow","exec_time":42.0}
'''


class SlowTests(unittest.TestCase):
    def test_both_records_give_the_same_rows(self):
        rows = [(0.5, 'romacs-vm::all', 'a::quick'), (42.0, 'romacs-vm::all', 'a::slow')]
        self.assertEqual(slow.junit_tests(JUNIT), rows)
        self.assertEqual(slow.gate_tests(GATE), rows)

    def reason(self, source, config=''):
        with tempfile.TemporaryDirectory() as tmp:
            for name, text in (('.config/nextest.toml', config), ('crates/romacs-vm/tests/a.rs', source)):
                Path(tmp, name).parent.mkdir(parents=True)
                Path(tmp, name).write_text(text)
            return slow.states_reason(Path(tmp), 'romacs-vm::all', 'a::slow')

    def test_a_reason_stands_directly_above_its_test_or_in_nextests_configuration(self):
        self.assertFalse(self.reason('#[test]\nfn slow() {}\n'))
        self.assertTrue(self.reason('// SLOW: boots GNU\n#[test]\nfn slow() {}\n'))
        self.assertFalse(self.reason('// SLOW:\n#[test]\nfn slow() {}\n'))
        self.assertFalse(self.reason('// SLOW: boots GNU\n#[test]\nfn other() {}\n\n#[test]\nfn slow() {}\n'))
        self.assertTrue(self.reason('#[test]\nfn slow() {}\n', "filter = 'test(/(^|::)(slow|z)$/)'"))
        self.assertFalse(self.reason('#[test]\nfn slow() {}\n', "filter = 'test(/slower/)'"))

    def test_a_slow_test_is_reported_and_fails_nothing(self):
        with tempfile.TemporaryDirectory() as tmp:
            run = lambda: subprocess.run([sys.executable, '-B', TOOL, tmp], capture_output=True, text=True)
            self.assertEqual(run().returncode, 2, 'no record')
            Path(tmp, 'junit.xml').write_text(JUNIT)
            done = run()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn('1 over 10 s with no stated reason', done.stdout)
        self.assertRegex(done.stdout, r'junit\.xml, written \d{4}-\d\d-\d\d \d\d:\d\d')


if __name__ == '__main__':
    unittest.main()
