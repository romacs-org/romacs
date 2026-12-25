#!/usr/bin/env python3
"""Help for what a real pointer is over, on a private compositor.

The pointer is the compositor's (`server_live.VirtualPointer'), so each step
runs the whole way: the window's motion, the place the display keeps, the
host's look, the text's `help-echo' and its tip.

  spacing  the first tip is as tall as its text where rows have room between them
  burst    motions faster than looks end in the help of the place they stop at
  rest     a resting pointer is looked at no more, nor is a function in a
           `help-echo' called again within its text
  failing  a handler or a look that fails is told once however far the pointer
           moves on its text, and leaves the next help to show
  asking   a function that asks gets no key: the key typed goes where one types
  waiting  a function that waits holds nothing up; overtaken by a key or another
           buffer in its window it shows nothing, else its help
  key      a key hides the tip that shows and is read; focus stays where it was
  click    a click on the tip reaches the text under it
  leave    the pointer leaving the window hides the tip

usage: hover_live.py --romacs BIN --output DIR
"""
import argparse
import json
from pathlib import Path
import struct
import sys
import time

import agent_runner
import parity_live
from server_live import Server, VirtualPointer, until

# Its own turn: what a client's `-e' shows does not outlast it.
SETUP = r"""(run-at-time 0 nil (lambda ()
  ;; No tip goes by itself while a step waits for what hides it.
  (setq hover-looks 0 hover-calls 0 hover-asked nil hover-waits nil tooltip-hide-delay 600)
  (defun hover-broken-look (_) (error "Broken look"))
  (advice-add 'romacs--pointer-look :before (lambda (_) (setq hover-looks (1+ hover-looks))))
  (switch-to-buffer "hover") (erase-buffer)
  (insert (propertize "plain help here" 'help-echo "Plain help") "\n\n"
          (propertize "function help here" 'help-echo
                      (lambda (&rest _) (setq hover-calls (1+ hover-calls)) (format "Call %d" hover-calls)))
          "\n\n" (propertize "failing help here" 'help-echo (lambda (&rest _) (error "Broken help"))) "\n\n"
          (propertize "asking help here" 'help-echo (lambda (&rest _) (setq hover-asked t) (format "%s" (read-char "Ask: ")))) "\n\n"
          (propertize "waiting help here" 'help-echo
                      (lambda (&rest _) (setq hover-waits t) (call-process "sleep" nil nil nil "1") (setq hover-waits nil) "Late help"))
          "\n")
  (goto-char (point-min))))"""
SHOWN = '(and (get-buffer-window "hover" t) t)'
PLACE = r"""(with-selected-window (get-buffer-window "hover" t)
  (let ((xy (posn-x-y (posn-at-point %s))) (edges (window-body-pixel-edges)))
    (list (+ (car edges) (car xy) 4) (+ (cadr edges) (cdr xy) 6))))"""
TIP = r"""(let (tip) (dolist (frame (frame-list) tip)
  (when (and (frame-parameter frame 'tooltip) (frame-visible-p frame))
    (setq tip (with-current-buffer (window-buffer (frame-root-window frame))
                (buffer-substring-no-properties (point-min) (point-max)))))))"""
TOLD = r"""(with-current-buffer "*Messages*" (save-excursion (goto-char 1)
  (let ((told 0)) (while (search-forward "%s" nil t)
      (setq told (+ told (if (looking-at ".*\\[\\([0-9]+\\) times\\]") (string-to-number (match-string 1)) 1))))
    (list told (> hover-looks 3)))))"""
ROWS = r'''(let (rows) (dolist (frame (frame-list) rows)
  (when (and (frame-parameter frame 'tooltip) (frame-visible-p frame))
    (setq rows (/ (float (frame-text-height frame)) (frame-char-height frame))))))'''
LEFT = 0x110


class Hover:
    """The session, its pointer and what it shows."""

    def __init__(self, server):
        self.server = server
        self.pointer = VirtualPointer(server.env)

    def place(self, position):
        return tuple(map(int, self.server.eval(PLACE % position).strip('()').split()))

    def tip(self):
        text = self.server.eval(TIP)
        return None if text == 'nil' else text.strip('"')

    def counts(self):
        return self.server.eval('(list hover-looks hover-calls)')

    def shows(self, text):
        return until(lambda: self.tip() == text, 10, f'the tip {text!r}, not {self.tip()!r}')

    def hidden(self):
        return until(lambda: self.tip() is None, 10, 'no tip')

    def click(self):
        for down in (1, 0):
            self.pointer.send(5, 2, struct.pack('<III', int(time.time() * 1000) & 0xffffffff, LEFT, down))
            self.pointer.send(5, 4)


def spacing(hover):
    hover.server.eval('(setq-default line-spacing 0.5)')
    hover.pointer.move(*hover.place(1))
    hover.shows('Plain help')
    rows = hover.server.eval(ROWS)
    hover.server.eval('(setq-default line-spacing nil)')
    return rows == '1.0'


def burst(hover):
    x, y = hover.place(1)
    for step in range(40):
        hover.pointer.move(x + 400 - 10 * step, y + 200 - 5 * step)
    hover.pointer.move(x, y)
    return hover.shows('Plain help')


