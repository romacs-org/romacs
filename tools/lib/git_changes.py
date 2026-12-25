"""The base a branch is held to, and the paths changed since it, in the working tree or a frozen submission."""
import os
import subprocess


def resolves(wt, rev):
    return subprocess.run(['git', 'rev-parse', '--verify', '--quiet', rev], cwd=wt,
                          stdout=subprocess.DEVNULL).returncode == 0


def trunk(wt, base='beta'):
    """BASE, or origin/BASE in a clone that has only the remote-tracking trunk."""
    return f'origin/{base}' if not resolves(wt, base) and resolves(wt, f'origin/{base}') else base


def merge_base(root, rev='beta'):
    """The commit of the trunk REV that ROOT's HEAD is held to; ValueError when there is none.
    Where a branch and the trunk have merged each other there are several merge-bases; the one
    on the trunk's own line (its first parents) is the trunk the branch last took in, and what
    the branch has beyond it is the branch's own."""
    def commits(*args):
        return subprocess.run(['git', *args], cwd=root, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              text=True).stdout.split()

    rev = trunk(root, rev)
    bases = commits('merge-base', '--all', 'HEAD', rev)
    if len(bases) > 1:
        own = set(commits('rev-list', '--first-parent', rev))
        bases = [base for base in bases if base in own] or bases
    if not bases:
        raise ValueError(f'no merge-base with {rev}; name the trunk with --base or ROMACS_BASE')
    if len(bases) > 1:
        raise ValueError(f'{len(bases)} merge-bases with {rev}, none on its own line; run `git merge {rev}`')
    return bases[0]


def changed(root, base='beta', *, tree=None):
    """Paths since ROOT's merge_base with BASE, in the worktree or a frozen TREE."""
    def names(*args):
        data = subprocess.check_output(['git', *args], cwd=root)
        return {os.fsdecode(name) for name in data.split(b'\0') if name}

    diff = ('diff', '--name-only', '--no-renames', '-z', merge_base(root, base))
    if tree is not None:
        return sorted(names(*diff, tree))
    return sorted(names(*diff) | names('ls-files', '-o', '--exclude-standard', '-z'))
