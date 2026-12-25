"""What tools/lib/smells.py holds of each source file to the merge-base.

A file's record depends on its path and text alone, as JSON keeps it, so a
record is made once and kept: a check measures the files a change touches. What
crosses files (which are test modules, which types hold a cell, how often a name
occurs) is settled when `summary' joins the records.
"""
import hashlib
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import lisp_functions  # noqa: E402
import long_files  # noqa: E402
import rust_functions  # noqa: E402
import state_census  # noqa: E402
import unsafe_census  # noqa: E402


def rust_record(path, text):
    """The record of the Rust file TEXT at PATH, lexed once."""
    lexed = unsafe_census.lex(text)
    functions, unwraps, undocumented = rust_functions.file_census(text, lexed, rust_functions.module_path(path))
    return {'functions': functions, 'unwraps': unwraps, 'unsafe_undocumented': undocumented,
            'test_modules': sorted(rust_functions.test_modules(path, text, lexed[0])),
            'lines': long_files.rust_long(text, lexed), **state_census.rust_file(path, text, lexed)}


def lisp_record(path, text):
    """The record of the Lisp file TEXT; `error' says why it could not be read."""
    record = {'functions': [], 'wide': [], 'error': None, 'lines': long_files.lisp_long(text)}
    try:
        nodes = lisp_functions.read(text)
    except lisp_functions.ReadError as exc:
        return {**record, 'error': f'{path}: {exc}'}
    return {**record, 'functions': lisp_functions.functions(text, nodes), 'wide': state_census.lisp_wide(text, nodes)}


def records(sources, kept, measure):
    """({path: record}, {key: record}) of SOURCES, (path, text) pairs: a record
    is KEPT's under its key, its path and text hashed, or MEASUREd."""
    found, keyed = {}, {}
    for path, text in sorted(sources):
        key = hashlib.sha256(f'{path}\0{text}'.encode()).hexdigest()
        found[path] = keyed[key] = kept[key] if key in kept else measure(path, text)
    return found, keyed


def summary(rust, lisp):
    """What the ratchets compare of the RUST and LISP records, {path: record}."""
    tests = {name for record in rust.values() for name in record['test_modules']}
    rust = {path: record for path, record in rust.items() if path not in tests}
    functions = lisp_functions.joined({path: record['functions'] for path, record in lisp.items()})
    return {'unread': [record['error'] for record in lisp.values() if record['error']],
            'long_files': {path: record['lines'] for path, record in {**rust, **lisp}.items() if record['lines']},
            'long_functions': lisp_functions.long_functions(functions), 'lisp_keys': sorted(functions),
            'rust': rust_functions.summary(rust_functions.joined(rust)),
            'mutable_statics': state_census.mutable_statics(rust),
            'wide_structs': state_census.wide_structs(
                {path: record['wide'] for path, record in {**rust, **lisp}.items()})}


def rises(base, tree):
    """Where TREE exceeds BASE, both summaries."""
    return long_files.rises(base['long_files'], tree['long_files']) \
        + lisp_functions.rises(base['long_functions'], tree['long_functions'], base['lisp_keys'], tree['lisp_keys']) \
        + rust_functions.rises(base['rust'], tree['rust']) \
        + state_census.static_rises(base['mutable_statics'], tree['mutable_statics']) \
        + state_census.struct_rises(base['wide_structs'], tree['wide_structs'])
