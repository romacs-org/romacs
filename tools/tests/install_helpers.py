"""What the tests of tools/install.sh share: local releases, CEF archives,
stubs of system commands and the case that runs the installer. Not a test
file: test_install.py, test_install_lifecycle.py and test_install_cef.py are."""
import hashlib
import io
import os
from pathlib import Path
import platform
import subprocess
import tarfile
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'install.sh'
SCRIPT_BYTES = SCRIPT.read_bytes()
NAME = f'romacs-{platform.machine()}-linux'
# Stands in for the binary: records its arguments and succeeds.
STUB = '#!/bin/sh\nprintf "%s\\n" "$*" >>"$HOME/romacs-calls"\n'
CORE_LIBS = (
    'libfontconfig.so.1', 'libfreetype.so.6', 'libz.so.1', 'libwayland-client.so.0',
    'libxkbcommon.so.0', 'libvulkan.so.1', 'libX11.so.6', 'libX11-xcb.so.1',
    'libxcb.so.1', 'libXi.so.6', 'libxkbcommon-x11.so.0',
)
CEF_LIBS = (
    'libnss3.so', 'libnspr4.so', 'libatk-1.0.so.0', 'libatk-bridge-2.0.so.0',
    'libcups.so.2', 'libdrm.so.2', 'libgbm.so.1', 'libasound.so.2',
    'libdbus-1.so.3', 'libXcomposite.so.1', 'libXdamage.so.1', 'libXfixes.so.3',
    'libXrandr.so.2', 'libpango-1.0.so.0', 'libcairo.so.2', 'libatspi.so.0',
)


def release(root, damaged=False, name=NAME, extra_checksums=()):
    """Write a release under ROOT/latest/download and return ROOT."""
    tree = root / 'tree' / name
    (tree / 'bin').mkdir(parents=True)
    for program in ('romacs', 'romacs-mcp', 'romacs-relay'):
        (tree / 'bin' / program).write_text(STUB)
        (tree / 'bin' / program).chmod(0o755)
    for path in ('share/applications/romacs.desktop', 'share/icons/hicolor/scalable/apps/romacs.svg'):
        (tree / path).parent.mkdir(parents=True)
        (tree / path).write_text('Exec=romacs %F\n')
    out = root / 'latest/download'
    out.mkdir(parents=True, exist_ok=True)
    archive = out / f'{name}.tar.gz'
    with tarfile.open(archive, 'w:gz', compresslevel=1) as tar:
        tar.add(tree, arcname=name)
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    lines = [f'{digest}  {name}.tar.gz'] + list(extra_checksums)
    (out / 'SHA256SUMS').write_text('\n'.join(lines) + '\n')
    if damaged:
        archive.write_bytes(archive.read_bytes()[:64])
    return root


def cef_archive(root, layout='split', name='cef_mock.tar.gz', payload=b'fake-libcef', mode='w:gz'):
    """Build a mock CEF tarball (split or flat) and return (path, sha256)."""
    stage = root / f'cef-src-{name}'
    if layout == 'split':
        top = stage / 'cef_binary_158.0.7_linux64_minimal'
        (top / 'Release').mkdir(parents=True)
        (top / 'Resources').mkdir(parents=True)
        (top / 'Release/libcef.so').write_bytes(payload)
        (top / 'Resources/icudtl.dat').write_bytes(b'fake-icu')
        (top / 'LICENSE.txt').write_text('BSD-3-Clause\n')
        (top / 'CMakeLists.txt').write_text('# excluded from split runtime\n')
        add_target, arcname = top, top.name
    else:
        top = stage / 'cef-flat'
        top.mkdir(parents=True)
        (top / 'libcef.so').write_bytes(payload)
        (top / 'icudtl.dat').write_bytes(b'fake-icu')
        add_target, arcname = top, top.name
    archive = root / name
    open_kwargs = {'compresslevel': 1} if mode == 'w:gz' else {}
    with tarfile.open(archive, mode, **open_kwargs) as tar:
        tar.add(add_target, arcname=arcname)
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    return archive, digest


def truncated_cef_tar(root):
    """An uncompressed CEF tarball cut inside its last member: tar fails
    after a valid runtime is already on disk.  Return (path, sha256)."""
    archive = root / 'cef-truncated.tar'
    top = 'cef_binary_truncated'

    def add(tar, name, data=None):
        info = tarfile.TarInfo(name)
        if data is None:
            info.type = tarfile.DIRTYPE
            info.mode = 0o755
            tar.addfile(info)
        else:
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))

    with tarfile.open(archive, 'w', format=tarfile.GNU_FORMAT) as tar:
        add(tar, top)
        add(tar, f'{top}/Release')
        add(tar, f'{top}/Release/libcef.so', b'fake-libcef')
        add(tar, f'{top}/Resources')
        add(tar, f'{top}/Resources/icudtl.dat', b'fake-icu')
        add(tar, f'{top}/filler', os.urandom(256 * 1024))
    data = archive.read_bytes()
    archive.write_bytes(data[:len(data) - 128 * 1024])
    return archive, hashlib.sha256(archive.read_bytes()).hexdigest()


