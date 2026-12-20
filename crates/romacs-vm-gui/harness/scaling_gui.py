"""Private headless labwc and child processes for GUI scaling sessions."""
import os
import shutil
import subprocess
import time

import live_oracle as live


class Compositor:
    """One private compositor shared by a job's GUI sessions."""

    def __init__(self, home, runtime, timeout, env, compositor_env):
        self.home = home
        (runtime / 'config').mkdir()
        (runtime / 'config' / 'rc.xml').write_text(live.RC_XML)
        self.env = env | {'XDG_RUNTIME_DIR': str(runtime), 'ROMACS_DIAGNOSTICS': '1',
                          'WLR_BACKENDS': 'headless', 'WLR_HEADLESS_OUTPUTS': '1',
                          'WLR_RENDERER': 'pixman', 'WLR_LIBINPUT_NO_DEVICES': '1',
                          'LIBSEAT_BACKEND': 'noop'}
        labwc = shutil.which(os.environ.get('ROMACS_TEST_LABWC', 'labwc'), path=self.env['PATH'])
        with (home / 'compositor.log').open('w') as log:
            self.compositor = subprocess.Popen([labwc or 'labwc', '-C', str(runtime / 'config')],
                                               env=self.env | compositor_env, stdout=log, stderr=log)
        try:
            self.configure(runtime, timeout)
        except BaseException:
            self.close()
            raise

    def configure(self, runtime, timeout):
        deadline = time.monotonic() + timeout
        while not any(p.is_socket() for p in runtime.glob('wayland-*')):
            if self.compositor.poll() is not None or time.monotonic() > deadline:
                raise OSError('private compositor failed')
            time.sleep(.05)
        self.socket = next(p for p in runtime.glob('wayland-*') if p.is_socket())
        self.env['WAYLAND_DISPLAY'] = self.socket.name
        randr = shutil.which(os.environ.get('ROMACS_TEST_WLR_RANDR', 'wlr-randr'), path=self.env['PATH'])
        subprocess.run([randr or 'wlr-randr', '--output', 'HEADLESS-1', '--custom-mode', '1600x1000'],
                       env=self.env, check=True, timeout=15, stdout=subprocess.DEVNULL)

    def run(self, argv, env, stderr, timeout):
        # Append mode: the session's marks append to the same file.
        with stderr.open('a') as log:
            proc = subprocess.Popen(argv, env={**self.env, **(env or {})}, cwd=self.home, stdin=subprocess.DEVNULL,
                                    stdout=subprocess.DEVNULL, stderr=log)
            try:
                return proc.wait(timeout=timeout)
            finally:
                live.stop(proc)

    def close(self):
        live.stop(self.compositor)
