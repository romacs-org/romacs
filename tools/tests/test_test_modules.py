#!/usr/bin/env python3
"""tools/lib/test_modules.py: the modules are the directory's files less the
standalone ones, in romacs-vm those that count allocations in `counting`,
those that boot GNU's Lisp in `gnu` and the rest in `all`; the manifests declare just the targets left; and `equal` passes only
when each folded target holds its files as modules, with their tests."""
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools/lib'))
import test_modules  # noqa: E402


def suite(name, tests, kind='test', package='romacs-vm'):
    return {'package-name': package, 'binary-name': name, 'kind': kind,
            'testcases': {test: {'ignored': test.endswith('_ignored')} for test in tests}}


def inventory(*suites):
    return {f'{s["package-name"]}::{s["binary-name"]}': s for s in suites}


class TestModulesTest(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        self.tests = self.root / 'crates/romacs-vm/tests'
        (self.tests / 'all').mkdir(parents=True)
        (self.tests / 'support').mkdir()
        self.enterContext(mock.patch.object(test_modules, 'FRONTIERS', {'romacs-vm': {'b': 'one'}}))
        for name in ('b', 'a', 'alone', 'support/helper'):
            (self.tests / f'{name}.rs').write_text('')
        (self.tests / 'g.rs').write_text('#[path = "support/gnu_lisp.rs"]\nmod gnu_lisp;\n')
        # It boots that Lisp too: the executable's one allocator decides.
        (self.tests / 'c.rs').write_text('use crate::counting_alloc::measure;\n#[path = "support/gnu_lisp.rs"]\nmod gnu_lisp;\n')
        (self.tests / 'all/standalone.txt').write_text('# why\nalone: it has an allocator of its own\n')

    def test_modules_are_the_files_less_the_standalone_ones(self):
        self.assertEqual(test_modules.package(self.root, 'romacs-vm'),
                         ({'a': 'all', 'b': 'all', 'c': 'counting', 'g': 'gnu'}, {'alone': 'it has an allocator of its own'}))
        self.assertEqual(test_modules.targets(self.root, 'romacs-vm'),
                         ['--lib', '--bins', '--test', 'all', '--test', 'gnu', '--test', 'counting', '--test', 'alone'])
        self.assertEqual(test_modules.targets(self.root, 'romacs-vm', ['c']), ['--test', 'counting'])
        self.assertEqual(test_modules.targets(self.root, 'romacs-vm', ['a', 'counting']), ['--test', 'all', '--test', 'counting'])

    def test_support_cycles_reach_gnu_only_when_a_branch_boots_it(self):
        (self.tests / 'a.rs').write_text('#[path = "support/helper.rs"]')
        (self.tests / 'b.rs').write_text('include!("support/next.rs");')
        helper = self.tests / 'support/helper.rs'
        helper.write_text('#[path = "next.rs"]')
        (self.tests / 'support/next.rs').write_text('#[path = "helper.rs"]')
        self.assertEqual(test_modules.targets(self.root, 'romacs-vm', ['a', 'b']), ['--test', 'all'])
        helper.write_text('#[path = "next.rs"]\n#[path = "gnu_lisp.rs"]')
        self.assertEqual(test_modules.targets(self.root, 'romacs-vm', ['a', 'b']), ['--test', 'gnu'])

    def test_a_package_without_gnu_folds_every_module_into_all(self):
        tests = self.root / 'crates/romacs-vm-gui/tests'
        (tests / 'all').mkdir(parents=True)
        (tests / 'a.rs').write_text('')
        # Only romacs-vm folds GNU support files into a separate target.
        (tests / 'g.rs').write_text('#[path = "support/gnu_lisp.rs"]\nmod gnu_lisp;\n')
        (tests / 'alone.rs').write_text('')
        (tests / 'all/standalone.txt').write_text('alone: why\n')
        self.assertEqual(test_modules.package(self.root, 'romacs-vm-gui'), ({'a': 'all', 'g': 'all'}, {'alone': 'why'}))
        self.assertEqual(test_modules.targets(self.root, 'romacs-vm-gui'), ['--lib', '--bins', '--test', 'all', '--test', 'alone'])

    def test_a_manifest_that_drifts_is_named(self):
        manifest = self.tests.parent / 'Cargo.toml'
        entry = '[[test]]\nname = "{0}"\npath = "tests/{1}.rs"\n'.format
        head = '[package]\nname = "romacs-vm"\n'
        entries = [entry('all', 'all/main'), entry('gnu', 'gnu/main'), entry('counting', 'counting/main'),
                   entry('alone', 'alone'), entry('b', 'b')]
        manifest.write_text(head + 'autotests = false\n' + ''.join(entries))
        self.assertEqual(test_modules.undeclared(self.root, 'romacs-vm'), [])
        manifest.write_text(head + ''.join(entries[:3] + entries[4:]) + entry('a', 'a'))
        self.assertEqual(test_modules.undeclared(self.root, 'romacs-vm'), [
            'romacs-vm: its Cargo.toml lacks `autotests = false`',
            'romacs-vm: its Cargo.toml declares the test target a, which no list names',
            'romacs-vm: its Cargo.toml lacks the test target alone'])

    def test_a_target_declared_without_its_path_is_named(self):
        # Cargo finds tests/a.rs for a bare `[[test]]`, which `a` in `all` holds already.
        manifest = self.tests.parent / 'Cargo.toml'
        entry = '[[test]]\nname = "{0}"\npath = "tests/{1}.rs"\n'.format
        manifest.write_text('[package]\nname = "romacs-vm"\nautotests = false\n' + entry('all', 'all/main') + entry('gnu', 'gnu/main') + entry('counting', 'counting/main')
                            + entry('b', 'b') + '[[test]]\nname = "alone"\n[[test]]\nname = "a"\n')
        self.assertEqual(test_modules.undeclared(self.root, 'romacs-vm'), [
            'romacs-vm: its Cargo.toml declares the test target a, which no list names',
            'romacs-vm: its Cargo.toml declares the test target alone at None, not tests/alone.rs'])

    def by_hand(self, listing, *alone):
        """`undeclared` of a package with the test files a and b, LISTING as its
        tests/all.rs and ALONE as targets of their own."""
        home = self.root / 'crates/by-hand'
        (home / 'tests').mkdir(parents=True, exist_ok=True)
        for name in 'ab':
            (home / f'tests/{name}.rs').write_text('')
        (home / 'tests/all.rs').write_text(listing)
        entry = '[[test]]\nname = "{0}"\npath = "tests/{0}.rs"\n'.format
        (home / 'Cargo.toml').write_text('[package]\nname = "by-hand"\nautotests = false\n' + ''.join(map(entry, ('all', *alone))))
        return test_modules.undeclared(self.root, 'by-hand')

    def test_a_handwritten_list_holds_plain_module_lines_only(self):
        for line, listing in (('/*', 'mod a;\n/*\nmod b;\n*/\n'), ('#[path = "a.rs"]', 'mod a;\n#[path = "a.rs"]\nmod b;\n'),
                              ('#[cfg_attr(unix, path = "a.rs")] mod b;', 'mod a;\n#[cfg_attr(unix, path = "a.rs")] mod b;\n'),
                              ('#[cfg(unix)] #[path = "a.rs"] mod b;', 'mod a;\n#[cfg(unix)] #[path = "a.rs"] mod b;\n'),
                              ('mod shim {', 'mod a;\nmod shim {\n    mod b;\n}\n'), ('mod b; /*', 'mod a;\nmod b; /*\n*/\n'),
                              ('const S: &str = "', 'mod a;\nconst S: &str = "\nmod b;\n";\n')):
            with self.subTest(listing=listing):
                self.assertIn(f'by-hand: tests/all.rs has `{line}`, which is no line of a list; '
                              'fix: write `mod FILE;`, after `#[cfg(...)]` at most', self.by_hand(listing))
        lost = ['by-hand: no target holds tests/b.rs; fix: add `mod b;` to tests/all.rs']
        helper = '#[path = "../../c/tests/support/s.rs"]\n'
        for listing in ('mod a;\n// mod b;\n', f'mod a;\n{helper}mod b;\n', f'mod a;\n{helper}// why\n#[cfg(unix)]\nmod b;\n'):
            with self.subTest(listing=listing):
                self.assertEqual(self.by_hand(listing), lost)
        for listing in ('mod a;\n#[cfg(unix)] mod b;\n', 'mod a;\n#[cfg(unix)]\nmod b;\n', '//! /* A list.\n\npub mod a; // why\nmod b;\n',
                        f'{helper}mod s;\nmod a;\nmod b;\n'):
            with self.subTest(listing=listing):
                self.assertEqual(self.by_hand(listing), [])

    def test_a_file_in_the_list_and_in_the_manifest_is_named(self):
        self.assertEqual(self.by_hand('mod a;\nmod b;\n', 'b'), [
            'by-hand: tests/b.rs is both a test target and a module of `all`; fix: keep its `[[test]]` or its `mod b;`'])

    def test_a_handwritten_list_names_every_file_or_the_manifest_does(self):
        tests = self.root / 'crates/by-hand/tests'
        (tests / 'support').mkdir(parents=True)
        for name in ('a', 'b', 'lone', 'support/mod'):
            (tests / f'{name}.rs').write_text('')
        (tests / 'all.rs').write_text('pub mod support;\n\nmod a;\n#[cfg(unix)]\nmod b;\n')
        manifest = tests.parent / 'Cargo.toml'
        entry = '[[test]]\nname = "{0}"\npath = "tests/{0}.rs"\n'.format
        manifest.write_text('[package]\nname = "by-hand"\nautotests = false\n' + entry('all') + entry('lone'))
        self.assertEqual(test_modules.undeclared(self.root, 'by-hand'), [])
        self.assertEqual(test_modules.package(self.root, 'by-hand')[0], {'a': 'all', 'b': 'all'})
        self.assertEqual(test_modules.targets(self.root, 'by-hand', ['a', 'lone']), ['--test', 'all', '--test', 'lone'])
        (tests / 'forgotten.rs').write_text('')
        self.assertEqual(test_modules.undeclared(self.root, 'by-hand'), [
            'by-hand: no target holds tests/forgotten.rs; fix: add `mod forgotten;` to tests/all.rs'])

    def test_a_standalone_entry_needs_a_file_and_a_reason(self):
        (self.tests / 'all/standalone.txt').write_text('gone: it was here\n')
        with self.assertRaisesRegex(ValueError, 'names no test file: gone'):
            test_modules.package(self.root, 'romacs-vm')
        for text in ('alone\n', 'alone: \n', 'alone: once\nalone: twice\n'):
            with self.assertRaisesRegex(ValueError, 'is not one `FILE: reason`'):
                test_modules.standalone(text)

    def equal(self, *suites):
        return test_modules.equal(inventory(*suites), 'romacs-vm', {'a': 'all', 'b': 'all', 'c': 'counting', 'g': 'gnu'}, {'alone': 'why'})

    def test_equal_passes_when_the_folded_targets_hold_each_file(self):
        self.assertEqual(self.equal(suite('all', ['a::deep::two_ignored', 'b::one', 'its_own_test']), suite('gnu', ['g::one']),
                                    suite('counting', ['c::one']), suite('alone', ['one']), suite('b', ['one']),
                                    suite('romacs_vm', ['unit'], kind='lib'), suite('a', ['other'], package='romacs-vm-gui')), (4, []))

    def test_equal_names_a_file_in_the_wrong_target_or_in_none(self):
        rest = (suite('counting', ['c::one']), suite('alone', ['one']), suite('b', ['one']))
        self.assertEqual(self.equal(*rest, suite('all', ['b::one', 'g::one']), suite('gnu', []))[1],
                         ['romacs-vm: a lists no test in `all`', 'romacs-vm: g is a module of `all`, not so by its file',
                          'romacs-vm: g lists no test in `gnu`'])

    def test_equal_holds_a_frontier_to_the_same_tests_in_both_its_targets(self):
        rest = (suite('gnu', ['g::one']), suite('counting', ['c::one']), suite('alone', ['one']))
        for test in ('two', 'one_ignored'):
            found = self.equal(*rest, suite('all', ['a::one', 'b::one']), suite('b', [test]))[1]
            self.assertEqual(found, ['romacs-vm: b lists other tests in `all` than in its own target'])

    def test_equal_refuses_other_targets_than_the_lists_name(self):
        self.assertEqual(self.equal(suite('all', ['a::one', 'b::one']), suite('gnu', ['g::one']), suite('counting', ['c::one']),
                                    suite('b', ['one']), suite('a', ['one'])),
                         (0, ['romacs-vm: no test target listed for alone', 'romacs-vm: a is a test target no list names']))


class Repository(unittest.TestCase):
    def test_the_manifests_declare_exactly_the_targets_the_lists_name(self):
        for name in test_modules.folding(ROOT):
            self.assertEqual(test_modules.undeclared(ROOT, name), [])


if __name__ == '__main__':
    unittest.main()
