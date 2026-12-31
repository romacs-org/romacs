#!/usr/bin/env python3
"""Clicks on every kind of floating panel, on a private compositor.

The pointer is the compositor's (`server_live.VirtualPointer'), so a click
runs the whole way: the display's hit on the panel, the host's report, the
event's keys and the command.  After each click nobody should take, the
windows, their text and the panels are what they were.  A row pressed and
released chooses nothing when the pointer left it meanwhile, or another
button was or went down.

  picker    a click chooses its row; a slip, another button, a wheel and a
            click outside choose nothing and leave the prompt; in the typed
            text one puts point there and a drag selects
  prompt    in a prompt's text a click puts point there, also once a picker was
            there before it or is there below it
  behind    text typed before a click that is none has its choices shown
  line      in an input line a click puts point there, a second one selects
            the word, whatever the global map binds, and a drag selects
  question  a click picks its option; a slip and another button do nothing
  page      a key menu's row runs its command; a click outside only ends it
  composer  a click puts point there; a drag selects, and ends outside
  card      a click on a completion's row accepts it; the wheel scrolls them
  menu      a click on a keymap opens it there; its release is no click, one
            outside or ESC only closes it, and a row's is the rest of the keys
  stale     a click made while Lisp is busy, on rows it then changes, is none
  calendar  a click picks its day; a slip and a click off the days do not
  board     a click on a thread in the drawer opens it; a slip does not
  message   a click on a message, or on a prefix's keys, is nobody's; one
            through an evaluation's result is the text's

usage: panel_live.py --romacs BIN --output DIR
"""
import argparse
import json
from pathlib import Path
import re
import struct
import sys
import time

import agent_runner
import parity_live
from server_live import Server, VirtualPointer, until

