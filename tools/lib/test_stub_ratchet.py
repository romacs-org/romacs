#!/usr/bin/env python3
"""The functions Romacs's ERT files replace, and a ratchet on the private ones.

A test that replaces a function of lisp/ no longer runs it, and one that
replaces a private function (`--' in its name) also breaks when its module
is reorganized. A replacement (`replacements') puts another definition in the
function cell of a symbol the code names: `cl-letf' and `cl-letf*' of a
`symbol-function' place with a value, `setf' and `add-function' of that place,
`fset', `defalias' and `advice-add'. Strings and quoted data are not code, a
macro's backquoted template is. One whose symbol is computed is `dynamic': the
census counts it, and no check judges it.

A symbol belongs to the file of lisp/ that defines it as a function (`owners'),
those a structure or class makes for itself among them. A variable, a primitive or a test's own function belongs to none.

What a change adds since its merge-base with ROMACS_BASE (default beta)
is counted by symbol over the ERT files it touches: a test that moves adds
nothing. No record is kept in the tree.

  test_stubs         a new replacement of a private function of lisp/: a
                     warning, which fails no check
  strict_test_stubs  a new replacement of any function of lisp/ in a file of
                     STRICT_PATHS (or --strict-paths): it fails

A deliberate one is declared in the comment lines directly above its line:
`;; SMELL(test-stub): reason'.

usage: test_stub_ratchet.py check [--base REV] [--root ROOT] [--strict-paths PATH ...]
       test_stub_ratchet.py census [--root ROOT] [--owner PATH] [--private] [--json]
"""
import argparse
import json
import os
import re
import sys
from collections import Counter
from pathlib import Path
from typing import NamedTuple

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ert_index  # noqa: E402
import git_changes  # noqa: E402
import lisp_functions  # noqa: E402
import lisp_layout  # noqa: E402

TESTS = 'test/romacs/lisp'
# The ERT files and directories, from the root, whose workflow no longer replaces functions of lisp/.
STRICT_PATHS: tuple[str, ...] = ()
WARNING, STRICT = 'test_stubs', 'strict_test_stubs'
MARK = re.compile(r'\bSMELL\(test-stub\):[ \t]*\S')
DECLARE = 'declare it with `;; SMELL(test-stub): reason` in the comment lines directly above it'
NAMING = frozenset(('fset', 'defalias', 'advice-add'))  # Their first argument is the symbol itself.
style = lisp_functions.style
STRUCT, CLASS, METHOD = 'cl-defstruct', 'defclass', 'cl-defmethod'
ALIASES = ('defalias', 'define-obsolete-function-alias')  # Their name is quoted.
# The forms that define functions.
DEFINERS = style.DEFINERS | {
    STRUCT, CLASS, *ALIASES, 'define-generic-mode', 'define-skeleton', 'evil-define-command', 'evil-define-motion',
    'evil-define-operator', 'evil-define-text-object'}
# Those tools/lib/ert_index.py does not name: a file with one that makes several is always read.
MAKERS = (f'({STRUCT}', f'({CLASS}')
UNINDEXED = re.compile(r"\((?:define-obsolete-function-alias|define-skeleton)\s+'?([^\s()]+)")


class Stub(NamedTuple):
    """One replacement: its place, the top-level form around it, the form that makes it,
    the symbol replaced (None when computed) and whether it is declared."""
    path: str
    line: int
    within: str
    how: str
    target: str | None
    declared: bool


# Reading a test file.

def symbol(node):
    """The symbol NODE quotes, as 'NAME, #'NAME or their long forms, or None."""
    if node.kind == 'atom' and node.prefix in ("'", "#'"):
        return node.text
    if not node.prefix and style.head(node) in ('quote', 'function') and len(node.kids) == 2:
        inner = node.kids[1]
        return inner.text if inner.kind == 'atom' and not inner.prefix else None
    return None


def cells(places):
    """(PLACE, its symbol) of the `symbol-function' places among PLACES."""
    return [(place, symbol(place.kids[1])) for place in places
            if style.head(place) == 'symbol-function' and len(place.kids) == 2]


def replaced(form):
    """[(node, symbol or None)] of the function cells FORM, a list, replaces itself."""
    how, args = ert_index.call_head(form), form.kids[1:]
    if how in ('cl-letf', 'cl-letf*') and args:
        # A place alone only has its value put back at the end.
        return cells(binding.kids[0] for binding in args[0].kids if len(binding.kids) > 1)
    if how == 'setf':
        return cells(args[::2])
    if how == 'add-function':
        return cells(args[1:2])
    return [(form, symbol(args[0]))] if how in NAMING and len(args) > 1 else []


