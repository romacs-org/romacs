"""tools/romacs-lint: which findings a change adds, and how they are counted."""
import contextlib
import importlib.machinery
import importlib.util
import io
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

loader = importlib.machinery.SourceFileLoader('romacs_lint', str(Path(__file__).resolve().parents[1] / 'romacs-lint'))
spec = importlib.util.spec_from_loader(loader.name, loader)
lint = importlib.util.module_from_spec(spec)
loader.exec_module(lint)

OLD = "lisp/session/a.el:10: warning: in f: `x' is a free variable; fix: `defvar' it, or bind it"
MOVED = "lisp/session/a.el:42: warning: in f: `x' is a free variable; fix: `defvar' it, or bind it"
NEW = "lisp/session/a.el:50: error: in g: `h' is not defined: fix: require its library"
HINT = "lisp/session/b.el:3: hint: in k: `syntax-ppss': served another way"


class EnvironmentTest(unittest.TestCase):
    def installed_environment(self, file, root=lint.ROOT, *, worlds=True, **overrides):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(lint.os.environ, overrides, clear=True):
            binary = Path(tmp) / 'bin/romacs-vm-gui'
            (Path(tmp) / 'share/romacs/lisp').mkdir(parents=True)
            if worlds:
                binary.with_suffix('.worlds').mkdir(parents=True)
            options = ['--root', str(lint.ROOT)] if root != lint.ROOT else []
            with patch.object(lint.subprocess, 'run') as run:
                run.return_value = lint.subprocess.CompletedProcess([], 0, 'romacs-lint: 1 file, 0 errors', '')
                lint.lint_each(binary, options, [file], 10, [root])
                return run.call_args.kwargs['env']

    def test_checkout_and_base_copy_start_with_the_lisp_the_linter_will_search(self):
        for root in (lint.ROOT, Path('/tmp/base-copy')):
            with self.subTest(root=root):
                env = self.installed_environment(root / 'lisp/languages/lean/lean-goal.el', root)
                self.assertEqual(env.get('ROMACS_LISP_DIR'), str(lint.ROOT / 'lisp'))
                self.assertNotIn('ROMACS_RUNTIME_ROOT', env)

    def test_external_file_keeps_the_installed_lisp(self):
        env = self.installed_environment(Path('/tmp/extension.el'))
        self.assertNotIn('ROMACS_RUNTIME_ROOT', env)
        self.assertNotIn('ROMACS_LISP_DIR', env)

    def test_installed_without_worlds(self):
        for overrides in ({}, {'ROMACS_RUNTIME_ROOT': '/explicit'}):
            env = self.installed_environment(Path('/tmp/extension.el'), worlds=False, **overrides)
            self.assertNotIn('ROMACS_LISP_DIR', env)

    def test_checkout_respects_each_explicit_runtime_setting(self):
        for runtime, lisp in (('/runtime', None), (None, '/lisp'), ('/runtime', '/lisp')):
            with self.subTest(runtime=runtime, lisp=lisp):
                settings = {'ROMACS_RUNTIME_ROOT': runtime, 'ROMACS_LISP_DIR': lisp}
                overrides = {key: value for key, value in settings.items() if value}
                env = self.installed_environment(lint.ROOT / 'lisp/projects/project.el', **overrides)
                self.assertEqual({key: env.get(key) for key in settings}, settings)

    def test_installed_host_discovers_its_runtime_unless_explicit(self):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(lint.os.environ, {}, clear=True):
            binary = Path(tmp) / 'bin/romacs-vm-gui'
            binary.with_suffix('.worlds').mkdir(parents=True)
            home = Path(tmp) / 'home'
            home.mkdir()
            env = lint.environment(binary, home)
            self.assertNotIn('ROMACS_RUNTIME_ROOT', env)
            self.assertNotIn('ROMACS_LISP_DIR', env)
            lint.os.environ['ROMACS_RUNTIME_ROOT'] = '/explicit'
            self.assertEqual(lint.environment(binary, Path(tmp))['ROMACS_RUNTIME_ROOT'], '/explicit')


    def test_a_machine_restores_the_world_only_on_the_lisp_it_holds(self):
        # A store named for other Lisp keeps an installed host from its own world.
        with tempfile.TemporaryDirectory() as tmp, patch.dict(lint.os.environ, {}, clear=True):
            binary, worlds = Path(tmp) / 'bin/romacs-vm-gui', Path(tmp) / 'worlds'
            (Path(tmp) / 'share/romacs/lisp').mkdir(parents=True)
            done = lint.subprocess.CompletedProcess([], 0, 'romacs-lint: 1 file, 0 errors', '')
            with patch.object(lint.subprocess, 'run', return_value=done) as run:
                own, other = lint.ROOT / 'lisp/ui/a.el', Path('/tmp/extension.el')
                self.assertFalse(lint.prepared_world(binary, [other], worlds, 10))
                run.assert_not_called()
                self.assertTrue(lint.prepared_world(binary, [own, other], worlds, 10))
                for file, named in ((own, True), (other, False)):
                    lint.lint_each(binary, [], [file], 10, worlds=worlds)
                    self.assertEqual(str(worlds) in run.call_args.args[0], named, file)

    def test_a_host_that_prepares_nothing_leaves_it_to_each_machine(self):
        import contextlib
        import io
        import sys
        host, own = Path(sys.executable), [lint.ROOT / 'lisp/ui/romacs-popup.el']
        with (tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stderr(io.StringIO()) as said):
            blocked = Path(tmp) / 'file'
            blocked.write_text('')
            self.assertFalse(lint.prepared_world(host, own, Path(tmp) / 'worlds', 10))
            self.assertFalse(lint.prepared_world(host, own, blocked / 'worlds', 10))
            self.assertFalse(lint.prepared_nodes(host, own, Path(tmp) / 'kept', Path(tmp) / 'nodes', 10))
        self.assertRegex(said.getvalue(), '(?s)no batch world .exit 2: .*no batch world .*Not a directory.*no index of the tree .exit 2: ')

    def test_the_index_is_handed_on_when_it_cannot_be_kept(self):
        import contextlib
        import io
        with (tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stderr(io.StringIO()) as said,
              patch.object(lint, 'prepare', return_value=None)):
            (Path(tmp) / 'nodes').write_text('nodes')
            own = [lint.ROOT / 'lisp/ui/romacs-popup.el']
            self.assertTrue(lint.prepared_nodes(None, own, Path(tmp) / 'absent/kept', Path(tmp) / 'nodes', 10))
            # A directory in its place: the copy is made, and must not stay.
            (Path(tmp) / 'kept/old').mkdir(parents=True)
            self.assertTrue(lint.prepared_nodes(None, own, Path(tmp) / 'kept', Path(tmp) / 'nodes', 10))
            self.assertEqual(sorted(path.name for path in Path(tmp).iterdir()), ['kept', 'nodes'])
        self.assertEqual(said.getvalue().count('is not kept'), 2)