def rest(hover):
    hover.server.eval('(setq hover-calls 0)')
    x, y = hover.place('(+ (point-min) 17)')
    hover.pointer.move(x, y)
    hover.shows('Call 1')
    for step in range(1, 6):
        hover.pointer.move(x + 3 * step, y)
        time.sleep(0.08)
    before = hover.counts()
    time.sleep(1.5)
    after = hover.counts()
    return before == after and after.endswith(' 1)') and hover.tip() == 'Call 1'


def failing(hover):
    hover.pointer.move(*hover.place('(+ (point-min) 37)'))
    hover.hidden()
    for error, broken in (('Broken handler', '(setq show-help-function (lambda (_) (error "Broken handler")))'),
                          ('Broken look', "(advice-add 'romacs-hover--at :override #'hover-broken-look)")):
        # The blank second line: no look stands for the handler to fail in hiding.
        hover.pointer.move(*hover.place('(+ (point-min) 16)'))
        until(lambda: hover.server.eval('romacs-hover--look') == 'nil', 10, 'no look')
        hover.server.eval(f'(progn (setq hover-shows show-help-function hover-looks 0) {broken})')
        for position in (1, 5, 3, 8):
            hover.pointer.move(*hover.place(position))
            time.sleep(0.2)
        if hover.server.eval(TOLD % error) != '(1 t)':
            raise AssertionError(f'{error} told (times, looked on): {hover.server.eval(TOLD % error)}')
        hover.server.eval("(progn (setq show-help-function hover-shows) (advice-remove 'romacs-hover--at #'hover-broken-look))")
        hover.pointer.move(*hover.place(1 + 2))
        hover.shows('Plain help')
    hover.pointer.move(*hover.place(1))
    return hover.shows('Plain help')


def asking(hover):
    text = '(with-current-buffer "hover" (buffer-substring-no-properties 1 3))'
    hover.pointer.move(*hover.place('(+ (point-min) 56)'))
    until(lambda: hover.server.eval('hover-asked') == 't', 10, 'the function called')
    time.sleep(0.2)
    hover.server.keys('z')
    until(lambda: hover.server.eval(text) == '"zp"', 10, 'the key typed in the text')
    hover.server.eval('(with-current-buffer "hover" (delete-region 1 2))')
    return hover.server.eval(text) == '"pl"'


def waiting(hover):
    late = hover.place('(+ (point-min) 74)')

    def overtaken(overtake):
        hover.pointer.move(*hover.place('(+ (point-min) 40)'))
        hover.hidden()
        hover.pointer.move(*late)
        until(lambda: hover.server.eval('hover-waits') == 't', 10, 'the function waiting')
        overtake()
        for _ in range(25):  # its second, then the tip's delay
            if hover.tip() == 'Late help':
                return True
            time.sleep(0.1)
        return False
    if not overtaken(lambda: None):
        raise AssertionError('a wait nothing overtook showed nothing')
    if overtaken(lambda: hover.server.keys('-k', 'Right')):
        raise AssertionError('shown after a command')
    if overtaken(lambda: hover.server.eval('(set-window-buffer (get-buffer-window "hover" t) "*Messages*")')):
        raise AssertionError('shown over another buffer')
    hover.server.eval('(set-window-buffer (selected-window) "hover")')
    return hover.server.eval('(with-current-buffer "hover" (set-window-point nil 1) (goto-char 1))') == '1'


def key(hover):
    hover.pointer.move(*hover.place('(+ (point-min) 5)'))
    hover.shows('Plain help')
    hover.server.eval('(setq hover-window (selected-window))')
    hover.server.keys('-k', 'Right')
    hover.hidden()
    return hover.server.eval('(list (eq hover-window (selected-window)) (with-current-buffer "hover" (point)))') == '(t 2)'


def click(hover):
    # Lines 2 and 3 are under the tip of line 1's text.
    x, y = hover.place(1)
    hover.pointer.move(x + 300, y + 300)
    time.sleep(0.2)
    hover.pointer.move(x, y)
    hover.shows('Plain help')
    under = hover.place('(+ (point-min) 19)')
    hover.pointer.move(*under)
    hover.click()
    return until(lambda: hover.server.eval('(with-current-buffer "hover" (line-number-at-pos))') == '3', 10, 'point on line 3')


def leave(hover):
    hover.pointer.move(*hover.place('(+ (point-min) 3)'))
    hover.shows('Plain help')
    hover.server.eval("(romacs--native-window 'hide)")
    return hover.hidden()


def journey(args, out):
    server = Server(args, out, 'hv')
    try:
        server.client('-n', str(server.file('a.txt')))
        server.keyboard_ready()
        server.eval(SETUP)
        until(lambda: server.eval(SHOWN) == 't', 10, 'the text on screen')
        hover = Hover(server)
        results = {step.__name__: bool(step(hover)) for step in (spacing, burst, rest, failing, asking, waiting, key, click, leave)}
        return {**results, 'ok': all(results.values())}
    finally:
        server.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--romacs', required=True)
    parser.add_argument('--output', required=True)
    parser.add_argument('--tools', default=parity_live.TOOLS)
    args = parser.parse_args()
    out = Path(args.output)
    out.mkdir(parents=True, exist_ok=False)
    try:
        results = {'hover': journey(args, out)}
    except Exception as error:  # the journey's failure is its result
        results = {'hover': {'ok': False, 'error': repr(error)}}
    print('hover', json.dumps(results['hover']), flush=True)
    return 0 if agent_runner.report(results)['status'] == 'PASS' else 1


if __name__ == '__main__':
    sys.exit(main())
