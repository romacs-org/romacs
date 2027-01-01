#!/usr/bin/env python3
"""Smells census, and a ratchet on it: no change adds an undeclared smell.

One report of the smells the cleanup removes, and a ratchet on each, so a
removed smell cannot come back. The scope is the unsafe census's: every .rs
file in a Cargo package, credited to its nearest package
(tools/lib/unsafe_census.py, whose sites the ratchet holds too).

What counts, summed over the workspace (`report` shows each crate's share):
  allows      lint names in `allow(...)` attributes that are dead_code, the
              unused group, or an unused_* lint (one per name), and in
              `expect(...)` attributes that give no `reason`
  todos       TODO, FIXME, XXX and HACK in comments
  long_files  non-test Rust and Romacs's own Lisp files over LONG_FILE_LINES
              lines (tools/lib/long_files.py): no new file may cross the limit,
              and no file already over it may grow
  unsafe_sites, unsafe_undocumented
              unsafe sites, and those without a SAFETY: comment
              (tools/lib/unsafe_census.py says what annotates a site)
  lint L      every rustc and Clippy warning of `cargo clippy --workspace
              --all-targets`, each distinct diagnostic once, however many
              targets compile its code. The root Cargo.toml chooses the
              lints, and every package must inherit them. Lints are capped
              at warn, so a deny-by-default lint is counted rather than
              stopping the count. Every warning fails the check, including
              pedantic lints and compiler warnings without a lint code.
  legacy_primitives  primitives registered through the legacy enum, the
              second route beside `defsubr!` (tools/lib/primitive_index.py)
  primitives_outside_prims  `defsubr! { name = ... }` declarations outside
              PRIMS (the harness's own tests and probes)
  vm_replacements  places in the engine's modules (ENGINE), outside tests,
              that make a `Vm`, `Mutator` or `Registers` or swap, replace or take one:
              a register capability would then outlive its file, which no
              type prevents (lisp-speed.md §13.6 I6). No declaration.
  generated   tracked files outside GNU's own trees and crates/vendor/ whose
              first lines say a tool wrote them: GNU's recordings and imports
              from outside sources, kept with their recorder
              (tools/lib/generated_files.py keeps what our tools make from the
              sources out of git); Cargo's lockfiles aside. A list: a new entry
              is a rise.
  long_functions  functions of Romacs's own Lisp over LONG_FUNCTION_LINES code
              lines (tools/lib/lisp_functions.py says what a code line is). A
              rise in their number fails, and so does one already over that
              grows.
  long_rust_functions  the same of the workspace's non-test Rust over 50 code
              lines, and its floors: unwrap()/expect( calls and unsafe sites
              with no SAFETY comment (tools/lib/rust_functions.py).
  mutable_statics  statics and thread-locals of the same Rust that hold state
              behind a cell, lock or atomic. A rise in their number fails.
  wide_structs  Rust structs and `cl-defstruct's over 15 fields: one that is
              new or gains a field is a warning, which fails no check
              (tools/lib/state_census.py says what either counts).
  test_stubs  functions of lisp/ an ERT file replaces: a new private one warns (tools/lib/test_stub_ratchet.py).

A deliberate new instance is declared where it occurs, and a declared one is
not counted:
  a lint      `#[expect(LINT, reason = "...")]` on the item; rustc warns once
              the lint no longer fires, so a declaration cannot go stale
  an allow    the same `expect`, with its reason
  a TODO      names its tracker issue: `TODO(#N)` or `TODO(repo#N)`
  an unsafe site  `UNSAFE(reason)` beside its SAFETY: comment
  a long file, a primitive outside PRIMS, a generated file, a long function
              `SMELL(long-file): reason` in a comment of the file,
              `SMELL(primitive): reason` in the comment lines directly above
              the `defsubr!`, `SMELL(generated): reason` in the file's first
              lines, `SMELL(long-function): reason` in the comment lines
              directly above the definition
  a mutable static or wide struct  `SMELL(mutable-static): reason` or
              `SMELL(wide-struct): reason`, in those same lines
An undocumented unsafe site and a legacy primitive have no declaration.

check requires zero warnings, every top-level entry named in the Top level
section of ARCHITECTURE.md, and every workspace member under crates/.
It holds source counts to the merge-base with BASE (--base, else
$ROMACS_BASE, else beta), both trees counted by this code. A drop needs
no record.

Source counts are kept under $ROMACS_SMELLS_CACHE, else
$XDG_CACHE_HOME/romacs/smells: one file per tree and counting code, and one of
the last check-functions' files. A clean tree's own counts are kept too. A
missing merge-base is measured in one kept checkout, without building it.
Warnings are never cached.

With ROMACS_CLIPPY_TARGET_DIR set, clippy builds each checkout in its own
tree there and writes the checkout's path into the tree's `checkout` file;
`prune` removes the trees whose checkout no longer exists.

check-functions holds what one file's text shows (tools/lib/source_census.py):
long files, long functions and wide structs of both languages, the Rust floors
and mutable statics, the merge-base's read from git's objects: no checkout and
no build, so tools/test preflight runs it. What each file held is kept for the next
check, which measures only files with another text.

usage: smells.py check [--base REV] [--root ROOT] [--clippy-json FILE]
       smells.py check-functions [--base REV] [--root ROOT]
       smells.py report [--root ROOT] [--clippy-json FILE]
       smells.py prune   (removes the clippy trees under $ROMACS_CLIPPY_TARGET_DIR whose checkout is gone)
"""
import argparse
import fcntl
import hashlib
import json
import os
import functools
import re
import shutil
import subprocess
import sys
import tomllib
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build_scope  # noqa: E402
import git_changes  # noqa: E402
import lisp_functions  # noqa: E402
import lisp_layout  # noqa: E402
import long_files  # noqa: E402
import rust_functions  # noqa: E402
import primitive_index  # noqa: E402
import source_census  # noqa: E402
import state_census  # noqa: E402
import test_stub_ratchet  # noqa: E402
import unsafe_census  # noqa: E402