SETUP = r"""(progn
  (require 'romacs-agent) (require 'romacs-agent-ask) (require 'keymap-popup)
  (setq panel-ran nil)
  (defun panel-frame (name)
    "The shown panel of the buffer NAME matches."
    (seq-find (lambda (f) (and (frame-parent f) (frame-visible-p f)
                               (string-match-p name (buffer-name (window-buffer (frame-root-window f))))))
              (frame-list)))
  (defun panel-place (window re at)
    "The pixels in the root of RE's first match in WINDOW, its frame at AT."
    (with-current-buffer (window-buffer window)
      (save-excursion
        (goto-char (window-start window)) (re-search-forward re) (goto-char (match-beginning 0))
        (let ((xy (posn-x-y (posn-at-point (point) window))) (edges (window-body-pixel-edges window)))
          (list (+ (car at) (car edges) (car xy) 4) (+ (cdr at) (cadr edges) (cdr xy) 8))))))
  (defun panel-text (name)
    (with-current-buffer (window-buffer (frame-root-window (panel-frame name))) (buffer-substring-no-properties 1 (point-max))))
  (defun panel-state ()
    "What a click by accident may not change."
    (list (mapcar (lambda (w) (list (buffer-name (window-buffer w)) (window-point w) (window-start w))) (window-list nil 'no))
          (delq nil (mapcar (lambda (f) (when-let* (((frame-parent f)) ((frame-visible-p f)) (name (buffer-name (window-buffer (frame-root-window f)))))
                                      ;; What is said comes and goes in its own time.
                                      (and (not (string-match-p "toast\\|eval-chip" name)) name)))
                            (frame-list)))
          (with-current-buffer "work" (md5 (buffer-string))) (buffer-name (window-buffer)) (minibuffer-depth) panel-ran))
  (keymap-popup-define panel-page-map "One command." :group "Rows" "a" ("First row" panel-first) "b" ("Second row" panel-second))
  (defun panel-first () (interactive) (push 'first panel-ran))
  (defun panel-second () (interactive) (push 'second panel-ran))
  (setq panel-chat (romacs-agent--make :id "11111111-2222-4333-8444-555555555555" :harness 'claude :state 'idle
                                       :title "clicks" :dir temporary-file-directory :tools (make-hash-table :test #'equal)))
  (puthash (romacs-agent-id panel-chat) panel-chat romacs-agent--sessions)
  (global-set-key [f5] (lambda () (interactive)
    (push (completing-read "Pick: " (mapcar (lambda (n) (format "item-%02d" n)) (number-sequence 1 60)) nil t) panel-ran)))
  (global-set-key [f1] (lambda () (interactive) (let ((enable-recursive-minibuffers t)) (read-string "Who: "))))
  (global-set-key [f6] (lambda () (interactive)
    (romacs-agent-ask-open panel-chat "ask" '(("Which way?" :options ("Tail" "Virtual") :no-other t)) nil
                           (lambda (chosen &rest _) (push chosen panel-ran)))))
  (defun panel-busy () (let ((end (+ 1.5 (float-time)))) (while (< (float-time) end))))
  (global-set-key [f2] (lambda () (interactive) (panel-busy) (insert "07")))
  (setq calendar-pick-function (lambda (date) (push date panel-ran)))
  (global-set-key [f3] (lambda () (interactive) (calendar) (calendar-goto-date '(12 3 2026))))
  (global-set-key [f7] (lambda () (interactive) (keymap-popup panel-page-map)))
  (defun panel-rows (first second)
    (with-current-buffer (get-buffer-create "*stale rows*")
      (erase-buffer) (insert first "\n" second) (goto-char (point-min))
      (setq-local mode-line-format nil romacs-floater-row-function (lambda (at) (save-excursion (goto-char at) (pos-bol))))
      (use-local-map (define-keymap "RET" (lambda () (interactive) (push (string-trim (thing-at-point 'line t)) panel-ran)) "b" #'panel-swap "q" #'quit-window))
      (current-buffer)))
  (defun panel-swap ()
    "Be busy a while, then show the rows the other way round."
    (interactive)
    (panel-busy)
    (apply #'panel-rows (reverse (split-string (panel-text "stale rows") "\n"))))
  (global-set-key [f4] (lambda () (interactive) (push (romacs-input-read-string "Name: ") panel-ran)))
  (global-set-key [f12] (lambda () (interactive)
    (romacs-popup-show 'palette (panel-rows "Keep" "Delete") :columns 20 :lines 2) (romacs-popup-take-keys (get-buffer "*stale rows*"))))
  (global-set-key [f8] (lambda () (interactive) (romacs-agent-show panel-chat)))
  (global-set-key [f9] (lambda () (interactive) (romacs-popup-show 'card (panel-rows "A message" "told in passing") :columns 29 :lines 2)))
  (global-set-key [f11] (lambda () (interactive) (goto-char (point-min)) (search-forward "2)") (eval-last-sexp nil)))
  (global-set-key [f10] (lambda () (interactive)
    (select-window (frame-first-window (romacs-chrome-root-frame)))
    (delete-other-windows) (switch-to-buffer "work") (erase-buffer) (setq panel-ran nil)
    (dotimes (i 30) (insert (format "work line %02d (+ 1 2) some words\n" i)))
    (goto-char (point-min)) (deactivate-mark) (split-window-below)))
  t)"""
LEFT, RIGHT, MIDDLE = 0x110, 0x111, 0x112
PROMPT = 'prompt'
PROMPTED = """(with-current-buffer (window-buffer (active-minibuffer-window))
  (list (minibuffer-contents-no-properties) (- (point) (minibuffer-prompt-end))))"""


