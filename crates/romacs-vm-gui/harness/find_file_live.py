#!/usr/bin/env python3
"""File visits on the full machine in a private compositor, by real keys.

close-prompts: closing the window over an open prompt, with modified text
shown or hidden, asks first and changes nothing when refused.
scroll: motion reveals point minimally, Romacs's default
`scroll-conservatively' 101; GNU's default 0 recentres instead, which
scroll_invisible_live covers.
dedicated: a visit leaves dedicated windows showing their own buffers.
"""
import argparse
import contextlib
import json
from pathlib import Path
import subprocess
import time

import live_oracle as live
import scene_helpers as scenes
from scene_helpers import current_rows


ORIGINAL = "Original sentinel\nsecond line\n"
SCROLL = "\n".join(f"ROW {i:03d} λ" for i in range(1, 151))
PROMPTS = {"find": "Find file:", "switch": "Switch to buffer", "mx": "M-x "}
DISCARD = "unsaved changes?"    # the question's last row, as its toast wraps it
INIT = """
(setq inhibit-startup-screen t
      switch-to-buffer-in-dedicated-window 'pop)
(defvar dedicated-origin nil)
(defvar dedicated-neighbor nil)
(defun dedicated-reset ()
  (interactive)
  (when (window-live-p dedicated-origin)
    (set-window-dedicated-p dedicated-origin nil)
    (select-window dedicated-origin))
  (delete-other-windows)
  (setq dedicated-origin (selected-window))
  (set-window-buffer dedicated-origin (get-buffer-create "dedicated-source"))
  (set-window-dedicated-p dedicated-origin t)
  (setq dedicated-neighbor (split-window-below))
  (set-window-buffer dedicated-neighbor (get-buffer-create "dedicated-neighbor"))
  (set-window-dedicated-p dedicated-neighbor 'weak))
(defun dedicated-check ()
  (interactive)
  (message (if (and (not (memq (selected-window) (list dedicated-origin dedicated-neighbor)))
                    (eq (window-dedicated-p dedicated-origin) t)
                    (eq (window-dedicated-p dedicated-neighbor) 'weak)
                    (equal (buffer-name (window-buffer dedicated-origin)) "dedicated-source")
                    (equal (buffer-name (window-buffer dedicated-neighbor)) "dedicated-neighbor"))
               "Dedicated panes preserved" "Dedicated panes check failed")))
(keymap-global-set "<f7>" #'dedicated-reset)
(keymap-global-set "<f8>" #'dedicated-check)
(dolist (entry '(("dedicated-source" . "Dedicated source\n")
                 ("dedicated-neighbor" . "Dedicated neighbor\n")
                 ("dedicated-target" . "Dedicated switch destination\n")))
  (with-current-buffer (get-buffer-create (car entry)) (insert (cdr entry))))
"""


