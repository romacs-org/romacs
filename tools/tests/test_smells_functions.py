"""check-functions measures only the files a change touches, and finds what
measuring both trees whole finds."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib'))
import smells  # noqa: E402

CENSUS = smells.source_census
LAYOUT = {'directories': ['agents'], 'runtime': [], 'owned': [], 'files': [], 'off_path': [], 'packages': 'packages'}
OWN_LISP, OTHER_LISP, OWN_RUST = 'lisp/agents/romacs-a.el', 'lisp/agents/view.el', 'crates/a/src/lib.rs'


def defun(name, lines):
    return f'(defun {name} ()\n' + '  (f)\n' * lines + ')\n'


def rust_fn(name, lines):
    return f'fn {name}() {{\n' + '    f();\n' * lines + '}\n'


class RepoTest(unittest.TestCase):
    def setUp(self):
        for name in ('repo', 'cache'):
            made = tempfile.TemporaryDirectory()
            self.addCleanup(made.cleanup)
            setattr(self, name, Path(made.name))
        patch = mock.patch.dict(os.environ, {'ROMACS_SMELLS_CACHE': str(self.cache)})
        patch.start()
        self.addCleanup(patch.stop)
        self.git('init', '-q', '-b', 'trunk')
        self.write('lisp/bundled.json', json.dumps(LAYOUT))
        self.write(OWN_LISP, defun('a', 150))
        self.write(OTHER_LISP, defun('view', 900))
        self.write(OWN_RUST, rust_fn('a', 60) + 'fn b() { x.unwrap(); }\n')
        self.commit()

    def git(self, *args):
        subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@example.org', '-c', 'commit.gpgsign=false',
                        *args], cwd=self.repo, check=True, stdout=subprocess.DEVNULL)

    def write(self, name, text):
        path = self.repo / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def commit(self):
        self.git('add', '-A')
        self.git('commit', '-q', '-m', 'c')
        smells.functions_held_to_base(self.repo, 'HEAD')

    def held(self):
        """The findings of one check, and the files it measured."""
        with mock.patch.object(CENSUS, 'lisp_record', wraps=CENSUS.lisp_record) as lisp, \
                mock.patch.object(CENSUS, 'rust_record', wraps=CENSUS.rust_record) as rust:
            found = smells.functions_held_to_base(self.repo, 'HEAD')
        return found, [call.args[0] for call in (*lisp.call_args_list, *rust.call_args_list)]

    def check(self):
        """`held', whose findings are those of a check that measures every file, and
        those of one that measures none."""
        found, measured = self.held()
        with tempfile.TemporaryDirectory() as cache, mock.patch.dict(os.environ, {'ROMACS_SMELLS_CACHE': cache}):
            self.assertEqual(self.held()[0], found)
        self.assertEqual(self.held(), (found, []))
        return found, measured


class CheckFunctionsTest(RepoTest):
    def test_an_unchanged_tree_measures_nothing(self):
        self.assertEqual(self.check(), ([], []))

    def test_a_lisp_edit_measures_that_file(self):
        self.write(OWN_LISP, defun('a', 151))
        found, measured = self.check()
        self.assertIn('a grew to 153', found[0])
        self.assertEqual((len(found), measured), (1, [OWN_LISP]))

    def test_a_rust_edit_measures_that_file(self):
        self.write(OWN_RUST, rust_fn('a', 61) + 'fn b() { x.unwrap(); y.unwrap(); }\n')
        found, measured = self.check()
        self.assertEqual((len(found), measured), (2, [OWN_RUST]))

    def test_staged_and_untracked_files_are_measured(self):
        self.write(OWN_LISP, defun('a', 151))
        self.git('add', '-A')
        self.write('crates/a/src/new.rs', rust_fn('n', 60))
        found, measured = self.check()
        self.assertEqual((len(found), measured), (2, [OWN_LISP, 'crates/a/src/new.rs']))

    def test_an_edit_git_is_told_to_ignore_is_measured(self):
        self.git('update-index', '--assume-unchanged', OWN_RUST)
        self.write(OWN_RUST, rust_fn('a', 61))
        self.assertEqual(self.check()[1], [OWN_RUST])

    def test_a_dropped_declaration_is_found(self):
        self.write(OWN_RUST, '// SMELL(long-function): a table\n' + rust_fn('a', 60))
        self.commit()
        self.write(OWN_RUST, rust_fn('a', 60))
        found, measured = self.check()
        self.assertIn('a is new', found[0])
        self.assertEqual(measured, [OWN_RUST])

    def test_an_unreadable_lisp_file_is_reported_beside_a_rust_edit(self):
        self.write(OWN_LISP, '(defun a ()\n')
        self.commit()
        self.write(OWN_RUST, rust_fn('a', 1))
        found, measured = self.check()
        self.assertIn(OWN_LISP, found[0])
        self.assertEqual((len(found), measured), (1, [OWN_RUST]))

    def test_a_layout_change_alone_measures_the_new_owner(self):
        self.write('lisp/bundled.json', json.dumps({**LAYOUT, 'owned': [OTHER_LISP]}))
        self.assertEqual(self.check(), ([], [OTHER_LISP]))
        self.write(OTHER_LISP, defun('view', 901))
        self.assertEqual(len(self.check()[0]), 2)

    def test_a_changed_checker_measures_the_base_again(self):
        with mock.patch.object(smells, 'counting', lambda modules=None: 'another way'):
            self.assertEqual(self.held(), ([], [OWN_LISP, OWN_RUST]))


if __name__ == '__main__':
    unittest.main()
