"""The changes a runner sees since its chosen base."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

TOOLS = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(TOOLS / 'lib'), str(TOOLS / 'tests')]
from git_fixture import clear_redirectors, git  # noqa: E402
import git_changes  # noqa: E402


class Changes(unittest.TestCase):
    def test_a_rename_reaches_both_paths_and_a_dirty_run_sees_new_files(self):
        clear_redirectors(self)
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))

        git(root, 'init', '-q', '-b', 'topic')
        (root / 'old.rs').write_text('fn test() {}\n')
        git(root, 'add', '.')
        git(root, 'commit', '-qm', 'base')
        git(root, 'update-ref', 'refs/remotes/origin/beta', 'HEAD')
        (root / 'Cargo.lock').touch()
        git(root, 'add', '.')
        git(root, 'commit', '-qm', 'new trunk')
        git(root, 'branch', 'trunk')
        git(root, 'mv', 'old.rs', 'new name.rs')
        (root / 'extra file.rs').touch()
        paths = ['extra file.rs', 'new name.rs', 'old.rs']
        self.assertEqual(git_changes.changed(root), ['Cargo.lock', *paths])
        self.assertEqual(git_changes.changed(root, 'trunk'), paths)

    def test_check_derived_children_use_the_requested_checkout(self):
        clear_redirectors(self)
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        inner, outer = root / 'inner', root / 'outer'
        for repo in (inner, outer):
            git(root, 'init', '-q', str(repo))
            git(repo, 'commit', '-qm', repo.name, '--allow-empty')
        hook = dict(GIT_DIR=str(outer / '.git'), GIT_WORK_TREE=str(outer), GIT_INDEX_FILE=str(outer / '.git/index'))
        lib = inner / 'tools/lib'
        lib.mkdir(parents=True)
        for name in ('check-derived', 'lib/tool_env.py', 'lib/git_changes.py'):
            shutil.copy(TOOLS / name, inner / 'tools' / name)
        for stage in ('generated_files', 'python_tests', 'bundled_fonts', 'treesit_grammars', 'unsafe_census', 'smells'):
            (lib / f'{stage}.py').write_text('import subprocess\nsubprocess.run(["git", "rev-parse", "HEAD"], check=True)\n')
        done = subprocess.run([sys.executable, '-B', 'tools/check-derived'], cwd=inner,
                              env=os.environ | hook, capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.splitlines()[:-1], [git(inner, 'rev-parse', 'HEAD').strip()] * 6)