LONG_FILE_LINES = long_files.LONG_FILE_LINES
# The findings, by kind, that are printed as warnings and fail no check.
WARNINGS = ('wide_structs', test_stub_ratchet.WARNING)
CRATE_SMELLS = ('allows', 'todos')
RUNTIME_DATA = 'etc/'
GENERATED_LIST = 'lisp/GENERATED'
LOCKFILE = 'Cargo.lock'
ARCHITECTURE = 'ARCHITECTURE.md'
GENERATED = re.compile(r'(?i)\b(?:generated by|do not edit|auto-?generated)\b|@generated\b')
COUNTING = ('smells.py', 'unsafe_census.py', 'primitive_index.py', 'rust_functions.py', 'lisp_layout.py')
# The code a file's record depends on (source_census.py).
SOURCE_COUNTING = ('source_census.py', 'state_census.py', 'rust_functions.py', 'unsafe_census.py',
                   'lisp_functions.py', 'long_files.py')
PRIMS = 'crates/romacs-vm/src/prims/'
ALLOW = re.compile(r'\b(allow|expect)\s*\(([^)]*)\)')
ALLOWED_LINT = re.compile(r'(?<![:\w])(?:dead_code|unused(?:_\w+)?)\b')
REASON = re.compile(r'\breason\s*=')
TODO = re.compile(r'\b(?:TODO|FIXME|XXX|HACK)\b(?!\([\w.-]*#\d+\))')
DEFSUBR = re.compile(r'\bdefsubr\s*!\s*\{\s*name\s*=')
ENGINE = re.compile(r'crates/romacs-vm/src/threaded(?:/\w+)*\.rs')
TEST_FILE = re.compile(r'_tests?\.rs$')
# A place that holds a VM, its register file or its mutator's context: a
# field path, its segments plain names or a parenthesized dereference
# (`(*vm).mutator`), behind an optional `&mut` and `*`.
PLACE = (r'(?:&\s*mut\s+)?\*?\s*(?:(?:\w+|\(\s*\*\s*[\w.]+\s*\))\s*\.\s*)*'
         r'(?:vm|stack|mutator|mutator_rest)')
VM_REPLACEMENT = re.compile(
    r'\b(?:Vm|Registers|Mutator|MutatorRest)\s*::\s*(?:new|default)\b'
    r'|\bmem\s*::\s*(?:swap|replace|take)\s*\(\s*' + PLACE + r'\s*[,)]'
    r'|\*\s*(?:[\w.]*\.)?vm\s*=(?!=)'
    # The mutator holds the register file (`Mutator::stack`), its rest the
    # parked engines and their code: replacing either whole drops what the
    # engine's raw pointers name too.
    r'|\.mutator(?:_rest)?\s*=(?!=)')
CLIPPY = ('cargo', 'clippy', '--locked', '--offline', '--workspace', '--all-targets',
          '--message-format=json', '--', '--cap-lints', 'warn')
UNNAMED_WARNING = 'compiler warning: '
# How each count's new instance is declared where it occurs, for the failure.
DECLARE = {
    'allows': 'declare it as `#[expect(LINT, reason = "...")]`',
    'todos': 'name its tracker issue: `TODO(#N)`',
    'unsafe_sites': 'declare it with `UNSAFE(reason)` beside its SAFETY: comment',
    'unsafe_undocumented': 'put a `// SAFETY:` comment on the line above its `unsafe`',
    'legacy_primitives': f'declare it with `defsubr!` in {PRIMS}',
    'primitives_outside_prims': 'declare it with `SMELL(primitive): reason` in the comment lines above it',
    'vm_replacements': 'remove it: the engine never makes or swaps a `Vm`, its `Mutator` or its `Registers`',
}