class Panels:
    """The session and its pointer."""

    def __init__(self, server):
        self.server = server
        self.pointer = VirtualPointer(server.env)

    def key(self, name):
        self.server.keys('-k', name)

    def ran(self):
        return self.server.eval('(prin1-to-string panel-ran)').strip('"').replace('\\"', '"')

    def state(self):
        return self.server.eval('(panel-state)')

    def shows(self, name):
        until(lambda: self.server.eval(f'(and (panel-frame "{name}") t)') == 't', 15, f'the panel {name}')
        time.sleep(0.3)

    def hidden(self, name):
        return until(lambda: self.server.eval(f'(panel-frame "{name}")') == 'nil', 10, f'no panel {name}')

    def at(self, name, text):
        """The place of TEXT on the panel NAME, or in the work window."""
        window = f'(frame-root-window (panel-frame "{name}"))' if name else '(get-buffer-window "work")'
        origin = f'(frame-position (panel-frame "{name}"))' if name else "'(0 . 0)"
        if name == PROMPT:
            # Its edges count the root frame's border, which the panel has none of.
            window = '(active-minibuffer-window)'
            origin = f"(let ((border (- (frame-parameter (window-frame {window}) 'internal-border-width)))) (cons border border))"
        return tuple(map(int, re.findall(r'-?\d+', self.server.eval(f'(panel-place {window} "{text}" {origin})'))))

    def move(self, place):
        self.pointer.move(*place)
        time.sleep(0.08)

    def button(self, button, down):
        self.pointer.send(5, 2, struct.pack('<III', int(time.time() * 1000) & 0xffffffff, button, down))
        self.pointer.send(5, 4)
        time.sleep(0.05)

    def drag(self, place, *places, button=LEFT):
        """Press at PLACE and release at the last of PLACES; a click with none."""
        self.move(place)
        self.button(button, 1)
        for each in places:
            self.move(each)
        self.button(button, 0)
        time.sleep(0.2)

    def choose(self, name, row):
        """Click ROW of the panel NAME, once: it is chosen.  Its rows are new
        ones, in Lisp before they are on the screen, and a click on the old
        ones, still shown, is none."""
        self.server.eval('(progn (redisplay t) t)')
        time.sleep(0.3)
        self.drag(self.at(name, row))
        time.sleep(0.5)
        if (ran := self.ran()) != f'("{row}")':
            raise AssertionError(f'a click on {row} chose {ran}')

    def selected(self, start, end, window):
        """The text of WINDOW that a drag from START to END selects."""
        self.drag(start, (start[0] + 8, start[1]), end)
        return self.server.eval(f"""(with-current-buffer (window-buffer {window})
          (and mark-active (buffer-substring-no-properties (region-beginning) (region-end))))""")

    def wheel(self, notches):
        """A wheel's NOTCHES, down when positive, one after another."""
        for _ in range(abs(notches)):
            step = 1 if notches > 0 else -1
            self.pointer.send(5, 5, struct.pack('<I', 0))  # axis_source: wheel
            self.pointer.send(5, 7, struct.pack('<IIii', int(time.time() * 1000) & 0xffffffff, 0, 15 * 256 * step, step))
            self.pointer.send(5, 4)
            time.sleep(0.1)
        time.sleep(0.3)

    def untouched(self, *drags):
        """Whether each of DRAGS, (BUTTON PLACE...), leaves all as it was."""
        before = self.state()
        for button, *places in drags:
            self.drag(*places, button=button)
            if (now := self.state()) != before:
                raise AssertionError(f'{button:#x} at {places}: {now} was {before}')
        return True

    def slips(self, row, away):
        """No click on ROW: dragged AWAY and back, with another button between
        the press and the release, that one's release alone between, or that
        one down since before."""
        self.untouched((LEFT, row, away, row))
        for buttons in ((LEFT, RIGHT, RIGHT, LEFT), (LEFT, RIGHT, LEFT, RIGHT), (RIGHT, LEFT, LEFT, RIGHT)):
            before, held = self.state(), set()
            self.move(row)
            for button in buttons:
                self.button(button, button not in held)
                held ^= {button}
            time.sleep(0.2)
            if (now := self.state()) != before:
                raise AssertionError(f'{buttons} on {row}: {now} was {before}')