class BoundaryReportingTest(unittest.TestCase):
    lower = "lisp/a.el:9: warning: in f: names `x' of lisp/b.el, a higher layer that requires this file; fix: move x"
    upper = "lisp/b.el:2: warning: lisp/a.el, which this file requires, names its `x' (in f); fix: pass x"

    def test_prefer_the_use_in_either_order_and_keep_every_use(self):
        second = self.lower.replace(':9:', ':19:')
        for pair in ([self.lower, self.upper], [self.upper, self.lower]):
            self.assertEqual(lint.reportable([OLD, *pair, second]), [OLD, self.lower, second])
        self.assertEqual(lint.reportable([self.upper.replace(' (in f)', ''), self.lower.replace('in f: ', '')]),
                         [self.lower.replace('in f: ', '')])

    def test_pair_each_owner_named_by_one_use(self):
        use = self.lower.replace('lisp/b.el', 'lisp/b.el, lisp/c.el')
        other = self.upper.replace('lisp/b.el', 'lisp/c.el')
        self.assertEqual(lint.reportable([self.upper, use, other]), [use])

    def test_cli_keeps_a_new_require_when_the_use_is_old(self):
        import contextlib
        import io
        import sys
        output = io.StringIO()
        runs = [([[self.lower], [self.upper]], ''), ([[self.lower], []], '')]
        files = [str(lint.ROOT / 'tools/romacs-lint'), __file__]
        with (patch.object(sys, 'argv', ['lint', '--binary', sys.executable, '--base', 'HEAD', *files]),
              patch.object(lint, 'base_files', return_value=[(file, Path('/')) for file in files]),
              patch.object(lint, 'prepared_world', return_value=False), patch.object(lint, 'prepared_nodes', return_value=False),
              patch.object(lint, 'lint_each', side_effect=runs), contextlib.redirect_stdout(output)):
            self.assertEqual(lint.main(), 1)
        self.assertEqual(output.getvalue().splitlines()[0], self.upper)

    def test_keep_unmatched_require_warnings(self):
        for old, new in [('in f', 'in g'), ('a.el', 'c.el'), ('b.el', 'd.el'), ("`x'", "`y'")]:
            lines = [self.lower.replace(old, new), self.upper]
            self.assertEqual(lint.reportable(lines), lines)
        self.assertEqual(lint.reportable([self.upper, self.lower, self.upper]), [self.lower, self.upper])