def smell_marks(text, kind):
    """Whether TEXT declares a smell of KIND: `SMELL(KIND): reason`."""
    return re.search(rf'\bSMELL\({re.escape(kind)}\):[ \t]*\S', text) is not None


def allowed_names(code):
    """The dead or unused lint names CODE allows, or expects without a reason."""
    return sum(len(ALLOWED_LINT.findall(m[2])) for m in ALLOW.finditer(code)
               if m[1] == 'allow' or not REASON.search(m[2]))


def file_smells(src, lexed=None):
    """SRC's undeclared smells, LEXED its unsafe_census.lex, and how many primitives it declares undeclared."""
    code, comments, _ = lexed or unsafe_census.lex(src)
    _, note = unsafe_census.annotator(src, code, comments)
    primitives = sum(not smell_marks(note(m.start()), 'primitive') for m in DEFSUBR.finditer(code))
    smells = Counter(allows=allowed_names(code), todos=sum(len(TODO.findall(text)) for _, _, text in comments))
    return smells, primitives


def without_tests(code):
    """CODE, comments and literals already blank, with every item only tests
    compile blanked too, its line breaks kept."""
    out = list(code)
    for start, end in rust_functions.test_spans(code):
        out[start:end] = [c if c == '\n' else ' ' for c in code[start:end]]
    return ''.join(out)


def vm_replacements(src):
    """The lines of SRC, an engine module, that make or replace a `Vm`, its
    `Mutator` or `MutatorRest`, or its `Registers` outside tests
    (`vm_replacements` above)."""
    code = without_tests(unsafe_census.lex(src)[0])
    starts = [m.start() for m in VM_REPLACEMENT.finditer(code)] + list(swapped_seconds(code))
    return sorted(code.count('\n', 0, at) + 1 for at in starts)


SWAP = re.compile(r'\bmem\s*::\s*swap\s*\(')
CLOSES = re.compile(r'\s*\)')
# A replaceable place, the whole of a swap's second operand.
REPLACEABLE = re.compile(PLACE)


def swapped_seconds(code):
    """Where each `mem::swap` in CODE names a replaceable second operand: the
    whole text after its last top-level comma, up to the call's closing
    parenthesis, a trailing comma dropped (the first operand is
    VM_REPLACEMENT's). Only that comma splits, so a generic argument's comma
    earlier in the call does not."""
    for m in SWAP.finditer(code):
        depth, comma = 0, m.end() - 1
        for i in range(m.end(), len(code)):
            c = code[i]
            if c in '([{':
                depth += 1
            elif c in ')]}' and depth:
                depth -= 1
            elif c == ',' and depth == 0 and not CLOSES.match(code, i + 1):
                comma = i
            elif c == ')':
                if REPLACEABLE.fullmatch(code[comma + 1:i].strip().rstrip(',').strip()):
                    yield m.start()
                break


def crate_census(root):
    """({crate: Counter of CRATE_SMELLS}, {crate: its unsafe_census.tally},
    {path outside PRIMS: undeclared primitives it declares})."""
    counts, unsafe, strays = {}, {}, {}
    for crate, name, src in unsafe_census.rust_sources(root):
        lexed = unsafe_census.lex(src)
        smells, declares = file_smells(src, lexed)
        counts.setdefault(crate, Counter()).update(smells)
        unsafe.setdefault(crate, Counter()).update(unsafe_census.tally(src, lexed))
        if declares and not name.startswith(PRIMS):
            strays[name] = declares
    return counts, unsafe, strays


def place(root, span):
    """SPAN's (file, line, column), the file relative to ROOT when inside it, so the
    aliases rustc prints for one file (`tests/../src/x.rs`, absolute and relative
    build scripts) are one place."""
    path = os.path.normpath(os.path.join(root, span['file_name']))
    inside = os.path.relpath(path, root)
    return (path if inside.startswith('..') else inside, span['line_start'], span['column_start'])


def call_site(span):
    """The outermost macro call SPAN expands from, or SPAN itself."""
    while span.get('expansion'):
        span = span['expansion']['span']
    return span


def warning_name(diagnostic: dict) -> str | None:
    """The lint code, or the warning text when rustc gives no code. Skip summaries."""
    if diagnostic.get('code'):
        return diagnostic['code']['code']
    if re.fullmatch(r'\d+ warnings? emitted', diagnostic['message']):
        return None
    return UNNAMED_WARNING + ' '.join(diagnostic['message'].splitlines())