def data(node):
    """Whether NODE is quoted, and so not run where it stands."""
    return "'" in node.prefix.replace("#'", '').rpartition(',')[2] or ert_index.call_head(node) == 'quote'


def forms(node):
    """The lists of code in NODE, itself included, in their order in the text."""
    pending = [node]
    while pending:
        node = pending.pop()
        if node.kind == 'list' and not data(node):
            yield node
            pending.extend(reversed(node.kids))


def named(top):
    """What a reader calls the top-level form TOP: the name it defines, else its head."""
    if len(top.kids) > 1 and top.kids[1].kind == 'atom':
        return top.kids[1].text
    return style.head(top) or '?'


def replacements(path, text):
    """The Stubs of the Lisp TEXT at PATH; ReadError when it does not read."""
    line_of, lines = style.line_index(text), text.split('\n')
    return [Stub(path, line, named(top), style.head(form), target,
                 style.declared(lines, line, MARK))
            for top in style.read(text) for form in forms(top) for node, target in replaced(form)
            for line in [line_of(node.start)]]


def read_all(sources):
    """(the Stubs of SOURCES, (path, text) pairs; [PATH: why it does not read])."""
    found, errors = [], []
    for path, text in sorted(sources):
        try:
            found += replacements(path, text)
        except style.ReadError as error:
            errors.append(f'{path}: {error}')
    return found, errors


# Who owns a symbol, and what a change adds.

def private(name):
    return '--' in name


class Struct(NamedTuple):
    """What a `cl-defstruct' form makes functions of. PREDICATE is '' for the default one."""
    parent: str | None
    slots: tuple[str, ...]
    prefix: str
    made: tuple[str, ...]  # Its constructors and copier.
    predicate: str
    typed: bool  # A list or vector, which has a predicate only when NAMED.
    named: bool


def constructors(name, given):
    """The constructors of the structure NAME, GIVEN the arguments of each `:constructor' option."""
    renamed = [made for made, *arguments in given if not arguments]  # With arguments it is one more.
    added = [made for made, *arguments in given if arguments]
    return [made for made in ((renamed or [f'make-{name}'])[-1], *added) if made != 'nil']


def struct(form):
    """(name, Struct) of the `cl-defstruct' FORM."""
    named = form.kids[1]
    name, options = (named.kids[0].text, named.kids[1:]) if named.kids else (named.text, ())
    given = {}
    for key, *arguments in ([kid.text for kid in option.kids] or [option.text] for option in options):
        given.setdefault(key, []).extend([arguments] if arguments else [])

    def last(key, default):
        return given[key][-1][0] if given.get(key) else default

    prefix, copier = last(':conc-name', f'{name}-'), last(':copier', f'copy-{name}')
    return name, Struct(last(':include', None), tuple((slot.kids[0] if slot.kids else slot).text
                                                      for slot in form.kids[2:] if slot.kind != 'string'),
                        '' if prefix == 'nil' else prefix,
                        (*constructors(name, given.get(':constructor', ())), *([copier] if copier != 'nil' else [])),
                        last(':predicate', ''), ':type' in given, ':named' in given)


def struct_functions(name, made, structs):
    """The functions the Struct MADE of NAME defines, its parents looked up in STRUCTS."""
    line, parent = [made], structs.get(made.parent)
    while parent and parent not in line:
        line.append(parent)
        parent = structs.get(parent.parent)
    named = any(each.named for each in line) or not any(each.typed for each in line)
    predicate = {'': f'{name}-p', 'nil': f'cl--struct-{name}-p'}.get(made.predicate, made.predicate)
    return {*made.made, *([predicate] if named else []), *(made.prefix + slot for each in line for slot in each.slots)}


def class_functions(name, form):
    """The functions the `defclass' FORM of NAME defines."""
    slots = [slot.kids for slot in (form.kids[3].kids if len(form.kids) > 3 else ())]
    return [name, f'{name}-p', f'{name}--eieio-childp',
            *(value.text for slot in slots for key, value in zip(slot, slot[1:])
              if key.text in (':accessor', ':reader', ':writer'))]