class BaseTest(unittest.TestCase):
    """The base a run without --base compares with."""

    def setUp(self):
        made = tempfile.TemporaryDirectory()
        self.addCleanup(made.cleanup)
        self.repo = Path(made.name)
        self.git('init', '-q', '-b', 'branch')
        self.git('commit', '-q', '--allow-empty', '-m', 'c')

    def git(self, *args):
        return subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@example.org', '-c', 'commit.gpgsign=false',
                               *args], cwd=self.repo, check=True, stdout=subprocess.PIPE, text=True).stdout.strip()

    def base(self, *flags):
        with (patch.object(lint.sys, 'argv', ['lint', '--binary', lint.sys.executable, *flags, __file__]),
              patch.dict(lint.os.environ, {'ROMACS_BASE': 'trunk'}), patch.object(lint, 'ROOT', self.repo),
              contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()),
              patch.object(lint, 'lint_run', return_value=([[]], '', {}, '')) as run):
            lint.main()
        return run.call_args.args[2]

    def test_a_trunk_only_origin_has_is_the_base(self):
        self.git('update-ref', 'refs/remotes/origin/trunk', 'HEAD')
        self.assertEqual(self.base(), self.git('rev-parse', 'HEAD'))

    def test_without_a_trunk_only_all_findings_can_be_shown(self):
        with self.assertRaises(SystemExit) as stopped:
            self.base()
        self.assertEqual(stopped.exception.code, 2)
        self.assertIsNone(self.base('--all'))