def clippy_failure(reason: str, lines: list[str]) -> ValueError:
    """Keep the original failure even if Cargo's last message was cut short."""
    errors = []
    for line in lines:
        if not line.startswith('{'):
            continue
        try:
            message = json.loads(line)
        except json.JSONDecodeError:
            continue
        match message:
            case {'reason': 'compiler-message', 'message': {'level': 'error'} as error}:
                if text := error.get('rendered') or error.get('message'):
                    errors.append(text.rstrip('\n'))
    return ValueError('\n'.join([reason, *errors]))


def lint_census(root, lines):
    """Warning counts by crate and the corresponding rendered diagnostics. A warning is
    its lint, message and primary spans, each with the call site it was expanded
    from, so one warning compiled by two targets counts once and a warning inside
    a shared macro counts once per call. LINES must end in a successful build."""
    root = os.path.realpath(root)
    dirs = {Path(root, d).resolve(): n for d, n in unsafe_census.packages(root).items()}
    vendor = Path(root, unsafe_census.VENDOR).resolve()
    seen, counts, finished = {}, {}, False
    for line in lines:
        if not line.startswith('{'):
            continue
        message = json.loads(line)
        diagnostic = message.get('message') or {}
        finished = message.get('reason') == 'build-finished' and message.get('success') is True
        if message.get('reason') != 'compiler-message' or diagnostic.get('level') != 'warning' \
                or Path(message['manifest_path']).resolve().is_relative_to(vendor):
            continue
        name = warning_name(diagnostic)
        if name is None:
            continue
        spans = tuple(sorted((place(root, s), place(root, call_site(s)))
                             for s in diagnostic['spans'] if s['is_primary']))
        key = (name, diagnostic['message'], spans)
        if key in seen:
            continue
        seen[key] = diagnostic.get('rendered')
        crate = dirs.get(Path(message['manifest_path']).parent.resolve(), '?')
        counts.setdefault(crate, Counter())[name] += 1
    if not finished:
        raise clippy_failure('the clippy messages do not end in a successful build; '
                             'a failed or cut-off build counts nothing', lines)
    return counts, [text.rstrip('\n') for text in seen.values() if text]


# The files in a checkout's clippy tree that name the checkout and the
# device of the directory holding it: the tree lives as long as that path
# does on that device.
OWNER = 'checkout'
DEVICE = 'device'


def clippy_tree(base, root):
    """ROOT's clippy target under BASE: one per checkout, named by its path."""
    return Path(base) / hashlib.sha1(str(Path(root).resolve()).encode()).hexdigest()[:12]


def owner(tree):
    """(the checkout TREE records, exactly as written, and the device of the
    directory that held it), or None."""
    try:
        return (tree / OWNER).read_bytes().decode(), int((tree / DEVICE).read_text())
    except (OSError, ValueError, UnicodeDecodeError):
        return None


def record_owner(tree, root):
    """Write ROOT's path and its directory's device into TREE."""
    path = Path(root).resolve()
    (tree / OWNER).write_bytes(str(path).encode())
    (tree / DEVICE).write_text(str(os.stat(path.parent).st_dev))


def orphan(tree):
    """Whether TREE, a clippy tree, outlived its checkout: it is a real
    directory named for the checkout it records, that checkout is gone, and
    the directory that held it is still there on the device it was on (a
    removed worktree; an unmounted disk leaves its mount point on another
    device, or no directory at all).  A tree without its owner files (made
    before trees named their checkout) is left to the idle sweep."""
    recorded = owner(tree)
    if recorded is None or tree.is_symlink() or not tree.is_dir():
        return False
    path, device = recorded
    parent = Path(path).parent
    return (tree == clippy_tree(tree.parent, path) and not Path(path).exists()
            and parent.is_dir() and os.stat(parent).st_dev == device)


def tree_lock(base, tree_name):
    """An open lock file for the clippy tree TREE_NAME, beside it under BASE
    so removing the tree leaves the lock."""
    return open(Path(base) / f'{tree_name}.lock', 'a')


def prune(base):
    """Remove the clippy trees under BASE that outlived their checkout,
    each under its lock, rechecked once held; a tree in use is skipped."""
    removed = []
    for tree in sorted(Path(base).iterdir()):
        if not orphan(tree):
            continue
        with tree_lock(base, tree.name) as held:
            try:
                fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                continue
            if orphan(tree):
                shutil.rmtree(tree)
                removed.append(tree)
    return removed


