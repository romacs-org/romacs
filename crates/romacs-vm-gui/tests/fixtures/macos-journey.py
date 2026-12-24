"""Drive an installed editor on a macOS desktop as its user does.

    python3 macos-journey.py EDITOR [--cef DIR]

Reads the application menu, types and saves with real keys, refuses and accepts AppKit's own request to
quit, and quits with Command-Q. With --cef it also draws a page and plays a
clip in the window. It needs leave to send keys (Accessibility); without it
the first key fails the run.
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

from importlib.util import module_from_spec, spec_from_file_location

spec = spec_from_file_location("smoke", Path(__file__).with_name("macos-smoke.py"))
smoke = module_from_spec(spec)
spec.loader.exec_module(smoke)

FRONT = """tell application "System Events"
  set editor to first application process whose unix id is {pid}
  set frontmost of editor to true
  delay 0.3
  if frontmost of editor is false then error "The editor has no focus"
  {keys}
end tell"""
QUIT = """ObjC.import("AppKit");
$.NSRunningApplication.runningApplicationWithProcessIdentifier({pid}).terminate"""


def script(source, *language):
    done = subprocess.run(["osascript", *language, "-e", source], capture_output=True, text=True, timeout=30)
    if done.returncode:
        raise RuntimeError(done.stderr.strip())
    return done.stdout


class Editor:
    def __init__(self, binary, home):
        self.home = home
        self.log = home / "editor.log"
        env = {key: value for key, value in os.environ.items()
               if not key.startswith(("ROMACS_", "XDG_", "EMACS"))}
        env.update(HOME=str(home), ROMACS_DIAGNOSTICS="1")
        command = [binary, "--loadup", home / "probe.txt", "-l", Path(__file__).with_suffix(".el")]
        with self.log.open("wb") as output:
            self.process = subprocess.Popen(command, env=env, stdout=output, stderr=subprocess.STDOUT)

    def painted(self):
        with self.log.open(errors="replace") as lines:
            smoke.wait_for_frame(self.process, lines)

    def close(self):
        """End the editor, if it runs: asked first, as then it ends its helpers."""
        for end in (self.process.terminate, self.process.kill):
            if self.process.poll() is None:
                end()
                try:
                    self.process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    pass

    def keys(self, keys):
        return script(FRONT.format(pid=self.process.pid, keys=keys))

    def ask(self, step):
        (self.home / "ask" / step).touch()

    def state(self):
        try:
            return json.loads((self.home / "state").read_text())
        except FileNotFoundError:
            return {}

    def until(self, what, met, seconds=30):
        deadline = time.monotonic() + seconds
        while not met():
            if self.process.poll() is not None:
                raise RuntimeError(f"The editor exited with status {self.process.returncode} before: {what}")
            if time.monotonic() > deadline:
                raise RuntimeError(f"Not within {seconds} s: {what}. {self.state()}")
            time.sleep(0.1)
        print(what, flush=True)

    def ended(self):
        if self.process.wait(timeout=30) != 0 or '"reason":"kill-emacs"' not in self.log.read_text(errors="replace"):
            raise RuntimeError(f"The editor exited with status {self.process.returncode}")


def session(binary, home, drive):
    editor = Editor(binary, home)
    try:
        editor.painted()
        drive(editor)
    except BaseException:
        editor.close()
        print(editor.log.read_text(errors="replace")[-6000:], file=sys.stderr)
        raise


def everyday(editor, cef):
    probe = editor.home / "probe.txt"
    menu = editor.keys("return name of every menu item of menu 1 of menu bar item 2 of menu bar 1 of editor")
    if "Quit Romacs" not in menu:
        raise RuntimeError(f"The application menu names another program: {menu}")
    editor.keys('keystroke "typed "\n  delay 0.5\n  keystroke "s" using command down')
    editor.until("Typed text saved with Command-S", lambda: probe.read_bytes() == b"typed original\n")
    if cef:
        editor.ask("page")
        editor.until("Page painted in the window", lambda: editor.state().get("paints", 0) > 0, 90)
        editor.ask("clip")
        editor.until("Clip played in the window", lambda: editor.state().get("clip") and editor.state()["time"] >= 1, 60)
    editor.ask("refuse")
    time.sleep(1)
    for times in (1, 2):
        script(QUIT.format(pid=editor.process.pid), "-l", "JavaScript")
        editor.until(f"Request to quit refused ({times})", lambda: editor.state().get("refused") == times)
    editor.ask("accept")
    time.sleep(1)
    script(QUIT.format(pid=editor.process.pid), "-l", "JavaScript")
    editor.ended()
    print("Request to quit accepted")


def command_q(editor):
    editor.keys('keystroke "q" using command down')
    editor.ended()
    print("Command-Q quit the editor")


def furnish(home, cef):
    """A home with a file to edit and, for Chromium, a page and a clip."""
    (home / "ask").mkdir()
    (home / "probe.txt").write_bytes(b"original\n")
    if not cef:
        return
    (home / "page.html").write_text("<title>Probe</title><h1>Romacs</h1>")
    frame = b"FRAME\n" + bytes(range(256)) * 75 + b"\x80" * 9600
    (home / "clip.y4m").write_bytes(b"YUV4MPEG2 W160 H120 F25:1 Ip A1:1 C420\n" + frame * 250)
    data = home / ".local/share/romacs"
    data.mkdir(parents=True)
    (data / "cef").symlink_to(Path(cef).resolve())


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("editor")
    parser.add_argument("--cef")
    options = parser.parse_args()
    # A cancelled job ends the editor too.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        home = Path(directory).resolve()
        furnish(home, options.cef)
        session(options.editor, home, lambda editor: everyday(editor, options.cef))
        session(options.editor, home, command_q)
