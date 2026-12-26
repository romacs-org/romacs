"""A memory cap and a compiler job count for the Cargo runs that no gate caps.

tools/gate caps its own jobs. The workspace Clippy (tools/lib/smells.py) and
the source rules of tools/dev-check run in the caller's shell, where one Cargo
takes a compiler a CPU and several lanes can exhaust the host.

ROMACS_CLIPPY_MEM is the cap (a count with K, M, G or T; default 14G).
ROMACS_CLIPPY_JOBS, else CARGO_BUILD_JOBS, is the job count (default 4). The
count holds everywhere, the cap only where systemd can give a scope.
"""
from pathlib import Path
import re
import shutil
import socket
import sys

MEMORY, SWAP, JOBS = '14G', '4G', '4'


def memory_capped(proc=Path('/proc/self/cgroup'), cgroups=Path('/sys/fs/cgroup')):
    """Whether this process's cgroup, or one holding it, has a memory limit."""
    try:
        lines = proc.read_text().splitlines()
    except OSError:
        return False
    group = next((line[len('0::'):] for line in lines if line.startswith('0::')), '/')
    here = cgroups / group.strip('/')
    for directory in (here, *here.parents):
        try:
            if (directory / 'memory.max').read_text().strip() != 'max':
                return True
        except OSError:
            pass    # the root group has no limit file
        if directory == cgroups:
            break
    return False


def answers(path):
    """Whether something accepts connections at the socket PATH: a manager that died leaves its file."""
    with socket.socket(socket.AF_UNIX) as probe:
        probe.settimeout(1)
        try:
            probe.connect(str(path))
        except OSError:
            return False
    return True


def scope_available(env, platform=sys.platform, **where):
    """Whether a build should get a scope of its own: on Linux with a user
    manager to ask, unless a cap holds already, which a new scope would leave."""
    runtime = env.get('XDG_RUNTIME_DIR')    # systemd-run finds the manager by it
    return (platform == 'linux' and bool(runtime)
            and shutil.which('systemd-run', path=env.get('PATH')) is not None
            and not memory_capped(**where) and answers(Path(runtime) / 'systemd/private'))


def scoped(command, env, available=None):
    """(COMMAND, ENV) with the job count set, and in a capped scope where one is AVAILABLE
    (default: ask the host). It shares the gate's slice, so all builds have one ceiling."""
    memory = env.get('ROMACS_CLIPPY_MEM') or MEMORY
    if not re.fullmatch(r'[1-9][0-9]*[KMGT]?', memory):
        raise ValueError(f'ROMACS_CLIPPY_MEM={memory}: not a count of bytes or K, M, G or T; fix: set it as 14G')
    env = {**env, 'CARGO_BUILD_JOBS': env.get('ROMACS_CLIPPY_JOBS') or env.get('CARGO_BUILD_JOBS') or JOBS}
    if not (scope_available(env) if available is None else available):
        return list(command), env
    return ['systemd-run', '--user', '--scope', '--quiet', '--slice=romacs-build.slice',
            '-p', f'MemoryMax={memory}', '-p', f'MemorySwapMax={SWAP}', '-p', 'OOMPolicy=stop', '--', *command], env
