"""Mutable global state in Rust, and structs that hold too many fields.

Mutable global state is each `static` of the workspace's own non-test Rust
(tools/lib/rust_functions.py scopes it), one in a `thread_local!` included,
that is `static mut` or whose type names a cell (CELLS), also inside a
OnceLock or LazyLock. A struct or alias of the same crate that names a cell
itself is one; a cell further down is not looked for. A table made once and
only read is not state, and crates/romacs-allocator/, the global allocator, is
left out.

A wide struct is a Rust struct over WIDE_FIELDS fields, those only tests
compile left out, or a `cl-defstruct` over as many slots, inherited ones left
out. A Rust struct of at most TABLE_TYPES field types is a table (interned
symbols, pipelines), not state.

tools/lib/smells.py holds both to the merge-base: the statics' number may not
rise, and a struct that becomes wide, or is and gains a field, is a warning. A
deliberate one is declared in the comment lines directly above it:
`SMELL(mutable-static): reason`, `SMELL(wide-struct): reason`.
"""
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import lisp_functions  # noqa: E402
import rust_functions  # noqa: E402
import unsafe_census  # noqa: E402

WIDE_FIELDS = 15
TABLE_TYPES = 2
ALLOCATOR = 'crates/romacs-allocator/'
CELLS = re.compile(r'\b(?:Atomic\w+|Mutex|RwLock|Condvar|Cell|RefCell|UnsafeCell|ArcSwap\w*|DashMap)\b')
STATIC = re.compile(r"(?<!['\w])static\s+(mut\s+)?([A-Za-z_]\w*)\s*:(?!:)")
ALIAS = re.compile(r'\btype\s+([A-Za-z_]\w*)[^=;{]*=([^;]*);')
STRUCT = re.compile(r'\bstruct\s+([A-Za-z_]\w*)')
IDENTIFIER = re.compile(r'[A-Za-z_]\w*')
STATIC_MARK = re.compile(r'\bSMELL\(mutable-static\):[ \t]*\S')
STRUCT_MARK = re.compile(r'\bSMELL\(wide-struct\):[ \t]*\S')


def top_level(code, at, end, stops):
    """The offsets from AT to END of CODE's characters in STOPS outside any
    bracket or generic argument list."""
    depth = 0
    for i in range(at, end):
        c = code[i]
        if c in stops and depth == 0:
            yield i
        elif c in '([{<':
            depth += 1
        elif c in ')]}' or (c == '>' and code[i - 1] not in '-='):
            depth -= 1


def without_attributes(code, at):
    """(the offset past the attributes at AT, whether one makes its item test-only)."""
    test = False
    while (m := rust_functions.NEXT_ATTR.match(code, at)):
        at = rust_functions.matching(code, m.end() - 1)
        test |= rust_functions.test_attribute(code[m.end():at - 1])
    return at, test


def field_types(code, at):
    """The type of each field of the struct whose name ends at AT, those only tests compile left out."""
    start = rust_functions.body_start(code, at)
    if start is None:
        start = code.find('(', at, rust_functions.item_end(code, at))    # a tuple struct
        if start < 0:
            return []
    end, types = rust_functions.matching(code, start) - 1, []
    for comma in [*top_level(code, start + 1, end, ','), end]:
        field, test = without_attributes(code, start + 1)
        text = code[field:comma]
        if text.strip() and not test:
            types.append(' '.join(text.split(':', 1)[-1].split()))
        start = comma
    return types


