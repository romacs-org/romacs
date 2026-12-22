#!/usr/bin/env python3
"""A stalled disk and the rest of the editor: does another buffer stay live?

Romacs runs in its own headless compositor (parity_live.py) with a file
system of this harness's mounted beside its work directory (slow_disk.py),
which stops answering for STALL seconds from the first call that asks it
anything.  A key in buffer A runs a command that makes one file call there
(SCENARIOS).  Each scenario runs twice, on names of its own:

  other-buffer  once the call waits, keys go to buffer B, type there and come
                back to A.  PASS: the typed character is in a frame Romacs
                submits within LIMIT of its key, before the disk is back.
  quit          once the call waits, C-g.  PASS: the command ends, by `quit',
                within LIMIT of it.

Neither verdict is given unless the disk held the call for its whole stall
and, where the command did not quit, the command waited for it: a run whose
stall reached nothing is an error, not a pass.

  attribution   every stall of the evaluator thread that the disk caused is
                put down by the stall record's `blocked_by' to the call that
                waited (WAITS_IN), nine tenths of the stall or more.

EXPECTED_FAILURES names each verdict known to fail, and why.  Such a case
still runs and is reported `known-failure'; the harness fails if it passes,
so whoever fixes one deletes its entry here, and if any other case fails.

Needs /dev/fuse and fusermount3.  Without them, or refused the mount, it
stops with status 2: incomplete, not passed.  About two minutes; runs of one
--scenario each may go side by side.

usage: slow_disk_live.py --binary BIN --output DIR [--scenario NAME]...
"""
import argparse
import json
import os
from pathlib import Path
import signal
import sys
import time

from parity_live import C, K, TOOLS, lisp_string, plist, private_tree, romacs_engine, wait
import parity_live
from scene_helpers import scene_rows
import slow_disk

STALL = 5
LIMIT = 1
# The part of a stall the stall record must put down to file calls.
ATTRIBUTED = .9
# Each scenario's one call, on FILE, a file under the mount, or DIR, its directory.
# `directory-files' waits on a worker thread while its command parks.  `menu'
# and `after-prompt' make the same call from a floating menu's command, and
# after a prompt that itself waited.
# `load' looks a file up and reads it as Lisp.
SCENARIOS = {
    'find-file': '(find-file FILE)',
    'directory-files': '(directory-files DIR)',
    'file-exists-p': '(file-exists-p FILE)',
    'file-name-case-insensitive-p': '(file-name-case-insensitive-p FILE)',
    'insert-file-contents': '(insert-file-contents FILE)',
    'load': '(load FILE nil t t)',
    'menu': '(directory-files DIR)',
    'after-prompt': '(progn (minibuffer-with-setup-hook (lambda () (sleep-for .05)) (read-string "Slow: ")) (directory-files DIR))',
}
# What starts a scenario's command, when F5 alone does not: its keys, and
# the text on screen before the last of them.
STARTS = {'menu': (K('F8'), 'Run the call', ['a']), 'after-prompt': (K('F5'), 'Slow: ', K('Return'))}
# The call each waits in where it waits on the evaluator, as `blocked_by' names it.
WAITS_IN = {'find-file': 'entry-type', 'file-exists-p': 'access', 'file-name-case-insensitive-p': 'entry-type',
            'insert-file-contents': 'open', 'load': 'probe',
            **dict.fromkeys(('directory-files', 'menu', 'after-prompt'), 'opendir')}
VERDICTS = ('other-buffer', 'quit', 'attribution')
ON_EVALUATOR = 'the call waits on the evaluator thread'
EXPECTED_FAILURES = {
    (name, verdict): ON_EVALUATOR
    for name in ('find-file', 'file-exists-p', 'file-name-case-insensitive-p', 'insert-file-contents', 'load')
    for verdict in ('other-buffer', 'quit')
}

