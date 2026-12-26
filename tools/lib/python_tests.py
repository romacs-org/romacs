#!/usr/bin/env python3
"""Run the repository's Python unit tests: every tracked test file that no
other runner owns, each in a process of its own with a private HOME and
TMPDIR, in parallel.

A test file is a tracked `test_*.py', `test-*.py' or `*_test.py' that uses
unittest, outside the Lisp tree. One a Rust test or the Makefile
already runs is listed in ELSEWHERE with that runner, which must name it.
Every other one runs here, so a new test file cannot go unrun. A file
passes only when at least one test body ran (not skipped) and all passed.

Exit 0 when every file passed, 1 when one failed (or the ELSEWHERE list
disagrees with the tree), 2 when this runner could not do its own part
(git, a private directory, starting a test process): that proves nothing
about the tests.

usage: python_tests.py [--root DIR] [--jobs N] [--report FILE] [FILE ...]
"""
import argparse
import concurrent.futures
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
from typing import NamedTuple

NAME = re.compile(r'(^|/)(test_[^/]*|test-[^/]*|[^/]*_test)\.py$')
OUTSIDE = 'lisp/'
# Test files another runner owns: path -> the runner that names it.
ELSEWHERE = {
    'crates/romacs-vm-gui/harness/test_find_file_live.py': 'crates/romacs-vm-gui/tests/find_file.rs',
    'crates/romacs-vm-gui/harness/test_perkey_ab.py': 'crates/romacs-vm-gui/tests/perkey_verdicts.rs',
    'crates/romacs-vm-gui/harness/test_perkey_live.py': 'crates/romacs-vm-gui/tests/perkey_verdicts.rs',
    'crates/romacs-vm-gui/harness/test_scaling_live.py': 'crates/romacs-vm-gui/tests/scaling.rs',
    'tools/tests/test_module_ert.py': 'crates/romacs-vm-gui/tests/module_ert.rs',
}
# Runs the tests of the file argv[2] as `python -m unittest' does, and writes to argv[1] how many
# ran and whether any failed. A skipped test did not run, one with a skipped subtest did, and a file that
# cannot be loaded has a failure but no test.
CHILD = '''
import json, os, sys, unittest
report, name = sys.argv[1:]
sys.argv[1:], sys.path[0] = [name], os.getcwd()

class Result(unittest.TextTestResult):
    ran, current = 0, None

    def startTest(self, test):
        super().startTest(test)
        self.current = None if isinstance(test, unittest.loader._FailedTest) else test
        self.ran += self.current is not None

    def addSkip(self, test, reason):
        super().addSkip(test, reason)
        if test is self.current:
            self.ran, self.current = self.ran - 1, None

class Runner(unittest.TextTestRunner):
    resultclass = Result

result = unittest.main(None, argv=['python -m unittest', name], testRunner=Runner, exit=False).result
with open(report, 'w') as file:
    json.dump(dict(tests=result.ran, failed=not result.wasSuccessful()), file)
sys.exit(not result.wasSuccessful())
'''
EMPTY, LATE, UNSTARTED = 'no test ran', 'its time ran out', 'it could not run'


class Row(NamedTuple):
    """What came of one test file. OK is None when it could not be run at all: the runner's failure, not the test's."""
    path: str
    ok: bool | None
    seconds: float
    tail: str
    tests: int = 0  # Not skipped.
    why: str | None = None  # Why the file, or the rest of it, has no verdict.


def test_files(root):
    """The tracked unittest files under ROOT, as root-relative paths."""
    listed = [os.fsdecode(name) for name in
              subprocess.check_output(['git', '-C', str(root), 'ls-files', '-z']).split(b'\0')]
    return sorted(path for path in listed
                  if NAME.search(path) and not path.startswith(OUTSIDE)
                  and 'unittest' in (root / path).read_text(errors='replace'))


def unowned(root, files):
    """FILES no other runner owns; an ELSEWHERE entry whose file or runner
    is gone, or whose runner does not name it, is an error."""
    for path, runner in ELSEWHERE.items():
        runner_text = (root / runner).read_text() if (root / runner).is_file() else ''
        if path not in files or Path(path).stem not in runner_text:
            raise ValueError(f'{path}: listed as run by {runner}, which does not run it')
    return [path for path in files if path not in ELSEWHERE]


def command(path, report):
    """Run PATH's tests from its directory and leave their counts in REPORT."""
    return [sys.executable, '-B', '-c', CHILD, str(report), Path(path).name]


