"""A change may not quietly replace more private functions of lisp/ in the ERT files."""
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

LIB = Path(__file__).resolve().parents[1] / 'lib'
sys.path[:0] = [str(LIB), str(Path(__file__).resolve().parent)]
import git_fixture  # noqa: E402
import smells  # noqa: E402
import test_stub_ratchet as ratchet  # noqa: E402

LAYOUT = {'directories': ['mail'], 'runtime': [], 'owned': [], 'files': [], 'off_path': [], 'packages': 'packages'}
OWNER, TESTS, OTHER = 'lisp/mail/romacs-mail.el', 'test/romacs/lisp/mail-tests.el', 'test/romacs/lisp/other-tests.el'


def stub(name, how="(cl-letf (((symbol-function '{}) #'ignore)) (x))", above=''):
    return f'(ert-deftest t-{name} ()\n{above}  {how.format(name)})\n'


class ReplacementsTest(unittest.TestCase):
    def targets(self, text):
        return [(s.how, s.target) for s in ratchet.replacements('t.el', text)]

    def test_every_form_that_fills_a_function_cell_counts(self):
        for how, text in (('cl-letf*', "(cl-letf* ((x 1) ((symbol-function #'a--b) (lambda () x))) (y))"),
                          ('cl-letf', "`(cl-letf (((symbol-function (quote a--b)) #'ignore)) ,@body)"),
                          ('setf', "(setf x 1 (symbol-function 'a--b) #'ignore)"),
                          ('add-function', "(add-function :around (symbol-function 'a--b) #'f)"),
                          ('fset', "(fset 'a--b #'ignore)"), ('defalias', "(defalias 'a--b #'ignore)"),
                          ('advice-add', "(add-hook 'h #'(lambda () (advice-add 'a--b :override #'ignore)))")):
            self.assertEqual([(how, 'a--b')], self.targets(text), text)

    def test_what_replaces_nothing_does_not_count(self):
        self.assertEqual([], self.targets(
            '"(fset \'a--b 1)" ; (fset \'a--b 1)\n'
            "(let ((was (symbol-function 'a--b))) (cl-flet ((a--b () 1)) (funcall was)))\n"
            "(cl-letf (((symbol-function 'a--b)) ((get 'a--b 'p) 1)) (setf y (symbol-function 'a--b)))"))

    def test_quoted_data_is_not_run_but_a_macros_template_is(self):
        self.assertEqual([('fset', 'c--d'), ('fset', 'e--f')], self.targets(
            "(defconst x '(fset 'a--b #'ignore)) (lint (quote (defalias 'a--b #'skip)))\n"
            "(pcase x (('advice-add 'a--b _) 1)) `(progn (x '(fset 'a--b 1)) (fset 'c--d ,f))\n"
            "`(x ',(fset 'e--f #'ignore))"))

    def test_a_computed_symbol_is_dynamic(self):
        self.assertEqual([('fset', None), ('cl-letf', None)], self.targets(
            "(fset name #'ignore) `(cl-letf (((symbol-function ',name) #'ignore)) (x))"))


class DefinitionsTest(unittest.TestCase):
    """What the forms of a file make functions of, as the macros name them."""

    def functions(self, text):
        found, structs = ratchet.definitions(text)
        return set(found).union(*(ratchet.struct_functions(name, made, structs) for name, made in structs.items()))

    def test_a_structure_makes_functions_but_its_name_and_a_variable_are_none(self):
        self.assertEqual(
            {'make-agent', 'agent--make', 'agent--make-of-row', 'copy-agent', 'agent-p', 'agent-id', 'agent-state'},
            self.functions("(defvar agent--sessions nil) (defcustom agent-limit 3 \"D.\") (defconst agent--all 1)\n"
                           "(cl-defstruct (agent (:constructor agent--make (&key id)) (:constructor agent--make-of-row (id)))\n"
                           '  "One session." id (state \'starting :read-only t))'))

    def test_a_structures_options_name_its_functions(self):
        for options, wanted in (
                ('(:constructor a--make) (:conc-name a--) (:predicate is-a) (:copier nil)', {'a--make', 'a--x', 'is-a'}),
                ('(:constructor nil) (:conc-name nil) (:copier a-dup) :named', {'x', 'a-dup', 'a-p'}),
                ('(:constructor nil) (:copier nil) (:type list)', {'a-x'}),
                ('(:constructor nil) (:copier nil) (:type list) :named', {'a-x', 'a-p'}),
                ('(:constructor make-a (x)) (:copier nil) (:predicate nil)', {'make-a', 'a-x', 'cl--struct-a-p'})):
            self.assertEqual(wanted, self.functions(f'(cl-defstruct (a {options}) x)'), options)

    def test_an_included_structures_slots_have_accessors_of_both(self):
        self.assertLessEqual({'a-x', 'b--x', 'b--y'}, self.functions(
            '(cl-defstruct a x) (cl-defstruct (b (:include a (x 2)) (:conc-name b--)) y)'))

    def test_other_forms_that_define_functions(self):
        self.assertEqual({
            'server', 'server-p', 'server--eieio-childp', 'server--caps', 'old', 'mode', 'm', 'g'}, self.functions(
            '(defclass server () ((caps :initform nil :accessor server--caps)) "D.")\n'
            "(define-obsolete-function-alias 'old #'new \"1\") (define-minor-mode mode \"D.\")\n"
            '(cl-defmethod m ((x string)) x) (cl-defgeneric g (x))'))