INIT = ''';; -*- lexical-binding: t -*-
(setq inhibit-startup-screen t initial-scratch-message nil create-lockfiles nil auto-save-default nil)
(defvar slow-disk-form nil "What the command under test evaluates.")
(defvar slow-disk-run nil "How the last run went: (OUTCOME START END).")
(defun slow-disk-command ()
  (interactive)
  (let ((start (float-time)) (outcome 'escaped))
    (setq slow-disk-run nil)
    (unwind-protect
        (condition-case err
            (progn (eval slow-disk-form t) (setq outcome 'finished))
          (quit (setq outcome 'quit) (signal 'quit (cdr err)))
          (error (setq outcome 'error) (signal (car err) (cdr err))))
      (setq slow-disk-run (list outcome start (float-time))))))
(defun slow-disk-to-a () (interactive) (switch-to-buffer "slow-a"))
(defun slow-disk-to-b () (interactive) (switch-to-buffer "slow-b"))
(global-set-key [f5] #'slow-disk-command)
(global-set-key [f6] #'slow-disk-to-a)
(global-set-key [f7] #'slow-disk-to-b)
(require 'romacs-popup)
(defun slow-disk-menu ()
  "Show a floating menu whose `a' runs the command, the menu's window selected."
  (interactive)
  (with-current-buffer (get-buffer-create " *slow-menu*")
    (erase-buffer)
    (insert "a  Run the call")
    (use-local-map (make-sparse-keymap))
    (local-set-key "a" #'slow-disk-command)
    (romacs-popup-show 'panel (current-buffer) :columns 24)
    (romacs-popup-take-keys (current-buffer))))
(global-set-key [f8] #'slow-disk-menu)
(defun slow-disk-prepare (form)
  (romacs-popup-dismiss)
  (dolist (buffer (buffer-list)) (when (buffer-file-name buffer) (kill-buffer buffer)))
  (dolist (name '("slow-a" "slow-b"))
    (with-current-buffer (get-buffer-create name)
      (fundamental-mode) (erase-buffer) (insert name ": ")))
  (setq slow-disk-form form slow-disk-run nil)
  (slow-disk-to-a)
  t)
(load {probe} nil t)
(with-temp-file (expand-file-name "alive" parity-probe-dir) (insert (number-to-string (float-time))))
'''


def files():
    """The mount's files: a directory of its own for each run, so no run
    finds what another left in a cache."""
    return {f'{name}-{run}/{file}': b';; on the slow disk\n'
            for name in SCENARIOS for run in ('other-buffer', 'quit') for file in ('file.txt', 'second', 'third')}


class Session:
    """The editor, its disk, and what it wrote to stderr since last read."""

    def __init__(self, engine, disk):
        self.engine, self.disk = engine, disk
        self.log = (engine.root / 'engine.log').open('rb')
        self.partial, self.shown, self.stalls, self.blocks = b'', [], [], {}

    def read(self):
        """Take the stall records and the last frame's rows from the log."""
        *lines, self.partial = (self.partial + self.log.read()).split(b'\n')
        scene = None
        for line in lines:
            if line.startswith(b'romacs-stall: '):
                self.stalls.append(json.loads(line.removeprefix(b'romacs-stall: ')))
            elif line.startswith(b'{') and b'"submitted-scene"' in line:
                scene = line
        if scene:
            self.shown = scene_rows(json.loads(scene))

    def shows(self, row, timeout):
        """When a submitted frame shows ROW; None after TIMEOUT."""
        end = time.time() + timeout
        while time.time() < end:
            self.read()
            if any(row in shown for shown in self.shown):
                return time.time()
            time.sleep(.005)
        return None

    def begin(self, name, run):
        """Start NAME's command with the disk about to stall; when its call
        arrived there, and the request it made."""
        file = self.disk.mount / f'{name}-{run}' / 'file.txt'
        form = (SCENARIOS[name].replace('FILE', lisp_string(str(file))).replace('DIR', lisp_string(str(file.parent))))
        self.engine.ask(f"(slow-disk-prepare '{form})")
        assert self.shows('slow-a: ', 10), 'buffer A is not on screen'
        self.read()
        self.stalls = []
        self.blocks = self.block_counts()
        first, prompt, last = STARTS.get(name, (None, None, K('F5')))
        if first:
            self.engine.keys(first)
            assert self.shows(prompt, 10), f'{prompt!r} is not on screen'
        self.disk.stall(STALL)
        self.engine.keys(last)
        wait(lambda: self.disk.requests, 10, f'{name} to reach the disk', self.engine.process, .002)
        request = self.disk.requests[0]
        time.sleep(.3)
        return request

    def block_counts(self):
        """The waits and calls Romacs counts as made in place, by what and why."""
        counts = self.engine.ask('(mapcar (lambda (c) (list (format "%s" (car c)) (cdr c))) (romacs-turn-blocks))', timeout=4 * STALL)
        return {str(site): n for site, n in counts or []}

    def blocked(self):
        """Those counted since the scenario began."""
        return {site: n - self.blocks.get(site, 0) for site, n in self.block_counts().items() if n > self.blocks.get(site, 0)}

    def finish(self):
        """Once the disk is back: how the command went (outcome, seconds, end)."""
        self.disk.release()
        run = wait(lambda: self.engine.ask('slow-disk-run', timeout=4 * STALL), 20, 'the command to end', self.engine.process, .05)
        outcome, start, end = run
        return str(outcome), end - start, end


