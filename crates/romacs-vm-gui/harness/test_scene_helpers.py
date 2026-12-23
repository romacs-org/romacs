"""Every harness that imports scene_helpers keeps its name for the module
and uses only what the module defines: a function, argument or variable
of the same name would shadow it, and its calls fail only in a live run.
And what the module reads of a document, on made-up scenes."""
import ast
import json
from pathlib import Path
import sys
import unittest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import scene_helpers  # noqa: E402


def aliases(tree):
    return {a.asname or a.name for n in ast.walk(tree) if isinstance(n, ast.Import)
            for a in n.names if a.name == 'scene_helpers'}


def rebinds(tree, alias):
    """Lines in TREE that bind ALIAS other than its import."""
    lines = []
    for n in ast.walk(tree):
        if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)) and n.name == alias \
                or isinstance(n, ast.Name) and n.id == alias and not isinstance(n.ctx, ast.Load) \
                or isinstance(n, ast.arg) and n.arg == alias \
                or isinstance(n, ast.alias) and (n.asname or n.name) == alias and n.name != 'scene_helpers':
            lines.append(n.lineno)
    return lines


def unknown(tree, alias):
    """Attributes TREE takes of ALIAS that scene_helpers does not define."""
    return sorted({n.attr for n in ast.walk(tree) if isinstance(n, ast.Attribute) and isinstance(n.value, ast.Name)
                   and n.value.id == alias and not hasattr(scene_helpers, n.attr)})


class Users(unittest.TestCase):
    def test_the_harnesses_bind_scene_helpers_once_and_use_what_it_defines(self):
        users = 0
        for path in sorted(HERE.glob('*.py')):
            tree = ast.parse(path.read_text(), str(path))
            for alias in aliases(tree):
                users += 1
                self.assertEqual(rebinds(tree, alias), [], f'{path.name} rebinds {alias}')
                self.assertEqual(unknown(tree, alias), [], f'{path.name}: not in scene_helpers')
        self.assertGreater(users, 20)

    def test_a_shadowing_function_is_caught(self):
        tree = ast.parse('import scene_helpers as scenes\ndef scenes(text):\n    return scenes.wait\n')
        self.assertEqual(rebinds(tree, 'scenes'), [2])
        self.assertEqual(unknown(ast.parse('import scene_helpers as s\ns.nonesuch()\n'), 's'), ['nonesuch'])


DOC = {"x": 0, "y": 0, "width": 1600, "height": 954}
ECHO = {"x": 0, "y": 977, "width": 1600, "height": 23}


def glyphs(text, clip, y=0):
    return [{"role": "Text", "clip": clip, "x": x * 12, "y": y, "char": char}
            for x, char in enumerate(text)]


def scene(*parts):
    return json.dumps({"diagnostic": "submitted-scene", "glyphs": sum(parts, [])}) + "\n"


class Documents(unittest.TestCase):
    """A document's rows are its own clip's, whole, from the last whole record."""

    def test_save_echo_does_not_change_document(self):
        before = scene(glyphs("* Heading λ!", DOC))
        after = scene(glyphs("* Heading λ!", DOC), glyphs("Saved /private/notes.org", ECHO, 977))
        self.assertEqual(scene_helpers.document_rows(before, DOC), scene_helpers.document_rows(after, DOC))
        self.assertIn("Saved /private/notes.org", scene_helpers.rows(after))

    def test_document_corruption_still_fails_equality(self):
        before = scene(glyphs("* Heading λ!", DOC))
        after = scene(glyphs("* Heading CORRUPTED", DOC), glyphs("Saved", ECHO, 977))
        with self.assertRaises(AssertionError):
            self.assertEqual(scene_helpers.document_rows(before, DOC), scene_helpers.document_rows(after, DOC))

    def test_saved_is_legitimate_document_text(self):
        text = scene(glyphs("Saved", DOC), glyphs("Saved", ECHO, 977))
        self.assertEqual(scene_helpers.document_rows(text, DOC), ["Saved"])

    def test_exact_clip_not_just_y_or_clip_key_order(self):
        neighbour = {"height": 954, "width": 800, "y": 0, "x": 800}
        reordered = {"height": 954, "width": 1600, "y": 0, "x": 0}
        text = scene(glyphs("document", reordered), glyphs("other window", neighbour))
        self.assertEqual(scene_helpers.document_rows(text, DOC), ["document"])

    def test_all_rows_keeps_close_cancel_and_supersession_prompts(self):
        for prompt in ("Discard? (y/n; C-g cancels)", "Cancelled", "File changed on disk"):
            text = scene(glyphs("document", DOC), glyphs(prompt, ECHO, 977))
            self.assertIn(prompt, scene_helpers.rows(text))
            self.assertEqual(scene_helpers.document_rows(text, DOC), ["document"])

    def test_full_document_not_first_six_rows_and_missing_clip_refuses(self):
        before = scene(*(glyphs(str(i), DOC, i * 23) for i in range(8)))
        after = scene(*(glyphs(str(i) if i != 7 else "CORRUPTED", DOC, i * 23) for i in range(8)))
        self.assertEqual(len(scene_helpers.document_rows(before, DOC)), 8)
        self.assertNotEqual(scene_helpers.document_rows(before, DOC), scene_helpers.document_rows(after, DOC))
        with self.assertRaises(AssertionError):
            scene_helpers.document_rows(scene(glyphs("Saved", ECHO, 977)), DOC)

    def test_last_complete_jsonl_scene_only(self):
        text = scene(glyphs("stale", DOC)) + "renderer log\n" + scene(glyphs("current", DOC))
        text += '{"diagnostic":"submitted-scene","glyphs":['
        self.assertEqual(scene_helpers.document_rows(text, DOC), ["current"])

    def test_pin_requires_one_exact_document_rowset(self):
        text = scene(glyphs("document", DOC), glyphs("Saved", ECHO, 977))
        self.assertEqual(scene_helpers.document_clip(text, ["document"]), DOC)
        with self.assertRaises(AssertionError):
            scene_helpers.document_clip(text, ["absent"])
        duplicate = dict(DOC, x=800)
        with self.assertRaises(AssertionError):
            scene_helpers.document_clip(scene(glyphs("document", DOC), glyphs("document", duplicate)), ["document"])

    def test_jsonl_unicode_separators_remain_inside_record(self):
        text = "NEL\u0085LINE\u2028PARAGRAPH\u2029"
        record = json.dumps({"diagnostic": "submitted-scene", "glyphs": glyphs(text, DOC)},
                            ensure_ascii=False) + "\n"
        self.assertEqual(scene_helpers.document_rows(record, DOC), [text])


if __name__ == '__main__':
    unittest.main()
