#!/usr/bin/env python3
"""The desktop's selections with a real pointer and real owners, on a private compositor.

The other program is `wl-copy', stopped (SIGSTOP) where an owner has to keep
its text to itself, and `wl-paste' reads what Romacs offers.

  offers    a drag offers its text to other programs
  keeps     their later selection survives the end of ours
  pastes    a middle click pastes theirs, point after it
  meanwhile what is typed while the owner is slow stays after the paste
  popped    M-y after a C-y that a late paste followed deletes nothing
  queued    nor after one whose own text came later than the paste's
  silent    an owner that never answers pastes nothing, says so, and holds
            up neither the keys nor the next read
  gone      a paste whose buffer was killed goes nowhere
  typed     a middle click pastes in an input line and in a prompt's text too
  yank      C-g ends the wait of a C-y at once
  killed    a C-y typed right after a C-k yanks that kill, not the one before
  published a kill no key made reaches other programs, also after their copy

usage: primary_live.py --romacs BIN --output DIR
"""
import argparse
import base64
import json
from pathlib import Path
import signal
import struct
import subprocess
import sys
import time

import agent_runner
import parity_live
from server_live import Server, VirtualPointer, until

LEFT, MIDDLE = 0x110, 0x112
SETUP = r"""(run-at-time 0 nil (lambda ()
  (switch-to-buffer "work") (erase-buffer) (insert "alpha beta gamma\nsecond line\n") (goto-char (point-min))
  (delete-other-windows) (setq mouse-yank-at-point nil interprogram-paste-function #'romacs-clipboard-selection-value)
  (kill-new "from the ring")))"""
PLACE = r"""(with-selected-window (get-buffer-window "work" t)
  (let ((xy (posn-x-y (posn-at-point %s))) (edges (window-body-pixel-edges)))
    (list (+ (car edges) (car xy) 1) (+ (cadr edges) (cdr xy) 8))))"""

STATE = r"""(list (with-current-buffer "*Messages*" (buffer-substring (max 1 (- (point-max) 300)) (point-max)))
  (and (get-buffer "work") (with-current-buffer "work" (list (buffer-string) (point) (mark t) mark-active))) (buffer-name (window-buffer)))"""

# The window one types in: an input line's when %s, else the minibuffer's.
TYPED_IN = r"""(if %s (when-let* ((frame (seq-find (lambda (f) (and (frame-parent f) (frame-visible-p f)
    (string-match-p "romacs-input" (buffer-name (window-buffer (frame-root-window f)))))) (frame-list)))) (frame-root-window frame))
  (active-minibuffer-window))"""
# Its `name' in the root frame's pixels.  A hosted prompt's edges count the
# root frame's border, which its panel has none of.
TYPED_AT = r"""(let* ((window %s) (frame (window-frame window)) (border (- (or (frame-parameter frame 'internal-border-width) 0)))
    (at (if (frame-parent frame) (frame-position frame) (cons border border))))
  (with-current-buffer (window-buffer window)
    (save-excursion (goto-char (point-min))
      (when (search-forward "a name" nil t)
        (let ((xy (posn-x-y (posn-at-point (- (point) 4) window))) (edges (window-body-pixel-edges window)))
          (list (+ (car at) (car edges) (car xy) 3) (+ (cdr at) (cadr edges) (cdr xy) 8)))))))"""


