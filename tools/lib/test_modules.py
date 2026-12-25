#!/usr/bin/env python3
"""One test executable for a package's integration tests.

Left to itself Cargo makes each `tests/FILE.rs` a test target of its own,
compiled and linked apart from the others. These packages turn that off
(`autotests = false`): `tests/all` holds each file as its module `FILE`, so
the test `NAME` of `tests/FILE.rs` is `FILE::NAME` of the target `all`, and
`cargo test --test all -- FILE::` runs one file.

`tests/all` declares the modules when it builds, from the directory's files
(crates/romacs-vm-test-build, whose build script watches `tests/`; romacs-vm's
own would rebuild its library on every edit of a test), so a new test file
edits no list. This tool reads the same files for the checks.

Each package of PACKAGES folds so, its folded targets in FOLDED, its modules
declared by its own proc-macro crate (romacs-vm-test-build,
romacs-vm-gui-test-build), so an edit of one package's tests rebuilds no other
package's. In romacs-vm, a file that boots GNU's Lisp (it includes
support/gnu_lisp.rs transitively) is a module of `tests/gnu` instead, whose executable
restores that boot from a world (support/gnu_lisp.rs). One that counts
allocations (it uses `crate::counting_alloc`) is a module of `tests/counting`,
whose allocator counts them, even when it boots that Lisp.
crates/romacs-vm-test-build holds the same rules.

Any other package folds by hand: its `tests/all.rs` declares each file (`mod
FILE;`), its manifest turns `autotests` off and declares `all` there. A file
that cannot be a module is another `[[test]]` of that manifest. `undeclared`
names a file in neither, which no build would compile, or in both, and any line
of the list that is not of LIST_LINE, so that what it reads is what Rust reads.

In a package of PACKAGES a file that cannot be a module is named in
`tests/all/standalone.txt`, one `FILE: reason` a line. It stays a target of
its own, and `targets` names it beside the folded targets, so what a check runs is every test either way. Those,
the folded targets and FRONTIERS are what the manifest declares (`undeclared`).

usage: test_modules.py modules [--root ROOT]
       test_modules.py targets [--root ROOT] PACKAGE
       test_modules.py equal [--root ROOT] PACKAGE < NEXTEST-LIST-JSON

`targets` prints the Cargo arguments that select what a check builds and runs
of PACKAGE. `modules` prints `PACKAGE FILE` for each file that is a module of
one of its package's folded targets: the targets a check of several packages
leaves out (tools/gate). `equal` reads `cargo nextest list --message-format
json` of every target of PACKAGE and fails unless Cargo built exactly the
targets named here, each folded target holds tests of every file it has as a
module and of no other, and a file of FRONTIERS lists the same tests, as
ignored, in its own target.
"""
import argparse
import json
from pathlib import Path
import re
import sys
import tomllib

# package name -> its directory
PACKAGES = {'romacs-vm': 'crates/romacs-vm', 'romacs-vm-gui': 'crates/romacs-vm-gui'}
ALL = 'all'
GNU = 'gnu'
COUNTING = 'counting'
# package name -> its folded targets
FOLDED = {'romacs-vm': (ALL, GNU, COUNTING), 'romacs-vm-gui': (ALL,)}
# package name -> {file: its test that pins how far bootstrap Lisp loads}: the
# modules that the manifest also declares as targets of their own. `make quick`
# runs them in `all`, with the other load chains (impact.BOOTSTRAP_TESTS).
FRONTIERS = {'romacs-vm': {
    'bootstrap_descriptors': 'subr_cold_frontier_is_pinned',
    'custom_bootstrap': 'custom_loads_and_files_frontier_is_pinned',
    'ert_require_chain': 'ordered_real_ert_dependency_frontier',
}}


# A line of a handwritten list: a blank or a line comment, `#[cfg(...)]`, `mod
# NAME;` on its own line or after that, or the path of another crate's helper.
LIST_LINE = re.compile(r'''(?://.*
    | (?P<helper>\#\[path\ =\ "(?:\.\./)+[\w-]+/tests/support/\w+\.rs"\])
    | \#\[cfg\([^]]*\)\]
    | (?:\#\[cfg\([^]]*\)\]\s*)?(?:pub\ )?mod\ (?P<module>\w+);(?:\s*//.*)?
    )?''', re.X)


def listed(root):
    """{package: its directory} of the packages whose `tests/all.rs` lists its modules."""
    homes = (path.parents[1] for path in sorted(Path(root).glob('crates/*/tests/all.rs')))
    return {home.name: f'crates/{home.name}' for home in homes}


def folding(root):
    """{package: its directory} of every package under ROOT that folds its test files."""
    return PACKAGES | listed(root)


