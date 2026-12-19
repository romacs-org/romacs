import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / 'tools/lisp-upstream'
sys.path.insert(0, str(ROOT / 'tools/lib'))
import lisp_upstream as up

LOG = '\0'.join([
    'commit aaa\x1f2026-11-01\x1fFix a thing', 'M', 'lisp/files.el', 'M', 'src/fileio.c', 'M', 'etc/NEWS',
    '\ncommit bbb\x1f2026-11-02\x1fNew library', 'A', 'lisp/net/new.el', 'M', 'lisp/ldefs-boot.el',
    '\ncommit ccc\x1f2026-11-03\x1fTouch what we dropped', 'M', 'lisp/play/tetris.el', 'M', 'lisp/ChangeLog.4',
    '\ncommit ddd\x1f2026-11-04\x1fInput methods', 'M', 'lisp/leim/quail/greek.el', 'M', 'lisp/language/greek.el',
    '\ncommit eee\x1f2026-11-05\x1fEDE', 'M', 'lisp/cedet/ede/files.el', 'M', 'lisp/term/pgtk-win.el',
    ''])
SRC_LOG = '\0'.join([
    'commit ' + 'a' * 40 + '\x1f2026-12-06\x1flength< etc match nthcdr',
    'M', 'src/fns.c', 'M', 'test/src/fns-tests.el', 'M', 'etc/NEWS', 'M', 'src/Makefile.in',
    '\ncommit ' + 'b' * 40 + '\x1f2026-12-13\x1fGuard textprop LIMIT',
    'M', 'src/textprop.c', 'M', 'test/src/textprop-tests.el',
    '\ncommit ' + 'c' * 40 + '\x1f2026-12-14\x1fLisp fix',
    'M', 'lisp/files.el',
    '\ncommit ' + 'd' * 40 + '\x1f2026-12-15\x1fAbsent lisp',
    'M', 'lisp/play/tetris.el',
    ''])
# What our `load' finds by each name: files.el, both greeks and pgtk-win live where their job is,
# not at GNU's paths.
OURS = {'files': 'lisp/files/files.el', 'greek': 'lisp/international/locales/greek.el',
        'quail/greek': 'lisp/international/quail/greek.el', 'pgtk-win': 'lisp/ui/platform/pgtk-win.el'}


def locate(path):
    return OURS.get(up.gnu_load_name(path))


def clean_git_env(extra=None):
    env = {k: v for k, v in os.environ.items() if k not in ('GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE')}
    if extra:
        env.update(extra)
    return env


