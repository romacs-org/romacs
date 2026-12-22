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

JOURNEYS are whole key sequences typed around one such call, each checked by
what the buffers hold once the disk is back: a key lands where it would had
the editor waited in place.

No verdict is given unless the disk held the call for its whole stall
and, where the command did not quit, the command waited for it: a run whose
stall reached nothing is an error, not a pass.

  attribution   every stall of the evaluator thread that the disk caused is
                put down by the stall record's `blocked_by' to the call that
                waited (WAITS_IN), nine tenths of the disk's delay or more.
                What else kept the stall going, a page fault on a loaded
                machine say, is no part of it.

EXPECTED_FAILURES names each verdict known to fail, and why.  Such a case
still runs and is reported `known-failure'; the harness fails if it passes,
so whoever fixes one deletes its entry here, and if any other case fails.

Needs /dev/fuse and fusermount3.  Without them, or refused the mount, it
stops with status 2: incomplete, not passed.  Its private tree goes when it
ends, however it does; a run that did not pass keeps the logs in DIR/logs.
About two minutes; runs of one
--scenario each may go side by side.

usage: slow_disk_live.py --binary BIN --output DIR [--scenario NAME]...
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import signal
import sys
import time

from parity_live import C, K, TOOLS, lisp_string, plist, private_tree, romacs_engine, wait
import parity_live
from scene_helpers import scene_rows
import slow_disk

STALL = 5
LIMIT = 1
# The part of the disk's delay the stall record must put down to the call.
ATTRIBUTED = .9
# Each scenario's one call, on FILE, a file under the mount, or DIR, its directory.
# `directory-files' waits on a worker thread while its command parks.
# `after-prompt' makes the same call after a prompt that itself waited, and
# `menu' from a floating menu's command, which waits in place.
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
# A journey: what sets it up, its keys up to the call (or the form that starts
# it), the keys typed during the wait, how the call's command ends, and what
# `slow-disk-state' says after it: buffer A, B and C's text, the selected
# window's buffer, and whether a menu shows.  Moving a day in the calendar
# makes the call (`calendar-move-hook').  A timer's `sit-for' runs all along:
# what it reads must not take a key from the command it is for.
OTHER_FRAME = ['-M', 'alt', '-k', 'Tab', '-m', 'alt']
JOURNEYS = {
    # A command that chose window B for the user and then waits in window C.
    'chosen-window': ('(slow-disk-windows)', [K('F10')], [['x']], 'finished', ('slow-a: ', 'slow-b: x', 'slow-c: ', 'slow-b', None)),
    # The calendar, moved, then reopened from buffer B: `q' closes it.
    'menu-reopened': (None, [K('F9'), C('f')], [K('F7'), K('F9'), ['q']], 'finished', ('slow-a: ', 'slow-b: ', 'slow-c: ', 'slow-b', None)),
    # C-g quits the wait and drops the keys typed so far: the calendar stays.
    'menu-reopened-quit': (None, [K('F9'), C('f')], [K('F7'), K('F9'), C('g'), ['z']], 'quit', ('slow-a: ', 'slow-b: ', 'slow-c: ', 'slow-a', True)),
    # The same, the user typing in another frame, on buffer C, in between.
    'menu-reopened-frames': ('(slow-disk-second-frame)', [K('F9'), C('f')], [K('F7'), OTHER_FRAME, ['x'], OTHER_FRAME, K('F9'), ['q']],
                             'finished', ('slow-a: ', 'slow-b: ', 'slow-c: x', 'slow-b', None)),
    # The same, a timer moving the calendar in between.
    'menu-reopened-timer': ('(setq slow-disk-later .15)', [K('F9'), C('f')], [K('F7'), K('F9'), ['q']],
                            'finished', ('slow-a: ', 'slow-b: ', 'slow-c: ', 'slow-b', None)),
    # A timer moves the calendar and waits; the calendar still takes its keys.
    'menu-behind-timer': (None, [K('F9'), '(run-at-time .1 nil #\'calendar-goto-today)'], [C('f'), ['q']],
                          'finished', ('slow-a: ', 'slow-b: ', 'slow-c: ', 'slow-a', None)),
    # A menu reopened while its command waits: `b' is its own.
    'menu-again': (None, [K('F8'), ['a']], [K('F8'), ['b']], 'finished', ('slow-a: ', 'slow-b: ', 'slow-c: b', 'slow-a', True)),
    # A command waits in window C, then writes there or moves point.  The next
    # one writes there too, over some seconds: a change it undoes takes only
    # its own text back, and one it keeps stays together.
    'change-undone': ('(slow-disk-windows t)', [K('F3')], [K('F2')], 'finished', ('slow-a: ', 'slow-b: ', 'slowx-c: ', 'slow-a', None)),
    'point-kept': ('(slow-disk-windows t)', [K('F4')], [K('F1')], 'finished', ('slow-a: 3/5', 'slow-b: ', 'slow-c: 12', 'slow-a', None)),
}
# The call each waits in where it waits on the evaluator, as `blocked_by' names it.
WAITS_IN = {'find-file': 'probe', 'file-exists-p': 'access', 'file-name-case-insensitive-p': 'entry-type',
            'insert-file-contents': 'open', 'load': 'probe',
            **dict.fromkeys(('directory-files', 'menu', 'after-prompt', *JOURNEYS), 'opendir')}
