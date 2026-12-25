"""check-functions measures only the files a change touches, and finds what
measuring both trees whole finds."""
import contextlib
import io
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
        """The failures of one check, and the files it measured; `warned' has its warnings."""
        with mock.patch.object(CENSUS, 'lisp_record', wraps=CENSUS.lisp_record) as lisp, \
                mock.patch.object(CENSUS, 'rust_record', wraps=CENSUS.rust_record) as rust, \
                contextlib.redirect_stderr(io.StringIO()) as said:
            found = smells.functions_held_to_base(self.repo, 'HEAD')
        self.warned = said.getvalue().splitlines()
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

    def test_records_that_do_not_read_are_measured_again(self):
        _, path = smells.kept_records()
        for text in ('null', '{'):
            path.write_text(text)
            self.assertEqual(self.held(), ([], [OWN_LISP, OWN_RUST]))


def static(name, held='Mutex<u8>'):
    return f'static {name}: {held} = make();\n'


def struct(name, fields, types=('bool', '[u8; 1 << 4]', 'HashMap<u8, u8>')):
    return f'struct {name} {{\n' + ''.join(f'    pub f{n}: {types[n % len(types)]},\n' for n in range(fields)) + '}\n'


def defstruct(name, slots):
    return f'(cl-defstruct ({name} (:copier nil))\n  "Doc."\n' + ''.join(f'  (s{n} nil)\n' for n in range(slots)) + ')\n'


class StateTest(RepoTest):
    """No change adds a mutable static. A struct over the limit, new or with a field more, is a warning."""

    def rust(self, *parts, path=OWN_RUST):
        self.write(path, ''.join(parts))

    def assert_rises(self, *starts, warnings=()):
        found = self.check()[0]
        for lines, expected in ((found, starts), (self.warned, warnings)):
            self.assertEqual(len(lines), len(expected), lines)
            for line, start in zip(lines, expected):
                self.assertTrue(line.startswith(start) and '; fix: ' in line, line)

    def test_a_new_mutable_static_fails_wherever_the_cell_is(self):
        self.write('crates/a/src/held.rs', 'pub struct Held { log: Mutex<u8> }\npub type Shared = RwLock<u8>;\n')
        self.commit()
        for new in (static('NEW'), 'static mut NEW: u8 = 0;\n', static('NEW', 'OnceLock<Mutex<u8>>'),
                    static('NEW', 'OnceLock<held::Held>'), static('NEW', 'Shared'), static('NEW', '[AtomicU8; 1 << 4]'),
                    'thread_local! {\n    ' + static('NEW', 'RefCell<Option<String>>') + '}\n',
                    'fn f() {\n    ' + static('NEW', 'Cell<u8>') + '}\n'):
            with self.subTest(new):
                self.rust(new)
                self.assert_rises('mutable_statics: 1 in non-test Rust, above the 0 of the merge-base; '
                                  'new: NEW (crates/a/src/lib.rs:')

    def test_what_is_read_only_declared_or_a_tests_is_no_mutable_static(self):
        self.rust(static('TABLE', 'LazyLock<Vec<u8>>'), static('BITS', '[u8; 1 << 4]'),
                  static('MADE', 'OnceLock<HashMap<&\'static str, Cellar>>'),
                  '// SMELL(mutable-static): the handler of a signal reads it\n', static('FLAG', 'AtomicBool'),
                  '// SMELL(mutable-static): the open calls of this thread\nstd::thread_local! {\n    /// Depth.\n    ',
                  static('DEPTH', 'Cell<u8>'), '    ', static('OPEN', 'RefCell<Vec<u8>>'), '}\n',
                  '#[cfg(test)]\nmod tests {\n', static('SEEN'), '}\n// static OLD: Mutex<u8>\n')
        self.write('crates/romacs-allocator/src/lib.rs', static('HEAP'))
        self.assert_rises()

    def test_a_mutable_static_renamed_or_moved_is_no_rise(self):
        self.rust(static('A'), static('B'))
        self.commit()
        self.rust(static('RENAMED'))
        self.rust(static('B'), path='crates/b/src/lib.rs')
        self.assert_rises()
        self.rust(static('B'), static('C'), path='crates/b/src/lib.rs')
        self.assert_rises('mutable_statics: 3 in non-test Rust, above the 2 of the merge-base; new: '
                          'RENAMED (crates/a/src/lib.rs:1), C (crates/b/src/lib.rs:2)')

    def test_a_struct_over_the_limit_that_is_new_or_grows_is_a_warning_and_no_failure(self):
        self.rust(struct('Wide', 20), struct('Near', 15))
        self.write(OWN_LISP, defstruct('romacs-wide', 20) + defstruct('romacs-near', 15))
        self.commit()
        self.rust(struct('Wide', 21), struct('Near', 16))
        self.write(OWN_LISP, defstruct('romacs-wide', 21) + defstruct('romacs-near', 16))
        self.assert_rises(warnings=[f'smells: warning: wide_structs: {line}' for line in (
            'crates/a/src/lib.rs:1: Wide grew to 21 fields from 20',
            'lisp/agents/romacs-a.el:1: romacs-wide grew to 21 fields from 20',
            'crates/a/src/lib.rs:24: Near is new at 16 fields, over 15',
            'lisp/agents/romacs-a.el:25: romacs-near is new at 16 fields, over 15')])

    def test_a_struct_that_shrinks_moves_declares_itself_or_is_a_table_passes(self):
        self.rust(struct('Wide', 20), struct('Moved', 20))
        self.commit()
        self.rust(struct('Wide', 19), struct('Table', 40, ('usize', 'Option<usize>')),
                  '// SMELL(wide-struct): one row of the database\n#[derive(Clone)]\npub(crate) ', struct('Row', 30),
                  'struct Near {\n    #[cfg(test)]\n    probe: u8,\n    map: HashMap<u8, (u8, u8)>,\n',
                  struct('X', 14).split('\n', 1)[1])
        self.rust(struct('Moved', 20), path='crates/b/src/lib.rs')
        self.write(OWN_LISP, ';; SMELL(wide-struct): one row of the index\n' + defstruct('romacs-row', 30))
        self.assert_rises()


if __name__ == '__main__':
    unittest.main()