class Digest(unittest.TestCase):
    def commits(self):
        return up.classify(up.parse_log(LOG), locate)

    def test_files_are_ours_absent_or_new_and_others_mark_the_commit(self):
        a, b, c, _, _ = self.commits()
        self.assertEqual([(f['path'], f['ours']) for f in a['files']], [('lisp/files.el', 'ours')])
        self.assertEqual(a['also'], ['etc/NEWS', 'src'])
        self.assertEqual([(f['path'], f['ours']) for f in b['files']], [('lisp/net/new.el', 'new')],
                         'ldefs-boot.el is generated; not a port')
        self.assertEqual(b['also'], [])
        self.assertEqual([f['path'] for f in c['files']], ['lisp/play/tetris.el'], 'ChangeLogs are left out')

    def test_a_moved_library_is_ours_at_its_own_path(self):
        a, _, c, d, e = self.commits()
        self.assertEqual(a['files'][0]['local'], 'lisp/files/files.el', 'resolved by name, not by GNU path')
        self.assertIsNone(c['files'][0]['local'])
        self.assertEqual([(f['path'], f['local']) for f in d['files']],
                         [('lisp/leim/quail/greek.el', 'lisp/international/quail/greek.el'),
                          ('lisp/language/greek.el', 'lisp/international/locales/greek.el')],
                         'a quail table and the language library of one name stay apart')
        self.assertEqual([(f['path'], f['local']) for f in e['files']],
                         [('lisp/cedet/ede/files.el', None), ('lisp/term/pgtk-win.el', 'lisp/ui/platform/pgtk-win.el')],
                         'ede/files is not our files; term/ is no namespace of ours')

    def test_select_by_glob_and_ours_only(self):
        commits = self.commits()
        self.assertEqual([c['commit'] for c in up.select(commits, ours_only=True)], ['aaa', 'bbb', 'ddd', 'eee'])
        self.assertEqual([c['commit'] for c in up.select(commits, path='lisp/net/*')], ['bbb'])
        self.assertEqual([c['commit'] for c in up.select(commits)], ['aaa', 'bbb', 'ccc', 'ddd', 'eee'])

    def test_include_src_covers_pure_src_commits_and_skips_build_files(self):
        commits = up.classify(up.parse_log(SRC_LOG, include_src=True), locate)
        a, b, _, _ = commits
        self.assertEqual([(f['path'], f['ours'], f['local']) for f in a['files']], [('src/fns.c', 'src', None)])
        self.assertEqual(a['also'], ['etc/NEWS', 'test'])
        self.assertEqual([(f['path'], f['ours']) for f in b['files']], [('src/textprop.c', 'src')])
        self.assertEqual([c['commit'] for c in up.select(commits, ours_only=True)], ['a' * 40, 'b' * 40, 'c' * 40])
        self.assertEqual([c['commit'] for c in up.select(commits, path='src/*')], ['a' * 40, 'b' * 40])
        # Default without include_src omits pure src/ commits when selected.
        lisp_only = up.select(up.classify(up.parse_log(SRC_LOG), locate))
        self.assertEqual([c['commit'] for c in lisp_only], ['c' * 40, 'd' * 40])

    def test_combined_merge_statuses_are_preserved_and_classified_accurately(self):
        merge_log = '\0'.join([
            'commit ' + 'f' * 40 + '\x1f2026-12-12\x1fMerge from origin/emacs-31',
            '', 'MM', 'src/process.c', 'AM', 'lisp/files.el', 'AA', 'lisp/net/new.el', '',
        ])
        commits = up.classify(up.parse_log(merge_log, include_src=True), locate)
        self.assertEqual(
            [(f['status'], f['ours'], f['path']) for f in commits[0]['files']],
            [('MM', 'src', 'src/process.c'), ('AM', 'ours', 'lisp/files.el'), ('AA', 'new', 'lisp/net/new.el')],
        )


class Names(unittest.TestCase):
    def test_gnu_load_names_keep_only_cedet_and_leim_subdirectories(self):
        for path, name in (('lisp/subr.el', 'subr'), ('lisp/progmodes/python.el', 'python'),
                           ('lisp/leim/quail/hangul.el', 'quail/hangul'), ('lisp/leim/leim-list.el', 'leim-list'),
                           ('lisp/cedet/ede.el', 'ede'), ('lisp/cedet/ede/files.el', 'ede/files'),
                           ('lisp/cedet/semantic/bovine/c.el', 'semantic/bovine/c'),
                           ('lisp/term/pgtk-win.el', 'pgtk-win'), ('lisp/net/tramp.el', 'tramp')):
            self.assertEqual(up.gnu_load_name(path), name, path)


class Destination(unittest.TestCase):
    def test_a_library_we_have_needs_no_destination(self):
        self.assertEqual(up.destination('lisp/files.el', 'lisp/files/files.el', None, False), 'lisp/files/files.el')
        self.assertEqual(up.destination('lisp/files.el', 'lisp/files/files.el', 'lisp/files/files.el', True),
                         'lisp/files/files.el')
        with self.assertRaisesRegex(ValueError, 'is our lisp/files/files.el; drop --to'):
            up.destination('lisp/files.el', 'lisp/files/files.el', 'lisp/network/files.el', True)

    def test_a_missing_or_ambiguous_library_needs_a_file_load_finds_by_its_name(self):
        with self.assertRaisesRegex(ValueError, r'lisp/net/new.el: no library new; name our file with --to'):
            up.destination('lisp/net/new.el', None, None, False)
        with self.assertRaisesRegex(ValueError, 'library new: ambiguous'):
            up.destination('lisp/net/new.el', None, None, False, why='library new: ambiguous')
        self.assertEqual(up.destination('lisp/net/new.el', None, 'lisp/network/new.el', True), 'lisp/network/new.el')
        with self.assertRaisesRegex(ValueError, 'load would not find it as new'):
            up.destination('lisp/net/new.el', None, 'lisp/network/extra/new.el', False)
        self.assertEqual(up.destination('lisp/leim/quail/x.el', None, 'lisp/international/quail/x.el', True),
                         'lisp/international/quail/x.el')

    def test_non_lisp_path_is_refused(self):
        with self.assertRaisesRegex(ValueError, 'only lisp/ files can be ported'):
            up.destination('src/fns.c', None, None, False)