def make_ldconfig_stub(path, present_libs):
    """Write an executable ldconfig stub that prints PRESENT_LIBS for -p."""
    lines = '\n'.join(f'\t{lib} (libc6,x86-64) => /usr/lib/{lib}' for lib in present_libs)
    path.write_text(f'#!/bin/sh\ncat <<\'EOF\'\n{lines}\nEOF\n')
    path.chmod(0o755)
    return path


def make_os_release(path, content):
    path.write_text(content)
    return path


def stub(directory, name, body):
    """Write an executable shell script NAME under DIRECTORY."""
    directory.mkdir(exist_ok=True)
    path = directory / name
    path.write_text(f'#!/bin/sh\n{body}')
    path.chmod(0o755)
    return path


def path_without(root, path, *names):
    """PATH with the commands NAMES gone: each directory that holds one is
    mirrored under ROOT by symlinks to everything else."""
    excluded = set(names)
    parts = []
    for index, entry in enumerate(path.split(os.pathsep)):
        if not any(os.path.exists(os.path.join(entry, name)) for name in excluded):
            parts.append(entry)
            continue
        mirror = root / f'path-{"-".join(names)}-{index}'
        mirror.mkdir()
        mirror_str = str(mirror)
        with os.scandir(entry) as entries:
            for item in entries:
                if item.name not in excluded:
                    try:
                        os.symlink(item.path, os.path.join(mirror_str, item.name))
                    except OSError:
                        pass
        parts.append(mirror_str)
    return os.pathsep.join(parts)


class InstallerCase(unittest.TestCase):
    """Runs tools/install.sh on a Linux release in a private HOME, over
    read-only fixtures its class shares."""

    @classmethod
    def setUpClass(cls):
        shared_tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(shared_tmp.cleanup)
        shared = Path(shared_tmp.name)
        cls._good_release = release(shared / 'good')
        cls._cef_split = cef_archive(shared, layout='split', name='cef-split.tar.gz')
        cls._cef_flat = cef_archive(shared, layout='flat', name='cef-flat.tar.gz')
        cls._ldconfig_full = make_ldconfig_stub(shared / 'ldconfig-full', CORE_LIBS + CEF_LIBS)
        cls._ldconfig_empty = make_ldconfig_stub(shared / 'ldconfig-empty', ())
        cls._os_deb = make_os_release(shared / 'os-deb', 'ID=debian\nPRETTY_NAME="Debian 13"\n')
        # A non-root user whose sudo refuses, whatever the host: a test
        # that wants root or a working sudo puts its own stub first.
        # Stubbing sleep avoids the 1s whole-second icon-theme wait in tests
        # that do not assert mtime advancement; those tests use _real_sleep_path.
        real_defaults = shared / 'defaults-real-sleep'
        fast_defaults = shared / 'defaults-fast'
        for directory in (real_defaults, fast_defaults):
            stub(directory, 'id', 'echo 1000\n')
            stub(directory, 'sudo', 'echo "$*" >>"$TMPDIR/unexpected-sudo"\nexit 1\n')
        stub(fast_defaults, 'sleep', 'exit 0\n')
        cls._real_sleep_path = f'{real_defaults}{os.pathsep}{os.environ["PATH"]}'
        cls._fast_path = f'{fast_defaults}{os.pathsep}{os.environ["PATH"]}'

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.home = self.root / 'my home'
        self.home.mkdir()
        self.prefix = self.home / '.local/opt' / NAME
        self.base_path = self._fast_path

    def run_script(self, *args, releases=None, path=None, env_extra=None):
        environment = {
            'HOME': str(self.home),
            'PATH': path or self.base_path,
            'TMPDIR': str(self.root),
            'ROMACS_RELEASES': f'file://{releases or self.good}',
        }
        if env_extra:
            environment.update(env_extra)
        # A new session has no controlling terminal, so no prompt can
        # reach the runner's /dev/tty.
        return subprocess.run(
            ['bash', '-s', '--', *args],
            input=SCRIPT_BYTES,
            env=environment,
            capture_output=True,
            cwd=self.root,
            start_new_session=True,
        )

    @property
    def good(self):
        return self._good_release
