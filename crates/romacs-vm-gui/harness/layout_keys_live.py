#!/usr/bin/env python3
"""Shortcuts typed on a layout that writes no Latin letters, and the text such
a layout must keep.

A keyboard with real layouts, us and gr for most (layout_keyboard.py), types each
case into a private session, on Wayland or on X11. A case sets up a buffer or
a question, types its keys and compares what Lisp says after. Prints one line
a case and writes OUTPUT/report.json; exits 1 when one differs.

usage: layout_keys_live.py --binary PATH --output NEW_DIRECTORY [--display wayland|x11] [--case TEXT]
"""
import argparse
import dataclasses
import json
import os
from pathlib import Path
import sys
import time

import layout_keyboard
import live_oracle as live
import scene_helpers as scenes

INIT = Path(__file__).resolve().parent / 'layout_keys/layout-keys.el'
QUESTION = '(progn (lk-text "") (setq lk-ask (lambda () {})))'


@dataclasses.dataclass(frozen=True)
class Case:
    """KEYS are the keyboard's own, named by their US letter, after the name
    of one of LAYOUT's; `~' waits. PROBE prints as WANT after them."""
    name: str
    setup: str
    keys: str
    probe: str
    want: str
    layout: str = 'us,gr'


def question(name, form, keys, want):
    return Case(name, QUESTION.format(form), f'gr F6 ~ {keys}', '(lk-answers)', f'((answer {want}))')


def text(name, before, keys, want, setup='', probe='(buffer-string)'):
    return Case(name, f'(progn (lk-text {json.dumps(before, ensure_ascii=False)}) {setup})', keys, probe, want)


def unsaved(name, asks, answer, want, layout='gr', setup=''):
    """A question that leaves nothing armed: the answer counted, the buffer's text, no question pending."""
    return Case(name, f'(progn (lk-unsaved "x") {setup})', f'{layout} {asks} ~ {answer}',
                "(list (lk-commands 'quit) (buffer-string) romacs-gui-pending)", want)


def both(name, setup, keys, probe, greek, latin):
    """The same keys under Greek and under Latin."""
    return (Case(name, setup, f'gr {keys}', probe, greek), Case(f'{name}, Latin', setup, f'us {keys}', probe, latin))