# What a hung test file takes, not what a quiet host does: gate_test.py
# runs 66 s on an idle host and 279 s at load 90.
HANG = 1800


def measure(root, path, timeout=HANG):
    """The Row of one test file."""
    started = time.monotonic()
    output, code, counts = None, None, {}
    try:
        with tempfile.TemporaryDirectory(prefix='pytest-') as private:
            home, tmp, report = (Path(private, name) for name in ('home', 'tmp', 'report.json'))
            home.mkdir(), tmp.mkdir()
            env = {**os.environ, 'HOME': str(home), 'TMPDIR': str(tmp),
                   'PYTHONDONTWRITEBYTECODE': '1'}
            try:
                done = subprocess.run(command(path, report), cwd=(root / path).parent, env=env, stdin=subprocess.DEVNULL,
                                      capture_output=True, text=True, errors='replace', timeout=timeout)
                output, code = done.stdout + done.stderr, done.returncode
                counts = json.loads(report.read_text()) if report.is_file() else {}
            except subprocess.TimeoutExpired:
                output, code = f'timed out after {timeout}s', LATE
            finally:
                subprocess.run(['chmod', '-R', 'u+w', private], check=False)
    except OSError as error:
        if code is None:  # the file never ran; a failure to clean up after it changes nothing
            return Row(path, None, time.monotonic() - started, f'could not run it: {error}', why=UNSTARTED)
    tests = counts.get('tests', 0)
    # A file that ended without its counts crashed, which is a failure.
    why = LATE if code == LATE else EMPTY if counts and not tests and not counts['failed'] else None
    return Row(path, code == 0 and tests > 0, time.monotonic() - started, '\n'.join(output.splitlines()[-15:]), tests, why)


def run(root, path):
    """(PATH, ok, seconds, output tail) of one test file."""
    return tuple(measure(root, path)[:4])


def run_all(root, files, jobs):
    """The Row of each of FILES, JOBS at a time; one no worker ran (the host
    gave no thread) is not run (ok None), every other one's verdict kept."""
    done = {}

    def one(path):
        done[path] = measure(root, path)
    try:
        with concurrent.futures.ThreadPoolExecutor(jobs) as pool:
            for path in files:
                pool.submit(one, path)
    except RuntimeError:
        pass  # no thread for the rest; what the started ones take is waited for
    return [done.get(path) or Row(path, None, 0.0, 'could not run it: no worker thread', why=UNSTARTED) for path in files]


def verdict(results):
    """The exit for RESULTS: a failed file outweighs one that could not run."""
    oks = [row[1] for row in results]
    return 1 if False in oks else 2 if None in oks else 0


def totals(rows):
    """(tests run, failed files, files without a verdict and why) of ROWS. A hang is both, an empty file only the last."""
    return (sum(row.tests for row in rows), [row.path for row in rows if row.ok is False and row.why != EMPTY],
            [f'{row.path}: {row.why}' for row in rows if row.why])


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    parser.add_argument('--root', default='.')
    parser.add_argument('--jobs', type=int, default=8)
    parser.add_argument('--report', type=Path, metavar='FILE', help='write the Row of each file there, as JSON')
    parser.add_argument('files', nargs='*', help='only these (root-relative) test files')
    args = parser.parse_args()
    root = Path(args.root).resolve()
    try:
        selected = args.files or unowned(root, test_files(root))
    except ValueError as error:
        print(f'python-tests: {error}', file=sys.stderr)
        return 1
    except (OSError, subprocess.CalledProcessError) as error:
        print(f'python-tests: could not list the test files: {error}', file=sys.stderr)
        return 2
    started = time.monotonic()
    results = run_all(root, selected, args.jobs)
    if args.report:
        args.report.write_text(json.dumps([row._asdict() for row in results]))
    failed = [r for r in results if not r.ok]
    for path, ok, seconds, tail, *_ in failed:
        print(f'python-tests: {"FAIL" if ok is False else "NOT RUN"} {path} ({seconds:.1f}s)\n{tail}',
              file=sys.stderr)
    slowest = max(results, key=lambda r: r[2], default=None)
    print(f'python-tests: {len(results) - len(failed)}/{len(results)} files passed in '
          f'{time.monotonic() - started:.1f}s'
          + (f' (slowest {slowest[0]} {slowest[2]:.1f}s)' if slowest else ''))
    return verdict(results)


if __name__ == '__main__':
    sys.exit(main())