class AddedTest(unittest.TestCase):
    def test_only_finding_lines_are_findings(self):
        output = '\n'.join(['Loading a...', OLD, 'romacs-lint: 1 file, 0 errors, 1 warning, 0 hints', NEW])
        self.assertEqual(lint.findings(output), [OLD, NEW])

    def test_a_finding_that_only_moved_is_not_new(self):
        self.assertEqual(lint.added([MOVED, NEW], [OLD]), [NEW])

    def test_a_second_like_finding_is_new(self):
        self.assertEqual(lint.added([OLD, MOVED], [OLD]), [MOVED])

    def test_a_finding_whose_suggestion_changed_is_not_new(self):
        was = "lisp/session/a.el:5: error: in g: `strng-trim' is not defined; fix: did you mean `string-trim'? else require its library"
        now = "lisp/session/a.el:9: error: in g: `strng-trim' is not defined; fix: did you mean `strng-trip'? else require its library"
        self.assertEqual(lint.added([now], [was]), [])

    def test_a_module_boundary_finding_the_base_gives_is_old_and_a_new_one_fails(self):
        reach = ("lisp/ui/romacs-panel.el:{}: warning: in romacs-panel-show: reaches `romacs-agent--secret', "
                 "internal to lisp/agents/romacs-agent-core.el of subsystem agents; fix: give agents a public entry point")
        cycle = ("lisp/ui/romacs-panel.el:3: error: requires lisp/ui/romacs-frame.el, which closes a require cycle: "
                 "lisp/ui/romacs-panel.el -> lisp/ui/romacs-frame.el -> lisp/ui/romacs-panel.el; fix: move it down")
        fresh = lint.added([reach.format(40), cycle], [reach.format(12)])
        self.assertEqual(fresh, [cycle])
        self.assertEqual(lint.verdict(fresh, 0), 1)

    def test_a_host_that_ends_before_the_closing_line_gave_no_result(self):
        self.assertTrue(lint.COMPLETE.search(NEW + '\nromacs-lint: 1 file, 1 error, 0 warnings, 0 hints\n'))
        self.assertFalse(lint.COMPLETE.search(NEW + '\n'))

    def test_a_findings_file_is_given_from_the_root_whatever_it_was_printed_from(self):
        # The host works in a private home; the judged code, maybe an older lint, prints from there.
        home, root = '/tmp/romacs-lint-x', '/w/tree'
        line = "../../w/tree/lisp/ui/a.el:3: warning: in f: `x' is a free variable; fix: `defvar' it, or bind it"
        self.assertEqual(lint.named_from(line, home, root),
                         "lisp/ui/a.el:3: warning: in f: `x' is a free variable; fix: `defvar' it, or bind it")
        base = "../base-copy/lisp/ui/a.el:5: warning: in f: `x' is a free variable; fix: `defvar' it, or bind it"
        self.assertEqual(lint.named_from(base, '/tmp/home', '/tmp/base-copy').split(':')[0], 'lisp/ui/a.el')
        self.assertEqual(lint.named_from('romacs-lint: 1 file, 0 errors', home, root), 'romacs-lint: 1 file, 0 errors')

    def test_a_file_the_base_lacks_gives_all_its_findings(self):
        self.assertEqual(lint.added([NEW, HINT], []), [NEW, HINT])

    def test_a_file_that_still_does_not_load_is_not_new(self):
        now = 'lisp/a.el:1: error: does not load: Category a is already defined; fix: load it in a batch machine'
        then = 'lisp/a.el:1: error: does not load: (file-missing "romacs-mule"); fix: load it in a batch machine'
        self.assertEqual(lint.added([now], [then]), [])

    def test_a_base_copy_has_no_other_changed_file_beside_it(self):
        # It would load that one's old text over the new one the machine has.
        names = ['lisp/projects/eglot.el', 'lisp/projects/flymake.el']
        with tempfile.TemporaryDirectory() as tmp:
            had = lint.base_files(lint.ROOT, 'HEAD', [lint.ROOT / n for n in names] + [Path('/tmp/x.el')], Path(tmp))
            self.assertEqual([n for n, _ in had], names)
            for n, home in had:
                self.assertEqual([str(p.relative_to(home)) for p in home.rglob('*.el')], [n])

    def test_a_moved_file_is_compared_with_its_old_path(self):
        status = 'M\0lisp/a.el\0R087\0lisp/b.el\0lisp/ui/b.el\0C100\0lisp/c.el\0lisp/d.el\0D\0lisp/e.el\0'
        self.assertEqual(lint.renames(status), {'lisp/ui/b.el': 'lisp/b.el'})

    def test_the_summary_counts_each_level_and_names_the_base(self):
        self.assertEqual(lint.summary(2, [NEW, HINT], None, 0), 'romacs-lint: 2 files, 1 error, 0 warnings, 1 hint')
        self.assertEqual(lint.summary(1, [], 'abcdef0123456789', 3),
                         'romacs-lint: 1 file, 0 errors, 0 warnings, 0 hints new since abcdef012345 (3 older not shown; --all shows them)')