def folded_targets(name):
    """The folded targets of the package NAME."""
    return FOLDED.get(name, (ALL,))


def test_files(tests):
    """The names of the test files of TESTS, less a handwritten list of them."""
    return sorted(path.stem for path in Path(tests).glob('*.rs') if path.name != 'all.rs')


def manifest(root, name):
    return tomllib.loads((Path(root) / folding(root)[name] / 'Cargo.toml').read_text())


def declared(contents):
    """{test target: its path} of a manifest's CONTENTS."""
    return {target['name']: target.get('path') for target in contents.get('test', ())}


def listed_modules(source):
    """(the test files a handwritten list's SOURCE declares, its lines that are
    none of LIST_LINE). A module after a helper's path is that helper."""
    held, odd, helper = set(), [], False
    for line in map(str.strip, source.splitlines()):
        match = LIST_LINE.fullmatch(line)
        if not match:
            odd.append(line)
        elif match['helper']:
            helper = True
        elif match['module']:
            if not helper:
                held.add(match['module'])
            helper = False
    return held, odd


def standalone(text):
    """{file: reason} of a standalone list's TEXT."""
    entries = {}
    for line in text.splitlines():
        if not line.strip() or line.startswith('#'):
            continue
        name, colon, reason = line.partition(': ')
        if not colon or not reason.strip() or name in entries:
            raise ValueError(f'standalone.txt: `{line}` is not one `FILE: reason` for a file named once')
        entries[name] = reason.strip()
    return entries


def modules(files, alone):
    """The FILES that are modules of `all`: all but those ALONE names, each
    of which must be a file."""
    gone = sorted(set(alone) - set(files))
    if gone:
        raise ValueError(f'standalone.txt names no test file: {", ".join(gone)}')
    return [name for name in files if name not in alone]


def includes(source, path):
    return f'#[path = "{path}"]' in source or f'include!("{path}")' in source


def gnu_support(directory):
    """Follow sibling includes backwards as in romacs-vm-test-build/gnu.rs."""
    files = {path.name: path.read_text() for path in directory.glob('*.rs')}
    found = ['gnu_lisp.rs']
    index = 0
    while index < len(found):
        for name, source in files.items():
            if name not in found and includes(source, found[index]):
                found.append(name)
        index += 1
    return [f'support/{name}' for name in found]


def target_of(source, support):
    """The folded target of romacs-vm's test file of SOURCE, SUPPORT being the
    helpers that boot GNU's Lisp: as romacs-vm-test-build/gnu.rs has it."""
    if 'use crate::counting_alloc::' in source:
        return COUNTING
    return GNU if any(includes(source, path) for path in support) else ALL


def alone(root, name):
    """{file: reason} of the package NAME's standalone files under ROOT."""
    if name not in PACKAGES:
        return {file: 'its own [[test]]' for file in declared(manifest(root, name)) if file != ALL}
    return standalone((Path(root) / PACKAGES[name] / 'tests' / ALL / 'standalone.txt').read_text())


def misfolded(root, name):
    """The lines of the package NAME's handwritten list that are none, and the
    test files no target holds or two do, one line each."""
    tests = Path(root) / folding(root)[name] / 'tests'
    held, odd = listed_modules((tests / 'all.rs').read_text())
    apart = alone(root, name).keys()
    return ([f'{name}: tests/all.rs has `{line}`, which is no line of a list; fix: write `mod FILE;`, after `#[cfg(...)]` at most'
             for line in odd]
            + [f'{name}: no target holds tests/{file}.rs; fix: add `mod {file};` to tests/all.rs'
               for file in test_files(tests) if file not in held | apart]
            + [f'{name}: tests/{file}.rs is both a test target and a module of `all`; fix: keep its `[[test]]` or its `mod {file};`'
               for file in sorted(held & apart)])


def undeclared(root, name):
    """Why the manifest of the package NAME under ROOT does not declare exactly
    its folded targets, its standalone files and its FRONTIERS, one line each,
    and what is wrong with a handwritten list (`misfolded`)."""
    contents = manifest(root, name)
    main = 'tests/{}/main.rs' if name in PACKAGES else 'tests/{}.rs'
    wanted = {**{target: main.format(target) for target in folded_targets(name)},
              **{file: f'tests/{file}.rs' for file in (*alone(root, name), *FRONTIERS.get(name, ()))}}
    targets = declared(contents)
    found = [] if contents['package'].get('autotests') is False else [f'{name}: its Cargo.toml lacks `autotests = false`']
    if name not in PACKAGES:
        found += misfolded(root, name)
    found += [f'{name}: its Cargo.toml declares the test target {target}, which no list names'
              for target in sorted(targets.keys() - wanted.keys())]
    found += [f'{name}: its Cargo.toml lacks the test target {target}' for target in sorted(wanted.keys() - targets.keys())]
    return found + [f'{name}: its Cargo.toml declares the test target {target} at {targets[target]}, not {path}'
                    for target, path in sorted(wanted.items()) if target in targets and targets[target] != path]