def picker(p):
    name = 'romacs-complete'
    p.key('F5')
    p.shows(name)
    p.server.keys('tem')
    until(lambda: p.server.eval(PROMPTED) == '("tem" 3)', 10, 'the text typed')
    p.drag(p.at(PROMPT, 'em'))
    until(lambda: p.server.eval(PROMPTED) == '("tem" 1)', 10, 'point where the prompt was clicked')
    if (chosen := p.selected(p.at(PROMPT, 'tem'), p.at(PROMPT, 'm'), '(active-minibuffer-window)')) != '"te"':
        raise AssertionError(f'a drag in the prompt selected {chosen}')
    p.server.eval('(with-current-buffer (window-buffer (active-minibuffer-window)) (delete-minibuffer-contents))')
    p.key('End')
    until(lambda: 'item-05' in p.server.eval(f'(panel-text "{name}")'), 10, 'all rows')
    time.sleep(0.3)
    row = p.at(name, 'item-05')
    outside = p.at(None, 'work line 02')
    p.untouched((LEFT, row, p.at(name, 'item-02')), (LEFT, row, outside), (RIGHT, row), (RIGHT, row), (MIDDLE, row))
    p.slips(row, p.at(name, 'item-02'))
    # The text beside the prompt takes its clicks as ever; the prompt stays.
    for places in ((outside,), (outside, row)):
        p.drag(*places)
        if p.server.eval(f'(list (minibuffer-depth) panel-ran (and (panel-frame "{name}") t))') != '(1 nil t)':
            raise AssertionError('a click outside ended the prompt')
    first = f'(panel-text "{name}")'
    p.move(row)
    p.wheel(3)
    scrolled = p.server.eval(first)
    p.wheel(-20)
    if 'item-01' in scrolled or 'item-01' not in p.server.eval(first):
        raise AssertionError(f'the wheel left {scrolled}')
    p.drag(p.at(name, 'item-03'))
    return p.hidden(name) and p.ran() == '("item-03")'


def prompt(p):
    """After a picker C-g ended, after one RET did, and in one."""
    for left in (('-M', 'ctrl', '-k', 'g', '-m', 'ctrl'), ('-k', 'Return'), None):
        p.key('F5')
        p.shows('romacs-complete')
        if left:
            p.server.keys(*left)
            p.hidden('romacs-complete')
        p.key('F1')
        until(lambda: p.server.eval(PROMPTED) == '("" 0)', 10, 'the prompt')
        p.server.keys('some name')
        until(lambda: p.server.eval(PROMPTED) == '("some name" 9)', 10, 'the text typed')
        time.sleep(0.3)
        p.drag(p.at(PROMPT, 'name'))
        if (typed := p.server.eval(PROMPTED)) != '("some name" 5)':
            raise AssertionError(f'a click in the prompt after {left} left {typed}')
        p.key('Return')
    p.server.keys('-M', 'ctrl', '-k', 'g', '-m', 'ctrl')
    return p.hidden('romacs-complete')


def behind(p):
    name = 'romacs-complete'
    p.key('F5')
    p.shows(name)
    row = p.at(name, 'item-06')
    # Lisp is busy in a key's command that types.
    p.key('F2')
    time.sleep(0.7)
    p.drag(row)
    until(lambda: p.server.eval(f'(panel-text "{name}")') == '"item-07"', 10, 'the choices that match')
    p.choose(name, 'item-07')
    return p.hidden(name)