CASES = (
    text('C-g stops a loop', '', 'gr F5 ~ C-g', '(stopped)', probe="(lk-commands 'stopped)"),
    text('C-g while idle', '', 'gr C-g', '(keyboard-quit)', probe="(lk-commands 'keyboard-quit)"),
    text('M-x', '', 'gr M-x s', '(1 "σ")', probe='(list (minibuffer-depth) (minibuffer-contents-no-properties))'),
    text('C-x b, and an accent in the minibuffer', '', 'gr C-x b ~ ; a', '(1 "ά")',
         probe='(list (minibuffer-depth) (minibuffer-contents-no-properties))'),
    text('a binding of the Greek key wins', '', 'gr C-v', '(lk-own)', probe="(lk-commands 'lk-own 'scroll-up-command)"),
    text('a sequence bound in neither', '', 'gr C-c z', '"C-c ζ is undefined"', probe='(current-message)'),
    Case('Dired n and q', '(lk-dired)', 'gr n n q', "(lk-commands 'dired-next-line 'quit-window 'undefined)",
         '(dired-next-line dired-next-line quit-window)'),
    Case('Evil dd', '(lk-evil "one\\ntwo\\n")', 'gr d d', '(string-lines (buffer-string) t)', '("two")'),
    Case('Evil f α', '(lk-evil "one τρια άλφα")', 'gr f a', '(list (point) (char-after))', '(8 945)'),
    Case('Evil insert', '(lk-evil "one")', 'gr i a ; a ESC', '(list (buffer-string) evil-state)', '("αάone" normal)'),
    text('a popup over text', 'x', 'gr F7 ~ n', '((next) "x")', probe="(list (lk-commands 'next) (buffer-string))"),
    text('a letter no popup key', 'x', 'gr F7 ~ z', '"ζx"'),
    text('a floating menu', 'x', 'gr F8 ~ n', '((next) "x")', probe="(list (lk-commands 'next) (buffer-string))"),
    text('C-h k', '', 'gr C-h k C-x b ~', 't', probe='(and (get-buffer "*Help*") (with-current-buffer "*Help*" (save-excursion (goto-char 1) (and (search-forward "C-x b" nil t) t))))'),
    question('y-or-n-p yes', '(y-or-n-p "Go? ")', 'y', 't'),
    question('y-or-n-p wrong, then no', '(y-or-n-p "Go? ")', 'a ~ ~ n', 'nil'),
    question('y-or-n-p with read-key', '(let ((y-or-n-p-use-read-key t)) (y-or-n-p "Go? "))', 'y', 't'),
    question('map-y-or-n-p', "(lk-object-walk '(1 2 3))", 'y n y', '(1 3)'),
    question('map-y-or-n-p with read-key', "(let ((y-or-n-p-use-read-key t)) (lk-object-walk '(1 2 3)))", 'y n y', '(1 3)'),
    question('read-multiple-choice', """(car (read-multiple-choice "Which" '((?a "all") (?z "zero"))))""", 'z', '122'),
    question('read-multiple-choice in the minibuffer', """(let ((read-char-choice-use-read-key nil)) (car (read-multiple-choice--from-minibuffer "Which" '((?a "all") (?z "zero")) nil nil)))""", 'z', '122'),
    question('read-char-choice', '(read-char-choice "Which" (list ?a ?z))', 'z', '122'),
    question('read-char-choice with read-key', '(let ((read-char-choice-use-read-key t)) (read-char-choice "Which" (list ?a ?z)))', 'z', '122'),
    question('a short read-answer', """(let ((read-answer-short t)) (read-answer "Which" '(("all" ?a "all") ("zero" ?z "zero"))))""", 'z', '"zero"'),
    question('a key read as it is', '(list (read-key "Key") (read-char "Char"))', 'n ~ n', '(957 957)'),
    text('query-replace', 'a a a', 'gr F6 ~ y ~ n ~ y', '"b a b"', setup='(setq lk-ask (lambda () (query-replace "a" "b")))'),
    text('a macro of Greek keys under us', 'xy', 'gr C-x S-9 C-f a C-x S-0 us C-x e', '("xαyα" (6 945))',
         probe='(list (buffer-string) (append last-kbd-macro nil))'),
    text('a macro of us keys under Greek', 'xy', 'us C-x S-9 C-f a C-x S-0 gr C-x e', '("xaya" (6 97))',
         probe='(list (buffer-string) (append last-kbd-macro nil))'),
    Case('a macro of a Greek letter that was a command', '(lk-dired)', 'gr C-x S-9 n C-x S-0 us C-x e',
         "(list (lk-commands 'dired-next-line 'undefined) (append last-kbd-macro nil))", '((dired-next-line dired-next-line) (110))'),
    text('text with accents', '', 'gr a ; a S-; i S-a SPC q', '"αάϊΑ ;"'),
    text('text in isearch', 'αβγ δα', 'gr C-s a C-s RET', '7', probe='(point)'),
    text('quoted text', '', 'gr C-q a', '((quoted-insert) "α")', probe="(list (lk-commands 'quoted-insert 'romacs-mode-menu) (buffer-string))",
         setup="(use-local-map (define-keymap \"C-;\" #'undefined))"),
    text('a bound C-; wins over C-q', '', 'gr C-q', '(romacs-mode-menu)', probe="(lk-commands 'quoted-insert 'romacs-mode-menu)"),
    text('text through an input method', '', 'gr a n', '"αν"', setup='(set-input-method "cyrillic-translit")'),
    Case('text to a terminal\'s program', '(lk-terminal)', 'gr a ; a n RET ~',
         '(and (string-search "αάν\\nαάν" (buffer-string)) t)', 't'),
    Case('Greek alone', '(lk-dired)', 'gr n C-x b', "(list (lk-commands 'dired-next-line) (minibuffer-depth))",
         '((dired-next-line) 1)', layout='gr'),
    Case('Dvorak keeps its own keys', '(lk-dired)', "us l q", "(lk-commands 'dired-next-line 'quit-window 'undefined)",
         '(dired-next-line undefined)', layout='us:dvorak'),
    Case('q the first Greek key', '(lk-dired)', 'gr q', "(lk-commands 'quit-window 'undefined)", '(quit-window)'),
    Case('AZERTY after Greek', '(lk-dired)', 'gr n fr m', "(lk-commands 'dired-next-line 'dired-mark 'undefined)",
         '(dired-next-line undefined)', layout='gr,fr'),
    Case('Dvorak after Greek', '(lk-dired)', 'gr n us q', "(lk-commands 'dired-next-line 'quit-window 'undefined)",
         '(dired-next-line undefined)', layout='gr,us:dvorak'),
    unsaved('closing: n', 'F9', 'n', '(nil "x" nil)'),
    unsaved('closing: y', 'F9', 'y', '((quit) "x" nil)'),
    unsaved('closing: another key', 'F9', 'a', '(nil "αx" nil)'),
    unsaved('closing: another key, Latin', 'F9', 'a', '(nil "ax" nil)', 'us'),
    unsaved('closing in Evil normal state', 'F9', 'y', '((quit) "x" nil)', setup='(evil-local-mode 1) (evil-normal-state)'),
    unsaved('closing in Evil normal state, Latin', 'F9', 'y', '((quit) "x" nil)', 'us', '(evil-local-mode 1) (evil-normal-state)'),
    *(unsaved(f'the window closes in a search: {answer}, {layout}', 'C-s z ~ ~ ~ ~', answer, f'({noted} "x" nil)', layout, '(lk-close-soon)')
      for layout in ('gr', 'us') for answer, noted in (('n', 'nil'), ('y', '(quit)'))),
    Case('closing: C-x C-s', '(lk-unsaved "x")', 'gr F9 ~ C-x C-s', "(list (lk-commands 'quit 'save-buffer) (buffer-modified-p) romacs-gui-pending)",
         '((save-buffer) nil nil)'),
    unsaved('closing: C-g', 'F9', 'C-g', '(nil "x" nil)'),
    unsaved('quitting: n', 'F10', 'n', '(nil "x" nil)'),
    unsaved('quitting: y', 'F10', 'y', '((quit) "x" nil)'),
    *both('a popup over Evil normal state', '(lk-evil "x")', 'F7 ~ S-u', '(buffer-string)', '"x"', '"x"'),
    *both('a popup over Dired', '(lk-dired)', 'F7 ~ b', "(lk-commands 'undefined 'self-insert-command)", '(undefined)', '(undefined)'),
    *both('a popup over a terminal', '(progn (lk-terminal) (keymap-popup lk-popup-map))',
          '~ z ~ a RET ~', """(seq-find (lambda (text) (string-search (concat text "\n" text) (buffer-string))) '("ζα" "za" "zα"))""", '"ζα"', '"za"'),
    text('a prefix the menu does not finish', 'x', 'gr F8 ~ g z', '"γζx"'),
    text('a macro of a menu\'s keys', '', 'gr C-x S-9 F8 ~ g z ~ F8 ~ n C-x S-0', '(f8 947 950 f8 110)', probe='(append (seq-take last-kbd-macro 5) nil)'),
    text('Caps Lock', '', 'gr CAPS C-x b CAPS ~ a', '(1 "α")', probe='(list (minibuffer-depth) (minibuffer-contents-no-properties))'),
    Case('Caps Lock in Dired', '(lk-dired)', 'gr CAPS m CAPS', "(lk-commands 'dired-mark 'dired-do-chmod 'undefined)", '(dired-do-chmod)'),
    text('AltGr', '', 'gr AltGr-e', '"€"'),
    Case('AltGr in Dired', '(lk-dired)', 'gr n AltGr-e', "(lk-commands 'dired-next-line 'dired-find-file 'undefined)", '(dired-next-line undefined)'),
)


