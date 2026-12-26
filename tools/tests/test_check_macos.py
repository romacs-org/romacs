#!/usr/bin/env python3
"""tools/check-macos: what it fetches, and what it asks of Cargo."""
import contextlib
import hashlib
import importlib.machinery
import importlib.util
import io
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
LOADER = importlib.machinery.SourceFileLoader('check_macos', str(ROOT / 'tools/check-macos'))
check = importlib.util.module_from_spec(importlib.util.spec_from_loader('check_macos', LOADER))
LOADER.exec_module(check)


def release(version):
    """The bytes of a release archive of VERSION holding one library."""
    data = io.BytesIO()
    with tarfile.open(fileobj=data, mode='w:xz') as tar:
        name = f'rust-std-{version}-{check.TARGET}/rust-std-{check.TARGET}/lib/rustlib/{check.TARGET}/lib/libstd-1.rlib'
        info = tarfile.TarInfo(name)
        info.size = 3
        tar.addfile(info, io.BytesIO(b'std'))
    return data.getvalue()


class StandardLibrary(unittest.TestCase):
    def test_the_pinned_toolchain_has_its_digest(self):
        self.assertIn(check.pinned_version((ROOT / 'rust-toolchain.toml').read_text()), check.STD_SHA256)

    def test_it_is_fetched_once(self):
        with tempfile.TemporaryDirectory() as scratch, patch.dict(check.STD_SHA256, {'9.9.9': 'd'}):
            asked = []
            fetch = lambda version, digest: asked.append((version, digest)) or release(version)
            homes = [check.standard_library('9.9.9', Path(scratch) / 'cache', fetch) for _ in range(2)]
            self.assertEqual(asked, [('9.9.9', 'd')])
            self.assertEqual(homes[0], homes[1])
            self.assertEqual((homes[0] / f'lib/rustlib/{check.TARGET}/lib/libstd-1.rlib').read_bytes(), b'std')
            self.assertEqual([path.name for path in homes[0].parent.iterdir()], [homes[0].name])

    def test_an_unpinned_or_altered_one_is_unavailable(self):
        with tempfile.TemporaryDirectory() as scratch:
            with self.assertRaisesRegex(check.Unavailable, 'STD_SHA256'):
                check.standard_library('0.0.0', Path(scratch), None)
        data = release('9.9.9')
        with patch.object(check.urllib.request, 'urlopen', side_effect=lambda *args, **kwargs: io.BytesIO(data)):
            self.assertEqual(check.archive('9.9.9', hashlib.sha256(data).hexdigest()), data)
            with self.assertRaisesRegex(check.Unavailable, 'not the pinned'):
                check.archive('9.9.9', '0' * 64)


class Cargo(unittest.TestCase):
    def test_it_checks_the_tests_of_each_package_for_the_mac(self):
        command = check.command(['romacs-browser', 'romacs-vm-gui'])
        self.assertEqual(command[:6], ['cargo', 'check', '--locked', '--all-targets', '--target', check.TARGET])
        self.assertEqual(command[-4:], ['-p', 'romacs-browser', '-p', 'romacs-vm-gui'])
        self.assertEqual(check.command([])[-1], '--workspace')

    def test_only_a_fetched_library_changes_the_flags(self):
        flags = 'CARGO_TARGET_AARCH64_APPLE_DARWIN_RUSTFLAGS'
        self.assertNotIn(flags, check.environment({}, None, Path('/cc'), Path('/t')))
        env = check.environment({'HOME': '/h'}, Path('/std'), Path('/cc'), Path('/t'))
        self.assertEqual((env['HOME'], env[flags]), ('/h', f'-L/std/lib/rustlib/{check.TARGET}/lib'))

    def test_the_library_joins_the_flags_cargo_reads(self):
        library = f'-L/std/lib/rustlib/{check.TARGET}/lib'
        flags = lambda **environ: check.environment(environ, Path('/std'), Path('/cc'), Path('/t'))
        self.assertEqual(flags(RUSTFLAGS='-Cdebuginfo=0')['RUSTFLAGS'], f'-Cdebuginfo=0 {library}')
        both = flags(RUSTFLAGS='-Ca', CARGO_ENCODED_RUSTFLAGS='-Cb\x1f-Cc')
        self.assertEqual((both['RUSTFLAGS'], both['CARGO_ENCODED_RUSTFLAGS']), ('-Ca', f'-Cb\x1f-Cc\x1f{library}'))

    def test_a_missing_cargo_or_crate_is_unavailable(self):
        with self.assertRaisesRegex(check.Unavailable, 'no cargo'), patch.object(check.subprocess, 'run', side_effect=FileNotFoundError('cargo')):
            check.fetch_dependencies({})
        offline = subprocess.CompletedProcess([], 101, '', 'error: no matching package')
        with self.assertRaisesRegex(check.Unavailable, 'no matching package'), patch.object(check.subprocess, 'run', return_value=offline):
            check.fetch_dependencies({})

    def test_a_cache_it_cannot_write_is_no_type_error(self):
        with patch.object(check, 'installed', return_value=True), patch.object(check, 'stand_in', side_effect=PermissionError('read-only')), \
                contextlib.redirect_stderr(io.StringIO()) as said:
            self.assertEqual(check.main([]), 2)
        self.assertIn('read-only', said.getvalue())