def line(p):
    name = 'romacs-input'
    p.key('F4')
    p.shows(name)
    p.server.keys('brave new')
    window = f'(frame-root-window (panel-frame "{name}"))'
    text = f'(with-current-buffer (window-buffer {window}) (list (buffer-string) (point)))'
    until(lambda: p.server.eval(text) == '("brave new" 10)', 10, 'the text typed')
    place = p.at(name, 'new')
    p.untouched((RIGHT, place), (RIGHT, place))
    p.drag(place)
    until(lambda: p.server.eval(text) == '("brave new" 7)', 10, 'point where the line was clicked')
    if (chosen := p.selected(p.at(name, 'rave'), place, window)) != '"rave "':
        raise AssertionError(f'a drag in the line selected {chosen}')
    # The harness may be slow between them.
    p.server.eval('(setq double-click-time 1500)')
    names = ('double-down-mouse-1', 'double-mouse-1', 'triple-down-mouse-1', 'triple-mouse-1')
    for each in names:
        p.server.eval(f"(progn (global-set-key [{each}] (lambda () (interactive) (push '{each} panel-ran))) t)")
    word = f'(with-current-buffer (window-buffer {window}) (list (and mark-active (buffer-substring (region-beginning) (region-end))) panel-ran))'
    p.server.eval(f'(with-current-buffer (window-buffer {window}) (deactivate-mark))')
    for count, chosen in ((2, '"new"'), (3, '"brave new"')):
        time.sleep(1.6)
        for _ in range(count):
            p.pointer.move(*place)
            p.button(LEFT, 1)
            p.button(LEFT, 0)
        time.sleep(0.3)
        if (now := p.server.eval(word)) != f'({chosen} nil)':
            raise AssertionError(f'{count} clicks in the line: {now}')
    for each in names:
        p.server.eval(f'(progn (global-unset-key [{each}]) t)')
    p.server.eval('(setq double-click-time 500)')
    p.key('Return')
    return p.hidden(name) and p.ran() == '("brave new")'


def question(p):
    name = 'ask'
    p.key('F6')
    p.shows(name)
    row, other = p.at(name, 'Tail'), p.at(name, 'Virtual')
    p.untouched((LEFT, row, other), (LEFT, other, p.at(None, 'work line 02')), (RIGHT, other), (MIDDLE, other),
                (LEFT, p.at(name, 'Which')))
    p.slips(other, row)
    p.drag(other)
    return p.hidden(name) and 'Virtual' in p.ran()


def page(p):
    name = 'keymap-popup'
    outside = p.at(None, 'work line 02')
    before = p.state()
    p.key('F7')
    p.shows(name)
    p.drag(outside)
    p.hidden(name)
    if p.state() != before:
        raise AssertionError('the click that ended the menu did more')
    p.key('F7')
    p.shows(name)
    p.slips(p.at(name, 'Second row'), p.at(name, 'First row'))
    p.drag(p.at(name, 'Second row'))
    return until(lambda: p.ran() == '(second)', 10, 'the row run')


def stale(p):
    name = 'stale rows'
    p.key('F12')
    p.shows(name)
    # Lisp is busy in a timer, then in a key's command.
    for shown, other, busy in (('Keep', 'Delete', lambda: p.server.eval("(progn (run-at-time 0.2 nil #'panel-swap) t)")),
                               ('Delete', 'Keep', lambda: p.server.keys('b'))):
        row = p.at(name, shown)
        busy()
        time.sleep(0.7)
        p.drag(row)
        if (ran := p.ran()) != 'nil' or other not in p.server.eval(f'(panel-text "{name}")')[:8]:
            raise AssertionError(f'a click on {shown}, read once {other} was there: {ran}')
    p.choose(name, 'Keep')
    p.server.keys('q')
    return p.hidden(name)


def calendar(p):
    name = 'Calendar'
    p.key('F3')
    p.shows(name)
    day, other = p.at(name, '15'), p.at(name, '16')
    p.untouched((LEFT, day, other), (LEFT, day, p.at(None, 'work line 02')), (RIGHT, day), (MIDDLE, day),
                (LEFT, p.at(name, '2026')))
    p.slips(day, other)
    p.drag(day)
    p.hidden(name)
    if p.ran() != '((12 15 2026))':
        raise AssertionError(f'the day picked: {p.ran()}')
    return True


