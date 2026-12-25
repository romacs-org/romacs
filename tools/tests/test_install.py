"""The curl installer per platform: Linux distributions, their packages and
missing tools, architectures, and macOS."""
import hashlib
import os
from pathlib import Path
import platform
import plistlib
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from install_helpers import (  # noqa: E402
    SCRIPT_BYTES, InstallerCase, cef_archive, make_os_release, path_without, release, stub,
)


class PlatformTests(InstallerCase):
    def test_distro_package_commands_and_vulkan_advice(self):
        cases = [
            ('arch', 'ID=arch\nPRETTY_NAME="Arch Linux"\n',
             'sudo pacman -S --needed fontconfig freetype2', 'vulkan-radeon'),
            ('arch-like', 'ID=omarchy\nID_LIKE=arch\nPRETTY_NAME="Omarchy"\n',
             'sudo pacman -S --needed fontconfig freetype2', 'vulkan-radeon'),
            ('debian', 'ID=ubuntu\nID_LIKE=debian\nPRETTY_NAME="Ubuntu 24.04 LTS"\n',
             'sudo apt-get update && sudo apt-get install -y libfontconfig1', 'mesa-vulkan-drivers'),
            ('fedora', 'ID=fedora\nPRETTY_NAME="Fedora Linux 42"\n',
             'sudo dnf install -y fontconfig freetype', 'dnf install mesa-vulkan-drivers'),
            ('rhel-like', 'ID=rocky\nID_LIKE="rhel centos fedora"\nPRETTY_NAME="Rocky Linux 9"\n',
             'sudo dnf install -y fontconfig freetype', 'dnf install mesa-vulkan-drivers'),
            ('opensuse', 'ID=opensuse-tumbleweed\nID_LIKE="opensuse suse"\nPRETTY_NAME="openSUSE Tumbleweed"\n',
             'sudo zypper --non-interactive install fontconfig libfreetype6', 'libvulkan_radeon'),
            ('void', 'ID=void\nPRETTY_NAME="Void Linux"\n',
             'sudo xbps-install -Sy fontconfig freetype', 'mesa-vulkan-radeon'),
        ]
        empty_ldconfig = self._ldconfig_empty
        full_ldconfig = self._ldconfig_full
        icd_dir = self.root / 'empty-icd'
        icd_dir.mkdir()
        (icd_dir / 'lvp_icd.x86_64.json').write_text('{}')

        for label, os_rel_text, expected_pkg_cmd, expected_gpu_hint in cases:
            with self.subTest(distro=label):
                os_rel = make_os_release(self.root / f'os-release-{label}', os_rel_text)
                # Missing core libraries -> prints distro-specific install command.
                missing = self.run_script(
                    '--no-cef',
                    env_extra={
                        'ROMACS_OS_RELEASE': str(os_rel),
                        'ROMACS_LDCONFIG': str(empty_ldconfig),
                        'ROMACS_CEF_SEARCH_PATH': str(self.root / 'no-cef'),
                    },
                )
                self.assertEqual(missing.returncode, 1)
                self.assertIn(expected_pkg_cmd.encode(), missing.stderr)

                # All core libraries present + only lavapipe ICD -> distro Vulkan advice.
                ok = self.run_script(
                    '--no-cef',
                    env_extra={
                        'ROMACS_OS_RELEASE': str(os_rel),
                        'ROMACS_LDCONFIG': str(full_ldconfig),
                        'ROMACS_VULKAN_ICD_DIR': str(icd_dir),
                        'ROMACS_CEF_SEARCH_PATH': str(self.root / 'no-cef'),
                    },
                )
                self.assertEqual(ok.returncode, 0, ok.stderr)
                self.assertIn(expected_gpu_hint.encode(), ok.stderr)

    def missing_libs_run(self, os_release_text, *args, path=None, tty=None, **extra):
        """Run with no system library present under OS_RELEASE_TEXT."""
        env = {
            'ROMACS_OS_RELEASE': str(make_os_release(self.root / 'os-release', os_release_text)),
            'ROMACS_LDCONFIG': str(self._ldconfig_empty),
            'ROMACS_CEF_SEARCH_PATH': str(self.root / 'no-cef'),
            **extra,
        }
        if tty is not None:
            (self.root / 'tty').write_text(tty)
            env['ROMACS_TTY'] = str(self.root / 'tty')
        return self.run_script('--no-cef', *args, path=path, env_extra=env)

    def test_derivatives_get_their_parents_package_manager(self):
        arch = 'sudo pacman -S --needed fontconfig freetype2'
        apt = 'sudo apt-get update && sudo apt-get install -y libfontconfig1'
        cases = [
            ('ID=linuxmint\nID_LIKE="ubuntu debian"\n', apt),
            ('ID=linuxmint\nID_LIKE=debian\n', apt),  # LMDE
            ('ID=pop\nID_LIKE="ubuntu debian"\n', apt),
            ('ID=elementary\nID_LIKE=ubuntu\n', apt),
            ('ID=zorin\nID_LIKE="ubuntu debian"\n', apt),
            ('ID=neon\nID_LIKE="ubuntu debian"\n', apt),
            ('ID=kali\nID_LIKE=debian\n', apt),
            ('ID=debian\nPRETTY_NAME="MX Linux"\n', apt),
            ('ID="omarchy"\nID_LIKE="arch"\n', arch),
            ('ID=endeavouros\nID_LIKE=arch\n', arch),
            ('ID=cachyos\nID_LIKE=arch\n', arch),
            ('ID=manjaro\nID_LIKE=arch\n', arch),
            ('ID=garuda\nID_LIKE=arch\n', arch),
            ('ID=steamos\nID_LIKE=arch\n', arch),
        ]
        for text, command in cases:
            with self.subTest(os_release=text):
                run = self.missing_libs_run(text)
                self.assertEqual(run.returncode, 1)
                self.assertIn(command.encode(), run.stderr)

    def test_an_unknown_derivative_falls_back_to_the_package_manager_present(self):
        apt = self.root / 'apt-only'
        stub(apt, 'apt-get', 'exit 0\n')
        pacman = self.root / 'pacman-only'
        stub(pacman, 'pacman', 'exit 0\n')
        without = path_without(self.root, self.base_path, 'pacman', 'apt-get')
        for stubs, command in ((apt, b'apt-get install -y libfontconfig1'),
                               (pacman, b'pacman -S --needed fontconfig')):
            with self.subTest(manager=stubs.name):
                run = self.missing_libs_run('ID=someos\n', path=f'{stubs}{os.pathsep}{without}')
                self.assertEqual(run.returncode, 1)
                self.assertIn(command, run.stderr)

    def test_os_release_falls_back_to_usr_lib(self):
        vendor = make_os_release(self.root / 'usr-lib-os-release', 'ID=debian\nPRETTY_NAME="Debian 13"\n')
        run = self.missing_libs_run(
            '', ROMACS_OS_RELEASE=f'{self.root}/no-such/os-release{os.pathsep}{vendor}')
        self.assertEqual(run.returncode, 1)
        self.assertIn(b'Debian 13', run.stdout)
        self.assertIn(b'apt-get install -y libfontconfig1', run.stderr)

    def test_glibc_older_than_ubuntu_24_04_refuses_before_any_work(self):
        stubs = self.root / 'glibc'
        for version, code in (('2.35', 1), ('2.36', 1), ('2.39', 0)):
            with self.subTest(glibc=version):
                stub(stubs, 'getconf', f'echo "glibc {version}"\n')
                run = self.run_script('--no-cef', path=f'{stubs}{os.pathsep}{self.base_path}',
                                      env_extra={'ROMACS_LDCONFIG': str(self._ldconfig_full)})
                self.assertEqual(run.returncode, code, run.stderr)
                if code:
                    self.assertIn(f'this system has {version} (Ubuntu 24.04, Debian 13'.encode(), run.stderr)
                    self.assertFalse((self.home / '.local').exists())

    def test_other_architectures_refuse_clearly(self):
        stubs = self.root / 'riscv'
        stub(stubs, 'uname', 'case $1 in -m) echo riscv64 ;; *) echo Linux ;; esac\n')
        run = self.run_script(path=f'{stubs}{os.pathsep}{self.base_path}')
        self.assertEqual(run.returncode, 1)
        self.assertIn(b'releases are x86_64 and aarch64 only; this is riscv64', run.stderr)
        self.assertFalse((self.home / '.local').exists())

    def test_aarch64_installs_and_uninstalls_from_multi_arch_checksums(self):
        stubs = self.root / 'arm64'
        stub(stubs, 'uname', 'case $1 in -m) echo aarch64 ;; *) echo Linux ;; esac\n')
        arm_rel = release(
            self.root / 'arm-rel',
            name='romacs-aarch64-linux',
            extra_checksums=('0' * 64 + '  romacs-x86_64-linux.tar.gz',),
        )
        path = f'{stubs}{os.pathsep}{self.base_path}'
        env = {'ROMACS_RELEASES': arm_rel.as_uri(), 'ROMACS_LDCONFIG': str(self._ldconfig_full)}
        run = self.run_script('--no-cef', path=path, env_extra=env)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn(b'Platform: aarch64 Linux', run.stdout)
        prefix = self.home / '.local/opt/romacs-aarch64-linux'
        self.assertTrue((prefix / 'bin/romacs').is_file())
        self.assertEqual(os.readlink(self.home / '.local/bin/romacs'), str(prefix / 'bin/romacs'))
        uninstall = self.run_script('--uninstall', path=path, env_extra=env)
        self.assertEqual(uninstall.returncode, 0, uninstall.stderr)
        self.assertFalse(prefix.exists())
        self.assertFalse((self.home / '.local/bin/romacs').exists())

    def test_multi_arch_checksums_missing_host_arch_refuses(self):
        stubs = self.root / 'arm64-missing'
        stub(stubs, 'uname', 'case $1 in -m) echo aarch64 ;; *) echo Linux ;; esac\n')
        arm_rel = release(self.root / 'arm-rel-missing', name='romacs-aarch64-linux')
        (arm_rel / 'latest/download/SHA256SUMS').write_text('0' * 64 + '  romacs-x86_64-linux.tar.gz\n')
        run = self.run_script(
            '--no-cef',
            path=f'{stubs}{os.pathsep}{self.base_path}',
            env_extra={'ROMACS_RELEASES': arm_rel.as_uri(), 'ROMACS_LDCONFIG': str(self._ldconfig_full)},
        )
        self.assertEqual(run.returncode, 1)
        self.assertIn(b"doesn't match its SHA256SUMS", run.stderr)
        self.assertFalse((self.home / '.local/opt/romacs-aarch64-linux').exists())

    def test_uninstall_on_aarch64_leaves_x86_64_install_and_shared_assets_intact(self):
        cef, digest = self._cef_split
        ok = self._ldconfig_full
        env = {
            'ROMACS_LDCONFIG': str(ok),
            'ROMACS_CEF_URL': cef.as_uri(),
            'ROMACS_CEF_SHA256': digest,
            'ROMACS_CEF_SEARCH_PATH': str(self.home / '.local/share/romacs/cef'),
        }
        # Install on x86_64 (with managed CEF), then run --uninstall on aarch64.
        x64_stubs = self.root / 'x64-stubs'
        stub(x64_stubs, 'uname', 'case $1 in -m) echo x86_64 ;; *) echo Linux ;; esac\n')
        x64_rel = release(self.root / 'x64-rel', name='romacs-x86_64-linux')
        run = self.run_script('--with-cef', path=f'{x64_stubs}{os.pathsep}{self.base_path}',
                              env_extra={**env, 'ROMACS_RELEASES': x64_rel.as_uri()})
        self.assertEqual(run.returncode, 0, run.stderr)
        arm_stubs = self.root / 'arm64-uninstall'
        stub(arm_stubs, 'uname', 'case $1 in -m) echo aarch64 ;; *) echo Linux ;; esac\n')
        un = self.run_script('--uninstall', path=f'{arm_stubs}{os.pathsep}{self.base_path}', env_extra=env)
        self.assertEqual(un.returncode, 0, un.stderr)
        self.assertTrue((self.home / '.local/opt/romacs-x86_64-linux/bin/romacs').is_file())
        self.assertTrue((self.home / '.local/bin/romacs').is_symlink())
        self.assertTrue((self.home / '.local/share/applications/romacs.desktop').is_file())
        self.assertTrue((self.home / '.local/share/icons/hicolor/scalable/apps/romacs.svg').is_file())
        self.assertTrue((self.home / '.local/share/romacs/cef/Release/libcef.so').is_file())

    def test_without_sudo_the_root_command_is_shown_not_offered(self):
        # Stock Debian, installed with a root password, has no sudo.
        run = self.missing_libs_run('ID=debian\n', path=path_without(self.root, self.base_path, 'sudo'), tty='y\n')
        self.assertEqual(run.returncode, 1)
        self.assertNotIn(b'[y/N]', run.stderr)
        self.assertIn(b"""run 'su -c "apt-get update && apt-get install -y libfontconfig1""", run.stderr)

    def test_as_root_packages_install_without_sudo(self):
        stubs = self.root / 'root'
        log = self.root / 'root-calls'
        stub(stubs, 'id', 'echo 0\n')
        stub(stubs, 'apt-get', f'printf "%s\\n" "apt-get $*" >>"{log}"\n')
        stub(stubs, 'sudo', f'echo sudo >>"{log}"; exit 1\n')
        run = self.missing_libs_run('ID=debian\n', path=f'{stubs}{os.pathsep}{self.base_path}', tty='y\n')
        self.assertIn(b"Run 'apt-get update && apt-get install -y libfontconfig1", run.stderr)
        calls = log.read_text().splitlines()
        self.assertEqual(calls[0], 'apt-get update')
        self.assertTrue(calls[1].startswith('apt-get install -y libfontconfig1'), calls)
        self.assertNotIn('sudo', calls)

    def test_a_failed_apt_update_still_installs(self):
        # One broken third-party repository fails `apt-get update'.
        stubs = self.root / 'apt'
        log = self.root / 'apt-calls'
        stub(stubs, 'sudo', f'printf "%s\\n" "$*" >>"{log}"\ncase $1 in apt-get) exit 100 ;; esac\n')
        run = self.missing_libs_run('ID=ubuntu\nID_LIKE=debian\n',
                                    path=f'{stubs}{os.pathsep}{self.base_path}', tty='y\n')
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn(b'apt-get update failed', run.stderr)
        self.assertEqual(len(log.read_text().splitlines()), 2)

    def test_a_refused_sudo_stops_before_apt_get_install(self):
        stubs = self.root / 'sudo-refused'
        log = self.root / 'refused-calls'
        stub(stubs, 'sudo', f'printf "%s\\n" "$*" >>"{log}"\nexit 1\n')
        run = self.missing_libs_run('ID=debian\n', path=f'{stubs}{os.pathsep}{self.base_path}', tty='y\n')
        self.assertEqual(run.returncode, 1)
        self.assertNotIn(b'apt-get update failed', run.stderr)
        self.assertEqual(log.read_text().splitlines(), ['apt-get update'])

    def test_a_failed_pacman_suggests_a_full_upgrade(self):
        stubs = self.root / 'pacman-fail'
        stub(stubs, 'sudo', 'exit 1\n')
        run = self.missing_libs_run('ID=arch\n', path=f'{stubs}{os.pathsep}{self.base_path}', tty='y\n')
        self.assertEqual(run.returncode, 1)
        self.assertIn(b"run 'sudo pacman -Syu' first", run.stderr)
        self.assertFalse((self.home / '.local/opt').exists())

    def test_a_missing_tool_is_named_with_its_package(self):
        stubs = self.root / 'sudo-ok'
        stub(stubs, 'sudo', 'exit 0\n')
        for tool, package in (('curl', 'curl'), ('tar', 'tar'), ('gzip', 'gzip'),
                              ('sha256sum', 'coreutils'), ('mktemp', 'coreutils'),
                              ('flock', 'util-linux')):
            with self.subTest(tool=tool):
                path = f'{stubs}{os.pathsep}{path_without(self.root, self.base_path, tool)}'
                run = self.missing_libs_run('ID=debian\n', path=path)
                self.assertEqual(run.returncode, 1)
                self.assertIn(f'the installer needs {tool},'.encode(), run.stderr)
                self.assertIn(f"run 'sudo apt-get update && sudo apt-get install -y {package}'".encode(),
                              run.stderr)
                self.assertFalse((self.home / '.local').exists())


