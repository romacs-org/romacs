#!/usr/bin/env python3
"""The functions of Romacs's own Lisp, and how long each is.

A function is a definition form (`DEFINERS`: defun, defmacro, cl-defmethod, a
mode's body, ...) found at any depth outside another one, so a defun inside
`with-eval-after-load' counts.  Its length is its code lines: the lines of the
form that hold code, as Clippy's too_many_lines counts a Rust function's.  A
line holding only blanks, a comment, the docstring, or literal data (a quoted
list or vector, a backquoted one without an unquote) is not code; literal data
is counted apart (`data`).  `lines` is the form's whole span.

A deliberately long function is declared in the comment lines directly above
it: `;; SMELL(long-function): reason`.

Romacs's own Lisp is lisp/bundled.json's (tools/lib/lisp_layout.py is_own_lisp): its
`romacs-*', `runtime' and `owned' libraries and its off-path halves, never a bundled package.  tools/lib/smells.py holds the count over LONG_FUNCTION_LINES to the
merge-base's, and no function already over it may grow.

usage: lisp_functions.py report [--root ROOT] [--over N]   the functions spanning N lines or more, by code lines
"""
import argparse
import json
import subprocess
import sys
from pathlib import Path

if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
import lisp_layout  # noqa: E402

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'etc'))
import romacs_lisp_style as style  # noqa: E402
from romacs_lisp_style import (  # noqa: E402,F401
    DEFINERS, LONG_FUNCTION_LINES, Function, ReadError, definitions, docstring,
    functions, head, line_index, literal, name_of, read, written,
)

KIND = 'long_functions'
LAYOUT = lisp_layout.LAYOUT


def own(layout, path):
    """Whether PATH, from the root, is Romacs's own Lisp by LAYOUT (lisp/bundled.json's data)."""
    return lisp_layout.is_own_lisp(layout, path)


def census(layout, sources):
    """({key: (path, Function)}, [what could not be read]) of the own files among
    SOURCES, (path, text) pairs.  A key is `PATH NAME', a second definition of
    a name in one file `PATH NAME#2'."""
    return source_census((path, text) for path, text in sources if own(layout, path))


def source_census(sources):
    """Index the definitions in selected (path, text) pairs and report unreadable files."""
    files, errors = {}, []
    for path, text in sorted(sources):
        try:
            files[path] = functions(text)
        except ReadError as exc:
            errors.append(f'{path}: {exc}')
    return joined(files), errors


def fresh_key(found, path, name):
    """NAME's key in PATH that FOUND lacks: `PATH NAME', or `PATH NAME#2' for a second one."""
    key, k = f'{path} {name}', 1
    while key in found:
        k += 1
        key = f'{path} {name}#{k}'
    return key


def joined(files):
    """{key: (path, Function)} of FILES, {path: its functions' fields}."""
    found = {}
    for path, rows in sorted(files.items()):
        for row in rows:
            f = Function(*row)
            found[fresh_key(found, path, f.name)] = (path, f)
    return found


def long_functions(found, limit=LONG_FUNCTION_LINES):
    """{key: [code lines, 'path:line', name]} of FOUND's undeclared functions over LIMIT code lines."""
    return {key: [f.code, f'{path}:{f.line}', f.name] for key, (path, f) in found.items()
            if style.over_limit(f, limit)}


DECLARE = 'declare it with `;; SMELL(long-function): reason` in the comment lines above it'


def by_name(long):
    """{name: LONG's entries of that name, longest first}."""
    names = {}
    for entry in sorted(long.values(), key=lambda e: -e[0]):
        names.setdefault(entry[2], []).append(entry)
    return names


def paired(base, tree, base_keys, tree_keys):
    """[(tree entry, base entry)] of the long functions TREE and BASE share: by
    key (file and name) first; then a function that moved, whose key the
    other side has no function at (BASE_KEYS, TREE_KEYS: every key, short
    ones too), by name, longest first.  A tree entry left unpaired is new."""
    pairs = [(tree[key], base[key]) for key in sorted(tree) if key in base]
    had = by_name({key: entry for key, entry in base.items() if key not in tree_keys})
    rest = by_name({key: entry for key, entry in tree.items() if key not in base_keys})
    return pairs + [pair for name, entries in sorted(rest.items()) for pair in zip(entries, had.get(name, []))]


def changes(base, tree, base_keys=None, tree_keys=None):
    """([(entry, base entry) that grew], [entry new since BASE, by place]) of TREE's
    entries, [size, place, name]; the keys as `paired' takes them, default the entries' own."""
    pairs = paired(base, tree, set(base) if base_keys is None else set(base_keys),
                   set(tree) if tree_keys is None else set(tree_keys))
    old = {id(entry) for entry, _ in pairs}
    return ([pair for pair in pairs if pair[0][0] > pair[1][0]],
            sorted((entry for entry in tree.values() if id(entry) not in old), key=lambda e: e[1]))


