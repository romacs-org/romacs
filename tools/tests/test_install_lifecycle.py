"""The curl installer over the life of an installation: placement, desktop
entry, upgrade, removal, interruption, rollback and concurrent runs."""
import fcntl
import hashlib
import os
from pathlib import Path
import pty
import select
import shutil
import subprocess
import sys
import tarfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from install_helpers import (  # noqa: E402
    NAME, SCRIPT, InstallerCase, path_without, release, stub,
)


class LifecycleTests(InstallerCase):
    def run_script_pty(self, *args, env_extra=None):
        """Run install.sh with stdout/stderr attached to a real PTY."""
        master, slave = pty.openpty()
        environment = {
            'HOME': str(self.home),
            'PATH': self.base_path,
            'TMPDIR': str(self.root),
            'TERM': 'xterm-256color',
            'ROMACS_RELEASES': f'file://{self.good}',
        }
        if env_extra:
            environment.update(env_extra)
        proc = subprocess.Popen(
            ['bash', str(SCRIPT), *args],
            stdin=subprocess.DEVNULL,
            stdout=slave,
            stderr=slave,
            env=environment,
            close_fds=True,
            cwd=self.root,
            start_new_session=True,
        )
        os.close(slave)
        chunks = []
        try:
            while True:
                ready, _, _ = select.select([master], [], [], 0.2)
                if ready:
                    try:
                        data = os.read(master, 4096)
                    except OSError:
                        break
                    if not data:
                        break
                    chunks.append(data)
                elif proc.poll() is not None:
                    break
        finally:
            os.close(master)
        proc.wait(timeout=15)
        return proc.returncode, b''.join(chunks)

    def test_installs_links_and_runs_nothing(self):
        # Downloading, checking and unpacking is all: the first start
        # prepares the startup image and the Lisp compiles in the background.
        for args in ((), ('--no-compile',)):
            run = self.run_script(*args)
            self.assertEqual(run.returncode, 0, run.stderr)
            for program in ('romacs', 'romacs-mcp', 'romacs-relay'):
                self.assertEqual((self.home / '.local/bin' / program).resolve(), self.prefix / 'bin' / program)
            self.assertTrue((self.home / '.local/share/applications/romacs.desktop').exists())
            self.assertFalse((self.home / 'romacs-calls').exists(), 'the installer ran the binary')
        entry = (self.home / '.local/share/applications/romacs.desktop').read_text()
        self.assertEqual(entry, f'Exec="{self.home}/.local/bin/romacs" %F\n')

    def test_desktop_and_icon_follow_the_data_home(self):
        xdg = self.root / 'desktop data'
        default = self.home / '.local/share'
        for value, data in ((str(xdg), xdg), ('relative', default)):
            with self.subTest(value=value):
                env = {'XDG_DATA_HOME': value}
                run = self.run_script('--no-cef', env_extra=env)
                self.assertEqual(run.returncode, 0, run.stderr)
                desktop = data / 'applications/romacs.desktop'
                icon = data / 'icons/hicolor/scalable/apps/romacs.svg'
                self.assertTrue(desktop.is_file())
                self.assertEqual(icon.read_bytes(), (self.prefix / 'share/icons/hicolor/scalable/apps/romacs.svg').read_bytes())
                run = self.run_script('--uninstall', env_extra=env)
                self.assertEqual(run.returncode, 0, run.stderr)
                self.assertFalse(desktop.exists())
                self.assertFalse(icon.exists())

    def test_existing_icon_theme_is_refreshed_when_its_icon_changes(self):
        data = self.root / 'desktop data'
        theme = data / 'icons/hicolor'
        (theme / 'scalable/apps').mkdir(parents=True)
        os.utime(theme, (1, 1))
        for action in ('--no-cef', '--no-cef', '--uninstall'):
            previous = int(theme.stat().st_mtime)
            run = self.run_script(action, path=self._real_sleep_path, env_extra={'XDG_DATA_HOME': str(data)})
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertGreater(int(theme.stat().st_mtime), previous, action)

    def test_upgrade_moves_legacy_desktop_files_to_xdg(self):
        xdg = self.root / 'desktop data'
        env = {'XDG_DATA_HOME': str(xdg)}
        old = self.home / '.local/share'
        files = ['applications/romacs.desktop', 'icons/hicolor/scalable/apps/romacs.svg']
        self.assertEqual(self.run_script('--no-cef').returncode, 0)
        expected = {p: (old / p).read_bytes() for p in files}
        stubs = self.root / 'interrupt'
        stub(stubs, 'update-desktop-database',
             'stat -c %Y "$HOME/.local/share/icons/hicolor" "$XDG_DATA_HOME/icons/hicolor" >before\n'
             'kill -INT $PPID\n')
        run = self.run_script('--no-cef', path=f'{stubs}{os.pathsep}{self._real_sleep_path}', env_extra=env)
        self.assertEqual(run.returncode, 130, run.stderr)
        before = (self.root / 'before').read_text().splitlines()
        for data_home, stamp in zip((old, xdg), before, strict=True):
            self.assertGreater(int((data_home / 'icons/hicolor').stat().st_mtime), int(stamp))
        for path, data in expected.items():
            self.assertEqual((old / path).read_bytes(), data)
            self.assertFalse((xdg / path).exists())
        for _ in range(2):
            run = self.run_script('--no-cef', env_extra=env)
            self.assertEqual(run.returncode, 0, run.stderr)
            for path, data in expected.items():
                self.assertEqual((xdg / path).read_bytes(), data)
                self.assertFalse((old / path).exists())

    def test_legacy_install_does_not_own_custom_xdg_files(self):
        xdg = self.root / 'desktop data'
        env = {'XDG_DATA_HOME': str(xdg)}
        self.assertEqual(self.run_script('--no-cef').returncode, 0)
        old = self.home / '.local/share'
        files = ['applications/romacs.desktop', 'icons/hicolor/scalable/apps/romacs.svg']
        for path in files:
            (xdg / path).parent.mkdir(parents=True)
            (xdg / path).write_text('my file')
        run = self.run_script('--no-cef', env_extra=env)
        self.assertNotEqual(run.returncode, 0)
        for path in files:
            self.assertEqual((xdg / path).read_text(), 'my file')
            self.assertTrue((old / path).exists())
        run = self.run_script('--uninstall', env_extra=env)
        self.assertEqual(run.returncode, 0, run.stderr)
        for path in files:
            self.assertEqual((xdg / path).read_text(), 'my file')
            self.assertFalse((old / path).exists())

    def test_legacy_uninstall_keeps_everything_if_comparison_fails(self):
        env = {'XDG_DATA_HOME': str(self.root / 'desktop data')}
        self.assertEqual(self.run_script('--no-cef').returncode, 0)
        (self.prefix / 'kept').write_text('still here\n')
        before = self.installed_state()
        missing = path_without(self.root, self.base_path, 'cmp')
        broken = self.root / 'broken'
        stub(broken, 'cmp', 'case "$3" in *.svg) exit 2 ;; esac\n'
             f'exec "{shutil.which("cmp")}" "$@"\n')
        for path in [missing, f'{broken}{os.pathsep}{self.base_path}']:
            with self.subTest(missing=path == missing):
                run = self.run_script('--uninstall', path=path, env_extra=env)
                self.assertNotEqual(run.returncode, 0)
                self.assertIn(b'cmp', run.stderr)
                for program in ('romacs-mcp', 'romacs-relay'):
                    self.assertEqual((self.home / '.local/bin' / program).resolve(), self.prefix / 'bin' / program)
                self.assertEqual(self.installed_state(), before)

    def test_a_reinstall_leaves_nothing_of_the_old_tree(self):
        self.run_script('--no-compile')
        (self.prefix / 'stale').write_text('old\n')
        self.assertEqual(self.run_script('--no-compile').returncode, 0)
        self.assertFalse((self.prefix / 'stale').exists())
        self.assertEqual(sorted(p.name for p in self.prefix.parent.iterdir()), [NAME])

    def test_a_damaged_download_changes_nothing(self):
        self.run_script('--no-compile')
        (self.prefix / 'kept').write_text('still here\n')
        run = self.run_script('--no-compile', releases=release(self.root / 'bad', damaged=True))
        self.assertEqual(run.returncode, 1)
        self.assertIn(b'nothing was installed', run.stderr)
        self.assertTrue((self.prefix / 'kept').exists())

    def test_a_failed_placement_restores_the_old_tree(self):
        self.run_script('--no-compile')
        (self.prefix / 'kept').write_text('still here\n')
        stubs = self.root / 'stubs'
        stubs.mkdir()
        (stubs / 'mv').write_text(f'#!/bin/sh\nfor a; do case $a in *.romacs-new*/{NAME}) exit 1 ;; esac; done\n'
                                  'exec /usr/bin/mv "$@"\n')
        (stubs / 'mv').chmod(0o755)
        run = self.run_script('--no-compile', path=f'{stubs}:{self.base_path}')
        self.assertEqual(run.returncode, 1, run.stderr)
        self.assertTrue((self.prefix / 'kept').exists())
        self.assertEqual(sorted(p.name for p in self.prefix.parent.iterdir()), [NAME])

    def test_a_foreign_launcher_is_left_alone(self):
        launcher = self.home / '.local/bin/romacs'
        launcher.parent.mkdir(parents=True)
        launcher.write_text('mine\n')
        run = self.run_script('--no-compile')
        self.assertEqual(run.returncode, 1)
        self.assertIn(b'already exists', run.stderr)
        self.assertEqual(self.run_script('--uninstall').returncode, 0)
        self.assertEqual(launcher.read_text(), 'mine\n')

    def test_foreign_companion_is_preserved(self):
        relay = self.home / '.local/bin/romacs-relay'
        relay.parent.mkdir(parents=True)
        relay.symlink_to('elsewhere')
        self.assertNotEqual(self.run_script('--no-cef').returncode, 0)
        self.assertFalse(self.prefix.exists())
        self.assertEqual(self.run_script('--uninstall').returncode, 0)
        self.assertEqual(os.readlink(relay), 'elsewhere')

    def test_uninstall_removes_only_what_it_placed(self):
        self.run_script('--no-compile')
        init = self.home / '.config/romacs/init.el'
        init.parent.mkdir(parents=True)
        init.write_text(';; mine\n')
        self.assertEqual(self.run_script('--uninstall').returncode, 0)
        self.assertFalse(self.prefix.exists())
        for program in ('romacs', 'romacs-mcp', 'romacs-relay'):
            self.assertFalse((self.home / '.local/bin' / program).is_symlink())
        self.assertFalse((self.home / '.local/share/applications/romacs.desktop').exists())
        self.assertTrue(init.exists())

    def test_an_unknown_argument_refuses_before_any_work(self):
        run = self.run_script('--nope')
        self.assertEqual(run.returncode, 1)
        self.assertFalse((self.home / '.local').exists())

    def test_no_color_and_non_tty_formatting(self):
        extra = {
            'ROMACS_LDCONFIG': str(self._ldconfig_full),
            'ROMACS_CEF_SEARCH_PATH': str(self.root / 'no-cef'),
        }
        # Non-TTY stdout/stderr: zero ANSI escape codes, has banner & cheatsheet.
        piped = self.run_script('--no-cef', env_extra=extra)
        self.assertEqual(piped.returncode, 0, piped.stderr)
        self.assertNotIn(b'\x1b', piped.stdout)
        self.assertNotIn(b'\x1b', piped.stderr)
        self.assertIn(b'C-x w o', piped.stdout)
        self.assertIn(b'C-x C-a', piped.stdout)

        # Real PTY without NO_COLOR -> emits ANSI escapes.
        rc_color, out_color = self.run_script_pty('--no-cef', env_extra=extra)
        self.assertEqual(rc_color, 0, out_color)
        self.assertIn(b'\x1b[', out_color)

        # Real PTY with NO_COLOR=1 -> zero ANSI escapes.
        rc_plain, out_plain = self.run_script_pty('--no-cef', env_extra={**extra, 'NO_COLOR': '1'})
        self.assertEqual(rc_plain, 0, out_plain)
        self.assertNotIn(b'\x1b', out_plain)

    def test_a_failed_download_names_the_url(self):
        run = self.run_script('--no-compile', releases=self.root / 'nowhere')
        self.assertEqual(run.returncode, 1)
        self.assertIn(b"couldn't download file://", run.stderr)
        self.assertFalse((self.home / '.local/opt').exists() and any((self.home / '.local/opt').iterdir()))

    def test_ctrl_c_between_the_moves_keeps_the_old_installation(self):
        self.run_script('--no-compile')
        (self.prefix / 'kept').write_text('still here\n')
        # Interrupt right after the old tree has moved aside, before the
        # new one takes its place.
        stubs = self.root / 'interrupt'
        stub(stubs, 'mv', '/usr/bin/mv "$@" || exit\n'
                          'case $* in *.romacs-new*/old) kill -INT $PPID ;; esac\n')
        run = self.run_script('--no-compile', path=f'{stubs}{os.pathsep}{self.base_path}')
        self.assertEqual(run.returncode, 130, run.stderr)
        self.assertIn(b'interrupted', run.stderr)
        self.assertTrue((self.prefix / 'kept').exists())
        self.assertEqual(sorted(p.name for p in self.prefix.parent.iterdir()), [NAME])
        self.assertEqual((self.home / '.local/bin/romacs').resolve(), self.prefix / 'bin/romacs')

    def test_the_launch_line_and_path_advice_follow_path(self):
        env = {'ROMACS_LDCONFIG': str(self._ldconfig_full), 'SHELL': '/usr/bin/zsh'}
        off_path = self.run_script('--no-cef', env_extra=env)
        self.assertEqual(off_path.returncode, 0, off_path.stderr)
        self.assertIn(b"~/.local/bin isn't on your PATH", off_path.stderr)
        self.assertIn(b""">> ~/.zshrc""", off_path.stderr)
        self.assertIn(b'    ~/.local/bin/romacs\n', off_path.stdout)

        on_path = self.run_script('--no-cef', path=f'{self.home}/.local/bin{os.pathsep}{self.base_path}',
                                  env_extra=env)
        self.assertEqual(on_path.returncode, 0, on_path.stderr)
        self.assertNotIn(b'PATH', on_path.stderr)
        self.assertIn(b'    romacs\n', on_path.stdout)

    def test_uninstall_with_nothing_installed_says_so(self):
        run = self.run_script('--uninstall')
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn(b'nothing to remove', run.stdout)
        self.assertEqual([p.name for p in (self.home / '.local').iterdir()], ['.romacs-install.lock'])

    def installed_state(self):
        """The release tree's marker, the launcher's target and the desktop
        entry and icon, as an earlier install left them."""
        local = self.home / '.local'
        return (
            (self.prefix / 'kept').read_text() if (self.prefix / 'kept').exists() else None,
            os.readlink(local / 'bin/romacs') if (local / 'bin/romacs').is_symlink() else None,
            (local / 'share/applications/romacs.desktop').read_text()
            if (local / 'share/applications/romacs.desktop').exists() else None,
            (local / 'share/icons/hicolor/scalable/apps/romacs.svg').read_bytes()
            if (local / 'share/icons/hicolor/scalable/apps/romacs.svg').exists() else None,
        )

    def test_a_failure_after_placing_rolls_everything_back(self):
        self.assertEqual(self.run_script('--no-compile').returncode, 0)
        (self.prefix / 'kept').write_text('still here\n')
        desktop = self.home / '.local/share/applications/romacs.desktop'
        desktop.write_text(desktop.read_text() + '# the earlier entry\n')
        (self.home / '.local/share/icons/hicolor/scalable/apps/romacs.svg').write_bytes(b'<svg>earlier</svg>')
        before = self.installed_state()
        # The new release is in place; its launcher link fails.
        stubs = self.root / 'ln-fails'
        stub(stubs, 'ln', 'exit 1\n')
        run = self.run_script('--no-compile', path=f'{stubs}{os.pathsep}{self.base_path}')
        self.assertEqual(run.returncode, 1, run.stderr)
        self.assertIn(b'rolled back; the earlier installation is as it was', run.stderr)
        self.assertEqual(self.installed_state(), before)
        self.assertEqual(sorted(p.name for p in self.prefix.parent.iterdir()), [NAME])

    def test_ctrl_c_during_desktop_registration_rolls_back(self):
        stubs = self.root / 'udd-interrupt'
        stub(stubs, 'update-desktop-database', 'kill -INT $PPID\n')
        path = f'{stubs}{os.pathsep}{self.base_path}'
        # A first install leaves nothing behind.
        run = self.run_script('--no-compile', path=path)
        self.assertEqual(run.returncode, 130, run.stderr)
        self.assertIn(b'rolled back; nothing was installed', run.stderr)
        self.assertEqual(self.installed_state(), (None, None, None, None))
        for program in ('romacs-mcp', 'romacs-relay'):
            self.assertFalse((self.home / '.local/bin' / program).is_symlink())
        self.assertEqual(list(self.prefix.parent.iterdir()), [])
        # An upgrade leaves the earlier one as it was.
        self.assertEqual(self.run_script('--no-compile').returncode, 0)
        (self.prefix / 'kept').write_text('still here\n')
        desktop = self.home / '.local/share/applications/romacs.desktop'
        desktop.write_text('# the earlier entry\n')
        (self.home / '.local/share/icons/hicolor/scalable/apps/romacs.svg').write_bytes(b'<svg>earlier</svg>')
        before = self.installed_state()
        self.assertEqual(before[3], b'<svg>earlier</svg>')
        run = self.run_script('--no-compile', path=path)
        self.assertEqual(run.returncode, 130, run.stderr)
        self.assertEqual(self.installed_state(), before)
        self.assertEqual(sorted(p.name for p in self.prefix.parent.iterdir()), [NAME])

    def test_an_earlier_release_that_cannot_go_back_is_kept_and_named(self):
        self.assertEqual(self.run_script('--no-compile').returncode, 0)
        (self.prefix / 'kept').write_text('still here\n')
        stubs = self.root / 'restore-fails'
        stub(stubs, 'ln', 'exit 1\n')
        stub(stubs, 'mv', 'for a; do last=$a; done\n'
                          'case $* in *.romacs-new*/old*) [ "$last" = "${last%/old}" ] && exit 1 ;; esac\n'
                          'exec /usr/bin/mv "$@"\n')
        run = self.run_script('--no-compile', path=f'{stubs}{os.pathsep}{self.base_path}')
        self.assertEqual(run.returncode, 1, run.stderr)
        kept = [p for p in self.prefix.parent.glob('.romacs-new.*/old')]
        self.assertEqual(len(kept), 1, run.stderr)
        self.assertEqual((kept[0] / 'kept').read_text(), 'still here\n')
        self.assertIn(b"couldn't roll the install back fully", run.stderr)
        self.assertIn(f'the earlier installation is at {kept[0]}'.encode(), run.stderr)

    def hold_install_lock(self):
        """Take the installers' lock as a running install would; return its fd."""
        (self.home / '.local').mkdir(parents=True, exist_ok=True)
        held = os.open(self.home / '.local/.romacs-install.lock', os.O_WRONLY | os.O_CREAT | os.O_APPEND)
        fcntl.flock(held, fcntl.LOCK_EX)
        return held

    def start_waiting(self, *args):
        """Start the installer with ARGS and return it once it waits for the lock."""
        environment = {'HOME': str(self.home), 'PATH': self.base_path, 'TMPDIR': str(self.root),
                       'ROMACS_RELEASES': f'file://{self.good}'}
        proc = subprocess.Popen(['bash', str(SCRIPT), *args], stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=environment,
                                cwd=self.root, start_new_session=True)
        for line in proc.stdout:
            if b'Waiting for another Romacs install to finish' in line:
                return proc
        proc.wait(timeout=30)
        self.fail(f'the installer did not wait: {proc.stderr.read()!r}')

    def test_an_uninstall_waits_for_an_install_that_has_not_made_opt_yet(self):
        held = self.hold_install_lock()
        try:
            proc = self.start_waiting('--uninstall')
            # The install holding the lock places its release meanwhile.
            self.assertFalse((self.home / '.local/opt').exists())
            (self.prefix / 'bin').mkdir(parents=True)
            (self.home / '.local/bin').mkdir(parents=True)
            (self.home / '.local/bin/romacs').symlink_to(self.prefix / 'bin/romacs')
        finally:
            fcntl.flock(held, fcntl.LOCK_UN)
            os.close(held)
        out = proc.stdout.read()
        self.assertEqual(proc.wait(timeout=30), 0, proc.stderr.read())
        self.assertIn(b'Removed Romacs', out)
        self.assertFalse(self.prefix.exists())
        self.assertFalse((self.home / '.local/bin/romacs').is_symlink())

    def test_a_second_install_waits_for_the_first(self):
        opt = self.home / '.local/opt'
        held = self.hold_install_lock()
        try:
            proc = self.start_waiting('--no-compile')
            self.assertFalse(self.prefix.exists())
            self.assertFalse(opt.exists() and any(opt.glob('.romacs-new.*')))
        finally:
            fcntl.flock(held, fcntl.LOCK_UN)
            os.close(held)
        proc.stdout.read()
        self.assertEqual(proc.wait(timeout=30), 0, proc.stderr.read())
        self.assertTrue((self.prefix / 'bin/romacs').is_file())

    def test_rollback_never_writes_through_a_symlinked_entry_or_icon(self):
        self.assertEqual(self.run_script('--no-compile').returncode, 0)
        local = self.home / '.local/share'
        dotfiles = self.home / 'dotfiles'
        dotfiles.mkdir()
        (dotfiles / 'romacs.desktop').write_text('# my own entry\n')
        (dotfiles / 'romacs.svg').write_bytes(b'<svg>mine</svg>')
        links = {local / 'applications/romacs.desktop': dotfiles / 'romacs.desktop',
                 local / 'icons/hicolor/scalable/apps/romacs.svg': dotfiles / 'romacs.svg'}
        for link, target in links.items():
            link.unlink()
            link.symlink_to(target)
        stubs = self.root / 'udd-interrupt'
        stub(stubs, 'update-desktop-database', 'kill -INT $PPID\n')
        run = self.run_script('--no-compile', path=f'{stubs}{os.pathsep}{self.base_path}')
        self.assertEqual(run.returncode, 130, run.stderr)
        self.assertEqual((dotfiles / 'romacs.desktop').read_text(), '# my own entry\n')
        self.assertEqual((dotfiles / 'romacs.svg').read_bytes(), b'<svg>mine</svg>')
        for link, target in links.items():
            self.assertEqual(os.readlink(link), str(target))
        self.assertEqual(sorted(p.name for p in local.rglob('.romacs-install.*')), [])

    def test_the_desktop_entry_quotes_any_home(self):
        self.home = self.root / 'a |&$`\\" home'
        self.home.mkdir()
        self.prefix = self.home / '.local/opt' / NAME
        run = self.run_script('--no-compile')
        self.assertEqual(run.returncode, 0, run.stderr)
        launcher = f'{self.home}/.local/bin/romacs'
        entry = (self.home / '.local/share/applications/romacs.desktop').read_text()
        # Inside the quotes " ` $ \ take a backslash, and the string value
        # doubles every backslash.
        quoted = (launcher.replace('\\', '\\\\').replace('"', '\\"')
                  .replace('`', '\\`').replace('$', '\\$').replace('\\', '\\\\'))
        self.assertEqual(entry, f'Exec="{quoted}" %F\n')
        self.assertEqual(entry, f'Exec="{self.root}/a |&\\\\$\\\\`\\\\\\\\\\\\" home/.local/bin/romacs" %F\n')

    def test_glib_reads_the_exec_back_as_the_launcher_for_any_home(self):
        try:
            from gi.repository import GLib
        except ImportError:
            self.skipTest('no GLib (python3-gi) to parse the desktop entry')
        self.home = self.root / 'a\nb\rc\td |&$`\\"% home'
        self.home.mkdir()
        self.prefix = self.home / '.local/opt' / NAME
        run = self.run_script('--no-compile')
        self.assertEqual(run.returncode, 0, run.stderr)
        entry = (self.home / '.local/share/applications/romacs.desktop').read_text()
        self.assertEqual(entry.count('\n'), 1, entry)
        full = self.root / 'full.desktop'
        full.write_text(f'[Desktop Entry]\nType=Application\nName=Romacs\n{entry}')
        if shutil.which('desktop-file-validate'):
            check = subprocess.run(['desktop-file-validate', str(full)], capture_output=True)
            self.assertEqual(check.returncode, 0, check.stdout + check.stderr)
        keys = GLib.KeyFile()
        keys.load_from_file(str(full), GLib.KeyFileFlags.NONE)
        _, argv = GLib.shell_parse_argv(keys.get_string('Desktop Entry', 'Exec'))
        # Field codes expand after parsing, %% to % (GLib's
        # expand_application_parameters).
        self.assertEqual(argv[0].replace('%%', '%'), f'{self.home}/.local/bin/romacs')
        self.assertEqual(argv[1:], ['%F'])

    def test_files_beside_the_entry_and_icon_are_not_the_installers(self):
        share = self.home / '.local/share'
        mine = {share / 'applications/romacs.desktop.romacs-new': b'# my desktop draft\n',
                share / 'icons/hicolor/scalable/apps/romacs.svg.romacs-new': b'<svg>my draft</svg>'}
        for path, data in mine.items():
            path.parent.mkdir(parents=True)
            path.write_bytes(data)
        # A verified archive with no bin/romacs fails inside the placement.
        empty = self.root / 'empty'
        (empty / 'tree' / NAME).mkdir(parents=True)
        out = empty / 'latest/download'
        out.mkdir(parents=True)
        with tarfile.open(out / f'{NAME}.tar.gz', 'w:gz', compresslevel=1) as tar:
            tar.add(empty / 'tree' / NAME, arcname=NAME)
        digest = hashlib.sha256((out / f'{NAME}.tar.gz').read_bytes()).hexdigest()
        (out / 'SHA256SUMS').write_text(f'{digest}  {NAME}.tar.gz\n')
        failed = self.run_script('--no-compile', releases=empty)
        self.assertEqual(failed.returncode, 1, failed.stderr)
        self.assertIn(b'holds no bin/romacs', failed.stderr)
        installed = self.run_script('--no-compile')
        self.assertEqual(installed.returncode, 0, installed.stderr)
        for path, data in mine.items():
            self.assertEqual(path.read_bytes(), data)
        self.assertEqual(sorted(p.name for p in share.rglob('.romacs-install.*')), [])
        self.assertEqual(oct((share / 'applications/romacs.desktop').stat().st_mode & 0o777), '0o644')
        self.assertEqual(oct((share / 'icons/hicolor/scalable/apps/romacs.svg').stat().st_mode & 0o777), '0o644')


if __name__ == '__main__':
    unittest.main()
