"""What a live harness reads of the editor's frames: the submitted scene
the binary logs on stderr (ROMACS_DIAGNOSTICS=1), the prompt snapshots,
and the private compositor's pixels, with a bounded wait to poll them.

Pure helpers with no harness of their own, so the harnesses that import
them do not depend on any one harness's script (impact.py selects the
harnesses importing a changed module).
"""
import json
import subprocess
import time


def last_scene(stderr_text):
    """Use the last complete submitted JSON record, not a partial append."""
    scene = None
    for line in stderr_text.split('\n'):
        if line.startswith("{") and '"submitted-scene"' in line:
            try:
                candidate = json.loads(line)
            except json.JSONDecodeError:
                continue
            if candidate.get("diagnostic") == "submitted-scene":
                scene = candidate
    return scene


def scene_rows(scene, clip=None):
    by_y = {}
    for g in scene["glyphs"]:
        if g["role"] == "Text" and (clip is None or g["clip"] == clip):
            by_y.setdefault((json.dumps(g["clip"], sort_keys=True), g["y"]), []).append((g["x"], g["char"]))
    return ["".join(c for _, c in sorted(r)) for _, r in sorted(by_y.items())]


def rows(stderr_text):
    """All Text rows, including echo/prompts, of the last submitted scene."""
    scene = last_scene(stderr_text)
    return [] if scene is None else scene_rows(scene)


def document_rows(stderr_text, clip):
    """All document rows at the exact clip pinned before editing; never filter text."""
    scene = last_scene(stderr_text)
    assert scene is not None, "no submitted scene for document observation"
    result = scene_rows(scene, clip)
    assert result, f"pinned document clip disappeared: {clip}"
    return result


def document_clip(stderr_text, expected_rows):
    """Identify the owned single document by its complete opened rowset once."""
    scene = last_scene(stderr_text)
    assert scene is not None, "no submitted scene to pin document clip"
    clips = {json.dumps(g["clip"], sort_keys=True) for g in scene["glyphs"] if g["role"] == "Text"}
    matches = [json.loads(clip) for clip in clips
               if scene_rows(scene, json.loads(clip)) == expected_rows]
    assert len(matches) == 1, f"expected one document clip, got {matches}"
    return matches[0]


def mode_line_box(stderr_text):
    """The single pane's mode line in compositor pixels at 1x scale."""
    scene = last_scene(stderr_text)
    assert scene is not None, "no submitted scene for mode line"
    clips = {tuple(g["clip"][k] for k in ("x", "y", "width", "height"))
             for g in scene["glyphs"] if g["role"] == "ModeLine"}
    assert len(clips) == 1, f"expected one mode line, got {clips}"
    x, y, width, height = clips.pop()
    return round(x), round(y), round(x + width), round(y + height)


def shot(path, env, report):
    """Capture the private compositor for pixel comparison and visual review."""
    try:
        time.sleep(0.4)
        subprocess.run(["grim", str(path)], env=env, check=True, timeout=10)
    except Exception as e:  # noqa: BLE001
        report.setdefault("screenshot_errors", []).append(repr(e))


def wait(pred, timeout, what, proc):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if pred():
            return
        if proc is not None and proc.poll() is not None:
            raise AssertionError(f"{what}: process exited {proc.returncode}")
        time.sleep(0.1)
    raise AssertionError(f"timed out waiting for {what}")


def current_rows(text):
    """Track the latest prompt snapshot or submitted scene, not a stale frame.

    Prompt text is pre-layout state; compositor captures qualify its visibility.
    """
    result = []
    for line in text.split('\n'):
        if not line.startswith('{'):
            continue
        try:
            record = json.loads(line)
        except json.JSONDecodeError:
            continue
        if record.get("diagnostic") == "prompt-paint":
            # The minibuffer's text (none while the layer hosting it is
            # hidden), then each layer's lines: candidates, messages.
            result = [record["minibuffer"]] if record.get("minibuffer") is not None else []
            result += [line for layer in record.get("layers") or [] for text in layer for line in text.split("\n")]
        elif record.get("diagnostic") == "submitted-scene":
            result = scene_rows(record)
    return result


def prompt_shown(rows, prompt):
    """Whether ROWS show PROMPT on the first or last row: the minibuffer's
    text, which romacs-complete's candidate count may precede."""
    return any(row.endswith(prompt) for row in rows[:1] + rows[-1:])