ON_EVALUATOR = 'the call waits on the evaluator thread'
EXPECTED_FAILURES = {
    (name, verdict): ON_EVALUATOR
    for name in ('find-file', 'file-exists-p', 'file-name-case-insensitive-p', 'insert-file-contents', 'load')
    for verdict in ('other-buffer', 'quit')
} | {('menu', verdict): "the command waits in the menu's window" for verdict in ('other-buffer', 'quit')}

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
    (local-set-key "b" (lambda () (interactive) (with-current-buffer "slow-c" (insert "b"))))
    (romacs-popup-show 'panel (current-buffer) :columns 24)
    (romacs-popup-take-keys (current-buffer))))
(global-set-key [f8] #'slow-disk-menu)
;; A journey's commands.
(defun slow-disk-chosen ()
  "Select window B for the user, then wait in window C."
  (interactive)
  (select-window (get-buffer-window "slow-b"))
  (with-selected-window (get-buffer-window "slow-c") (slow-disk-command)))
(global-set-key [f9] #'calendar)
(global-set-key [f10] #'slow-disk-chosen)
(defun slow-disk-write ()
  "Wait in window C, then write there."
  (interactive)
  (with-selected-window (get-buffer-window "slow-c") (slow-disk-command) (insert "x")))
(defun slow-disk-change-undone ()
  "Write in buffer C past the stall's end, then take it back."
  (interactive)
  (with-current-buffer "slow-c"
    (ignore-errors (atomic-change-group (insert "y") (sleep-for 6) (error "Undo it"))))
  (setq slow-disk-writes nil))
(defun slow-disk-look ()
  "Wait in window C, say in buffer A where its start and point are, move point."
  (interactive)
  (with-selected-window (get-buffer-window "slow-c")
    (slow-disk-command)
    (let ((seen (format "%d/%d" (window-start) (point)))) (with-current-buffer "slow-a" (insert seen)))
    (goto-char (point-min))))
(defun slow-disk-change-kept ()
  "Write twice at the end of buffer C, past the stall's end between."
  (interactive)
  (with-current-buffer "slow-c" (goto-char (point-max)) (insert "1") (sleep-for 6) (insert "2"))
  (setq slow-disk-writes nil))
(global-set-key [f1] #'slow-disk-change-kept)
(global-set-key [f2] #'slow-disk-change-undone)
(global-set-key [f3] #'slow-disk-write)
(global-set-key [f4] #'slow-disk-look)
(defvar slow-disk-writes nil "Non-nil until the command that writes buffer C past the stall ends.")
(defun slow-disk-windows (&optional writes)
  "Show buffers A, B and C in windows of their own, A's selected.
WRITES says that a command is to write buffer C past the stall's end."
  (setq slow-disk-writes writes)
  (slow-disk-to-a)
  (dolist (name '("slow-b" "slow-c")) (set-window-buffer (split-window) name))
  (let ((window (get-buffer-window "slow-c"))) (set-window-start window 3) (set-window-point window 5)))
(defvar slow-disk-timer nil "Reads input for a moment, over and over, in a journey.")
(defvar slow-disk-later nil "Seconds after the next move that a timer moves the calendar too, or nil.")
(defun slow-disk-moved ()
  (when slow-disk-later
    (run-at-time slow-disk-later nil #'calendar-goto-today)
    (setq slow-disk-later nil))
  ;; The run is the first move's.
  (if slow-disk-run (eval slow-disk-form t) (slow-disk-command)))
(defun slow-disk-second-frame ()
  "Show buffer C in a second frame, which takes the focus."
  (with-selected-frame (make-frame) (switch-to-buffer "slow-c"))
  t)
(defun slow-disk-state ()
  (list (mapcar (lambda (name) (with-current-buffer name (buffer-string))) '("slow-a" "slow-b" "slow-c"))
        (buffer-name (window-buffer (selected-window)))
        (and (seq-some (lambda (name) (when-let* ((window (get-buffer-window name t))) (frame-visible-p (window-frame window))))
                       '("Calendar" "*Calendar*" " *slow-menu*"))
             t)))
(defun slow-disk-focus ()
  "The buffer of the frame with the focus, for the harness."
  (when-let* ((frame (seq-find (lambda (f) (eq (frame-focus-state f) t)) (frame-list))))
    (buffer-name (window-buffer (frame-selected-window frame)))))
(defun slow-disk-prepare (form)
  (romacs-popup-dismiss)
  (delete-other-frames)
  (delete-other-windows)
  (setq slow-disk-later nil slow-disk-writes nil)
  (remove-hook 'calendar-move-hook #'slow-disk-moved)
  (when slow-disk-timer (cancel-timer slow-disk-timer))
  (dolist (buffer (buffer-list)) (when (buffer-file-name buffer) (kill-buffer buffer)))
  (dolist (name '("slow-a" "slow-b" "slow-c"))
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
            for name in (*SCENARIOS, *JOURNEYS) for run in ('other-buffer', 'quit', 'keys') for file in ('file.txt', 'second', 'third')}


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
        self.prepare(name, run, SCENARIOS[name])
        first, prompt, last = STARTS.get(name, (None, None, K('F5')))
        if first:
            self.engine.keys(first)
            assert self.shows(prompt, 10), f'{prompt!r} is not on screen'
        return self.stall_at(last, name)

    def prepare(self, name, run, call):
        """Buffer A on screen, and CALL on RUN's own files to be made."""
        file = self.disk.mount / f'{name}-{run}' / 'file.txt'
        form = call.replace('FILE', lisp_string(str(file))).replace('DIR', lisp_string(str(file.parent)))
        self.engine.ask(f"(slow-disk-prepare '{form})")
        assert self.shows('slow-a: ', 10), 'buffer A is not on screen'
        self.read()
        self.stalls = []
        self.blocks = self.block_counts()

    def stall_at(self, last, name):
        """Type LAST, whose command finds the disk stalled: its request."""
        self.disk.stall(STALL)
        if isinstance(last, str):
            self.engine.ask(last)
        else:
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


def journey(session, name):
    """NAME's keys typed around a stalled call, and where each went."""
    setup, opening, during, ending, (*texts, selected, shown) = JOURNEYS[name]
    ask, process = session.engine.ask, session.engine.process
    session.prepare(name, 'keys', '(directory-files DIR)')
    ask("(progn (setq slow-disk-timer (run-with-timer .1 .1 (lambda () (sit-for .01)))) t)")
    if setup:
        ask(setup)
    if 'frame' in (setup or ''):
        wait(lambda: ask('(slow-disk-focus)') == 'slow-c', 10, 'the second frame to take the focus', process, .05)
        session.engine.keys(OTHER_FRAME)
        wait(lambda: ask('(slow-disk-focus)') == 'slow-a', 10, 'the first frame to take the focus', process, .05)
    for keys in opening[:-1]:
        session.engine.keys(keys)
        wait(lambda: ask('(caddr (slow-disk-state))'), 10, 'the menu to show', process, .05)
    if opening[0] == K('F9'):
        ask("(add-hook 'calendar-move-hook #'slow-disk-moved)")
    request = session.stall_at(opening[-1], name)
    for keys in during:
        session.engine.keys(keys)
        time.sleep(.2)
    wait(lambda: 'seconds' in request, 2 * STALL, 'the disk to come back', process)
    outcome, seconds, _ = session.finish()
    wait(lambda: ask('(not (or (romacs-turn-waits) slow-disk-writes))', timeout=4 * STALL), 20, 'the commands to end', process, .05)
    time.sleep(.5)  # the keys typed behind them
    state = ask('(slow-disk-state)')
    result = {'state': state, 'command': outcome, 'command_s': round(seconds, 2), 'in_place': session.blocked(), 'disk_held_s': request.get('seconds')}
    result['pass'] = outcome == ending and state == [texts, selected, shown and 't']
    if error := unfit(request, outcome, seconds):
        result['error'] = error
    return {'keys': result, 'attribution': attribution(session, name, request['arrived'])}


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
    return {'stalls': rows, 'pass': all(attributed(s, WAITS_IN[name]) for s in disk)}


def attributed(stall, api):
    """Whether STALL's record puts the disk's delay down to API: the part
    of it that STALL covers, as a record can begin after the call did."""
    named = sum(ms for called, _, _, ms in stall.get('blocked_by', []) if called == api)
    return named >= ATTRIBUTED * min(stall['ms'], STALL * 1000)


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


def verdicts(report):
    return [result['status'] for results in report['scenarios'].values() for result in results.values() if 'status' in result]


def run(args, root, home, env, report):
    """The scenarios ARGS asks for, in the tree ROOT, into REPORT; nothing
    runs or is mounted there after."""
    engine, disk = None, slow_disk.SlowDisk(root / 'slow', files())
    try:
        init = INIT.replace('{probe}', lisp_string(str(parity_live.PROBE)))
        engine = romacs_engine(args.binary, root, home, env, init, None, args.timeout, args.tools,
                               args=['--trace-scene'], wait_ready=True)
        session = Session(engine, disk)
        for name in args.scenario or (*SCENARIOS, *JOURNEYS):
            results = report['scenarios'][name] = (journey if name in JOURNEYS else scenario)(session, name)
            for verdict in results:
                results[verdict]['status'] = judge(name, verdict, results[verdict])
                report_line(name, verdict, results[verdict])
        report['pass'] = set(verdicts(report)) <= {'pass', 'known-failure'}
    finally:
        uninterrupted()
        try:
            disk.release()
            if engine:
                engine.stop()
        finally:
            disk.close()
            (args.output / 'report.json').write_text(json.dumps(report, indent=1) + '\n')


def uninterrupted():
    """Let what ends the run finish: a second interrupt would leave the tree."""
    for number in (signal.SIGINT, signal.SIGTERM):
        signal.signal(number, signal.SIG_IGN)


def clear(root, logs):
    """Remove the run's tree ROOT, half a gigabyte, its logs moved to LOGS
    first if given."""
    uninterrupted()
    if logs:
        logs.mkdir(parents=True, exist_ok=True)
        for log in root.glob('*.log'):
            shutil.move(log, logs / log.name)
        print(f'logs kept in {logs}')
    if why := slow_disk.remove_tree(root):
        print(f'{root} is left: {why}')


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--binary', required=True)
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--work', default=os.environ.get('TMPDIR', '/tmp'))
    parser.add_argument('--tools', default=TOOLS)
    parser.add_argument('--scenario', action='append', choices=(*SCENARIOS, *JOURNEYS))
    parser.add_argument('--timeout', type=float, default=60)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    missing = slow_disk.available()
    if missing:
        print(f'SLOW-DISK-LIVE INCOMPLETE: {missing}')
        return 2
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    root, home, env = private_tree('romacs', Path(args.work), args.tools)
    report = {'binary': args.binary, 'stall_s': STALL, 'limit_s': LIMIT, 'scenarios': {}, 'pass': False}
    refused = None
    try:
        run(args, root, home, env, report)
    except slow_disk.Unavailable as error:
        refused = error
    finally:
        clear(root, None if report['pass'] or refused else args.output / 'logs')
    if refused:
        print(f'SLOW-DISK-LIVE INCOMPLETE: {refused}')
        return 2
    statuses = verdicts(report)
    for (name, verdict), why in EXPECTED_FAILURES.items():
        if report['scenarios'].get(name, {}).get(verdict, {}).get('status') == 'unexpected-pass':
            print(f'{name} {verdict} passes now: delete it from EXPECTED_FAILURES ({why})')
    print('SLOW-DISK-LIVE', 'PASS' if report['pass'] else 'FAIL', {s: statuses.count(s) for s in sorted(set(statuses))})
    return 0 if report['pass'] else 1


if __name__ == '__main__':
    sys.exit(main())