def check_close_prompts(ui, work, report):
    """Closing the window protects modified visits, shown or hidden, over any prompt."""
    ui.answer("find", "original.txt")
    ui.wait_visible("Original sentinel")
    ui.control("e")
    ui.keys(" DIRTY")
    expected = "Original sentinel DIRTY"
    ui.wait_visible(expected)
    clip = scenes.document_clip(ui.trace(), [expected, "second line"])
    ui.answer("switch", "other")
    ui.keys("Other sentinel")
    ui.wait_visible("Other sentinel")
    ui.answer("switch", "original.txt")
    ui.wait_visible(expected)
    cases = [("outside", None, False), *((f"{prompt}-{state}", prompt, state == "hidden")
                                         for prompt in PROMPTS for state in ("visible", "hidden"))]
    for index, (name, prompt, hidden) in enumerate(cases):
        if hidden:
            ui.answer("switch", "other")
            ui.wait_visible("Other sentinel")
        before = scenes.document_rows(ui.trace(), clip)
        if prompt:
            ui.prompt(prompt)
        ui.close_window()
        ui.wait_visible(DISCARD)
        if index < 2:    # past a message's time: `y' still means discard
            time.sleep(3)
            ui.close_window()    # asked again, not answered
            ui.wait_visible(DISCARD)
            assert ui.shows(DISCARD), f"CLOSE_QUESTION_STAYS: {name}"
        # The question ends the prompt, so no answer can go into it.
        assert not (prompt and ui.shows(PROMPTS[prompt])), f"CLOSE_ENDS_PROMPT: {name}"
        ui.capture(name + "-confirmation")
        ui.control("g") if index % 2 else ui.keys("n")
        ui.wait_visible("Cancelled")
        assert scenes.document_rows(ui.trace(), clip) == before, f"CLOSE_CANCEL_DOCUMENT: {name}"
        assert (work / "original.txt").read_text() == ORIGINAL, f"CLOSE_CANCEL_DISK: {name}"
        ui.prompt("find")
        ui.control("g")
        ui.wait_gone(PROMPTS["find"])
        if hidden:
            ui.answer("switch", "original.txt")
        ui.keys("!")
        expected += "!"
        ui.wait_visible(expected)
        assert scenes.document_rows(ui.trace(), clip) == [expected, "second line"], f"CLOSE_CANCEL_POINT: {name}"
    ui.prompt("switch")
    ui.close_window()
    ui.wait_visible(DISCARD)
    ui.keys("y")
    ui.proc.wait(timeout=ui.timeout)
    assert ui.proc.returncode == 0, "CLOSE_EXPLICIT_DISCARD_EXIT"
    assert (work / "original.txt").read_text() == ORIGINAL, "CLOSE_DISCARD_DISK"
    report["close_cases"] = [name for name, _, _ in cases]


def scroll_state(trace):
    """The top row's number, the caret's place and point, from TRACE's last frame."""
    publication = None
    for line in trace.split("\n"):
        if '"cursor-publication"' in line:
            with contextlib.suppress(json.JSONDecodeError):
                publication = json.loads(line)
    assert publication is not None, "SCROLL_CURSOR_PUBLICATION_REQUIRED"
    cursors = [c for c in publication["cursors"] if c["active"]]
    assert len(cursors) == 1, "SCROLL_ONE_ACTIVE_CURSOR"
    cursor = cursors[0]
    point = next(p["point_byte"] for p in publication["points"] if p["id"] == cursor["window"])
    rows = [row for row in current_rows(trace) if row.startswith("ROW ")]
    assert rows, "SCROLL_DOCUMENT_ROWS_REQUIRED"
    return {"top": int(rows[0][4:7]), "cursor": [cursor["x"], cursor["y"]], "point_byte": point}


def check_scroll(ui, work, report):
    """Motion reveals minimally, and motion refused at the end changes nothing."""
    ui.answer("find", "scroll.txt")
    ui.wait_visible("ROW 001 λ")
    previous = scroll_state(ui.trace())
    for _ in range(150):
        ui.control("n")
        current = scroll_state(ui.trace())
        if current["top"] != previous["top"]:
            break
        previous = current
    else:
        raise AssertionError("SCROLL_BOUNDARY_NOT_EXERCISED")
    ui.capture("scroll-first-edge-reveal")
    report["edge_transition"] = [previous, current]
    assert current["top"] == previous["top"] + 1, "NATIVE_MINIMAL_SCROLL_REVEAL"
    assert current["cursor"] == previous["cursor"], "NATIVE_SCROLL_CARET_STABLE_AT_EDGE"
    ui.keys("-M", "ctrl", "n" * 160, "-m", "ctrl")
    ui.wait_visible("End of buffer")
    stable = scroll_state(ui.trace())
    ui.capture("scroll-eof")
    for _ in range(3):
        ui.control("n")
        assert scroll_state(ui.trace()) == stable, "NATIVE_EOF_POINT_VIEWPORT_AND_CARET_STABLE"
    ui.control("p", "n")
    back = scroll_state(ui.trace())    # in the goal column, not at the row's end
    assert (back["top"], back["cursor"][1]) == (stable["top"], stable["cursor"][1]), "NATIVE_REVERSE_FROM_EOF_RETURNS_TO_THE_ROW"
    assert (work / "scroll.txt").read_text() == SCROLL, "SCROLL_NAVIGATION_CHANGED_DISK"