def run_clippy(root):
    """Cargo's JSON message lines for the workspace's warnings.

    ROMACS_CLIPPY_TARGET_DIR, when set, is where clippy builds instead of a
    full dev-profile tree inside the worktree's own target: one subdirectory
    per checkout, named by its path. Cargo names a path crate's artifacts by
    its path inside the workspace, so two checkouts sharing one directory
    would compile against each other's sources.

    tools/lib/build_scope.py caps its memory and compiler jobs."""
    command, env = build_scope.scoped(CLIPPY, os.environ)
    if env.get('ROMACS_CLIPPY_TARGET_DIR'):
        tree = clippy_tree(env['ROMACS_CLIPPY_TARGET_DIR'], root)
        tree.parent.mkdir(parents=True, exist_ok=True)
        with tree_lock(tree.parent, tree.name) as held:
            fcntl.flock(held, fcntl.LOCK_EX)    # `prune` removes no tree in use
            tree.mkdir(exist_ok=True)
            record_owner(tree, root)
            env['CARGO_TARGET_DIR'] = str(tree)
            done = subprocess.run(command, cwd=root, stdout=subprocess.PIPE, text=True, env=env)
    else:
        done = subprocess.run(command, cwd=root, stdout=subprocess.PIPE, text=True, env=env)
    lines = done.stdout.splitlines()
    if done.returncode:
        killed = done.returncode < 0 or done.returncode > 128
        why = '; it was killed, perhaps at its memory cap: ROMACS_CLIPPY_MEM raises it' if killed else ''
        reason = f'`{" ".join(CLIPPY)}` failed with {done.returncode}; a failed build counts nothing{why}'
        raise clippy_failure(reason, lines)
    return lines


def tracked(root):
    """The paths git has, or would have, in ROOT that exist."""
    listed = subprocess.run(['git', 'ls-files', '--cached', '--others', '--exclude-standard', '-z'],
                            cwd=root, check=True, stdout=subprocess.PIPE).stdout.decode()
    return [name for name in listed.split('\0') if name and (Path(root) / name).exists()]


def without_lints(root, names):
    """The directories of ROOT's packages among NAMES that do not take the workspace's lints. Cargo makes
    a package another reaches by path a member unlisted, so each of ours counts unless it is a workspace itself."""
    manifests = {str(Path(n).parent): tomllib.loads((Path(root) / n).read_text()) for n in names
                 if Path(n).name == 'Cargo.toml' and not n.startswith(unsafe_census.VENDOR)}
    return sorted(directory for directory, manifest in manifests.items() if 'workspace' not in manifest
                  and manifest.get('lints', {}).get('workspace') is not True)


def layout(root, strays):
    """{'root': [top-level entries], 'members_outside_crates': [...],
    'packages_without_lints': [...], 'generated': [undeclared ...],
    'legacy_primitives': N, 'primitives_outside_prims': N}."""
    names = tracked(root)
    members = tomllib.loads((Path(root) / 'Cargo.toml').read_text())['workspace']['members']
    primitives = primitive_index.primitives(Path(root).resolve() / 'crates/romacs-vm/src').values()
    return {'root': sorted({name.split('/', 1)[0] for name in names}),
            'members_outside_crates': sorted(m for m in members if not m.startswith('crates/')),
            'packages_without_lints': without_lints(root, names),
            'legacy_primitives': sum('variant' in p for p in primitives),
            'primitives_outside_prims': sum(strays.values()),
            'vm_replacements': sum(len(vm_replacements((Path(root) / n).read_text())) for n in names
                                   if ENGINE.fullmatch(n) and not TEST_FILE.search(n)),
            'generated': sorted(n for n in names if says_generated(root, n))}


def head(root, name):
    """NAME's first five lines."""
    with open(Path(root) / name, 'rb') as f:
        return f.read(2048).decode('utf-8', 'replace').split('\n')[:5]


@functools.cache
def kept_generated(root):
    """The generated files lisp/ keeps (lisp/GENERATED, and the loaddefs files tools/lisp-loaddefs
    makes), whose generated headers are expected."""
    if not (Path(root) / GENERATED_LIST).is_file():
        return frozenset()
    return frozenset(lisp_layout.generated_files(Path(root)))


def says_generated(root, name):
    """Whether NAME, outside the generated files lisp/ keeps, the runtime data under etc/ and upstream's
    under crates/vendor/, and no lockfile, says in its first lines that a tool writes it, and does not
    declare it."""
    if name.startswith((RUNTIME_DATA, unsafe_census.VENDOR)) or name in kept_generated(str(root)) \
            or Path(name).name == LOCKFILE or (Path(root) / name).is_symlink():
        return False
    try:
        lines = head(root, name)
    except FileNotFoundError:
        return False                                 # gone since it was listed (another run's scratch): none
    return any(GENERATED.search(line) for line in lines) and not smell_marks('\n'.join(lines), 'generated')


def measure_sources(root: Path | str) -> dict:
    """Read the source counts shared by the candidate and the merge-base."""
    crates, unsafe, strays = crate_census(root)
    return {'crates': crates, 'unsafe': unsafe, 'strays': strays, 'layout': layout(root, strays)}


def measure(root: Path | str, clippy_json: Path | str | None = None) -> tuple[dict, list[str]]:
    """Candidate counts for check and report, and diagnostics for check."""
    lines = Path(clippy_json).read_text().splitlines() if clippy_json else run_clippy(root)
    by_crate, warnings = lint_census(root, lines)
    return {**measure_sources(root), 'lints_by_crate': by_crate, 'lints': sum(by_crate.values(), Counter())}, warnings