def unfit(request, outcome, seconds):
    """Why the run shows nothing: its command neither finished nor quit, or
    the stall held its call or its command for less than the window."""
    if outcome not in ('finished', 'quit'):
        return f'the command ended by {outcome}'
    held = request.get('seconds', 0) >= STALL * .9 and (outcome == 'quit' or seconds >= STALL * .9)
    return None if held else 'the stall did not hold the command'


def other_buffer(session, name):
    request = session.begin(name, 'other-buffer')
    back = request['arrived'] + STALL
    session.engine.keys(K('F7'))
    typed = time.time()
    session.engine.keys(['z'])
    seen = session.shows('slow-b: z', 2 * STALL)
    session.engine.keys(K('F6'))
    returned = session.shows('slow-a: ', 2 * STALL)
    outcome, seconds, _ = session.finish()
    result = {'key_to_frame_ms': seen and round((seen - typed) * 1000), 'returned_to_a': returned is not None,
              'before_disk_back': bool(seen and seen < back), 'command': outcome, 'command_s': round(seconds, 2)}
    result['pass'] = bool(seen and returned and seen - typed < LIMIT and seen < back)
    return request, unfit(request, outcome, seconds), result


def quit_run(session, name):
    request = session.begin(name, 'quit')
    pressed = time.time()
    session.engine.keys(C('g'))
    wait(lambda: 'seconds' in request, 2 * STALL, 'the disk to come back', session.engine.process)
    outcome, seconds, end = session.finish()
    result = {'quit_ms': round((end - pressed) * 1000), 'command': outcome, 'command_s': round(seconds, 2)}
    result['pass'] = outcome == 'quit' and end - pressed < LIMIT
    return request, unfit(request, outcome, seconds), result


def attribution(session, name, arrived):
    """What the stall records put down to NAME's call: the evaluator's stalls that
    ended after the call ARRIVED at the disk, long enough to be the disk's.
    An earlier stall's record can come later than it (startup's does)."""
    time.sleep(.8)  # a record waits half a second for the key it kept waiting
    session.read()
    disk = [s for s in session.stalls if not s.get('ongoing') and s['t'] > arrived and s['ms'] >= STALL * 500]
    rows = [{'ms': s['ms'], 'cpu_ms': s.get('cpu_ms'), 'blocked_ms': s.get('blocked_ms'),
             'top': sorted(s.get('blocked_by', []), key=lambda call: -call[3])[:3],
             'state': sorted({f"{i.get('state')}/{i.get('wchan')}" for i in s.get('sample_info', []) if i.get('state')})} for s in disk]
    return {'stalls': rows, 'pass': all(named_ms(s, WAITS_IN[name]) >= ATTRIBUTED * s['ms'] for s in disk)}