class Capped(unittest.TestCase):
    """The check runs under the memory cap and compiler job count of tools/lib/build_scope.py."""

    def main(self, code=0, available=True, launch=None, **environ):
        """main's exit status, what it said, and the command and environment it checked with.
        The check exits with CODE, or its launch raises LAUNCH."""
        done = subprocess.CompletedProcess([], code)
        with tempfile.TemporaryDirectory() as cache, contextlib.redirect_stderr(io.StringIO()) as said, \
                patch.dict(os.environ, {'PATH': os.environ['PATH'], 'ROMACS_MACOS_STD_DIR': cache, **environ}, clear=True), \
                patch.object(check, 'installed', return_value=True), patch.object(check, 'fetch_dependencies'), \
                (patch.object(check.build_scope, 'scope_available', return_value=available) if available is not None
                 else contextlib.nullcontext()), \
                patch.object(check.subprocess, 'run', return_value=done, side_effect=launch) as run:
            status = check.main(['romacs-browser'])
        return status, said.getvalue(), *((run.call_args.args[0], run.call_args.kwargs['env']) if run.called else (None, None))

    def test_it_runs_in_a_capped_scope(self):
        status, _, command, env = self.main()
        self.assertEqual((status, command[:3]), (0, ['systemd-run', '--user', '--scope']))
        self.assertIn('MemoryMax=14G', command)
        self.assertEqual(command[command.index('--') + 1:], check.command(['romacs-browser']))
        self.assertEqual((env['CARGO_BUILD_JOBS'], env['DOCS_RS']), ('4', '1'))

    def test_a_cap_and_job_count_it_has_are_kept(self):
        with patch.object(check.build_scope, 'memory_capped', return_value=True), \
                patch.object(check.build_scope, 'answers', return_value=True), \
                patch.object(check.build_scope.shutil, 'which', return_value='/usr/bin/systemd-run'):
            _, _, command, env = self.main(available=None, XDG_RUNTIME_DIR='/run/user/1', CARGO_BUILD_JOBS='2')
        self.assertEqual((command, env['CARGO_BUILD_JOBS']), (check.command(['romacs-browser']), '2'))

    def test_only_a_check_that_ended_itself_finds_type_errors(self):
        for code, expected in ((0, 0), (101, 1), (-9, 2), (137, 2)):
            with self.subTest(code):
                status, said, *_ = self.main(code)
                self.assertEqual((status, 'ROMACS_CLIPPY_MEM' in said), (expected, expected == 2))

    def test_a_check_that_never_started_is_no_type_error(self):
        # systemd-run exits 1 when the user manager went away after the probe.
        for failure in ({'code': 1}, {'launch': FileNotFoundError('systemd-run')}):
            with self.subTest(failure):
                status, said, *_ = self.main(**failure)
                self.assertEqual(status, 2)
                self.assertRegex(said, 'did not run|systemd-run')

    def test_a_mistyped_cap_is_no_type_error(self):
        status, said, command, _ = self.main(ROMACS_CLIPPY_MEM='lots')
        self.assertEqual((status, command), (2, None))
        self.assertIn('ROMACS_CLIPPY_MEM=lots', said)


if __name__ == '__main__':
    unittest.main()