def summary(now):
    """What the ratchet compares of NOW, a measure: {'totals': {what: n}, 'generated': [...]}."""
    crates = sum(now['crates'].values(), Counter())
    unsafe = sum(now['unsafe'].values(), Counter())
    totals = {smell: crates[smell] for smell in CRATE_SMELLS}
    totals.update(unsafe_sites=unsafe['sites'] - unsafe['declared'], unsafe_undocumented=unsafe['undocumented'])
    totals.update({key: now['layout'][key] for key in ('legacy_primitives', 'primitives_outside_prims', 'vm_replacements')})
    return {'totals': totals, 'generated': list(now['layout']['generated'])}


def rises(base: dict, tree: dict) -> list[str]:
    """Where TREE exceeds BASE's source counts."""
    found = []
    for what, count in sorted(tree['totals'].items()):
        previous = base['totals'].get(what, 0)
        if count > previous:
            found.append(f'{what}: {count}, above the {previous} of its merge-base; '
                         f'remove {count - previous}, or {DECLARE[what]}')
    return found + [f'generated: {name} is new; declare it with `SMELL(generated): reason` in its first lines'
                    for name in sorted(set(tree['generated']) - set(base['generated']))]


def named(text):
    """The names the Top level section of ARCHITECTURE.md's TEXT gives in
    backquotes, a directory's trailing slash dropped."""
    section = re.search(r'^## Top level\n(.*?)(?=^## |\Z)', text, re.M | re.S)
    return {name.rstrip('/') for name in re.findall(r'`([^`\n]+)`', section[1] if section else '')}


def warning_problem(name: str, count: int) -> str:
    """The fix for a warning, with a possible declaration only for named lints."""
    if name.startswith(UNNAMED_WARNING):
        return f'{name} ({count}), none allowed; fix: correct the source or compiler flags'
    return (f'lint {name}: {count}, none allowed; fix: remove {count}, or '
            f'declare it as `#[expect({name}, reason = "...")]` on the item')


def rules(root, now):
    """Warnings and layout violations fail regardless of the merge-base."""
    names = named((Path(root) / ARCHITECTURE).read_text())
    found = [f'top level: {entry} is not named in the Top level section of {ARCHITECTURE}; name it there'
             for entry in now['layout']['root'] if entry not in names]
    found.extend(f'workspace member {member} is outside crates/; move it there'
                 for member in now['layout']['members_outside_crates'])
    found.extend(f'package {package} does not inherit the workspace lints; add `[lints] workspace = true`'
                 for package in now['layout']['packages_without_lints'])
    return found + [warning_problem(name, count) for name, count in sorted(now['lints'].items()) if count]


def new_owner_sources(root, commit):
    """(path, text) in COMMIT of the Lisp that ROOT's layout newly owns: files taken
    over are held to their size at the merge-base, not counted as new ones."""
    path = Path(root) / lisp_functions.LAYOUT
    if not path.is_file():
        return []
    layout = json.loads(path.read_text())
    previous = git(root, 'show', f'{commit}:{lisp_functions.LAYOUT}')
    was_own = lisp_layout.own_lisp(json.loads(previous)) if previous else lambda name: False
    names = {name for name in layout.get('owned', ()) if lisp_functions.own(layout, name) and not was_own(name)}
    return lisp_functions.blobs(root, commit, 'lisp', names.__contains__) if names else []


def source_records(rust, lisp, records):
    """(the summary of the RUST and LISP sources, {key: record} of their files), a
    file measured only when RECORDS, {key: record}, has none for it."""
    rust, rust_keyed = source_census.records(rust, records, source_census.rust_record)
    lisp, lisp_keyed = source_census.records(lisp, records, source_census.lisp_record)
    return source_census.summary(rust, lisp), {**rust_keyed, **lisp_keyed}


def kept_records():
    """({key: record} of the last check's files, the path they are kept at)."""
    path = kept('source records', counting(SOURCE_COUNTING))
    try:
        records = json.loads(path.read_text())
    except (OSError, ValueError):
        records = None
    return records if isinstance(records, dict) else {}, path


def working_records(root, records):
    """source_records of the working tree at ROOT."""
    return source_records(rust_functions.working_sources(root), lisp_functions.working_sources(root), records)


def failures(findings):
    """FINDINGS less those of the WARNINGS kinds, which are printed."""
    failing = []
    for finding in findings:
        if finding.split(':', 1)[0] in WARNINGS:
            print(f'smells: warning: {finding}', file=sys.stderr)
        else:
            failing.append(finding)
    return failing


