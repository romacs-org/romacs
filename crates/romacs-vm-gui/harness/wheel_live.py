#!/usr/bin/env python3
"""Real Wayland pointer clicks, wheel detents and touchpad scrolling against the GNU fixture."""

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import signal
import struct
import sys
import time

import parity_live
from model_live import Pointer

HERE = Path(__file__).resolve().parent
INIT = f"""
(setq inhibit-startup-screen t initial-scratch-message nil)
(load {parity_live.lisp_string(str(HERE / "wheel_fixture.el"))} nil t)
(load {parity_live.lisp_string(str(parity_live.PROBE))} nil t)
(defvar wheel-live-fenced nil)
(defun wheel-live-fence () (interactive) (setq wheel-live-fenced t))
(global-set-key [f12] #'wheel-live-fence)
(with-temp-file (expand-file-name "alive" parity-probe-dir)
  (insert (number-to-string (float-time))))
"""


def pointer_position(engine):
    value = engine.ask("(prin1-to-string (cdr (mouse-pixel-position)))")
    if pair := re.fullmatch(r"\((-?\d+) \. (-?\d+)\)", value):
        return tuple(map(int, pair.groups()))


def put_pointer(engine, pointer):
    # Calibrate the compositor's origin against the actual client surface.
    pointer.move(300, 220)
    first = parity_live.wait(lambda: pointer_position(engine), 5, "pointer enters editor")
    pointer.move(320, 240)
    x0, y0 = parity_live.wait(
        lambda: pos if (pos := pointer_position(engine)) and pos != first else None,
        5, "pointer moves inside editor",
    )
    x, y = engine.ask("(wheel-fixture-coordinates 'plain)")
    xy = (320 + x - x0, 240 + y - y0)
    pointer.move(*xy)
    parity_live.wait(lambda: pointer_position(engine) == (x, y), 5, "pointer reaches test glyph")
    return xy


def fence(engine, pointer):
    # Drain Wayland pointer packets before sending the keyboard fence.
    pointer.send(1, 0, struct.pack("<I", 6))
    for _ in pointer.events(6):
        pass
    engine.keys(("-k", "F12"))
    parity_live.wait(lambda: engine.ask("wheel-live-fenced"), 5, "native keyboard fence")


def finger(engine, steps, at=None):
    """Move two fingers by STEPS of a touchpad's units, down the text when positive,
    over AT or the test glyph; where that is."""
    engine.ask("(setq wheel-live-fenced nil)")
    pointer = Pointer(engine.env)
    pointer.sock.settimeout(5)
    try:
        if at:
            pointer.move(*at)
        else:
            at = put_pointer(engine, pointer)
        for step in steps:
            pointer.send(5, 5, struct.pack("<I", 1))  # axis_source: finger
            pointer.send(5, 3, struct.pack("<IIi", int(time.time() * 1000) & 0xffffffff, 0, int(step * 256)))
            pointer.send(5, 4)  # frame
            time.sleep(.004)
        pointer.send(5, 5, struct.pack("<I", 1))
        pointer.send(5, 6, struct.pack("<II", int(time.time() * 1000) & 0xffffffff, 0))  # axis_stop
        pointer.send(5, 4)
        fence(engine, pointer)
    finally:
        pointer.sock.close()
    return at


def finger_scroll(engine):
    """Text follows the finger pixel by pixel, in a file and in a chat, down and back."""
    results = {}
    for name, setup in (("file", "(wheel-fixture-setup 'single)"), ("chat", "(wheel-fixture-chat-setup)")):
        engine.ask(f"(prin1-to-string {setup})")
        at = None
        for case, steps, depth in (("down", [12] * 10 + [.4] * 5, 122), ("up", [-7] * 11, 45), ("top", [-30] * 3, 0)):
            at = finger(engine, steps, at)
            results[f"{name}/finger-{case}"] = {"gnu": str(depth), "romacs": engine.ask("(number-to-string (wheel-fixture-depth))")}
    return results


def chat_wheel(engine):
    # The chat has no GNU counterpart: one notch scrolls one screen line,
    # as it does in the fixture's plain buffer.
    expected = engine.ask("(prin1-to-string (wheel-fixture-chat-setup))")
    engine.ask("(setq wheel-live-fenced nil)")
    pointer = Pointer(engine.env)
    pointer.sock.settimeout(5)
    try:
        put_pointer(engine, pointer)
        pointer.wheel(1)
        fence(engine, pointer)
    finally:
        pointer.sock.close()
    return {"gnu": expected, "romacs": engine.ask("(prin1-to-string (wheel-fixture-chat-result))")}