def definitions(text):
    """({function: its definer}, {structure: Struct}) of the Lisp TEXT, a method the least of definers."""
    found, structs = {}, {}
    for how, form in ((ert_index.call_head(form), form) for top in style.read(text) for form in forms(top)):
        if how not in DEFINERS or len(form.kids) < 2:
            continue
        named = form.kids[1].kids[0] if how == STRUCT and form.kids[1].kids else form.kids[1]
        name = symbol(named) if how in ALIASES else named.text if named.kind == 'atom' and not named.prefix else None
        if name and how == STRUCT:
            structs.update([struct(form)])
        elif name and how == CLASS:
            found.update(dict.fromkeys(class_functions(name, form), CLASS))
        elif name and len(form.kids) > 2 and found.get(name, METHOD) == METHOD:
            found[name] = how
    return found, structs


def owners(root, names):
    """{function of NAMES: the file of lisp/, from ROOT, that defines it}, generated files aside. Of several
    files the first has it that defines it by itself, else as a part of a structure, else as a method."""
    generated, read = lisp_layout.generated_files(root), {}
    for path, info in ert_index.index_root(root / 'lisp', include_symbols=False).items():
        place, text = path.relative_to(root).as_posix(), lisp_functions.read_file(path)
        named = {name.removeprefix("#'") for name in info.definitions}.union(UNINDEXED.findall(text))
        if place not in generated and (names & named or any(maker in text for maker in MAKERS)):
            read[place] = definitions(text)
    structs = {name: made for _, own in read.values() for name, made in own.items()}
    ranked = [(name, (2 if how == METHOD else 0, place)) for place, (found, _) in read.items()
              for name, how in found.items()]
    ranked += [(name, (1, place)) for place, (_, own) in read.items() for of, made in own.items()
               for name in struct_functions(of, made, structs)]
    best = {}
    for name, rank in ranked:
        if name in names:
            best[name] = min(rank, best.get(name, rank))
    return {name: place for name, (_, place) in best.items()}


def under(path, places):
    """Whether PATH is one of PLACES, files or directories, or in one."""
    return any(Path(path).is_relative_to(place) for place in places)


def added(base, tree):
    """{symbol: (how many more undeclared Stubs of it TREE has than BASE, those in the files that gained one)}."""
    def counts(stubs, key):
        return Counter(key(stub) for stub in stubs if stub.target and not stub.declared)

    def place(stub):
        return stub.path, stub.target

    more = counts(tree, lambda stub: stub.target) - counts(base, lambda stub: stub.target)
    gained = counts(tree, place) - counts(base, place)
    return {name: (n, [stub for stub in tree if not stub.declared and stub.target == name and place(stub) in gained])
            for name, n in sorted(more.items())}


def findings(kind, new, owner):
    """A line of KIND for each symbol of NEW, `added''s, with its OWNER."""
    return [f'{kind}: {", ".join(f"{stub.path}:{stub.line}" for stub in stubs)}: {n} new replacement'
            f'{"s" if n > 1 else ""} of {name} ({owner[name]}); '
            f'fix: test through what the module offers, or {DECLARE}'
            for name, (n, stubs) in new.items()]


def judged(base, tree, owned, strict=STRICT_PATHS):
    """The findings for the Stubs TREE adds to BASE, both of the ERT files a change touches. The STRICT
    files are counted by themselves, so a replacement moved into one is new there. OWNED gives the
    owners of a set of symbols."""
    blocked = added([s for s in base if under(s.path, strict)], [s for s in tree if under(s.path, strict)])
    warned = {name: gain for name, gain in added(base, tree).items() if private(name) and name not in blocked}
    names = {*blocked, *warned}
    owner = owned(names) if names else {}
    return [finding for kind, new in ((STRICT, blocked), (WARNING, warned))
            for finding in findings(kind, {name: gain for name, gain in new.items() if name in owner}, owner)]


# The working tree and its merge-base.

def is_test(path):
    return path.startswith(f'{TESTS}/') and path.endswith('.el')


def held_to_base(root, commit, strict=STRICT_PATHS):
    """The findings for the working tree at ROOT since COMMIT, its merge-base."""
    root = Path(root).resolve()
    changed = {path for path in git_changes.changed(root, commit) if is_test(path)}
    if not changed:
        return []
    now = [(path, lisp_functions.read_file(root / path)) for path in changed if (root / path).is_file()]
    tree, errors = read_all(now)
    base, _ = read_all(lisp_functions.blobs(root, commit, TESTS, changed.__contains__))
    unread = [f'{STRICT if under(error.split(":", 1)[0], strict) else WARNING}: {error}; fix: balance the file'
              for error in errors]
    return unread + judged(base, tree, lambda names: owners(root, names), strict)