class RatchetTest(unittest.TestCase):
    def setUp(self):
        git_fixture.clear_redirectors(self)
        for name in ('repo', 'cache'):
            made = tempfile.TemporaryDirectory()
            self.addCleanup(made.cleanup)
            setattr(self, name, Path(made.name))
        patch = mock.patch.dict(os.environ, {'ROMACS_SMELLS_CACHE': str(self.cache), 'ROMACS_ERT_INDEX_CACHE': 'off'})
        patch.start()
        self.addCleanup(patch.stop)
        git_fixture.git(self.repo, 'init', '-q', '-b', 'trunk')
        self.write('lisp/bundled.json', json.dumps(LAYOUT))
        self.write('lisp/GENERATED', '')
        self.write(OWNER, '(defun mail--send ())\n(defun mail-open ())\n')
        self.write(TESTS, stub('mail--send'))
        git_fixture.git(self.repo, 'add', '-A')
        git_fixture.git(self.repo, 'commit', '-q', '-m', 'c')

    def write(self, name, text):
        path = self.repo / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def found(self, strict=()):
        return ratchet.held_to_base(self.repo, 'HEAD', strict)

    def test_a_new_private_replacement_warns_and_fails_no_check(self):
        self.write(OTHER, stub('mail--send'))
        said = io.StringIO()
        with contextlib.redirect_stderr(said):
            self.assertEqual([], smells.functions_held_to_base(self.repo, 'HEAD'))
        self.assertIn(f'smells: warning: test_stubs: {OTHER}:2: 1 new replacement of mail--send ({OWNER})',
                      said.getvalue())

    def test_only_an_owned_private_function_warns(self):
        self.write(OTHER, stub('mail-open') + stub('native--primitive') + "(defalias 'other--mine #'ignore)\n")
        self.assertEqual([], self.found())

    def test_a_moved_replacement_is_not_new(self):
        self.write(OTHER, '\n\n' + stub('mail--send'))
        (self.repo / TESTS).unlink()
        self.assertEqual([], self.found())

    def test_a_file_moved_into_a_strict_path_brings_new_ones(self):
        strict = 'test/romacs/lisp/strict/mail-tests.el'
        self.write(strict, (self.repo / TESTS).read_text())
        (self.repo / TESTS).unlink()
        self.assertEqual([], self.found())
        self.assertEqual([f'strict_test_stubs: {strict}:2'],
                         [each[:each.index(': 1 new')] for each in self.found(['test/romacs/lisp/strict'])])

    def test_the_file_that_defines_the_function_owns_it(self):
        self.write('lisp/mail/a.el', '(cl-defstruct mail--send slot)\n(defvar mail-open nil)\n')
        self.write('lisp/mail/b.el', "(cl-defmethod mail--send ((x string)) x)\n(defvar mail--limit 3)\n")
        self.write('lisp/mail/z.el', "(defalias 'mail--limit #'ignore)\n")
        self.assertEqual({'mail--send': OWNER, 'mail-open': OWNER, 'mail--limit': 'lisp/mail/z.el'},
                         ratchet.owners(self.repo, {'mail--send', 'mail-open', 'mail--limit', 'unknown'}))

    def test_a_class_owns_the_predicate_of_its_children(self):
        self.write('lisp/mail/a.el', '(defclass mail-peer () ())\n')
        self.write(OTHER, stub('mail-peer--eieio-childp'))
        self.assertEqual([f'test_stubs: {OTHER}:2: 1 new replacement of mail-peer--eieio-childp (lisp/mail/a.el)'],
                         [each.split(';')[0] for each in self.found()])

    def test_a_strict_path_blocks_public_ones_and_those_moved_into_it(self):
        self.write(OTHER, stub('mail-open') + stub('mail--send'))
        self.write(TESTS, '')
        self.assertEqual(['strict_test_stubs'] * 2, [each.split(':')[0] for each in self.found([OTHER])])

    def test_a_declaration_covers_its_own_line_alone(self):
        mark = '  ;; SMELL(test-stub): the daemon\n  ;; is a real peer.\n'
        second = "(cl-letf (((symbol-function 'x) #'ignore)\n   ((symbol-function '{}) #'ignore)) (x))"
        self.write(OTHER, stub('mail--send', above=mark))
        self.assertEqual([], self.found([OTHER]))
        self.write(OTHER, stub('mail--send', second, above=mark))
        self.assertEqual(1, len(self.found([OTHER])))
        self.write(OTHER, stub('mail--send', above='  ;; SMELL(test-stub):\n'))
        self.assertEqual(1, len(self.found([OTHER])))

    def test_a_strict_path_that_never_was_fails_the_command(self):
        def status(path):
            return subprocess.run([sys.executable, '-B', str(LIB / 'test_stub_ratchet.py'), 'check', '--root',
                                   str(self.repo), '--base', 'HEAD', '--strict-paths', path], capture_output=True).returncode

        self.write(OTHER, stub('mail--send'))
        (self.repo / TESTS).unlink()
        self.assertEqual([2, 2, 0, 1, 1], [status(path) for path in (
            f'{OTHER}x', '../elsewhere', TESTS, f'./{OTHER}', str(self.repo.resolve() / OTHER))])


class CallerTest(unittest.TestCase):
    def test_the_callers_repository_is_untouched(self):
        git_fixture.check_outer_repository(self, 'test_test_stub_ratchet.RatchetTest')


if __name__ == '__main__':
    unittest.main()