class MacInstallerTests(unittest.TestCase):
    """Run the piped installer with the system Bash, including on macOS CI."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.home = self.root / 'Mac home'
        self.home.mkdir()
        self.release = release(self.root / 'dist', name='romacs-aarch64-macos',
                               extra_checksums=('0' * 64 + '  romacs-aarch64-linux.tar.gz',))
        self.bin = self.root / 'tools'
        if platform.system() != 'Darwin':
            stub(self.bin, 'uname', 'case $1 in -m) echo arm64 ;; *) echo Darwin ;; esac\n')
        self.mpv = self.home / 'libmpv.2.dylib'
        self.calls = self.home / 'brew-calls'
        # The installer's /opt/homebrew, with the font libraries it requires.
        self.brew = self.home / 'homebrew'
        self.fonts = (self.brew / 'opt/fontconfig/lib/libfontconfig.1.dylib',
                      self.brew / 'opt/freetype/lib/libfreetype.6.dylib')
        for library in self.fonts:
            library.parent.mkdir(parents=True)
            library.write_text('arm64')
        stub(self.bin, 'lipo', 'test "$2 $3" = "-verify_arch arm64" && grep -q arm64 "$1"\n')
        stub(self.bin, 'brew', 'echo "$*" >> "$HOME/brew-calls"\n'
             'case "$*" in\n'
             '*mpv) echo arm64 > "$HOME/libmpv.2.dylib" ;;\n'
             '*) for library in opt/fontconfig/lib/libfontconfig.1 opt/freetype/lib/libfreetype.6; do\n'
             '     echo arm64 > "$HOME/homebrew/$library.dylib"; done ;;\n'
             'esac\n')
        self.cef = self.home / '.local/share/romacs/cef'
        self.framework = 'Chromium Embedded Framework.framework'
        self.archive = self.root / 'mac.tar.bz2'
        bundle = self.root / 'Release' / self.framework
        (bundle / 'Resources').mkdir(parents=True)
        (bundle / 'Chromium Embedded Framework').write_bytes(b'framework')
        (bundle / 'Resources/icudtl.dat').write_bytes(b'icu')
        (bundle / 'Libraries').mkdir()
        (bundle / 'Libraries/libcef_sandbox.dylib').write_bytes(b'sandbox')
        (bundle / 'alias').symlink_to('Resources/icudtl.dat')
        with tarfile.open(self.archive, 'w:bz2') as archive:
            archive.add(bundle, arcname=f'dist/Release/{self.framework}')
        self.env = dict(HOME=str(self.home), PATH=f'{self.bin}:/usr/bin:/bin:{os.environ["PATH"]}',
                        ROMACS_RELEASES=self.release.as_uri(), ROMACS_CEF_SEARCH_PATH=str(self.cef),
                        ROMACS_CEF_SHA256=hashlib.sha256(self.archive.read_bytes()).hexdigest(),
                        ROMACS_CEF_URL=self.archive.as_uri())

    def install(self, *args, status=0):
        # Isolate both library locations even on Macs with mpv already installed.
        script = SCRIPT_BYTES
        for directory in (b'/opt/homebrew/lib', b'/usr/local/lib'):
            script = script.replace(directory + b'/libmpv.2.dylib', b'"$HOME/libmpv.2.dylib"')
        script = script.replace(b'/opt/homebrew', b'"$HOME"/homebrew')
        result = subprocess.run(['/bin/bash', '-s', '--', *args], input=script,
                                env=self.env, capture_output=True, start_new_session=True, timeout=30)
        self.assertEqual(result.returncode, status, result.stderr)
        return result.stdout + result.stderr

    def answer(self, text):
        tty = self.root / 'answers'
        tty.write_text(text)
        self.env['ROMACS_TTY'] = str(tty)

    def test_missing_fonts_stop_the_install_unless_accepted(self):
        for library in self.fonts:
            library.unlink()
        nothing_installed = self.home / '.local/opt'
        self.assertIn(b'brew install fontconfig freetype', self.install('--no-cef', '--no-mpv', status=1))
        self.answer('n\n')
        self.assertIn(b'then run this again', self.install('--no-cef', '--no-mpv', status=1))
        self.assertFalse(self.calls.exists() or nothing_installed.exists())
        self.answer('y\n')
        self.install('--no-cef', '--no-mpv')
        self.assertEqual(self.calls.read_text(), 'install fontconfig freetype\n')
        self.assertTrue((self.home / '.local/bin/romacs').is_file())
        self.install('--yes', '--no-cef', '--no-mpv')
        self.assertEqual(self.calls.read_text(), 'install fontconfig freetype\n')

    def test_yes_installs_fonts_from_the_native_homebrew_outside_path(self):
        self.fonts[0].write_text('x86_64')
        native = stub(self.brew / 'bin', 'brew', (self.bin / 'brew').read_text().split('\n', 1)[1])
        stub(self.bin, 'brew', 'exit 1\n')
        self.install('--yes', '--no-cef', '--no-mpv')
        self.assertTrue(native.exists() and self.fonts[0].read_text().strip() == 'arm64')

    def test_failed_font_install_installs_nothing(self):
        self.fonts[1].unlink()
        for body in ('exit 1\n', 'exit 0\n'):
            stub(self.bin, 'brew', body)
            self.assertIn(b'did not provide the arm64 font libraries',
                          self.install('--yes', '--no-cef', '--no-mpv', status=1))
        self.assertFalse((self.home / '.local/opt').exists())
        self.install('--uninstall')

    def test_media_install_is_independent_and_survives_uninstall(self):
        self.install('--no-cef', '--with-mpv')
        self.assertTrue(self.mpv.is_file())
        self.install('--yes', '--no-cef')
        self.install('--uninstall')
        self.assertEqual(self.calls.read_text(), 'install mpv\n')
        self.assertTrue(self.mpv.is_file())

    def test_intel_only_mpv_does_not_prevent_native_install(self):
        self.mpv.write_text('x86_64')
        self.install('--with-mpv', '--no-cef')
        self.assertEqual(self.calls.read_text(), 'install mpv\n')
        self.assertEqual(self.mpv.read_text().strip(), 'arm64')

    def test_media_opt_out_and_auto(self):
        self.install('--yes', '--no-mpv', '--no-cef')
        self.install('--no-cef')
        self.assertFalse(self.calls.exists())
        self.install('--yes', '--no-cef')
        self.assertEqual(self.calls.read_text(), 'install mpv\n')

    def test_explicit_media_requires_a_library_even_if_brew_succeeds(self):
        stub(self.bin, 'brew', 'exit 0\n')
        self.assertIn(b'did not provide libmpv', self.install('--with-mpv', '--no-cef', status=1))

    def test_finder_launch_update_and_removal(self):
        app = self.home / 'Applications/Romacs.app'
        for _ in range(2):
            out = self.install('--no-cef', '--no-mpv')
            self.assertIn(b'~/Applications', out)
            self.assertIn(b'Command-O', out)
            self.assertNotIn(b'For the browser', out)
            info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
            self.assertEqual(info['CFBundlePackageType'], 'APPL')
            program = app / 'Contents/MacOS' / info['CFBundleExecutable']
            subprocess.run([program, 'a file'], env=dict(HOME=str(self.home), PATH='/usr/bin:/bin'),
                           cwd='/', check=True)
        self.assertEqual((self.home / 'romacs-calls').read_text(), 'a file\na file\n')
        self.install('--uninstall')
        self.assertFalse(app.is_symlink() or app.exists())

    def test_finder_keeps_the_installed_data_home_unless_overridden(self):
        data = self.home / "User's $data"
        self.env['XDG_DATA_HOME'] = str(data)
        self.install('--with-cef', '--no-mpv')
        self.assertTrue((data / 'romacs/cef' / self.framework).is_dir())
        app = self.home / 'Applications/Romacs.app'
        program = app / 'Contents/MacOS/Romacs'
        (app.resolve().parent / 'bin/romacs').write_text('#!/bin/sh\nprintenv XDG_DATA_HOME\n')
        env = dict(HOME=str(self.home), PATH='/usr/bin:/bin')
        self.assertEqual(subprocess.check_output([program], env=env, text=True), f'{data}\n')
        env['XDG_DATA_HOME'] = '/override'
        self.assertEqual(subprocess.check_output([program], env=env, text=True), '/override\n')

    def test_finder_sets_a_locale_only_when_there_is_none(self):
        self.install('--no-cef', '--no-mpv')
        app = self.home / 'Applications/Romacs.app'
        (app.resolve().parent / 'bin/romacs').write_text(
            '#!/bin/sh\nprintf "%s|%s|%s" "${LC_ALL-unset}" "${LC_CTYPE-unset}" "${LANG-unset}"\n')
        for given, seen in (({}, 'unset|unset|en_US.UTF-8'),
                            (dict(LC_ALL='', LC_CTYPE='', LANG=''), '||en_US.UTF-8'),
                            (dict(LANG='el_GR.UTF-8'), 'unset|unset|el_GR.UTF-8'),
                            (dict(LC_CTYPE='UTF-8'), 'unset|UTF-8|unset'),
                            (dict(LC_ALL='C', LANG=''), 'C|unset|')):
            with self.subTest(given=given):
                env = dict(HOME=str(self.home), PATH='/usr/bin:/bin', **given)
                self.assertEqual(subprocess.check_output([app / 'Contents/MacOS/Romacs'], env=env, text=True), seen)

    def test_missing_homebrew_has_a_next_step(self):
        self.fonts[0].unlink()
        (self.bin / 'brew').unlink()
        (self.bin / 'shasum').symlink_to(shutil.which('shasum'))
        self.env['PATH'] = f'{self.bin}:/usr/bin:/bin'
        self.assertIn(b'https://brew.sh', self.install('--yes', status=1))
        self.assertFalse((self.home / 'Applications').exists())

    def test_manual_finder_alias_survives_an_install_and_uninstall(self):
        app = self.home / 'Applications/Romacs.app'
        app.parent.mkdir()
        app.symlink_to(self.home / 'Other.app')
        self.env['ROMACS_CEF_SEARCH_PATH'] = ':'
        out = self.install('--no-cef', '--no-mpv')
        self.assertIn(b'Start Romacs from Terminal', out)
        self.assertNotIn(b'For the browser', out)
        self.install('--uninstall')
        self.assertEqual(app.readlink(), self.home / 'Other.app')

    def test_existing_finder_app_is_left_alone(self):
        app = self.home / 'Applications/Romacs.app'
        app.mkdir(parents=True)
        note = app / 'mine'
        note.write_text('keep')
        self.assertIn(b'left it alone', self.install('--no-cef', '--no-mpv'))
        self.install('--uninstall')
        self.assertEqual(note.read_text(), 'keep')
        self.assertEqual(list(app.iterdir()), [note])

    def test_install_upgrade_and_remove(self):
        out = self.install('--yes')
        self.assertIn(b'macOS (experimental)', out)
        self.assertIn(b'For the browser', out)
        for word in (b'Vulkan', b'WAYLAND_DISPLAY', b'glibc'):
            self.assertNotIn(word, out)
        launcher = self.home / '.local/bin/romacs'
        self.assertTrue(launcher.is_file())
        self.assertFalse((self.home / '.local/share/applications').exists())
        alias = self.cef / self.framework / 'alias'
        self.assertTrue(alias.is_symlink())
        self.assertEqual(alias.read_bytes(), b'icu')
        self.assertIn(b'CEF runtime found', self.install('--with-cef'))
        marker = self.cef / '.romacs-installer-managed'
        marker.write_text('old')
        self.assertIn(b'CEF runtime installed', self.install('--with-cef'))
        self.assertEqual(marker.read_text().strip(), self.env['ROMACS_CEF_SHA256'])
        self.install('--uninstall')
        self.assertFalse(launcher.is_symlink())
        self.assertFalse(self.cef.exists())

    def test_skip_and_reject_wrong_digest_or_layout(self):
        self.install('--yes', '--no-cef')
        self.assertFalse(self.cef.exists())
        self.env['ROMACS_CEF_SHA256'] = '0' * 64
        self.assertIn(b"doesn't match its SHA-256", self.install('--with-cef'))
        linux, digest = cef_archive(self.root)
        self.env.update(ROMACS_CEF_SHA256=digest, ROMACS_CEF_URL=linux.as_uri())
        self.assertIn(b'no valid runtime', self.install('--with-cef'))
        self.assertFalse(self.cef.exists())

    def test_translated_shell_can_remove_native_release(self):
        self.install('--no-cef')
        stub(self.bin, 'uname', 'case $1 in -m) echo x86_64 ;; *) echo Darwin ;; esac\n')
        self.install('--uninstall')
        self.assertFalse((self.home / '.local/bin/romacs').is_symlink())

    def test_preserve_manual_directory(self):
        self.cef.mkdir(parents=True)
        existing = self.cef / 'notes'
        existing.write_text('mine')
        self.assertIn(b'unmanaged directory', self.install('--with-cef'))
        self.install('--uninstall')
        self.assertEqual(existing.read_text(), 'mine')

    def test_unsupported_target_and_corrupt_release(self):
        (self.release / 'latest/download/romacs-aarch64-macos.tar.gz').write_bytes(b'bad')
        self.assertIn(b"doesn't match its SHA256SUMS", self.install(status=1))
        stub(self.bin, 'uname', 'case $1 in -m) echo x86_64 ;; *) echo Darwin ;; esac\n')
        self.assertIn(b'Apple Silicon', self.install(status=1))
        self.assertFalse((self.home / '.local').exists())


if __name__ == '__main__':
    unittest.main()