def board(p):
    name = 'agents'
    beside = p.at(None, 'some words')[0] + 700, p.at(None, 'work line 02')[1]
    p.server.eval('(progn (run-at-time 0 nil (lambda () (romacs-agents))) t)')
    p.shows(name)
    row = p.at(name, 'clicks')
    p.untouched((LEFT, row, beside), (RIGHT, row), (MIDDLE, row))
    p.slips(row, beside)
    p.drag(row)
    return until(lambda: 'clicks' in p.server.eval('(buffer-name (window-buffer))'), 10, 'the thread opened')


COMPOSER = 'agent-composer'
TYPED = f"""(with-current-buffer (window-buffer (frame-root-window (panel-frame "{COMPOSER}")))
  (list (buffer-substring-no-properties (point-min) (point-max)) (point) (and mark-active (mark)) track-mouse))"""


def compose(p, text):
    if COMPOSER not in p.server.eval('(buffer-name (window-buffer))'):
        p.key('F8')
        until(lambda: 'agent: clicks' in p.server.eval('(buffer-name (window-buffer))'), 15, 'the chat')
        p.server.keys('i')
        p.shows(COMPOSER)
        p.key('BackSpace')
    p.server.keys(text)


def typed(p, expected):
    """Wait until the composer's text, point and mark are EXPECTED."""
    try:
        until(lambda: p.server.eval(TYPED) == expected, 10, expected)
    except Exception as error:
        raise AssertionError(f'{p.server.eval(TYPED)}, not {expected}') from error


def composer(p):
    compose(p, 'hello brave new world')
    until(lambda: 'world' in p.server.eval(TYPED), 10, 'the text')
    text = '"hello brave new world"'
    p.drag(p.at(COMPOSER, 'new'))
    typed(p, f'({text} 13 nil nil)')
    start = p.at(COMPOSER, 'brave')
    end = p.at(COMPOSER, ' new')
    p.move(start)
    p.button(LEFT, 1)
    p.move((start[0] + 20, start[1]))
    p.move(end)
    # Motion is dropped while Lisp is behind: leave only once it came.
    typed(p, f'({text} 12 7 drag-tracking)')
    p.move((start[0] + 100, start[1] - 200))
    p.button(LEFT, 0)
    typed(p, f'({text} 12 7 nil)')
    p.move(p.at(COMPOSER, 'world'))
    typed(p, f'({text} 12 7 nil)')
    p.untouched((RIGHT, start), (RIGHT, start), (RIGHT, start))
    return p.server.eval(TYPED).startswith(f'({text} ')


def card(p):
    name = 'completion at point'
    compose(p, '')
    p.server.keys('-M', 'ctrl', '-k', 'a', '-k', 'k', '-m', 'ctrl')
    p.server.keys('/')
    p.shows(name)
    row, other = p.at(name, '/compact'), p.at(name, '/clear')
    p.untouched((RIGHT, row), (MIDDLE, row), (LEFT, row, other), (LEFT, other, p.at(COMPOSER, '/')))
    p.slips(row, other)
    shown = f'(panel-text "{name}")'
    before = p.server.eval(shown)
    p.wheel(2)
    scrolled = p.server.eval(shown)
    p.wheel(-2)
    if scrolled == before or p.server.eval(shown) != before:
        raise AssertionError(f'the wheel left {scrolled} of {before}')
    # A row goes on past its text, to the card's padding.
    edge = int(p.server.eval(f'(let ((card (panel-frame "{name}"))) (+ (car (frame-position card)) (frame-pixel-width card) -16))'))
    p.drag((edge, p.at(name, '/compact')[1]))
    p.hidden(name)
    return '/compact' in p.server.eval(TYPED)