def named_ms(stall, api):
    """The milliseconds of STALL its record puts down to API."""
    return sum(ms for called, _, _, ms in stall.get('blocked_by', []) if called == api)


def scenario(session, name):
    """NAME's verdicts, and which thread each run's call waited on."""
    results = {}
    attributed = {'stalls': [], 'pass': True}
    for verdict, run in (('other-buffer', other_buffer), ('quit', quit_run)):
        request, error, result = run(session, name)
        seen = attribution(session, name, request['arrived'])
        attributed = {'stalls': attributed['stalls'] + seen['stalls'], 'pass': attributed['pass'] and seen['pass']}
        results[verdict] = {**result, 'in_place': session.blocked(), 'waited': f"{request['op']} on {request['name']}", 'disk_held_s': request.get('seconds')}
        if error:
            results[verdict]['error'] = error
        elif verdict == 'other-buffer' and not result['pass'] and not seen['stalls']:
            results[verdict]['error'] = 'frozen, yet no stall record'
    results['attribution'] = attributed
    return results


def judge(name, verdict, result):
    """RESULT's status against EXPECTED_FAILURES."""
    known = EXPECTED_FAILURES.get((name, verdict))
    if 'error' in result:
        return 'error'
    if result['pass']:
        return 'unexpected-pass' if known else 'pass'
    return 'known-failure' if known else 'fail'


def report_line(name, verdict, result):
    detail = {key: value for key, value in result.items() if key not in ('pass', 'status')}
    print(f"{result['status']:16} {name:30} {verdict:13} {json.dumps(detail)}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--binary', required=True)
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--work', default=os.environ.get('TMPDIR', '/tmp'))
    parser.add_argument('--tools', default=TOOLS)
    parser.add_argument('--scenario', action='append', choices=SCENARIOS)
    parser.add_argument('--timeout', type=float, default=60)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    missing = slow_disk.available()
    if missing:
        print(f'SLOW-DISK-LIVE INCOMPLETE: {missing}')
        return 2
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    root, home, env = private_tree('romacs', Path(args.work), args.tools)
    report = {'binary': args.binary, 'root': str(root), 'stall_s': STALL, 'limit_s': LIMIT, 'scenarios': {}}
    try:
        disk = slow_disk.SlowDisk(root / 'slow', files())
    except slow_disk.Unavailable as refused:
        print(f'SLOW-DISK-LIVE INCOMPLETE: {refused}')
        return 2
    engine = None
    try:
        init = INIT.replace('{probe}', lisp_string(str(parity_live.PROBE)))
        engine = romacs_engine(args.binary, root, home, env, init, None, args.timeout, args.tools,
                               args=['--trace-scene'], wait_ready=True)
        session = Session(engine, disk)
        for name in args.scenario or SCENARIOS:
            results = report['scenarios'][name] = scenario(session, name)
            for verdict in VERDICTS:
                results[verdict]['status'] = judge(name, verdict, results[verdict])
                report_line(name, verdict, results[verdict])
    finally:
        disk.release()
        if engine:
            engine.stop()
        disk.close()
        statuses = [r['status'] for results in report['scenarios'].values() for r in results.values() if 'status' in r]
        report['pass'] = bool(statuses) and set(statuses) <= {'pass', 'known-failure'}
        (args.output / 'report.json').write_text(json.dumps(report, indent=1) + '\n')
    for (name, verdict), why in EXPECTED_FAILURES.items():
        if report['scenarios'].get(name, {}).get(verdict, {}).get('status') == 'unexpected-pass':
            print(f'{name} {verdict} passes now: delete it from EXPECTED_FAILURES ({why})')
    print('SLOW-DISK-LIVE', 'PASS' if report['pass'] else 'FAIL', {s: statuses.count(s) for s in sorted(set(statuses))})
    return 0 if report['pass'] else 1


if __name__ == '__main__':
    sys.exit(main())