class Decisions(unittest.TestCase):
    def test_validate_decisions_normalizes_statuses_and_rejects_bad_entries(self):
        valid = up.validate_decisions({
            'a' * 40: {'status': 'applicable', 'reason': 'port to Rust'},
            'b' * 40: {'status': 'already solved', 'reason': 'fixed in VM', 'romacs_commit': '1234abcd'},
            'c' * 40: {'status': 'intentionally_divergent', 'reason': 'native UI', 'divergence': 'LISP-SPELL'},
            'd' * 40: {'status': 'deferred', 'reason': 'needs later follow-up'},
            'e' * 40: {'status': 'actionable', 'reason': 'alias normalizes to applicable'},
        })
        self.assertEqual(valid['a' * 40]['status'], 'applicable')
        self.assertEqual(valid['b' * 40]['status'], 'already-solved')
        self.assertEqual(valid['c' * 40]['status'], 'intentionally-divergent')
        self.assertEqual(valid['e' * 40]['status'], 'applicable')
        with self.assertRaisesRegex(ValueError, f'^{"a" * 12}: unknown status'):
            up.validate_decisions({'a' * 40: {'status': 'bogus', 'reason': 'x'}})
        for bad in (
            [],
            {'shortsha': {'status': 'applicable', 'reason': 'x'}},
            {'A' * 40: {'status': 'applicable', 'reason': 'x'}},
            {'a' * 40: {'status': 'applicable', 'reason': '   '}},
            {'a' * 40: {'status': 'applicable', 'reason': 'x', 'extra': 'nope'}},
            {'a' * 40: {'status': 'applicable', 'reason': 'x', 'romacs_commit': ''}},
        ):
            with self.assertRaises(ValueError):
                up.validate_decisions(bad)

    def test_join_filter_and_counts_keep_unclassified_visible(self):
        commits = up.select(up.classify(up.parse_log(SRC_LOG, include_src=True), locate), ours_only=True)
        decisions = up.validate_decisions({
            'a' * 40: {'status': 'applicable', 'reason': 'match nthcdr'},
            'b' * 40: {'status': 'deferred', 'reason': 'review later'},
        })
        joined = up.join_decisions(commits, decisions)
        self.assertEqual([c['decision']['status'] if c['decision'] else None for c in joined],
                         ['applicable', 'deferred', None])
        self.assertEqual(up.decision_counts(joined), {
            'unclassified': 1, 'applicable': 1, 'already-solved': 0,
            'intentionally-divergent': 0, 'deferred': 1,
        })
        self.assertEqual([c['commit'] for c in up.filter_decisions(joined, ['applicable'])], ['a' * 40])
        self.assertEqual([c['commit'] for c in up.filter_decisions(joined, ['actionable'])], ['a' * 40])
        self.assertEqual([c['commit'] for c in up.filter_decisions(joined, ['open'])], ['a' * 40, 'c' * 40])
        self.assertEqual([c['commit'] for c in up.filter_decisions(joined, ['deferred', 'unclassified'])],
                         ['b' * 40, 'c' * 40])