class Editor:
    """The session's binary, spoken to by files (`lk-serve')."""

    def __init__(self, session, timeout):
        self.session, self.timeout, self.count = session, timeout, 0

    def evaluate(self, form, timeout=None):
        home = self.session.home
        self.count += 1
        reply = home / f'reply-{self.count}'
        (home / 'request.new').write_text(f'({json.dumps(str(reply))} . {form})')
        os.replace(home / 'request.new', home / 'request')
        scenes.wait(reply.exists, timeout or self.timeout, f'an answer to {form}', self.session.process)
        return reply.read_text()

    def probe(self, form, want, seconds):
        """What FORM prints as, once that is WANT or SECONDS have passed."""
        deadline = time.monotonic() + seconds
        while (value := self.evaluate(form)) != want and time.monotonic() < deadline:
            time.sleep(.05)
        return value


def type_keys(keyboard, layout, keys):
    groups = [name.partition(':')[0] for name in layout.split(',')]
    for word in keys.split():
        if word in groups:
            keyboard.set_group(groups.index(word))
        elif word == '~':
            time.sleep(.5)
        else:
            keyboard.press(word)
            time.sleep(.04)


def run_case(editor, keyboards, case, seconds):
    """What CASE got, and whether the editor still answers after it."""
    try:
        setup = editor.evaluate(f'(progn {case.setup} nil)')
        keyboard = keyboards(case.layout)
        keyboard.set_group(0)
        type_keys(keyboard, case.layout, case.keys)
        got = editor.probe(case.probe, case.want, seconds) if setup == 'nil' else setup
    except (RuntimeError, AssertionError, TimeoutError) as problem:
        got = f'no answer: {problem}'
    return got, leave_case(editor, keyboards)


