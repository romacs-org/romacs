#!/usr/bin/env python3
"""Let a competing turn in at every wait of an operation, and check that the
result is one that running the two in some order gives.

Each pair in turn_stress/pairs.el runs in a private headless session
(tools/romacs-headless). Prints one JSON object: for each pair its waits and
the violations, each with the number and place of the wait that shows it.
Exits 1 on a violation, or where a pair is untested: it never waits and is not
said to be atomic, it fails with no rival, or the second operation got no turn of its own at a wait.

  turn_stress_live.py                     every pair, this checkout's Lisp
  turn_stress_live.py --pair 'dired: '    the pairs whose name has the text
  turn_stress_live.py --load FILE         with FILE loaded first: a planted bug
"""
import argparse
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
HEADLESS = [sys.executable, str(ROOT / 'tools/romacs-headless')]


def headless(command, session, *args):
    done = subprocess.run([*HEADLESS, command, '--id', session, *map(str, args)], capture_output=True, text=True, check=False)
    if done.returncode:
        raise SystemExit(f'romacs-headless {command}: {done.stderr.strip()}')
    return json.loads(done.stdout)


def start_form(pair, loads):
    files = ' '.join(f'(load {json.dumps(str(path))} nil t)' for path in
                     (HERE / 'turn_stress/turn-stress.el', HERE / 'turn_stress/pairs.el', *loads))
    return (f'(progn {files} (turn-stress-start (cl-remove-if-not (lambda (pair) (string-search {json.dumps(pair)} (car pair)))'
            ' turn-stress-pairs)) t)')


def results_form(path):
    """Write the results to PATH as JSON once there are all of them; the state of a pair stays printed Lisp."""
    return f'''(when (eq (car turn-stress-results) 'done)
      (let ((text (lambda (value) (prin1-to-string value))))
        (write-region
         (json-serialize
          (vconcat (mapcar (lambda (r)
                             (list :pair (plist-get r :pair) :waits (plist-get r :waits)
                                   :right (vconcat (mapcar text (plist-get r :right)))
                                   :untested (vconcat (mapcar text (plist-get r :untested)))
                                   :violations (vconcat (mapcar (lambda (v) (list :wait (plist-get v :wait)
                                                                                  :at (funcall text (plist-get v :at))
                                                                                  :outcome (funcall text (plist-get v :outcome))))
                                                                (plist-get r :violations)))))
                           (reverse (cdr turn-stress-results)))))
         nil {json.dumps(str(path))} nil 'silent)))'''


def check(session, pair, loads, seconds):
    headless('eval', session, start_form(pair, loads))
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory) / 'results.json'
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            headless('eval', session, results_form(path))
            if path.exists():
                return json.loads(path.read_text())
            time.sleep(0.5)
    raise SystemExit(f'the pairs did not end in {seconds} s: {headless("eval", session, "turn-stress-results")["result"]}')


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--binary', help='the romacs-vm-gui to run (default: the installed one)')
    parser.add_argument('--pair', default='', help='check only pairs whose name has this text')
    parser.add_argument('--load', type=Path, action='append', default=[], help='Lisp to load after the pairs')
    parser.add_argument('--seconds', type=float, default=120, help='the longest the pairs may take')
    args = parser.parse_args()
    session = f'turns{os.getpid()}'
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    try:
        headless('start', session, '--worktree', ROOT, *(['--binary', args.binary] if args.binary else []))
        pairs = check(session, args.pair, [path.resolve() for path in args.load], args.seconds)
    finally:
        headless('stop', session)
    ok = bool(pairs) and not any(pair['violations'] or pair['untested'] for pair in pairs)
    print(json.dumps({'ok': ok, 'pairs': pairs}, indent=1))
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
