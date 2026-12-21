"""Run from the checkout with a linked romacs-vm-gui on a macOS desktop."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time


def wait_for_frame(editor, log):
    deadline = time.monotonic() + 90
    ready = None
    latest = 0
    metal = False
    while editor.poll() is None and time.monotonic() < deadline:
        start = log.tell()
        line = log.readline()
        if not line.endswith("\n"):
            log.seek(start)
            time.sleep(0.1)
            continue
        if line.startswith("romacs: gpu ") and " backend=Metal " in line:
            metal = True
        elif line.startswith("{"):
            event = json.loads(line)
            if event.get("ready") is True:
                ready = event["presentation"]
            if event.get("diagnostic") == "paint" and event.get("buffer_versions"):
                latest = max(latest, event["presentation"])
        if metal and ready is not None and latest >= ready > 0:
            return
    raise RuntimeError(f"No focused, painted editor frame ({metal=}, {ready=}, {latest=})")


def run(binary, home, installed, restore):
    probe = home / "probe.txt"
    probe.write_bytes(b"original\n")
    log = home / "editor.log"
    env = {key: value for key, value in os.environ.items()
           if not key.startswith(("ROMACS_", "XDG_", "EMACS"))}
    env.update(HOME=str(home), ROMACS_DIAGNOSTICS="1")
    if not restore:
        env["ROMACS_WORLD"] = "off"
    if not installed:
        env.update(ROMACS_RUNTIME_ROOT=str(Path.cwd()), ROMACS_LISP_DIR=str(Path.cwd() / "lisp"))
    if restore:
        subprocess.run([binary, "--loadup", "--world-build"], env=env, check=True, timeout=180)
    command = [binary, "--loadup", "-Q", probe, "-l", Path(__file__).with_suffix(".el")]
    with log.open("wb") as output, subprocess.Popen(
            command, env=env, stdout=output, stderr=subprocess.STDOUT) as editor:
        try:
            with log.open(errors="replace") as lines:
                wait_for_frame(editor, lines)
            (home / "painted").touch()
            if editor.wait(timeout=80 if restore else 20) != 0:
                raise RuntimeError(f"Editor exited with status {editor.returncode}")
            if not any(line.startswith("romacs-exit: ") and
                       json.loads(line.removeprefix("romacs-exit: "))["reason"] == "kill-emacs"
                       for line in log.read_text(errors="replace").splitlines()):
                raise RuntimeError("Missing kill-emacs exit record")
            if restore and not any(
                    json.loads(line.removeprefix("romacs-world: ")).get("mode") == "restored"
                    for line in log.read_text(errors="replace").splitlines()
                    if line.startswith("romacs-world: ")):
                raise RuntimeError("The GUI did not restore its prepared world")
            if probe.read_bytes() != b"Saved on macOS\noriginal\n":
                raise RuntimeError("Unexpected saved file contents")
        except BaseException:
            editor.kill()
            print(log.read_text(errors="replace")[-6000:], file=sys.stderr)
            raise


if __name__ == "__main__":
    for restore in (False, True):
        with tempfile.TemporaryDirectory() as directory:
            run(sys.argv[1], Path(directory).resolve(), "--installed" in sys.argv[2:], restore)
        print(f"Metal frame painted, Command-S saved and Command-Q exited ({restore=})")