class Desk:
    """The session, its pointer and the programs beside it."""

    def __init__(self, server):
        self.server, self.pointer, self.owners = server, VirtualPointer(server.env), []

    def fresh(self):
        self.server.eval(SETUP)
        until(lambda: self.text() == 'alpha beta gamma\nsecond line\n', 10, 'the text')

    def text(self):
        text = self.server.eval('(with-current-buffer "work" (base64-encode-string (encode-coding-string (buffer-string) (quote utf-8)) t))')
        return base64.b64decode(text.strip('"')).decode()

    def said(self, words):
        return until(lambda: self.server.eval(f'(with-current-buffer "*Messages*" (save-excursion (goto-char (point-max)) (and (search-backward "{words}" nil t) t)))') == 't',
                     10, f'{words!r} said')

    def button(self, button, down):
        self.pointer.send(5, 2, struct.pack('<III', int(time.time() * 1000) & 0xffffffff, button, down))
        self.pointer.send(5, 4)
        time.sleep(.05)

    def at(self, position):
        self.pointer.move(*map(int, self.server.eval(PLACE % position).strip('()').split()))
        time.sleep(.05)

    def click(self, button, position=None):
        """Click at POSITION in the work buffer, or where the pointer is."""
        if position:
            self.at(position)
        self.button(button, 1)
        self.button(button, 0)

    def drag(self, start, end):
        self.at(start)
        self.button(LEFT, 1)
        for position in range(start + 1, end + 1):
            self.at(position)
        self.button(LEFT, 0)

    def own(self, text, *which):
        """Another program owns TEXT, WHICH being --primary or nothing."""
        owner = subprocess.Popen(['wl-copy', '--foreground', '--type', 'text/plain;charset=utf-8', *which, text],
                                 env=self.server.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.owners.append(owner)
        until(lambda: self.others(*which) == text, 10, f'{text!r} owned')
        return owner

    def others(self, *which):
        """What another program would paste."""
        try:
            done = subprocess.run(['wl-paste', '--no-newline', *which], env=self.server.env, capture_output=True, text=True, timeout=.5)
        except subprocess.TimeoutExpired:  # a stopped owner's
            return None
        return done.stdout if done.returncode == 0 else None

    def close(self):
        for owner in self.owners:
            for sent in (signal.SIGCONT, signal.SIGTERM):
                if owner.poll() is None:
                    owner.send_signal(sent)
            owner.wait(5)


def offers(desk):
    desk.fresh()

    def dragged():
        """Drag, and whether it came: a window not drawn yet takes no press."""
        desk.drag(7, 11)
        time.sleep(.3)
        return desk.server.eval('(with-current-buffer "work" (list (point) (mark t)))') == '(11 7)'
    until(dragged, 15, 'the drag')
    return until(lambda: desk.others('--primary') == 'beta', 10, 'beta offered')


def keeps(desk):
    desk.own('θεωρία', '--primary')
    desk.click(LEFT, 3)
    time.sleep(.5)
    return desk.server.eval('(with-current-buffer "work" (region-active-p))') == 'nil' and desk.others('--primary') == 'θεωρία'


def pastes(desk):
    desk.click(MIDDLE, 7)
    until(lambda: desk.text().startswith('alpha θεωρίαbeta'), 10, 'the paste')
    return desk.server.eval('(with-current-buffer "work" (list (window-point (get-buffer-window)) (mark t)))') == '(13 7)'


def meanwhile(desk):
    desk.fresh()
    owner = desk.own('slow ', '--primary')
    owner.send_signal(signal.SIGSTOP)
    desk.click(MIDDLE, 7)
    desk.server.keys('xyz')
    until(lambda: desk.text().startswith('alpha xyzbeta'), 1, 'the keys typed at once')
    owner.send_signal(signal.SIGCONT)
    return until(lambda: desk.text().startswith('alpha slow xyzbeta'), 10, 'the paste before them')


def popped(desk):
    desk.fresh()
    owner = desk.own('slow ', '--primary')
    owner.send_signal(signal.SIGSTOP)
    desk.click(MIDDLE, 7)
    desk.server.eval('(run-at-time 0 nil (lambda () (goto-char (point-max)) (setq interprogram-paste-function nil)))')
    desk.server.keys('-M', 'ctrl', '-k', 'y', '-m', 'ctrl')
    until(lambda: desk.text().endswith('from the ring'), 1, 'the yank')
    owner.send_signal(signal.SIGCONT)
    pasted = until(lambda: (lambda text: 'slow' in text and text)(desk.text()), 10, 'the paste')
    desk.server.keys('-M', 'alt', '-k', 'y', '-m', 'alt')
    time.sleep(.5)
    desk.server.keys('-M', 'ctrl', '-k', 'g', '-m', 'ctrl')
    return desk.text() == pasted


def queued(desk):
    desk.fresh()
    owners = desk.own('clip'), desk.own('slow ', '--primary')
    for owner in owners:
        owner.send_signal(signal.SIGSTOP)
    desk.click(MIDDLE, 7)
    desk.server.keys('-M', 'ctrl', '-k', 'y', '-m', 'ctrl')
    time.sleep(.1)
    for owner in reversed(owners):
        owner.send_signal(signal.SIGCONT)
        time.sleep(.2)
    until(lambda: 'clip' in desk.text() and 'slow' in desk.text(), 10, 'both')
    desk.server.keys('-M', 'alt', '-k', 'y', '-m', 'alt')
    time.sleep(.5)
    desk.server.keys('-M', 'ctrl', '-k', 'g', '-m', 'ctrl')
    return desk.text() == 'alpha slow clipbeta gamma\nsecond line\n'


def silent(desk):
    desk.fresh()
    desk.server.eval('(with-current-buffer "*Messages*" (let ((inhibit-read-only t)) (erase-buffer)))')
    owner = desk.own('never', '--primary')
    owner.send_signal(signal.SIGSTOP)
    desk.click(MIDDLE, 7)
    desk.server.keys('k')
    until(lambda: desk.text().startswith('alpha kbeta'), 1, 'the key typed at once')
    desk.said('Nothing pasted')
    if 'never' in desk.text():
        return False
    desk.own('next ', '--primary')
    desk.click(MIDDLE, 1)
    return until(lambda: desk.text().startswith('next alpha kbeta'), 10, 'the next paste')


def gone(desk):
    desk.fresh()
    owner = desk.own('lost', '--primary')
    owner.send_signal(signal.SIGSTOP)
    desk.click(MIDDLE, 7)
    print('killed', desk.server.eval('(list (kill-buffer "work") (get-buffer "work"))'), flush=True)
    owner.send_signal(signal.SIGCONT)
    desk.said('Its buffer is gone')
    return desk.server.eval('(seq-some (lambda (b) (with-current-buffer b (save-excursion (goto-char 1) (and (not (string-search "*" (buffer-name))) (search-forward "lost" nil t))))) (buffer-list))') == 'nil'


def typed(desk):
    desk.fresh()
    desk.server.eval("""(progn (setq primary-read nil)
      (global-set-key [f4] (lambda () (interactive) (push (romacs-input-read-string "Name: ") primary-read)))
      (global-set-key [f6] (lambda () (interactive) (push (read-string "Prompt: ") primary-read))))""")
    desk.own('new ', '--primary')
    for key, own in (('F4', True), ('F6', False)):
        desk.server.keys('-k', key)
        until(lambda: desk.server.eval(TYPED_IN % ('t' if own else 'nil')) != 'nil', 10, f'the panel of {key}')
        time.sleep(.3)
        desk.server.keys('a name')
        # The pointer over `name'.
        place = until(lambda: (lambda at: at != 'nil' and at)(desk.server.eval(TYPED_AT % (TYPED_IN % ('t' if own else 'nil')))), 10, 'the text typed')
        desk.pointer.move(*map(int, place.strip('()').split()))
        time.sleep(.05)
        desk.click(MIDDLE)
        time.sleep(.5)
        desk.server.keys('-k', 'Return')
    return until(lambda: desk.server.eval('(length primary-read)') == '2', 10, 'both read') and \
        desk.server.eval('primary-read') == '("a new name" "a new name")'


def yank(desk):
    desk.fresh()
    owner = desk.own('never')
    owner.send_signal(signal.SIGSTOP)
    desk.server.eval('(progn (defun yank-timed () (interactive) (let ((from (float-time))) (condition-case nil (progn (call-interactively (function yank)) (setq yank-ended (list (quote yanked) (- (float-time) from)))) (quit (setq yank-ended (list (quote quit) (- (float-time) from))))))) (setq yank-ended nil) (global-set-key [f5] (function yank-timed)))')
    desk.server.keys('-k', 'F5')
    time.sleep(.2)
    desk.server.keys('-M', 'ctrl', '-k', 'g', '-m', 'ctrl')
    ended = until(lambda: (lambda answer: answer != 'nil' and answer)(desk.server.eval('yank-ended')), 10, 'the yank ended')
    print('yank', ended, flush=True)
    how, seconds = ended.strip('()').split()
    return how == 'quit' and float(seconds) < .9 and desk.text() == 'alpha beta gamma\nsecond line\n'


def killed(desk):
    desk.fresh()
    for number in range(20):
        cut = f'cut {number}.'
        desk.server.eval(f'(run-at-time 0 nil (lambda () (with-selected-window (get-buffer-window "work" t) (erase-buffer) (insert "{cut}") (goto-char 1))))')
        until(lambda: desk.text() == cut, 10, cut)
        time.sleep(.1)
        desk.server.keys('-M', 'ctrl', '-k', 'k', '-k', 'y', '-m', 'ctrl')
        time.sleep(.3)
        if desk.text() != cut:
            print('killed', cut, 'yanked', repr(desk.text()), flush=True)
            return False
    return True


def published(desk):
    desk.fresh()
    desk.own('foreign')
    desk.server.eval('(run-at-time 0 nil (lambda () (kill-new "ours")))')
    return until(lambda: desk.others() == 'ours', 10, 'the kill published')


def journey(args, out):
    server = Server(args, out, 'ps')
    desk = None
    try:
        server.client('-n', str(server.file('a.txt')))
        server.keyboard_ready()
        desk = Desk(server)
        steps = (offers, keeps, pastes, meanwhile, popped, queued, silent, gone, typed, yank, killed, published)
        results = {}
        for step in steps:
            if args.only and step.__name__ not in args.only:
                continue
            try:
                results[step.__name__] = bool(step(desk))
            except Exception as error:  # a step's failure is its result
                results[step.__name__] = repr(error)
            if results[step.__name__] is not True:
                print(step.__name__, server.eval(STATE), repr(desk.others('--primary')), flush=True)
        return {**results, 'ok': all(value is True for value in results.values())}
    finally:
        if desk:
            desk.close()
        server.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--romacs', required=True)
    parser.add_argument('--output', required=True)
    parser.add_argument('--only', nargs='*')
    parser.add_argument('--tools', default=parity_live.TOOLS)
    args = parser.parse_args()
    out = Path(args.output)
    out.mkdir(parents=True, exist_ok=False)
    try:
        results = {'primary': journey(args, out)}
    except Exception as error:  # the journey's failure is its result
        results = {'primary': {'ok': False, 'error': repr(error)}}
    print('primary', json.dumps(results['primary'], ensure_ascii=False), flush=True)
    return 0 if agent_runner.report(results)['status'] == 'PASS' else 1


if __name__ == '__main__':
    sys.exit(main())