def check_dedicated(ui, _work, _report):
    """A file, a directory and a buffer each open beside the dedicated windows."""
    for name, prompt, argument, destination in (
            ("file", "find", "original.txt", "Original sentinel"),
            ("directory", "find", "dir/", "Dired destination"),
            ("switch", "switch", "dedicated-target", "Dedicated switch destination")):
        ui.keys("-k", "F7")
        ui.wait_visible("Dedicated source")
        ui.wait_visible("Dedicated neighbor")
        ui.answer(prompt, argument)
        ui.wait_visible(destination)
        ui.keys("-k", "F8")
        ui.wait_visible("Dedicated panes preserved")
        ui.capture("dedicated-" + name)


JOURNEYS = {"close-prompts": check_close_prompts, "scroll": check_scroll, "dedicated": check_dedicated}


class Ui:
    """The session's keyboard and what its screen shows."""

    def __init__(self, session, output, timeout, report):
        self.proc, self.env, self.log = session.process, session.env, session.log
        self.output, self.timeout, self.report = output, timeout, report

    def trace(self):
        return self.log.read_text(errors="replace")

    def shows(self, text):
        return any(text in row for row in current_rows(self.trace()))

    def wait(self, pred, what):
        scenes.wait(pred, self.timeout, what, self.proc)

    def wait_visible(self, text):
        self.wait(lambda: self.shows(text), f"observed {text!r}")

    def wait_gone(self, text):
        self.wait(lambda: not self.shows(text), f"{text!r} gone")

    def keys(self, *parts):
        subprocess.run(["wtype", "-d", "75", *parts], env=self.env, check=True, timeout=30)
        time.sleep(0.2)

    def control(self, *chords):
        for key in chords:
            self.keys("-M", "ctrl", key, "-m", "ctrl")

    def close_window(self):
        self.keys("-M", "alt", "-k", "F4", "-m", "alt")

    def prompt(self, name):
        """Open the prompt NAME: find, switch or mx."""
        if name == "mx":
            self.keys("-M", "alt", "x", "-m", "alt")
        else:
            self.control("x")
            self.control("f") if name == "find" else self.keys("b")
        self.wait_visible(PROMPTS[name])

    def answer(self, name, text):
        """Open the prompt NAME and answer it with TEXT."""
        self.prompt(name)
        self.keys(text, "-k", "Return")
        self.wait_gone(PROMPTS[name])

    def capture(self, name):
        subprocess.run(["grim", str(self.output / f"{name}.png")], env=self.env, check=True, timeout=10)
        self.report["steps"].append({"name": name, "rows": current_rows(self.trace())})


def run(journey, args):
    """Run JOURNEY in its own session; its report."""
    output = args.output / journey
    output.mkdir(parents=True, exist_ok=True)
    report = {"binary": str(args.binary.resolve()), "journey": journey, "status": "FAIL", "steps": []}

    def prepare(session):
        work = session.work
        (work / "original.txt").write_text(ORIGINAL)
        (work / "scroll.txt").write_text(SCROLL)
        (work / "dir").mkdir()
        (work / "dir" / "Dired destination").touch()

    with live.session(args.binary, output, prefix="find-file-live-", init=INIT, size=args.size,
                      prepare=prepare, report=report) as session:
        ui = Ui(session, output, args.timeout, report)
        try:
            ui.wait(lambda: '"ready":true' in ui.trace(), "native GUI ready")
            JOURNEYS[journey](ui, session.work, report)
            report["status"] = "PASS"
        except Exception:
            # The failure's screen, while the session still shows it.
            if session.process.poll() is None:
                scenes.shot(output / "failure.png", session.env, report)
            raise
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--timeout", type=float, default=45)
    parser.add_argument("--journey", action="append", choices=JOURNEYS, help="default: each in turn")
    parser.add_argument("--size", default="1000x600")
    args = parser.parse_args()
    reports = [run(journey, args) for journey in args.journey or JOURNEYS]
    for report in reports:
        print(json.dumps({key: value for key, value in report.items() if key != "steps"}, ensure_ascii=False))
    return any(report["status"] != "PASS" for report in reports)


if __name__ == "__main__":
    raise SystemExit(main())
