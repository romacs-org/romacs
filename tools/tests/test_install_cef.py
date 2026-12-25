"""The curl installer and the CEF browser runtime: detection, download,
verification, prompts, its system packages, upgrade and removal."""
import fcntl
import os
from pathlib import Path
import pty
import select
import shutil
import subprocess
import sys
import termios
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from install_helpers import (  # noqa: E402
    CEF_LIBS, CORE_LIBS, SCRIPT_BYTES, InstallerCase, cef_archive, make_ldconfig_stub,
    make_os_release, path_without, stub, truncated_cef_tar,
)


class CefTests(InstallerCase):
    def test_existing_cef_detection_flat_and_split(self):
        bad_dir = self.root / 'cef-incomplete'
        bad_dir.mkdir()
        (bad_dir / 'libcef.so').write_bytes(b'only-lib')

        flat_dir = self.root / 'cef-flat'
        flat_dir.mkdir()
        (flat_dir / 'libcef.so').write_bytes(b'lib')
        (flat_dir / 'icudtl.dat').write_bytes(b'icu')

        split_dir = self.root / 'cef-split'
        (split_dir / 'Release').mkdir(parents=True)
        (split_dir / 'Resources').mkdir(parents=True)
        (split_dir / 'Release/libcef.so').write_bytes(b'lib')
        (split_dir / 'Resources/icudtl.dat').write_bytes(b'icu')

        for label, cef_dir in (('flat', flat_dir), ('split', split_dir)):
            with self.subTest(layout=label):
                run = self.run_script(
                    env_extra={
                        'ROMACS_LDCONFIG': str(self._ldconfig_full),
                        'ROMACS_CEF_SEARCH_PATH': f'{bad_dir}:{cef_dir}',
                    },
                )
                self.assertEqual(run.returncode, 0, run.stderr)
                self.assertIn(f'CEF runtime found at {cef_dir}'.encode(), run.stdout)

    def test_no_cef_flag_and_noninteractive_skip(self):
        xdg_data = self.root / 'xdg-data'
        cef_target = xdg_data / 'romacs/cef'
        base_env = {
            'XDG_DATA_HOME': str(xdg_data),
            'ROMACS_LDCONFIG': str(self._ldconfig_full),
            'ROMACS_CEF_SEARCH_PATH': str(cef_target),
            'ROMACS_CEF_URL': 'file:///nonexistent/should-not-download.tar.gz',
        }
        # --no-cef skips even with --yes.
        run = self.run_script('--yes', '--no-cef', env_extra=base_env)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertFalse(cef_target.exists())
        self.assertIn(b'Skipping CEF browser runtime (--no-cef)', run.stdout)

        # Non-interactive without --with-cef or --yes also skips cleanly.
        run_auto = self.run_script(env_extra=base_env)
        self.assertEqual(run_auto.returncode, 0, run_auto.stderr)
        self.assertFalse(cef_target.exists())
        self.assertIn(b'Skipping CEF browser runtime', run_auto.stdout)

    def test_with_cef_installs_split_and_flat_tarballs_with_sha256(self):
        # Split layout tarball
        split_tar, split_sha = self._cef_split
        xdg_split = self.root / 'xdg-split'
        cef_split = xdg_split / 'romacs/cef'
        run = self.run_script('--with-cef', env_extra=self.cef_env(xdg_split, split_tar, split_sha))
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertTrue((cef_split / 'Release/libcef.so').is_file())
        self.assertTrue((cef_split / 'Resources/icudtl.dat').is_file())
        self.assertTrue((cef_split / 'LICENSE.txt').is_file())
        self.assertFalse((cef_split / 'CMakeLists.txt').exists())
        self.assertIn(f'CEF runtime installed at {cef_split}'.encode(), run.stdout)

        # Flat layout tarball
        flat_tar, flat_sha = self._cef_flat
        xdg_flat = self.root / 'xdg-flat'
        cef_flat = xdg_flat / 'romacs/cef'
        run_flat = self.run_script('--with-cef', env_extra=self.cef_env(xdg_flat, flat_tar, flat_sha))
        self.assertEqual(run_flat.returncode, 0, run_flat.stderr)
        self.assertTrue((cef_flat / 'libcef.so').is_file())
        self.assertTrue((cef_flat / 'icudtl.dat').is_file())

    def test_with_cef_rejects_sha256_mismatch(self):
        os_rel = make_os_release(self.root / 'os-fed', 'ID=fedora\nPRETTY_NAME="Fedora 42"\n')
        archive, _ = self._cef_split
        xdg_data = self.root / 'xdg-bad'
        cef_target = xdg_data / 'romacs/cef'
        run = self.run_script(
            '--with-cef',
            env_extra=self.cef_env(xdg_data, archive, '0' * 64, ROMACS_OS_RELEASE=str(os_rel)),
        )
        # CEF is optional: Romacs stays installed, nothing is published.
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertTrue((self.prefix / 'bin/romacs').is_file())
        self.assertIn(b'SHA-256', run.stderr)
        self.assertIn(b'CEF was not installed', run.stderr)
        self.assertFalse(cef_target.exists())

    def test_interactive_cef_prompt_defaults_yes_and_respects_no(self):
        archive, sha = self._cef_split

        # Answering 'n' declines CEF install.
        tty_no = self.root / 'tty-no'
        tty_no.write_text('n\n')
        xdg_no = self.root / 'xdg-no'
        cef_no = xdg_no / 'romacs/cef'
        run_no = self.run_script(env_extra=self.cef_env(xdg_no, archive, sha, ROMACS_TTY=str(tty_no)))
        self.assertEqual(run_no.returncode, 0, run_no.stderr)
        self.assertIn(b'Install CEF runtime for the built-in browser (C-x w)? [Y/n]', run_no.stderr)
        self.assertFalse(cef_no.exists())

        # Empty Enter defaults to yes and installs CEF.
        tty_enter = self.root / 'tty-enter'
        tty_enter.write_text('\n')
        xdg_yes = self.root / 'xdg-yes'
        cef_yes = xdg_yes / 'romacs/cef'
        run_yes = self.run_script(env_extra=self.cef_env(xdg_yes, archive, sha, ROMACS_TTY=str(tty_enter)))
        self.assertEqual(run_yes.returncode, 0, run_yes.stderr)
        self.assertTrue((cef_yes / 'Release/libcef.so').is_file())

    def test_missing_cef_libraries_prompt_warns_on_decline_and_installs_on_yes(self):
        # All core libs present, but missing libnss3.so and libatspi.so.0 for CEF.
        partial_libs = CORE_LIBS + tuple(lib for lib in CEF_LIBS if lib not in ('libnss3.so', 'libatspi.so.0'))
        ldconfig = make_ldconfig_stub(self.root / 'ldconfig-partial', partial_libs)
        os_rel = make_os_release(self.root / 'os-ubuntu', 'ID=ubuntu\nID_LIKE=debian\nPRETTY_NAME="Ubuntu 24.04"\n')
        archive, sha = self._cef_split

        # Declining sudo prompt warns but NEVER aborts Romacs install.
        tty_decline = self.root / 'tty-decline'
        tty_decline.write_text('n\n')
        xdg_dec = self.root / 'xdg-dec'
        cef_dec = xdg_dec / 'romacs/cef'
        run_dec = self.run_script(
            '--with-cef',
            env_extra={
                'XDG_DATA_HOME': str(xdg_dec),
                'ROMACS_OS_RELEASE': str(os_rel),
                'ROMACS_LDCONFIG': str(ldconfig),
                'ROMACS_CEF_SEARCH_PATH': str(cef_dec),
                'ROMACS_CEF_URL': f'file://{archive}',
                'ROMACS_CEF_SHA256': sha,
                'ROMACS_TTY': str(tty_decline),
            },
        )
        self.assertEqual(run_dec.returncode, 0, run_dec.stderr)
        self.assertIn(b'libnss3.so', run_dec.stderr)
        self.assertIn(b'libatspi.so.0', run_dec.stderr)
        self.assertIn(b'sudo apt-get update && sudo apt-get install -y libnss3', run_dec.stderr)
        self.assertIn(b'the built-in browser needs those libraries', run_dec.stderr)

        # Accepting sudo prompt executes distro CEF library install via sudo.
        stubs = self.root / 'sudo-stubs'
        stubs.mkdir()
        sudo_log = self.root / 'sudo-calls'
        (stubs / 'sudo').write_text(f'#!/bin/sh\nprintf "%s\\n" "$*" >>"{sudo_log}"\n')
        (stubs / 'sudo').chmod(0o755)
        tty_accept = self.root / 'tty-accept'
        tty_accept.write_text('y\n')
        xdg_acc = self.root / 'xdg-acc'
        cef_acc = xdg_acc / 'romacs/cef'
        run_acc = self.run_script(
            '--with-cef',
            path=f'{stubs}:{self.base_path}',
            env_extra={
                'XDG_DATA_HOME': str(xdg_acc),
                'ROMACS_OS_RELEASE': str(os_rel),
                'ROMACS_LDCONFIG': str(ldconfig),
                'ROMACS_CEF_SEARCH_PATH': str(cef_acc),
                'ROMACS_CEF_URL': f'file://{archive}',
                'ROMACS_CEF_SHA256': sha,
                'ROMACS_TTY': str(tty_accept),
            },
        )
        self.assertEqual(run_acc.returncode, 0, run_acc.stderr)
        calls = sudo_log.read_text().splitlines()
        self.assertEqual(calls[0], 'apt-get update')
        self.assertTrue(calls[1].startswith('env DEBIAN_FRONTEND=noninteractive apt-get install -y libnss3 libnspr4 '))

    def test_arch_cef_offers_pacman_when_in_sync_db(self):
        os_rel = make_os_release(self.root / 'os-arch', 'ID=arch\nPRETTY_NAME="Arch Linux"\n')
        stubs = self.root / 'arch-stubs'
        stubs.mkdir()
        sudo_log = self.root / 'arch-sudo-calls'
        (stubs / 'pacman').write_text('#!/bin/sh\n[ "$1" = "-Si" ] && [ "$2" = "cef" ] && exit 0\nexit 1\n')
        (stubs / 'pacman').chmod(0o755)
        (stubs / 'sudo').write_text(f'#!/bin/sh\nprintf "%s\\n" "$*" >>"{sudo_log}"\n')
        (stubs / 'sudo').chmod(0o755)
        tty_in = self.root / 'arch-tty'
        tty_in.write_text('y\ny\n')
        run = self.run_script(
            path=f'{stubs}:{self.base_path}',
            env_extra={
                'ROMACS_OS_RELEASE': str(os_rel),
                'ROMACS_LDCONFIG': str(self._ldconfig_full),
                'ROMACS_CEF_SEARCH_PATH': str(self.root / 'no-cef'),
                'ROMACS_TTY': str(tty_in),
            },
        )
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(sudo_log.read_text().strip(), 'pacman -S --needed cef')
        self.assertIn(b'CEF runtime installed via pacman', run.stdout)

    def cef_env(self, xdg, archive, sha, **extra):
        """Environment for a user-local CEF install under XDG."""
        return {
            'XDG_DATA_HOME': str(xdg),
            'ROMACS_OS_RELEASE': str(self._os_deb),
            'ROMACS_LDCONFIG': str(self._ldconfig_full),
            'ROMACS_CEF_SEARCH_PATH': str(xdg / 'romacs/cef'),
            'ROMACS_CEF_URL': f'file://{archive}',
            'ROMACS_CEF_SHA256': sha,
            **extra,
        }

    def cef_leftovers(self, parent):
        return sorted(p.name for p in parent.glob('.cef-*')) if parent.exists() else []

    def test_a_truncated_cef_archive_publishes_nothing(self):
        archive, sha = truncated_cef_tar(self.root)
        xdg = self.root / 'xdg-trunc'
        run = self.run_script('--with-cef', env_extra=self.cef_env(xdg, archive, sha))
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn(b'CEF was not installed', run.stderr)
        self.assertFalse((xdg / 'romacs/cef').exists())
        self.assertEqual(self.cef_leftovers(xdg / 'romacs'), [])

    def test_an_incomplete_manual_cef_tree_survives_setup(self):
        xdg = self.root / 'data'
        cef = xdg / 'romacs/cef'
        cef.mkdir(parents=True)
        (cef / 'notes').write_text('mine')
        run = self.run_script('--with-cef', env_extra=self.cef_env(xdg, *self._cef_split))
        self.assertIn(b'unmanaged directory', run.stderr)
        self.assertEqual((cef / 'notes').read_text(), 'mine')

    def test_replacing_a_cef_dir_never_nests_and_restores_on_failure(self):
        archive, sha = self._cef_split
        xdg = self.root / 'xdg-replace'
        cef = xdg / 'romacs/cef'

        def stale():
            cef.mkdir(parents=True, exist_ok=True)
            (cef / '.romacs-installer-managed').touch()
            (cef / 'stale').write_text('old\n')

        # A cef dir reappearing between move-aside and publish (another
        # install) must be replaced, never gain a nested `ready'.
        stubs = self.root / 'mv-recreate'
        stubs.mkdir()
        (stubs / 'mv').write_text(
            '#!/bin/sh\n'
            'command -p mv "$@" || exit\n'
            'src= prev=\n'
            'for arg; do src=$prev; prev=$arg; done\n'
            'case $src in */romacs/cef) mkdir -p "$src" ;; esac\n'
        )
        (stubs / 'mv').chmod(0o755)
        stale()
        run = self.run_script('--with-cef', path=f'{stubs}:{self.base_path}',
                              env_extra=self.cef_env(xdg, archive, sha))
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertFalse((cef / 'ready').exists())
        self.assertFalse((cef / 'stale').exists())
        self.assertTrue((cef / 'Release/libcef.so').is_file())
        self.assertEqual(self.cef_leftovers(xdg / 'romacs'), [])

        # A failed publish puts the old directory back.
        stubs = self.root / 'mv-fail'
        stubs.mkdir()
        (stubs / 'mv').write_text(
            '#!/bin/sh\n'
            'for last; do :; done\n'
            'case $last in */romacs/cef) case $* in *ready*) exit 1 ;; esac ;; esac\n'
            'command -p mv "$@"\n'
        )
        (stubs / 'mv').chmod(0o755)
        for child in cef.iterdir():
            subprocess.run(['rm', '-rf', str(child)], check=True)
        stale()
        run = self.run_script('--with-cef', path=f'{stubs}:{self.base_path}',
                              env_extra=self.cef_env(xdg, archive, sha))
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn(b'CEF was not installed', run.stderr)
        self.assertEqual(sorted(p.name for p in cef.iterdir()), ['.romacs-installer-managed', 'stale'])
        self.assertEqual(self.cef_leftovers(xdg / 'romacs'), [])

    def test_arch_yes_passes_noconfirm_to_pacman(self):
        os_rel = make_os_release(self.root / 'os-arch', 'ID=arch\nPRETTY_NAME="Arch Linux"\n')
        stubs = self.root / 'arch-yes-stubs'
        stubs.mkdir()
        sudo_log = self.root / 'arch-yes-calls'
        (stubs / 'pacman').write_text('#!/bin/sh\n[ "$1" = "-Si" ] && [ "$2" = "cef" ] && exit 0\nexit 1\n')
        (stubs / 'pacman').chmod(0o755)
        (stubs / 'sudo').write_text(f'#!/bin/sh\nprintf "%s\\n" "$*" >>"{sudo_log}"\n')
        (stubs / 'sudo').chmod(0o755)
        run = self.run_script(
            '--yes',
            path=f'{stubs}:{self.base_path}',
            env_extra={
                'ROMACS_OS_RELEASE': str(os_rel),
                'ROMACS_LDCONFIG': str(self._ldconfig_empty),
                'ROMACS_CEF_SEARCH_PATH': str(self.root / 'no-cef'),
            },
        )
        self.assertEqual(run.returncode, 0, run.stderr)
        calls = sudo_log.read_text().splitlines()
        self.assertTrue(calls[0].startswith('pacman -S --needed --noconfirm fontconfig '), calls)
        self.assertIn('pacman -S --needed --noconfirm cef', calls)
        self.assertTrue(all('--noconfirm' in call for call in calls if call.startswith('pacman -S')), calls)

    def test_prompts_reach_the_terminal_when_stdout_is_piped(self):
        xdg = self.root / 'xdg-tee'
        master, slave = pty.openpty()

        def controlling_tty():
            fcntl.ioctl(slave, termios.TIOCSCTTY, 0)

        environment = {
            'HOME': str(self.home),
            'PATH': self.base_path,
            'TMPDIR': str(self.root),
            'ROMACS_RELEASES': f'file://{self.good}',
            'XDG_DATA_HOME': str(xdg),
            'ROMACS_LDCONFIG': str(self._ldconfig_full),
            'ROMACS_CEF_SEARCH_PATH': str(xdg / 'romacs/cef'),
            'ROMACS_CEF_URL': 'file:///nonexistent/should-not-download.tar.gz',
        }
        os.write(master, b'n\n')
        # The script arrives on stdin, as from `curl ... | bash'.
        proc = subprocess.Popen(
            ['bash', '-s', '--'],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            env=environment, cwd=self.root, start_new_session=True,
            pass_fds=(slave,), preexec_fn=controlling_tty,
        )
        os.close(slave)
        out, err = proc.communicate(SCRIPT_BYTES, timeout=30)
        terminal = b''
        while select.select([master], [], [], 0.2)[0]:
            try:
                chunk = os.read(master, 4096)
            except OSError:
                break
            if not chunk:
                break
            terminal += chunk
        os.close(master)
        self.assertEqual(proc.returncode, 0, err)
        self.assertIn(b'Install CEF runtime for the built-in browser (C-x w)? [Y/n]', terminal)
        self.assertNotIn(b'non-interactive', out)
        self.assertIn(b'Skipping CEF browser runtime\n', out)
        self.assertNotIn(b'Downloading CEF', out)
        self.assertNotIn(b"couldn't download the CEF runtime", err)
        self.assertFalse((xdg / 'romacs/cef').exists())

    def test_a_relative_xdg_data_home_is_ignored(self):
        archive, sha = self._cef_split
        default_cef = self.home / '.local/share/romacs/cef'
        env = self.cef_env(Path('relative-data'), archive, sha,
                           ROMACS_CEF_SEARCH_PATH=str(default_cef))
        run = self.run_script('--with-cef', env_extra=env)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertTrue((default_cef / 'Release/libcef.so').is_file())
        self.assertFalse((self.root / 'relative-data').exists())

    def test_uninstall_removes_only_installer_managed_cef(self):
        archive, sha = self._cef_split
        xdg = self.root / 'xdg-managed'
        cef = xdg / 'romacs/cef'
        env = self.cef_env(xdg, archive, sha)
        self.assertEqual(self.run_script('--with-cef', env_extra=env).returncode, 0)
        self.assertTrue((cef / 'Release/libcef.so').is_file())
        run = self.run_script('--uninstall', env_extra={'XDG_DATA_HOME': str(xdg)})
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertFalse(cef.exists())
        self.assertTrue((xdg / 'romacs').is_dir())

        manual = self.root / 'xdg-manual'
        manual_cef = manual / 'romacs/cef'
        manual_cef.mkdir(parents=True)
        (manual_cef / 'libcef.so').write_bytes(b'lib')
        (manual_cef / 'icudtl.dat').write_bytes(b'icu')
        run = self.run_script('--uninstall', env_extra={'XDG_DATA_HOME': str(manual)})
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertTrue((manual_cef / 'libcef.so').is_file())

    def test_managed_cef_upgrades_when_sha256_changes_and_skips_when_current(self):
        v1_tar, v1_sha = cef_archive(self.root, layout='split', name='cef-v1.tar.gz', payload=b'cef-v1')
        v2_tar, v2_sha = cef_archive(self.root, layout='split', name='cef-v2.tar.gz', payload=b'cef-v2')
        xdg = self.root / 'xdg-upgrade'
        cef = xdg / 'romacs/cef'

        # Initial install writes target SHA-256 into the marker.
        run = self.run_script('--with-cef', env_extra=self.cef_env(xdg, v1_tar, v1_sha))
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual((cef / 'Release/libcef.so').read_bytes(), b'cef-v1')
        self.assertEqual((cef / '.romacs-installer-managed').read_text().strip(), v1_sha)

        # Matching SHA-256 skips re-download even with --with-cef.
        run_same = self.run_script(
            '--with-cef',
            env_extra=self.cef_env(xdg, self.root / 'nonexistent.tar.gz', v1_sha),
        )
        self.assertEqual(run_same.returncode, 0, run_same.stderr)
        self.assertIn(f'CEF runtime found at {cef}'.encode(), run_same.stdout)
        self.assertEqual((cef / 'Release/libcef.so').read_bytes(), b'cef-v1')

        # Non-interactive without --with-cef/--yes keeps existing and notes --with-cef.
        run_nonint = self.run_script(
            env_extra=self.cef_env(xdg, self.root / 'nonexistent.tar.gz', v2_sha),
        )
        self.assertEqual(run_nonint.returncode, 0, run_nonint.stderr)
        self.assertIn(b'pass --with-cef to update', run_nonint.stdout)
        self.assertEqual((cef / 'Release/libcef.so').read_bytes(), b'cef-v1')

        # --no-cef skips update even when newer SHA-256 is available.
        run_skip = self.run_script(
            '--no-cef',
            env_extra=self.cef_env(xdg, self.root / 'nonexistent.tar.gz', v2_sha),
        )
        self.assertEqual(run_skip.returncode, 0, run_skip.stderr)
        self.assertEqual((cef / 'Release/libcef.so').read_bytes(), b'cef-v1')

        # Interactive prompt defaults to yes and respects 'n'.
        tty_no = self.root / 'up-tty-no'
        tty_no.write_text('n\n')
        run_decline = self.run_script(
            env_extra=self.cef_env(xdg, self.root / 'nonexistent.tar.gz', v2_sha, ROMACS_TTY=str(tty_no)),
        )
        self.assertEqual(run_decline.returncode, 0, run_decline.stderr)
        self.assertIn(f'Update CEF runtime at {cef}? [Y/n]'.encode(), run_decline.stderr)
        self.assertEqual((cef / 'Release/libcef.so').read_bytes(), b'cef-v1')

        tty_yes = self.root / 'up-tty-yes'
        tty_yes.write_text('\n')
        run_accept = self.run_script(
            env_extra=self.cef_env(xdg, v2_tar, v2_sha, ROMACS_TTY=str(tty_yes)),
        )
        self.assertEqual(run_accept.returncode, 0, run_accept.stderr)
        self.assertEqual((cef / 'Release/libcef.so').read_bytes(), b'cef-v2')
        self.assertEqual((cef / '.romacs-installer-managed').read_text().strip(), v2_sha)
        self.assertEqual(self.cef_leftovers(xdg / 'romacs'), [])

        # --with-cef atomically upgrades to v1 and updates the marker.
        run_up = self.run_script('--with-cef', env_extra=self.cef_env(xdg, v1_tar, v1_sha))
        self.assertEqual(run_up.returncode, 0, run_up.stderr)
        self.assertEqual((cef / 'Release/libcef.so').read_bytes(), b'cef-v1')
        self.assertEqual((cef / '.romacs-installer-managed').read_text().strip(), v1_sha)
        self.assertEqual(self.cef_leftovers(xdg / 'romacs'), [])

        # Empty marker from an earlier installer release upgrades cleanly too.
        (cef / '.romacs-installer-managed').write_text('')
        run_legacy = self.run_script('--with-cef', env_extra=self.cef_env(xdg, v2_tar, v2_sha))
        self.assertEqual(run_legacy.returncode, 0, run_legacy.stderr)
        self.assertEqual((cef / 'Release/libcef.so').read_bytes(), b'cef-v2')
        self.assertEqual((cef / '.romacs-installer-managed').read_text().strip(), v2_sha)

        # Failed upgrade keeps the existing managed runtime untouched.
        run_bad = self.run_script('--with-cef', env_extra=self.cef_env(xdg, v1_tar, '0' * 64))
        self.assertEqual(run_bad.returncode, 0, run_bad.stderr)
        self.assertIn(b'CEF was not updated; keeping existing runtime', run_bad.stderr)
        self.assertEqual((cef / 'Release/libcef.so').read_bytes(), b'cef-v2')
        self.assertEqual((cef / '.romacs-installer-managed').read_text().strip(), v2_sha)

    def test_hand_installed_cef_is_never_updated(self):
        v2_tar, v2_sha = cef_archive(self.root, layout='split', name='cef-hand.tar.gz', payload=b'cef-v2')
        xdg = self.root / 'xdg-hand'
        cef = xdg / 'romacs/cef'
        cef.mkdir(parents=True)
        (cef / 'libcef.so').write_bytes(b'mine')
        (cef / 'icudtl.dat').write_bytes(b'icu')
        run = self.run_script('--with-cef', env_extra=self.cef_env(xdg, v2_tar, v2_sha))
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual((cef / 'libcef.so').read_bytes(), b'mine')
        self.assertFalse((cef / '.romacs-installer-managed').exists())

    def test_missing_bzip2_offers_install_and_unpacks_bz2(self):
        real_bzip2 = subprocess.run(['sh', '-c', 'command -v bzip2'], capture_output=True, text=True).stdout.strip()
        if not real_bzip2:
            self.skipTest('host has no bzip2')
        bz2_tar, bz2_sha = cef_archive(self.root, layout='split', name='cef-bz2.tar.bz2', mode='w:bz2')
        stubs = self.root / 'bz2-stubs'
        stubs.mkdir()
        sudo_log = self.root / 'bz2-sudo-calls'
        (stubs / 'sudo').write_text(
            f'#!/bin/sh\n'
            f'printf "%s\\n" "$*" >>"{sudo_log}"\n'
            f'case "$*" in *bzip2*) ln -sf "{real_bzip2}" "{stubs}/bzip2" ;; esac\n'
        )
        (stubs / 'sudo').chmod(0o755)
        no_bzip2_path = f'{stubs}{os.pathsep}{path_without(self.root, self.base_path, "bzip2")}'

        # Declining bzip2 install warns with the apt command and leaves Romacs installed.
        tty_no = self.root / 'bz2-tty-no'
        tty_no.write_text('n\n')
        xdg_no = self.root / 'xdg-bz2-no'
        run_no = self.run_script(
            '--with-cef',
            path=no_bzip2_path,
            env_extra=self.cef_env(xdg_no, bz2_tar, bz2_sha, ROMACS_TTY=str(tty_no)),
        )
        self.assertEqual(run_no.returncode, 0, run_no.stderr)
        self.assertIn(b'sudo apt-get update && sudo apt-get install -y bzip2', run_no.stderr)
        self.assertFalse((xdg_no / 'romacs/cef').exists())

        # Accepting installs bzip2 via sudo and unpacks the .tar.bz2 CEF archive.
        tty_yes = self.root / 'bz2-tty-yes'
        tty_yes.write_text('y\n')
        xdg_yes = self.root / 'xdg-bz2-yes'
        run_yes = self.run_script(
            '--with-cef',
            path=no_bzip2_path,
            env_extra=self.cef_env(xdg_yes, bz2_tar, bz2_sha, ROMACS_TTY=str(tty_yes)),
        )
        self.assertEqual(run_yes.returncode, 0, run_yes.stderr)
        self.assertTrue((xdg_yes / 'romacs/cef/Release/libcef.so').is_file())
        calls = sudo_log.read_text().splitlines()
        self.assertEqual(calls, ['apt-get update', 'env DEBIAN_FRONTEND=noninteractive apt-get install -y bzip2'])

    def test_debian_cef_packages_use_their_t64_names(self):
        # glibc 2.39 admits Ubuntu 24.04+ and Debian 13+, where the plain
        # names (libasound2 ...) are virtual and fail `apt-get install'.
        partial = CORE_LIBS + tuple(lib for lib in CEF_LIBS if lib != 'libasound.so.2')
        os_rel = make_os_release(self.root / 'os-noble', 'ID=ubuntu\nID_LIKE=debian\n')
        cef = self.root / 'cef'
        cef.mkdir()
        (cef / 'libcef.so').write_bytes(b'lib')
        (cef / 'icudtl.dat').write_bytes(b'icu')
        run = self.run_script(env_extra={
            'ROMACS_OS_RELEASE': str(os_rel),
            'ROMACS_LDCONFIG': str(make_ldconfig_stub(self.root / 'ldconfig', partial)),
            'ROMACS_CEF_SEARCH_PATH': str(cef),
        })
        self.assertEqual(run.returncode, 0, run.stderr)
        for package in (b'libasound2t64', b'libcups2t64', b'libatk1.0-0t64',
                        b'libatk-bridge2.0-0t64', b'libatspi2.0-0t64'):
            self.assertIn(package, run.stderr)
        self.assertNotIn(b'libasound2 ', run.stderr)

    def test_a_pacman_interrupted_installing_cef_ends_the_install(self):
        stubs = self.root / 'pacman-130'
        log = self.root / 'cef-downloads'
        stub(stubs, 'pacman', '[ "$1" = -Si ] && exit 0\nexit 1\n')
        stub(stubs, 'sudo', 'case $* in "pacman -S"*) exit 130 ;; esac\nexit 1\n')
        stub(stubs, 'curl', f'case $* in *spotifycdn*) echo "$*" >>"{log}"; exit 1 ;; esac\n'
                            f'exec {shutil.which("curl")} "$@"\n')
        (self.root / 'tty').write_text('y\ny\n')
        run = self.run_script(path=f'{stubs}{os.pathsep}{self.base_path}', env_extra={
            'ROMACS_OS_RELEASE': str(make_os_release(self.root / 'os-arch', 'ID=arch\n')),
            'ROMACS_LDCONFIG': str(self._ldconfig_full),
            'ROMACS_CEF_SEARCH_PATH': str(self.root / 'no-cef'),
            'ROMACS_TTY': str(self.root / 'tty'),
        })
        self.assertEqual(run.returncode, 130, run.stderr)
        self.assertIn(b'interrupted', run.stderr)
        self.assertFalse(log.exists(), 'the installer went on to download CEF')
        self.assertNotIn(b'falling back', run.stderr)


if __name__ == '__main__':
    unittest.main()