class JudgedTest(unittest.TestCase):
    """One file the host gives no result for leaves the others judged (romacs#334), and the run incomplete."""
    A, B = 'lisp/session/a.el', 'lisp/session/b.el'
    DIED = 'exit 255'

    def test_a_file_with_no_result_here_and_at_the_base_is_quiet_and_the_others_are_judged(self):
        shown, older, quiet, broken, unbased = lint.judged([self.A, self.B], [[OLD, NEW], self.DIED],
                                                           {self.A: [OLD], self.B: 'timeout'})
        self.assertEqual((shown, older, quiet, broken, unbased), ([NEW], 1, [self.B], [], []))

    def test_a_file_the_base_gives_no_result_for_has_every_finding_new(self):
        shown, older, quiet, broken, unbased = lint.judged([self.A, self.B], [[OLD], [HINT]], {self.A: [OLD], self.B: self.DIED})
        self.assertEqual((shown, older, quiet, broken, unbased), ([HINT], 1, [], [], [self.B]))

    def test_no_result_here_for_a_file_the_base_lints_or_lacks_is_broken(self):
        self.assertEqual(lint.judged([self.A], [self.DIED], {self.A: [OLD]})[3], [self.A])
        self.assertEqual(lint.judged([self.A], [self.DIED], {})[3], [self.A])

    def test_with_no_base_every_file_without_a_result_is_broken(self):
        self.assertEqual(lint.judged([self.A, self.B], [[NEW], self.DIED], None), ([NEW], 0, [], [self.B], []))

    def test_an_unjudged_file_leaves_the_run_incomplete_never_passed(self):
        # The contract (tools/AGENTS.md): a stage that could not run is incomplete, never passed.
        self.assertEqual(lint.verdict([HINT], 1), 2)
        self.assertEqual(lint.verdict([HINT], 0), 0)
        # A real finding still fails, whatever was left unjudged.
        self.assertEqual(lint.verdict([NEW], 1), 1)

    def test_the_summary_counts_the_files_left_unjudged(self):
        self.assertEqual(lint.summary(1, [], 'abcdef0123456789', 2, 1),
                         'romacs-lint: 1 file, 0 errors, 0 warnings, 0 hints new since abcdef012345 '
                         '(2 older not shown; --all shows them); 1 more gave no result, so the lint is incomplete')


class StyleTest(unittest.TestCase):
    def check(self, source, status):
        import subprocess
        import sys
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'extension.el'
            path.write_text(source)
            run = subprocess.run([sys.executable, '-B', lint.__file__, '--style-only', str(path)],
                                 cwd=tmp, capture_output=True, text=True)
            self.assertEqual(status, run.returncode, run.stderr + run.stdout)
            return run.stdout

    def test_snapshot_without_host_or_repository(self):
        prefix = '(defun review ()\n  "Doc.\nMore."\n  ;; note\n'
        data = "  '(one\n    two)\n"
        body = '  (ignore)\n' * 38 + '  nil)\n'
        self.assertEqual('', self.check(prefix + data + body, 0))
        long = prefix + data + '  (ignore)\n' + body
        self.assertIn(':1: hint: long-function review: 41 code lines', self.check(long, 1))
        self.assertEqual('', self.check(';; SMELL(long-function): table\n' + long, 0))
        self.assertIn('style-incomplete', self.check('(defun unfinished', 2))

    def test_unfinished_large_draft_keeps_sibling_results(self):
        import subprocess
        import sys
        with tempfile.TemporaryDirectory() as tmp:
            a, b = Path(tmp) / 'a.el', Path(tmp) / 'b.el'
            a.write_text('\n' * 800 + '?')
            b.write_text('\n' * 801)
            run = subprocess.run([sys.executable, '-B', lint.__file__, '--style-only', str(a), str(b)],
                                 capture_output=True, text=True)
            self.assertEqual(2, run.returncode, run.stderr)
            self.assertIn('a.el:1: hint: style-incomplete', run.stdout)
            self.assertIn('b.el:1: hint: long-file', run.stdout)

    def test_file_threshold_and_declaration(self):
        self.assertEqual('', self.check('\n' * 800, 0))
        self.assertIn('801 lines', self.check('\n' * 801, 1))
        self.assertEqual('', self.check(';; SMELL(long-file): table\n' + '\n' * 800, 0))


if __name__ == '__main__':
    unittest.main()