def rises(base, tree, base_keys=None, tree_keys=None, limit=LONG_FUNCTION_LINES, kind=KIND,
          declare=None, each_new=False):
    """Why TREE adds to BASE's long functions, one line each, each headed
    KIND, saying how to DECLARE one: both long_functions; BASE_KEYS and
    TREE_KEYS every function's key on each side, default the long ones'.
    A rise in their number is one finding, or with EACH_NEW each long
    function the base had not is."""
    declare = declare or DECLARE
    longer, new = changes(base, tree, base_keys, tree_keys)
    grown = [f'{kind}: {place}: {name} grew to {code} code lines from {was[0]}; '
             f'fix: move a job out of it into a function of its own, or {declare}'
             for (code, place, name), was in longer]
    if each_new:
        return grown + [f'{kind}: {place}: {name} is new at {code} code lines, over {limit}; '
                        f'fix: split it into functions of one job, or {declare}' for code, place, name in new]
    if len(tree) > len(base):
        grown.append(f'{kind}: {len(tree)} over {limit} code lines, above the {len(base)} of the '
                     f'merge-base; new: {", ".join(f"{name} ({place})" for _, place, name in new)}; '
                     f'fix: split each into functions of one job, or {declare}')
    return grown


# Reading a tree: the working tree, or a commit's objects.

def git(root, *args):
    return subprocess.run(['git', '-C', str(root), *args], check=True, stdout=subprocess.PIPE, text=True).stdout


def working_sources(root):
    """(path, text) of the own Lisp git has, or would have, in the working tree at ROOT;
    a tree without lisp/bundled.json has none."""
    if not (Path(root) / LAYOUT).is_file():
        return []
    own_path = lisp_layout.own_lisp(lisp_layout.layout(root))
    names = git(root, 'ls-files', '-z', '--cached', '--others', '--exclude-standard', '--', 'lisp').split('\0')
    files = [(name, Path(root) / name) for name in names if name and own_path(name)]
    return [(name, read_file(path)) for name, path in files if path.is_file()]


def read_file(path):
    """PATH's text as its git blob decodes, line ends untranslated."""
    with open(path, encoding='utf-8', errors='replace', newline='') as f:
        return f.read()


def commit_sources(root, commit):
    """(layout, [(path, text)]) of the own Lisp in COMMIT, read from git's objects;
    a tree without lisp/bundled.json has none."""
    shown = subprocess.run(['git', '-C', str(root), 'show', f'{commit}:{LAYOUT}'], stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, text=True)
    if shown.returncode:
        return None, []
    layout = json.loads(shown.stdout)
    return layout, blobs(root, commit, 'lisp', lisp_layout.own_lisp(layout))


def blobs(root, commit, scope, keep):
    """[(path, text)] of COMMIT's files under SCOPE that KEEP, a predicate
    of the path, keeps; read from git's objects in one batch."""
    listed = git(root, 'ls-tree', '-r', '-z', commit, '--', scope).split('\0')
    wanted = [(entry.split('\t', 1)[1], entry.split()[2]) for entry in listed
              if entry and entry.split()[1] == 'blob' and keep(entry.split('\t', 1)[1])]
    batch = subprocess.run(['git', '-C', str(root), 'cat-file', '--batch'], check=True, stdout=subprocess.PIPE,
                           input=''.join(f'{sha}\n' for _, sha in wanted).encode()).stdout
    out, at = [], 0
    for path, _ in wanted:
        header_end = batch.index(b'\n', at)
        size = int(batch[at:header_end].split()[2])
        out.append((path, batch[header_end + 1:header_end + 1 + size].decode('utf-8', 'replace')))
        at = header_end + 1 + size + 1
    return out


def tree_census(root):
    """source_census of the working tree at ROOT."""
    return source_census(working_sources(root))


def report(found, over):
    rows = sorted(((f.code, key, path, f) for key, (path, f) in found.items() if f.lines >= over),
                  key=lambda r: (-r[0], r[1]))
    return '\n'.join(f'{f.code:>5} {f.lines:>5} {f.data:>5}{" D" if f.declared else "  "} {f.name}  {path}:{f.line}'
                     for _, _, path, f in rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('command', choices=['report'])
    parser.add_argument('--root', default='.')
    parser.add_argument('--over', type=int, default=LONG_FUNCTION_LINES + 1)
    args = parser.parse_args()
    found, errors = tree_census(args.root)
    for error in errors:
        print(f'lisp_functions: {error}', file=sys.stderr)
    print(f'{"code":>5} {"lines":>5} {"data":>5}   function  file:line')
    print(report(found, args.over))
    return 1 if errors else 0


if __name__ == '__main__':
    sys.exit(main())