def functions_held_to_base(root, rev):
    """The failures of what source_census holds of the tree at ROOT, Lisp and Rust, against its merge-base
    with REV, that merge-base read from git's objects. The records of both are kept for the next check."""
    commit = git_changes.merge_base(root, rev)
    records, path = kept_records()
    base, base_records = source_records(
        rust_functions.commit_sources(root, commit),
        lisp_functions.commit_sources(root, commit)[1] + new_owner_sources(root, commit), records)
    tree, tree_records = working_records(root, {**records, **base_records})
    used = {**base_records, **tree_records}
    if used.keys() != records.keys():
        try:
            keep(path, used)
        except OSError:
            pass   # measured again next time
    return unread(tree['unread']) + failures(
        source_census.rises(base, tree) + test_stub_ratchet.held_to_base(root, commit))


def unread(errors):
    """The findings for the own Lisp files tools/lib/lisp_functions.py cannot read."""
    return [f'{error}; fix: balance the file, or teach tools/lib/lisp_functions.py its syntax' for error in errors]


def git(root, *args):
    """A git command's output in ROOT, or None when it fails."""
    done = subprocess.run(['git', *args], cwd=root, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    return None if done.returncode else done.stdout.strip()


def cache_dir():
    home = os.environ.get('XDG_CACHE_HOME') or Path.home() / '.cache'
    return Path(os.environ.get('ROMACS_SMELLS_CACHE') or Path(home) / 'romacs/smells')


def counting(modules: tuple[str, ...] = COUNTING) -> str:
    """Fingerprint the code that computes the cached source counts."""
    lib = Path(__file__).resolve().parent
    reader = Path(lisp_functions.style.__file__).read_bytes()
    return hashlib.sha256(reader + b''.join((lib / name).read_bytes() for name in modules)).hexdigest()


def kept(tree, how):
    """Where TREE's counts are kept, counted HOW."""
    return cache_dir() / f'{hashlib.sha256(f"{tree} {how}".encode()).hexdigest()}.json'


def keep(path, counts):
    path.parent.mkdir(parents=True, exist_ok=True)
    scratch = path.with_suffix(f'.{os.getpid()}')
    scratch.write_text(json.dumps(counts))
    os.replace(scratch, path)


def clean_tree(root):
    """The tree ROOT's files are, when git has all of them, else None: the
    index's tree, with nothing unstaged and nothing untracked."""
    if git(root, 'diff', '--quiet') is None or git(root, 'ls-files', '--others', '--exclude-standard') != '':
        return None
    return git(root, 'write-tree')


def base_counts(root, commit, how):
    """COMMIT's summary, measured once: in the one kept checkout, one measurer at a time."""
    path = kept(git(root, 'rev-parse', f'{commit}^{{tree}}'), how)
    if path.exists():
        return json.loads(path.read_text())
    cache = cache_dir()
    cache.mkdir(parents=True, exist_ok=True)
    with open(cache / 'lock', 'w') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if not path.exists():
            print(f'smells: measuring the merge-base {commit[:12]}, once', file=sys.stderr)
            checkout = cache / 'base'
            moved = git(checkout, 'checkout', '--detach', '--force', commit) if (checkout / '.git').exists() \
                else git(root, 'worktree', 'add', '--detach', '--force', str(checkout), commit)
            if moved is None or git(checkout, 'clean', '-fdq') is None:
                raise ValueError(f'cannot check the merge-base {commit[:12]} out into {checkout}')
            keep(path, summary(measure_sources(checkout)))
    return json.loads(path.read_text())


def held_to_base(root: Path | str, rev: str, tree: dict) -> list[str]:
    """`rises` for the tree at ROOT, whose summary is TREE, against its merge-base
    with REV. Keep the source summary first when git has the whole tree so
    a tree that is its own merge-base, or a later branch's, is measured once."""
    commit = git_changes.merge_base(root, rev)
    how = counting()
    own = clean_tree(root)
    if own:
        keep(kept(own, how), tree)
    base = base_counts(root, commit, how)
    return rises(base, tree)


def largest(found, top):
    """The TOP largest of FOUND's entries, [size, place, name], one line each."""
    return [f'{size:>7} {name}  {place}' for size, place, name in
            sorted(found.values(), key=lambda row: (-row[0], row[1]))[:top]]


def report(now, sources, top=12):
    """The census of a tree: NOW, a measure, and SOURCES, its source_census.summary."""
    unsafe = unsafe_census.report(now['unsafe'])
    crates = [f'{"crate":32} {"allows":>7} {"todos":>6}']
    total = Counter()
    for crate, tally in sorted(now['crates'].items(), key=lambda item: -sum(item[1].values())):
        if any(tally[s] for s in CRATE_SMELLS):
            total.update(tally)
            crates.append(f'{crate:32} {tally["allows"]:>7} {tally["todos"]:>6}')
    crates.append(f'{"total":32} {total["allows"]:>7} {total["todos"]:>6}')
    long = [f'{lines:>7} {path}' for path, lines in
            sorted(sources['long_files'].items(), key=lambda item: (-item[1], item[0]))[:top]]
    lints = [f'{n:>7} {lint}' for lint, n in sorted(now['lints'].items(), key=lambda item: (-item[1], item[0]))]
    per_crate = [f'{sum(c.values()):>7} {crate}' for crate, c in
                 sorted(now['lints_by_crate'].items(), key=lambda item: -sum(item[1].values()))]
    lay = now['layout']
    over, wide = sources['long_functions'], sources['wide_structs']
    statics = Counter(place.split('/')[1] for _, place, _ in sources['mutable_statics'].values())
    return '\n'.join(['unsafe (tools/lib/unsafe_census.py):', unsafe, '', 'smells (undeclared):', *crates, '',
                      f'longest undeclared files ({len(sources["long_files"])} over {LONG_FILE_LINES} lines):', *long, '',
                      f'warnings by lint ({sum(now["lints"].values())}):', *lints, '',
                      'warnings by crate:', *per_crate, '',
                      f'longest undeclared Lisp functions ({len(over)} over '
                      f'{lisp_functions.LONG_FUNCTION_LINES} code lines):', *largest(over, top), '',
                      f'widest undeclared structs ({len(wide)} over {state_census.WIDE_FIELDS} fields):',
                      *largest(wide, top), '',
                      f'undeclared mutable statics ({statics.total()}):',
                      *(f'{n:>7} {crate}' for crate, n in statics.most_common()), '',
                      f'layout: {len(lay["root"])} top-level entries, {lay["legacy_primitives"]} primitives '
                      f'registered in the legacy table, {lay["primitives_outside_prims"]} undeclared outside {PRIMS}, '
                      f'{len(lay["generated"])} undeclared generated files tracked',
                      *(f'{n:>7} {path}' for path, n in sorted(now['strays'].items()))])


def inherited_report(root):
    """Measure inherited libraries independently of the merge-base ratchet."""
    layout = lisp_layout.layout(root)
    generated = kept_generated(root)
    packages = root / 'lisp' / layout['packages']
    sources = []
    for path in lisp_layout.census_files(root):
        name = path.relative_to(root).as_posix()
        if (not path.is_relative_to(packages) and name not in generated
                and not lisp_functions.own(layout, name)):
            sources.append((name, lisp_functions.read_file(path)))
    found, errors = lisp_functions.source_census(sources)
    functions = lisp_functions.long_functions(found)
    files = {path: lines for path, text in sources if (lines := long_files.lisp_long(text))}
    rows = [f'{len(sources)} inherited libraries, {len(found)} functions',
            f'{len(files)} files over {LONG_FILE_LINES} lines']
    rows.extend(f'{n:>7} {path}' for path, n in sorted(files.items(), key=lambda item: (-item[1], item[0])))
    rows.append(f'{len(functions)} functions over {lisp_functions.LONG_FUNCTION_LINES} code lines')
    rows.extend(f'{n:>7} {place} {name}' for n, place, name in
                sorted(functions.values(), key=lambda row: (-row[0], row[1])))
    return '\n'.join(rows), errors


def main():
    for name in git_changes.REDIRECTORS:
        os.environ.pop(name, None)
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('command', choices=['check', 'check-functions', 'report', 'report-inherited', 'prune'])
    parser.add_argument('--root', default='.')
    parser.add_argument('--clippy-json', help="cargo clippy's JSON messages, instead of running it")
    parser.add_argument('--base', default=os.environ.get('ROMACS_BASE') or 'beta',
                        help='check: the trunk whose merge-base the tree is held to')
    args = parser.parse_args()
    if args.command == 'prune':
        base = os.environ.get('ROMACS_CLIPPY_TARGET_DIR')
        for tree in prune(base) if base and Path(base).is_dir() else []:
            print(f'smells: removed {tree}, whose checkout is gone')
        return 0
    try:
        if args.command == 'report-inherited':
            output, errors = inherited_report(Path(args.root))
            print(output)
            found = unread(errors)
        elif args.command == 'check-functions':
            found = functions_held_to_base(args.root, args.base)
        else:
            now, warnings = measure(args.root, args.clippy_json)
            if args.command == 'report':
                print(report(now, working_records(args.root, kept_records()[0])[0]))
                return 0
            for warning in warnings:
                print(warning, file=sys.stderr)
            found = rules(args.root, now) + held_to_base(args.root, args.base, summary(now)) \
                + functions_held_to_base(args.root, args.base)
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        print(f'smells: {exc}', file=sys.stderr)
        return 1
    for problem in found:
        print(f'smells: {problem}', file=sys.stderr)
    return 1 if found else 0


if __name__ == '__main__':
    sys.exit(main())