def leave_case(editor, keyboards):
    """Out of what a case left open, for the next one: whether the editor answers."""
    latin = keyboards('us,gr')
    for _ in range(4):
        latin.set_group(0)
        latin.press('C-g')
        time.sleep(.1)
        try:
            if editor.evaluate('(lk-idle-p)', 5) == 't':
                return True
        except (RuntimeError, AssertionError, TimeoutError):
            pass
    return False


def run_session(args, cases, output):
    """The results of CASES in one session, up to one that leaves it stuck."""
    results = []
    x11 = args.display == 'x11'
    compositor = {}
    def before_launch(session):
        compositor['socket'] = session.env['WAYLAND_DISPLAY']
        if x11:
            layout_keyboard.x_server(session)
    with live.session(args.binary, output, prefix='lk-', init=INIT.read_text(), tools=args.tools,
                      args=('--loadup', *(('--world-store', str(args.world_store)) if args.world_store else ())),
                      before_launch=before_launch) as session:
        editor = Editor(session, args.timeout)
        editor.evaluate('t')
        if x11:
            layout_keyboard.focus_x_window(session.env['DISPLAY'])
        made = {}
        def keyboards(layout):
            if layout not in made:
                made[layout] = layout_keyboard.Keyboard(compositor['socket'], layout)
            return made[layout]
        editor.timeout = args.seconds + 10
        for case in cases:
            got, answers = run_case(editor, keyboards, case, args.seconds)
            results.append({'case': case.name, 'ok': got == case.want and answers, 'got': got, 'want': case.want, 'stuck': not answers})
            print(f"{'ok  ' if results[-1]['ok'] else 'FAIL'} {case.name}: {got}" + ('' if got == case.want else f'   wanted {case.want}')
                  + ('' if answers else '   and the session answers no more'), flush=True)
            if not answers:
                break
    return results


def run(args, cases):
    """Every case's result: a stuck session costs its own case, and a new one goes on."""
    results = []
    while len(results) < len(cases):
        output = args.output / f'session-{len(results)}'
        output.mkdir()
        results += run_session(args, cases[len(results):], output)
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--binary', required=True)
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--tools', default=os.environ.get('ROMACS_DISPLAY_TOOLS'))
    parser.add_argument('--display', choices=('wayland', 'x11'), default='wayland')
    parser.add_argument('--case', default='', help='only the cases whose name has this text')
    parser.add_argument('--seconds', type=float, default=3, help='the longest a case waits for its result')
    parser.add_argument('--timeout', type=float, default=180, help='the longest the start may take')
    parser.add_argument('--world-store', type=Path, help='a store kept from run to run, which spares a minute of the start')
    args = parser.parse_args()
    cases = [case for case in CASES if args.case in case.name]
    if not cases:
        parser.error(f'no case has {args.case!r} in its name')
    args.output.mkdir(parents=True)
    results = run(args, cases)
    (args.output / 'report.json').write_text(json.dumps(results, indent=1, ensure_ascii=False) + '\n')
    print(f"{sum(result['ok'] for result in results)} of {len(cases)} cases as wanted")
    return 0 if all(result['ok'] for result in results) else 1


if __name__ == '__main__':
    sys.exit(main())