def rust_file(path, src, lexed):
    """What of SRC, at PATH and LEXED, the ratchets need, as JSON keeps it:
    `statics', its undeclared ones that hold a cell or may, [name, line,
    whether it does, the types it names]; `cells', the structs and aliases that
    name a cell; `wide', its undeclared wide structs, [name, line, fields]."""
    code, comments, _ = lexed
    line_of, note = unsafe_census.annotator(src, code, comments)
    tests = rust_functions.test_spans(code)

    def undeclared(m, mark):
        return not mark.search(note(rust_functions.head(code, m.start())))

    statics, wide = [], []
    cells = [m[1] for m in ALIAS.finditer(code) if CELLS.search(m[2])]
    for m in STATIC.finditer(code):
        if path.startswith(ALLOCATOR) or rust_functions.inside(tests, m.start()) or not undeclared(m, STATIC_MARK):
            continue
        held = code[m.end():next(top_level(code, m.end(), len(code), '=;'), len(code))]
        statics.append([m[2], line_of(m.start()) + 1, bool(m[1] or CELLS.search(held)),
                        sorted(set(IDENTIFIER.findall(held)))])
    for m in STRUCT.finditer(code):
        if rust_functions.inside(tests, m.start()):
            continue
        types = field_types(code, m.end())
        if any(CELLS.search(held) for held in types):
            cells.append(m[1])
        if len(types) > WIDE_FIELDS and len(set(types)) > TABLE_TYPES and undeclared(m, STRUCT_MARK):
            wide.append([m[1], line_of(m.start()) + 1, len(types)])
    return {'statics': statics, 'cells': cells, 'wide': wide}


def lisp_wide(text, nodes):
    """The undeclared wide `cl-defstruct' forms of TEXT, read into NODES: [name, line, slots]."""
    style, found = lisp_functions.style, []
    line_of, lines = style.line_index(text), text.splitlines()
    for form in style.definitions(nodes, ('cl-defstruct',)):
        slots = sum(kid.kind != 'string' for kid in form.kids[2:])
        line = line_of(form.start)
        if slots > WIDE_FIELDS and not style.declared(lines, line, STRUCT_MARK):
            named = form.kids[1]
            found.append([(named.kids[0] if named.kids else named).text, line, slots])
    return found


def entries(rows):
    """{`PATH NAME': [size, `PATH:LINE', NAME]} of ROWS, (path, name, line, size)."""
    found = {}
    for path, name, line, size in rows:
        found[lisp_functions.fresh_key(found, path, name)] = [size, f'{path}:{line}', name]
    return found


def mutable_statics(files):
    """The entries of the mutable statics in FILES, {path: rust_file's}."""
    cells = {(path.split('/')[1], name) for path, file in files.items() for name in file['cells']}
    return entries((path, name, line, 1) for path, file in sorted(files.items())
                   for name, line, mutable, types in file['statics']
                   if mutable or any((path.split('/')[1], held) in cells for held in types))


def wide_structs(files):
    """The entries of the wide structs in FILES, {path: a file's `wide' rows}."""
    return entries((path, name, line, size) for path, rows in sorted(files.items()) for name, line, size in rows)


def static_rises(base, tree):
    """Why TREE, mutable_statics, adds to BASE: one that moved or was renamed adds none."""
    if len(tree) <= len(base):
        return []
    _, new = lisp_functions.changes(base, tree)
    return [f'mutable_statics: {len(tree)} in non-test Rust, above the {len(base)} of the merge-base; new: '
            + ', '.join(f'{name} ({place})' for _, place, name in new)
            + '; fix: keep the state in a struct its owner holds and pass it, or declare the static with '
              '`// SMELL(mutable-static): reason` in the comment lines above it']


def struct_rises(base, tree):
    """Why TREE, wide_structs, adds to BASE, one line for each struct that is new or grew."""
    grown, new = lisp_functions.changes(base, tree)
    fix = ('fix: move the fields that change together into a struct of their own, or declare it with '
           '`SMELL(wide-struct): reason` in the comment lines above it')
    return [f'wide_structs: {place}: {name} grew to {size} fields from {was}; {fix}'
            for (size, place, name), (was, _, _) in grown] \
        + [f'wide_structs: {place}: {name} is new at {size} fields, over {WIDE_FIELDS}; {fix}'
           for size, place, name in new]