def package(root, name):
    """({module: its target}, standalone) of the package NAME under ROOT."""
    tests = Path(root) / folding(root)[name] / 'tests'
    apart = alone(root, name)
    files = modules(test_files(tests), apart)
    if folded_targets(name) == (ALL,):
        return dict.fromkeys(files, ALL), apart
    support = gnu_support(tests / 'support')
    return {file: target_of((tests / f'{file}.rs').read_text(), support) for file in files}, apart


def test_targets(root, name):
    """Every test target of the package NAME that holds its files."""
    return [*folded_targets(name), *sorted(alone(root, name))]


def targets(root, name, files=None):
    """Build just the targets holding FILES, each a test file or a folded target,
    or the full set for an unknown one."""
    folded, alone = package(root, name)
    if files is not None and set(files) <= {*folded, *alone, *folded_targets(name)}:
        targets = sorted({folded.get(file, file) for file in files})
        return [arg for target in targets for arg in ('--test', target)]
    if name not in PACKAGES:  # --lib refuses a package with no library.
        return ['--tests']
    return ['--lib', '--bins'] + [arg for target in test_targets(root, name) for arg in ('--test', target)]


def equal(inventory, name, folded, alone):
    """(how many tests of files the folded targets of the package NAME hold,
    why Cargo's targets are not those of FOLDED ({module: its target}), ALONE
    and FRONTIERS with the tests of their files, one line each), from
    INVENTORY, nextest's `rust-suites`."""
    suites = {suite['binary-name']: suite['testcases'] for suite in inventory.values()
              if suite['package-name'] == name and suite['kind'] == 'test'}
    frontiers = FRONTIERS.get(name, ())
    wanted = {*folded_targets(name), *alone, *frontiers}
    if wanted != suites.keys():
        return 0, ([f'{name}: no test target listed for {target}' for target in sorted(wanted - suites.keys())]
                   + [f'{name}: {target} is a test target no list names' for target in sorted(suites.keys() - wanted)])
    count, found = 0, []
    for target in folded_targets(name):
        # The target's own tests are the ones outside every module.
        held = {file: {} for file, into in folded.items() if into == target}
        for test, case in suites[target].items():
            file, inside, rest = test.partition('::')
            if inside:
                # A handwritten list declares its helpers beside the files.
                if file in held or name in PACKAGES:
                    held.setdefault(file, {})[rest] = case['ignored']
        for file, tests in sorted(held.items()):
            if folded.get(file) != target:
                found.append(f'{name}: {file} is a module of `{target}`, not so by its file')
            elif not tests:
                found.append(f'{name}: {file} lists no test in `{target}`')
            elif file in frontiers and tests != {test: case['ignored'] for test, case in suites[file].items()}:
                found.append(f'{name}: {file} lists other tests in `{target}` than in its own target')
        count += sum(map(len, held.values()))
    return count, found


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('command', choices=('modules', 'targets', 'equal'))
    parser.add_argument('package', nargs='?')
    parser.add_argument('--root', type=Path, default=Path(__file__).resolve().parents[2])
    args = parser.parse_args()
    if (args.command in ('targets', 'equal')) != bool(args.package):
        parser.error('targets and equal take a package; modules takes none')
    if args.package and args.package not in folding(args.root):
        parser.error(f'{args.package} folds no test files')
    try:
        if args.command == 'targets':
            print(' '.join(targets(args.root, args.package)))
            return 0
        if args.command == 'modules':
            for name in folding(args.root):
                print(''.join(f'{name} {file}\n' for file in sorted(package(args.root, name)[0])), end='')
            return 0
        folded, alone = package(args.root, args.package)
        count, found = equal(json.load(sys.stdin)['rust-suites'], args.package, folded, alone)
        for line in found:
            print(f'test-modules: {line}', file=sys.stderr)
        if not found:
            held = ' and '.join(f'`{target}`' for target in folded_targets(args.package))
            verb = 'holds' if len(folded_targets(args.package)) == 1 else 'hold'
            print(f'test-modules: {args.package}: {held} {verb} the {count} tests of their '
                  f'{len(folded)} files, each under its file\'s name; {len(alone)} files stand alone')
        return 1 if found else 0
    except (OSError, ValueError, KeyError) as exc:
        print(f'test-modules: {exc}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