def library_picker(engine):
    """Scroll, shrink the panel, wheel and insert the row under the pointer."""
    engine.ask("""(progn
      (require 'library-ui-pick)
      (delete-other-windows)
      (switch-to-buffer (get-buffer-create "Atlas.org"))
      (org-mode)
      (setq library-sources nil library-database (expand-file-name "books.sqlite" user-emacs-directory))
      (dotimes (i 48) (library-add (format "demo:%d" i) (format "Book %02d" i) :type 'book))
      (pixel-scroll-precision-mode 1)
      (setq mouse-wheel-scroll-amount '(2))
      (defun wheel-live-picker ()
        (when-let* ((mini (active-minibuffer-window)) (frame romacs-complete--layer)
                    ((frame-visible-p frame)) (w (frame-first-window frame)))
          (with-current-buffer (window-buffer mini)
            (when-let* (((eq minibuffer-completion-table 'library-ui-pick--table))
                        (names romacs-complete--candidates) (index romacs-complete--index)
                        ((>= index 0)))
              (with-current-buffer (window-buffer w)
                (when-let* (((eq names romacs-complete--shown))
                            (at (text-property-any (point-min) (point-max) 'romacs-complete-index index))
                            (first (get-text-property (point-min) 'romacs-complete-index))
                            (pos (posn-at-point at w)) (top (posn-at-point (point-min) w)))
                  (let ((y (+ (cadr (window-inside-pixel-edges w)) 5)))
                    (list (aref names index) (frame-edges frame)
                          (+ y (cdr (posn-x-y pos))) (aref names first)
                          (+ y (cdr (posn-x-y top)))))))))))
      t)""")

    def state():
        return engine.ask("(wheel-live-picker)")

    def open_picker():
        engine.keys(("-M", "ctrl", "-k", "c", "-k", "l", "-m", "ctrl", "library:", "-k", "Return"))
        return parity_live.wait(state, 5, "Library panel")

    def scroll():
        engine.keys(("-M", "ctrl", *(["-k", "n"] * 28), "-m", "ctrl"))
        parity_live.wait(lambda: (state() or [None])[0] == "Book 28", 5, "scroll past the edge")

    engine.randr(1920, 1080)
    open_picker()
    assert engine.ask("(window-live-p romacs-complete--preview-window)"), "no wide preview"
    scroll()
    size = 830, 500
    engine.randr(*size)

    def resized():
        if row := state():
            _, (_, top, right, bottom), y, _, _ = row
            if right <= size[0] and top + y < bottom <= size[1]:
                return row

    title, (left, top, _, _), y, _, first_y = parity_live.wait(resized, 5, "panel and selection fit")
    assert title == "Book 28", title
    pointer = Pointer(engine.env)

    def point_at(y):
        pointer.move(left + 100, top + y, size)
        parity_live.wait(lambda: pointer_position(engine) == (100, y), 5, "pointer on row")

    def click(y, book):
        point_at(y)
        pointer.button(True)
        parity_live.wait(lambda: state()[0] == book, 5, "press selects")
        pointer.button(False)
        parity_live.wait(lambda: engine.ask("(zerop (minibuffer-depth))"), 5, "click inserts")
        text = engine.ask('(with-current-buffer "Atlas.org" (buffer-substring-no-properties (point-min) (point-max)))')
        assert text.startswith("[[library:") and text.endswith(f"][{book}]]"), text

    try:
        point_at(y)
        first = state()[3]
        pointer.wheel(1)
        expected = f"Book {int(first.split()[1]) + 2:02d}"
        parity_live.wait(lambda: state()[3] == expected, 5, "precision mode respects the wheel step")
        click(first_y, state()[3])
        engine.ask('(with-current-buffer "Atlas.org" (erase-buffer) t)')
        open_picker()
        scroll()
        click(state()[2], "Book 28")
    finally:
        pointer.sock.close()


def run(engine):
    capture = json.loads((HERE / "wheel_oracle.json").read_text())
    expected = capture["commands"] | {
        "single/2-notches": capture["regressions"]["single/2-notches-state"],
    }
    results = {}
    for layout, action in (("single", "wheel-down"), ("below", "wheel-down"), ("below", "click"), ("single", "2-notches")):
        engine.ask(f"(wheel-fixture-setup '{layout})")
        assert engine.ask("(prin1-to-string (wheel-fixture-state))") == "(origin 1 1 1)", layout
        engine.ask("(setq wheel-live-fenced nil)")
        pointer = Pointer(engine.env)
        pointer.sock.settimeout(5)
        try:
            xy = put_pointer(engine, pointer)
            if action == "click":
                pointer.click(*xy)
            else:
                pointer.wheel(1)
                if action == "2-notches":
                    time.sleep(.035)
                    pointer.wheel(1)
            fence(engine, pointer)
        finally:
            pointer.sock.close()
        case = f"{layout}/{action}"
        actual = engine.ask("(prin1-to-string (wheel-fixture-result))")
        results[case] = {"gnu": expected[case], "romacs": actual}
    results |= finger_scroll(engine)
    results["chat/wheel-down"] = chat_wheel(engine)
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--romacs", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--work", type=Path, default=Path(os.environ.get("TMPDIR", "/tmp")))
    parser.add_argument("--tools", default=parity_live.TOOLS)
    args = parser.parse_args()
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    args.output.mkdir(parents=True)
    root, home, env = parity_live.private_tree("romacs", args.work, args.tools, prefix="wh-")
    engine = parity_live.romacs_engine(str(args.romacs.resolve()), root, home, env, INIT, None,
                                       20, args.tools)
    try:
        results = run(engine)
        library_picker(engine)
    finally:
        engine.stop()
    (args.output / "report.json").write_text(json.dumps(results, indent=2) + "\n")
    failures = [f"{case}: expected GNU {row['gnu']}, got {row['romacs']}"
                for case, row in results.items() if row["gnu"] != row["romacs"]]
    assert not failures, "\n".join(failures)
    # A failed run's stay to be looked at.
    shutil.rmtree(root, ignore_errors=True)


if __name__ == "__main__":
    main()
