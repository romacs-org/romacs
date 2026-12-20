"""Every harness that imports scene_helpers keeps its name for the module
and uses only what the module defines: a function, argument or variable
of the same name would shadow it, and its calls fail only in a live run."""
import ast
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


if __name__ == '__main__':
    unittest.main()