def message(p):
    p.key('F9')
    p.shows('stale rows')
    place = p.at('stale rows', 'told')
    p.untouched((LEFT, place), (LEFT, place), (RIGHT, place), (RIGHT, place), (MIDDLE, place), (LEFT, place, p.at(None, 'work line 02')))
    p.server.keys('-M', 'ctrl', '-k', 'x', '-m', 'ctrl')
    p.shows('which-key')
    place = p.at('which-key', '[a-z]')
    p.untouched((LEFT, place), (RIGHT, place), (MIDDLE, place))
    p.server.keys('-M', 'ctrl', '-k', 'g', '-m', 'ctrl')
    p.hidden('which-key')
    p.key('F11')
    p.shows('eval-chip')
    p.drag(p.at('eval-chip', '3'))
    after = p.server.eval('(with-current-buffer (window-buffer) (list (buffer-name) (> (current-column) 21)))')
    if after != '("work" t)':
        raise AssertionError(f'a click through the result: {after}')
    return True


def menu(p):
    name = 'click-menu'
    p.server.eval("""(progn (context-menu-mode 1)
      (global-set-key [tab-line mouse-1] (lambda () (interactive) (push 'header panel-ran))))""")
    place, before = p.at(None, 'work line 02'), p.state()
    outside = place[0] + 600, place[1]
    top = int(p.server.eval('(cadr (window-pixel-edges (get-buffer-window "work")))'))

    def opened():
        p.drag(place, button=RIGHT)
        p.shows(name)
    for how, close in (('beside', lambda: p.drag(outside)), ('header', lambda: p.drag((60, top + 14))),
                       ('right', lambda: p.drag(outside, button=RIGHT)), ('escape', lambda: p.key('Escape'))):
        opened()
        close()
        p.hidden(name)
        if p.state() != before:
            raise AssertionError(f'{how}: the menu closed, and {p.state()} was {before}')
    opened()
    p.untouched((LEFT, p.at(name, 'Paste'), p.at(name, 'Select')), (LEFT, p.at(name, 'Paste'), outside))
    # Down to another item with a key, the button held over the first.
    before, row = p.state(), p.at(name, 'Paste')
    p.slips(row, p.at(name, 'Select'))
    p.move(row)
    p.button(LEFT, 1)
    p.key('Down')
    p.button(LEFT, 0)
    time.sleep(0.2)
    if p.state() != before:
        raise AssertionError(f'a key between: {p.state()} was {before}')
    p.drag(p.at(name, 'Select'))
    p.drag(p.at(name, 'All'))
    p.hidden(name)
    p.server.eval('(context-menu-mode -1)')
    return p.server.eval('(with-current-buffer "work" (= (- (region-end) (region-beginning)) (buffer-size)))') == 't'


STEPS = (picker, prompt, behind, line, question, page, stale, calendar, board, message, composer, card, menu)


def journey(args, out):
    server = Server(args, out, 'pn')
    results = {}
    try:
        server.client('-n', str(server.file('a.txt')))
        server.keyboard_ready()
        server.eval(SETUP)
        panels = Panels(server)
        for step in STEPS:
            if args.only and step.__name__ not in args.only:
                continue
            try:
                panels.key('F10')
                until(lambda: server.eval('(and (get-buffer-window "work") (null panel-ran))') == 't', 10, 'the work window')
                results[step.__name__] = bool(step(panels))
            except Exception as error:  # a step's failure is its result
                results[step.__name__] = repr(error)
                for _ in range(3):  # whatever it left open
                    server.keys('-M', 'ctrl', '-k', 'bracketright', '-m', 'ctrl')
        return {**results, 'ok': all(result is True for result in results.values())}
    finally:
        server.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--romacs', required=True)
    parser.add_argument('--output', required=True)
    parser.add_argument('--tools', default=parity_live.TOOLS)
    parser.add_argument('--only', nargs='*', choices=[step.__name__ for step in STEPS])
    args = parser.parse_args()
    out = Path(args.output)
    out.mkdir(parents=True, exist_ok=False)
    try:
        results = {'panels': journey(args, out)}
    except Exception as error:  # the journey's failure is its result
        results = {'panels': {'ok': False, 'error': repr(error)}}
    print('panels', json.dumps(results['panels'], indent=1), flush=True)
    return 0 if agent_runner.report(results)['status'] == 'PASS' else 1


if __name__ == '__main__':
    sys.exit(main())