class CliIntegration(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        self.repo, self.base, self.src1, self.src2, self.lisp1 = self._make_repo(self.tmp)
        self.decisions = self.tmp / 'decisions.json'
        self.decisions.write_text(json.dumps({
            self.src1: {'status': 'applicable', 'reason': 'port nthcdr behavior'},
            self.src2: {'status': 'deferred', 'reason': 'review textprop limit later'},
        }), encoding='utf-8')
        self.env = clean_git_env({'ROMACS_GNU_UPSTREAM': str(self.repo)})

    def tearDown(self):
        self._tmp.cleanup()

    def _make_repo(self, directory):
        repo = directory / 'gnu'
        repo.mkdir()
        env = clean_git_env({
            'GIT_AUTHOR_NAME': 'Test', 'GIT_AUTHOR_EMAIL': 'test@example.com',
            'GIT_COMMITTER_NAME': 'Test', 'GIT_COMMITTER_EMAIL': 'test@example.com',
        })
        def git(*args):
            return subprocess.run(['git', '-C', str(repo), *args], check=True,
                                  capture_output=True, text=True, env=env).stdout.strip()
        git('init', '-b', 'master')
        def commit(files, subject):
            for rel, body in files.items():
                p = repo / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(body, encoding='utf-8')
                git('add', rel)
            git('commit', '-m', subject)
            return git('rev-parse', 'HEAD')
        base = commit({'lisp/files.el': ';; base\n', 'src/fns.c': '/* base */\n'}, 'Base')
        src1 = commit({'src/fns.c': '/* nthcdr */\n', 'test/src/fns-tests.el': ';; test\n'}, 'length< match nthcdr')
        src2 = commit({'src/textprop.c': '/* limit */\n'}, 'Guard textprop LIMIT')
        lisp1 = commit({'lisp/files.el': ';; fix\n'}, 'Fix files.el')
        return repo, base, src1, src2, lisp1

    def run_tool(self, *args, env=None):
        return subprocess.run([sys.executable, str(TOOL), *args],
                              capture_output=True, text=True, env=env or self.env)

    def test_default_digest_output_remains_compatible(self):
        done = self.run_tool('digest', '--no-fetch', '--since', self.base, '--format', 'json')
        self.assertEqual(done.returncode, 0, done.stderr)
        data = json.loads(done.stdout)
        self.assertEqual(set(data), {'since', 'head', 'commits'})
        self.assertEqual([c['commit'] for c in data['commits']], [self.lisp1])
        self.assertNotIn('decision', data['commits'][0])

    def test_no_fetch_refuses_missing_path_without_cloning(self):
        missing = self.tmp / 'missing-repo'
        done = self.run_tool('digest', '--no-fetch', '--since', self.base,
                             env=clean_git_env({'ROMACS_GNU_UPSTREAM': str(missing)}))
        self.assertNotEqual(done.returncode, 0)
        self.assertIn('refusing to clone with --no-fetch', done.stderr)
        self.assertFalse(missing.exists())

    def test_no_fetch_succeeds_on_bare_clone_without_fetching_origin(self):
        bare = self.tmp / 'bare.git'
        subprocess.run(['git', 'clone', '--quiet', '--bare', str(self.repo), str(bare)],
                       check=True, env=clean_git_env())
        subprocess.run(['git', '-C', str(bare), 'remote', 'set-url', 'origin', str(self.tmp / 'gone.git')],
                       check=True, env=clean_git_env())
        done = self.run_tool('digest', '--no-fetch', '--since', self.base, '--include-src', '--format', 'json',
                             env=clean_git_env({'ROMACS_GNU_UPSTREAM': str(bare)}))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual([c['commit'] for c in json.loads(done.stdout)['commits']], [self.src1, self.src2, self.lisp1])

    def test_working_tree_refuses_fetch_without_no_fetch(self):
        done = self.run_tool('digest', '--since', self.base)
        self.assertNotEqual(done.returncode, 0)
        self.assertIn('--no-fetch', done.stderr)

    def test_include_src_join_keeps_unclassified_visible_and_filters_open_and_actionable(self):
        joined = self.run_tool('digest', '--no-fetch', '--since', self.base, '--include-src',
                               '--decisions', str(self.decisions), '--format', 'json')
        self.assertEqual(joined.returncode, 0, joined.stderr)
        data = json.loads(joined.stdout)
        self.assertTrue(data['include_src'])
        self.assertEqual([c['commit'] for c in data['commits']], [self.src1, self.src2, self.lisp1])
        self.assertEqual([c['decision']['status'] if c['decision'] else None for c in data['commits']],
                         ['applicable', 'deferred', None])
        self.assertEqual(data['counts']['unclassified'], 1)

        opened = self.run_tool('digest', '--no-fetch', '--since', self.base, '--include-src',
                               '--decisions', str(self.decisions), '--status', 'open', '--format', 'json')
        self.assertEqual(opened.returncode, 0, opened.stderr)
        self.assertEqual([c['commit'] for c in json.loads(opened.stdout)['commits']], [self.src1, self.lisp1])

        act = self.run_tool('digest', '--no-fetch', '--since', self.base, '--include-src',
                            '--decisions', str(self.decisions), '--status', 'actionable')
        self.assertEqual(act.returncode, 0, act.stderr)
        self.assertIn('[applicable: port nthcdr behavior]', act.stdout)
        self.assertNotIn(self.src2[:12], act.stdout)
        self.assertIn('1/3 commits touching lisp/ and src/', act.stderr)

    def test_empty_range_omits_trailing_empty_parens(self):
        done = self.run_tool('digest', '--no-fetch', '--since', self.lisp1, '--include-src',
                             '--decisions', str(self.decisions), '--status', 'open')
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, '')
        self.assertIn(f'0/0 commits touching lisp/ and src/ after {self.lisp1[:12]}', done.stderr)
        self.assertNotIn('()', done.stderr)

    def test_status_without_decisions_and_empty_decisions_path_fail_clearly(self):
        no_dec = self.run_tool('digest', '--no-fetch', '--since', self.base, '--status', 'actionable')
        self.assertNotEqual(no_dec.returncode, 0)
        self.assertIn('--status requires --decisions', no_dec.stderr)

        empty_dec = self.run_tool('digest', '--no-fetch', '--since', self.base, '--decisions', '')
        self.assertNotEqual(empty_dec.returncode, 0)
        self.assertIn('--decisions requires a non-empty file path', empty_dec.stderr)

    def test_invalid_decisions_show_sha_and_port_refuses_src(self):
        bad_key = self.tmp / 'bad-key.json'
        bad_key.write_text(json.dumps({self.src1[:12]: {'status': 'applicable', 'reason': 'short key'}}),
                           encoding='utf-8')
        fail_key = self.run_tool('digest', '--no-fetch', '--since', self.base, '--decisions', str(bad_key))
        self.assertNotEqual(fail_key.returncode, 0)
        self.assertIn('40-char SHA', fail_key.stderr)

        bad_status = self.tmp / 'bad-status.json'
        bad_status.write_text(json.dumps({self.src1: {'status': 'bogus', 'reason': 'x'}}), encoding='utf-8')
        fail_status = self.run_tool('digest', '--no-fetch', '--since', self.base, '--decisions', str(bad_status))
        self.assertNotEqual(fail_status.returncode, 0)
        self.assertIn(self.src1[:12], fail_status.stderr)

        bad_port = self.run_tool('port', self.src1, 'src/fns.c')
        self.assertNotEqual(bad_port.returncode, 0)
        self.assertIn('only lisp/ files can be ported', bad_port.stderr)

    def test_conflicting_merge_resolution_included_in_extended_mode_and_not_default(self):
        env = clean_git_env({
            'GIT_AUTHOR_NAME': 'Test', 'GIT_AUTHOR_EMAIL': 'test@example.com',
            'GIT_COMMITTER_NAME': 'Test', 'GIT_COMMITTER_EMAIL': 'test@example.com',
        })
        def git(*args, check=True):
            return subprocess.run(['git', '-C', str(self.repo), *args], check=check,
                                  capture_output=True, text=True, env=env)
        git('checkout', '-q', '-b', 'side', self.base)
        (self.repo / 'src/process.c').write_text('/* side accept4 */\n', encoding='utf-8')
        (self.repo / 'lisp/files.el').write_text(';; side\n', encoding='utf-8')
        git('add', 'src/process.c', 'lisp/files.el')
        git('commit', '-q', '-m', 'Side branch change')
        git('checkout', '-q', 'master')
        (self.repo / 'src/process.c').write_text('/* master accept4 */\n', encoding='utf-8')
        git('add', 'src/process.c')
        git('commit', '-q', '-m', 'Master process change')
        # Conflicting merge resolved differently from both parents.
        self.assertNotEqual(git('merge', '--no-commit', 'side', check=False).returncode, 0)
        (self.repo / 'src/process.c').write_text('/* combined resolution */\n', encoding='utf-8')
        (self.repo / 'lisp/files.el').write_text(';; combined resolution\n', encoding='utf-8')
        git('add', 'src/process.c', 'lisp/files.el')
        git('commit', '-q', '-m', 'Merge side with conflict resolution')
        merge_sha = git('rev-parse', 'HEAD').stdout.strip()

        ext = self.run_tool('digest', '--no-fetch', '--since', self.base, '--include-src', '--format', 'json')
        self.assertEqual(ext.returncode, 0, ext.stderr)
        by_sha = {c['commit']: c for c in json.loads(ext.stdout)['commits']}
        self.assertIn(merge_sha, by_sha)
        self.assertEqual(
            {(f['path'], f['status'], f['ours']) for f in by_sha[merge_sha]['files']},
            {('src/process.c', 'MM', 'src'), ('lisp/files.el', 'MM', 'ours')},
        )

        # Default mode omits merge commits as before.
        default = self.run_tool('digest', '--no-fetch', '--since', self.base, '--format', 'json')
        self.assertEqual(default.returncode, 0, default.stderr)
        self.assertNotIn(merge_sha, {c['commit'] for c in json.loads(default.stdout)['commits']})

    def test_head_is_resolved_before_log_even_if_branch_advances_concurrently(self):
        real_git = subprocess.run(['which', 'git'], check=True, capture_output=True, text=True).stdout.strip()
        wrapper_dir = self.tmp / 'bin'
        wrapper_dir.mkdir()
        marker = self.tmp / 'advanced'
        wrapper = wrapper_dir / 'git'
        wrapper.write_text(
            '#!/bin/sh\n'
            f'REAL_GIT="{real_git}"\n'
            f'REPO="{self.repo}"\n'
            f'MARKER="{marker}"\n'
            'for arg in "$@"; do\n'
            '  if [ "$arg" = "log" ] && [ ! -f "$MARKER" ]; then\n'
            '    : > "$MARKER"\n'
            '    printf ";; concurrent\\n" >> "$REPO/lisp/files.el"\n'
            '    "$REAL_GIT" -C "$REPO" add lisp/files.el\n'
            '    GIT_AUTHOR_NAME=T GIT_AUTHOR_EMAIL=t@e GIT_COMMITTER_NAME=T GIT_COMMITTER_EMAIL=t@e \\\n'
            '      "$REAL_GIT" -C "$REPO" commit -q -m "Concurrent fetch commit"\n'
            '  fi\n'
            'done\n'
            'exec "$REAL_GIT" "$@"\n',
            encoding='utf-8',
        )
        wrapper.chmod(0o755)
        old_head = self.lisp1
        env = clean_git_env({
            'ROMACS_GNU_UPSTREAM': str(self.repo),
            'PATH': f'{wrapper_dir}:{os.environ.get("PATH", "")}',
        })
        done = self.run_tool('digest', '--no-fetch', '--since', self.base, '--format', 'json', env=env)
        self.assertEqual(done.returncode, 0, done.stderr)
        data = json.loads(done.stdout)
        self.assertTrue(marker.exists(), 'wrapper should have advanced master during git log')
        new_head = subprocess.run([real_git, '-C', str(self.repo), 'rev-parse', 'refs/heads/master'],
                                  check=True, capture_output=True, text=True, env=clean_git_env()).stdout.strip()
        self.assertNotEqual(old_head, new_head)
        self.assertEqual(data['head'], old_head)
        seen = [c['commit'] for c in data['commits']]
        self.assertIn(old_head, seen)
        self.assertNotIn(new_head, seen)


if __name__ == '__main__':
    unittest.main()