# The census.

def census(root):
    """([(Stub, its owner or None)] of every ERT file at ROOT, [what did not read])."""
    root = Path(root).resolve()
    sources = [(path.relative_to(root).as_posix(), lisp_functions.read_file(path))
               for path in (root / TESTS).rglob('*.el') if path.is_file()]
    stubs, errors = read_all(sources)
    owner = owners(root, {stub.target for stub in stubs if stub.target})
    return [(stub, owner.get(stub.target)) for stub in stubs], errors


def document(rows):
    """The census of ROWS, (Stub, owner) pairs, as JSON keeps it."""
    def ranked(names):
        return dict(sorted(Counter(names).items(), key=lambda item: (-item[1], item[0])))

    owned = [(stub, owner) for stub, owner in rows if owner]
    return {'total': len(rows), 'dynamic': sum(stub.target is None for stub, _ in rows), 'owned': len(owned),
            'owned_private': sum(private(stub.target) for stub, _ in owned),
            'declared': sum(stub.declared for stub, _ in rows),
            'how': ranked(stub.how for stub, _ in rows),
            'owners': ranked(owner for _, owner in owned),
            'targets': ranked(f'{stub.target} ({owner})' for stub, owner in owned),
            'fixtures': ranked(f'{stub.path} {stub.within}' for stub, _ in owned),
            'stubs': [{**stub._asdict(), 'owner': owner} for stub, owner in rows]}


def table(told, top=20):
    """The census TOLD, a document, in lines: its totals and the TOP of each count."""
    lines = [f'{told["total"]} replacements ({told["dynamic"]} dynamic, {told["declared"]} declared), '
             f'{told["owned"]} of functions of lisp/, {told["owned_private"]} of them private']
    for title in ('how', 'owners', 'targets', 'fixtures'):
        lines += ['', f'{title} ({len(told[title])}):', *(f'{n:>6} {name}' for name, n in [*told[title].items()][:top])]
    return '\n'.join(lines)


def arguments():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('command', choices=['check', 'census'])
    parser.add_argument('--root', default='.')
    parser.add_argument('--base', default=os.environ.get('ROMACS_BASE') or 'beta',
                        help='check: the trunk whose merge-base the tree is held to')
    parser.add_argument('--strict-paths', nargs='+', default=[], metavar='PATH',
                        help='check: ERT files or directories, from the root, held as those of STRICT_PATHS')
    parser.add_argument('--owner', help='census: only functions of this file or directory')
    parser.add_argument('--private', action='store_true', help='census: only private functions of lisp/')
    parser.add_argument('--json', action='store_true', help='census: every replacement and count, as JSON')
    return parser.parse_args()


def named_paths(root, commit, paths):
    """PATHS from ROOT, and those of them neither its tree nor COMMIT has."""
    places = [os.path.relpath(Path(root, path), root) for path in paths]
    return places, [place for place in places if place.startswith('..') or not (
        Path(root, place).exists() or git_changes.resolves(root, f'{commit}:{place}'))]


def main():
    args = arguments()
    if args.command == 'check':
        commit = git_changes.merge_base(args.root, args.base)
        strict, missing = named_paths(Path(args.root).resolve(), commit, args.strict_paths)
        if missing:
            print(f'test_stub_ratchet: --strict-paths: no {", ".join(missing)} in the tree or its merge-base',
                  file=sys.stderr)
            return 2
        found = held_to_base(args.root, commit, (*STRICT_PATHS, *strict))
        for finding in found:
            print(f'test_stub_ratchet: {finding}', file=sys.stderr)
        return int(any(finding.startswith(f'{STRICT}:') for finding in found))
    rows, errors = census(args.root)
    kept = [(stub, owner) for stub, owner in rows
            if (not args.owner or owner and under(owner, [args.owner]))
            and (not args.private or owner and private(stub.target))]
    told = document(kept)
    print(json.dumps(told, indent=1) if args.json else table(told))
    for error in errors:
        print(f'test_stub_ratchet: {error}', file=sys.stderr)
    return int(bool(errors))


if __name__ == '__main__':
    sys.exit(main())
