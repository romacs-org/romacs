"""check-functions measures only the language a change touches, and finds what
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

LISP, RUST = smells.lisp_functions, smells.rust_functions
LAYOUT = {'directories': ['agents'], 'runtime': [], 'owned': [], 'files': [], 'off_path': [], 'packages': 'packages'}
OWN_LISP, OTHER_LISP, OWN_RUST = 'lisp/agents/romacs-a.el', 'lisp/agents/view.el', 'crates/a/src/lib.rs'


def defun(name, lines):
    return f'(defun {name} ()\n' + '  (f)\n' * lines + ')\n'


def rust_fn(name, lines):
    return f'fn {name}() {{\n' + '    f();\n' * lines + '}\n'


def whole_findings(root, rev):
    """The findings from a census of both whole trees, nothing kept or skipped."""
    commit = smells.git_changes.merge_base(root, rev)
    found, errors = LISP.tree_census(root)
    functions, _ = LISP.commit_census(root, commit)
    base = {'long_files': smells.long_files.commit_census(root, commit), 'lisp_keys': list(functions),
            'long_functions': LISP.long_functions(functions)}
    smells.include_new_owners(root, commit, base)
    return smells.unread(errors) \
        + smells.long_files.rises(base['long_files'], smells.long_files.tree_census(root)) \
        + LISP.rises(base['long_functions'], LISP.long_functions(found), base['lisp_keys'], found) \
        + RUST.rises(RUST.summary(RUST.commit_census(root, commit)), RUST.summary(RUST.tree_census(root)))


class CheckFunctionsTest(unittest.TestCase):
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

    def check(self):
        """The findings, equal to the whole trees' with a cold and a warm cache, and which
        languages the warm check measured."""
        whole = whole_findings(self.repo, 'HEAD')
        self.assertEqual(smells.functions_held_to_base(self.repo, 'HEAD'), whole)
        with mock.patch.object(LISP, 'source_census', wraps=LISP.source_census) as lisp, \
                mock.patch.object(RUST, 'census', wraps=RUST.census) as rust, \
                mock.patch.object(smells.unsafe_census, 'lex', wraps=smells.unsafe_census.lex) as lex:
            self.assertEqual(smells.functions_held_to_base(self.repo, 'HEAD'), whole)
        self.assertEqual(rust.called, lex.called)
        return whole, {name for name, census in (('lisp', lisp), ('rust', rust)) if census.called}

    def test_an_unchanged_tree_measures_nothing(self):
        self.assertEqual(self.check(), ([], set()))

    def test_a_lisp_edit_measures_no_rust(self):
        self.write(OWN_LISP, defun('a', 151))
        found, measured = self.check()
        self.assertIn('a grew to 153', found[0])
        self.assertEqual((len(found), measured), (1, {'lisp'}))

    def test_a_rust_edit_measures_no_lisp(self):
        self.write(OWN_RUST, rust_fn('a', 61) + 'fn b() { x.unwrap(); y.unwrap(); }\n')
        found, measured = self.check()
        self.assertEqual((len(found), measured), (2, {'rust'}))

    def test_staged_and_untracked_files_are_measured(self):
        self.write(OWN_LISP, defun('a', 151))
        self.git('add', '-A')
        self.write('crates/a/src/new.rs', rust_fn('n', 60))
        found, measured = self.check()
        self.assertEqual((len(found), measured), (2, {'lisp', 'rust'}))

    def test_an_edit_git_is_told_to_ignore_is_measured(self):
        self.git('update-index', '--assume-unchanged', OWN_RUST)
        self.write(OWN_RUST, rust_fn('a', 61))
        self.assertEqual(self.check()[1], {'rust'})

    def test_a_dropped_declaration_is_found(self):
        self.write(OWN_RUST, '// SMELL(long-function): a table\n' + rust_fn('a', 60))
        self.commit()
        self.write(OWN_RUST, rust_fn('a', 60))
        found, measured = self.check()
        self.assertIn('a is new', found[0])
        self.assertEqual(measured, {'rust'})

    def test_an_unreadable_lisp_file_is_reported_beside_a_rust_edit(self):
        self.write(OWN_LISP, '(defun a ()\n')
        self.commit()
        self.write(OWN_RUST, rust_fn('a', 1))
        found, measured = self.check()
        self.assertIn(OWN_LISP, found[0])
        self.assertEqual((len(found), measured), (1, {'rust'}))

    def test_a_layout_change_alone_measures_the_new_owner(self):
        self.write('lisp/bundled.json', json.dumps({**LAYOUT, 'owned': [OTHER_LISP]}))
        self.assertEqual(self.check(), ([], {'lisp'}))
        self.write(OTHER_LISP, defun('view', 901))
        self.assertEqual(len(self.check()[0]), 2)

    def test_a_changed_checker_measures_the_base_again(self):
        self.check()
        with mock.patch.object(smells, 'counting', lambda modules=None: 'another way'), \
                mock.patch.object(LISP, 'source_census', wraps=LISP.source_census) as lisp, \
                mock.patch.object(RUST, 'census', wraps=RUST.census) as rust:
            self.assertEqual(smells.functions_held_to_base(self.repo, 'HEAD'), [])
        self.assertTrue(lisp.called and rust.called)


if __name__ == '__main__':
    unittest.main()
