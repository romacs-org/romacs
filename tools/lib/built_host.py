"""The built Romacs a tool or a Python suite drives."""
import os
from pathlib import Path

HOST = 'romacs-vm-gui'
PROFILES = ('gate', 'stage', 'dev-fast', 'release', 'debug')


def built_host(root, given=None):
    """GIVEN, else ROMACS_TEST_BINARY, else the newest build of the checkout ROOT.
    RuntimeError names every path tried when none is an executable file."""
    if named := given or os.environ.get('ROMACS_TEST_BINARY'):
        candidates = [Path(named).expanduser()]
    else:
        target = Path(root) / (os.environ.get('CARGO_TARGET_DIR') or 'target')
        candidates = [target / profile / HOST for profile in PROFILES]
    built = [path for path in candidates if path.is_file() and os.access(path, os.X_OK)]
    if not built:
        raise RuntimeError(f'no built Romacs at {", ".join(map(str, candidates))}; '
                           f'build {HOST} or name one in ROMACS_TEST_BINARY')
    return max(built, key=lambda path: path.stat().st_mtime).resolve()
