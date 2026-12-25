"""The pinned tools of a checkout, for tools/gate, tools/dev-check and those that
prepare their shell with the gate.

Each setting comes from the first of these that has it:
  1. the caller's environment, unless it only repeats 3: systemd exports that
     file to every session, so an equal value is no choice of the caller's;
  2. the flake's profile (tools/agent-env --wait, which builds it when missing),
     for the tools that run there;
  3. the host's environment.d/40-romacs-pins.conf;
  4. PATH and the host's usual places, which the callers search themselves.
"""
import hashlib
import os
from pathlib import Path
import re
import subprocess
import tempfile

# What names each tool: where it is in the flake's profile (nix/agent-tools.nix),
# and, for a directory, the programs it must have.
PINS = {
    'ROMACS_TOOLCHAIN_BIN': ('bin', ('cargo', 'rustc')),
    'ROMACS_NEXTEST_BIN': ('bin', ('cargo-nextest',)),
    'ROMACS_DISPLAY_TOOLS': ('bin', ('weston', 'Xvfb', 'xauth', 'xdpyinfo')),
    'ROMACS_TEST_LABWC': ('bin/labwc', ()), 'ROMACS_TEST_WTYPE': ('bin/wtype', ()),
    'ROMACS_SCCACHE': ('bin/sccache', ()), 'ROMACS_GATE_FONTCONFIG': ('etc/fonts/fonts.conf', ()),
}


def host_pins():
    """Only literal paths from the host's environment.d file, never shell code."""
    config = Path(os.environ.get('XDG_CONFIG_HOME') or Path.home() / '.config')
    try:
        lines = (config / 'environment.d/40-romacs-pins.conf').read_text().splitlines()
    except FileNotFoundError:
        return {}
    except (OSError, UnicodeError) as error:
        raise SystemExit(f'romacs: cannot read environment.d/40-romacs-pins.conf: {error}') from error
    pins = {}
    for line in lines:
        name, _, path = line.partition('=')
        if name in PINS and re.fullmatch(r'/[^$`\x00]+', path):
            pins[name] = path
    return pins


def agent_tools(root):
    """The bin directory of ROOT's pinned tools, built if missing, or None when this
    host cannot have them; tools/agent-env says why on stderr."""
    try:
        done = subprocess.run([str(root / 'tools/agent-env'), '--wait'], stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, text=True)
    except OSError:
        return None
    tools = Path(done.stdout.strip())
    return tools if done.returncode == 0 and tools.is_absolute() and tools.is_dir() else None


def executable(path):
    return path.is_file() and os.access(path, os.X_OK)


def agent_pins(profile):
    """The settings of PINS that PROFILE can serve: every program there and executable."""
    def serves(place, programs):
        if programs:
            return all(executable(place / program) for program in programs)
        return executable(place) if place.parent.name == 'bin' else place.is_file()
    return {name: str(profile / place) for name, (place, programs) in PINS.items()
            if serves(profile / place, programs)}


def nextest_alone(directory):
    """A directory with DIRECTORY's cargo-nextest and nothing else. Its name is that
    of the program, so that two gates with one nextest have the same PATH."""
    target = (Path(directory) / 'cargo-nextest').resolve()
    cache = Path(os.environ.get('XDG_CACHE_HOME') or Path.home() / '.cache')
    alone = cache / 'romacs/nextest' / hashlib.sha256(os.fsencode(target)).hexdigest()[:16]
    link = alone / 'cargo-nextest'  # Cargo finds its commands by name, whatever TARGET's is.
    if not (link.is_symlink() and link.readlink() == target):
        alone.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=alone) as scratch:
            fresh = Path(scratch) / 'cargo-nextest'
            fresh.symlink_to(target)
            fresh.replace(link)
    return str(alone)


def nextest_directory(env):
    """The directory for ENV's cargo-nextest: ROMACS_NEXTEST_BIN, or, when either it
    or ROMACS_TOOLCHAIN_BIN has the other's program too, one with it alone, to put first."""
    rust, nextest = env.get('ROMACS_TOOLCHAIN_BIN'), env.get('ROMACS_NEXTEST_BIN')
    if not nextest or nextest == rust or not executable(Path(nextest) / 'cargo-nextest'):
        return nextest
    collide = (rust and executable(Path(rust) / 'cargo-nextest')) or executable(Path(nextest) / 'cargo')
    return nextest_alone(nextest) if collide else nextest


def chosen_directories(env):
    """The directories ENV names for cargo and cargo-nextest, so ordered that each
    program is its own setting's."""
    rust, named, nextest = env.get('ROMACS_TOOLCHAIN_BIN'), env.get('ROMACS_NEXTEST_BIN'), nextest_directory(env)
    return [place for place in ((rust, nextest) if nextest == named else (nextest, rust)) if place]


def with_cargo_home(path, env):
    """PATH, ending with the bin of ENV's Cargo home unless it names it already. Cargo
    looks for a subcommand there first unless PATH names that directory."""
    home = os.path.join(env.get('CARGO_HOME') or os.path.join(env.get('HOME', ''), '.cargo'), 'bin')
    return path if home in path.split(os.pathsep) else os.pathsep.join([path, home])


def prepare_shell(root):
    """Give this process and its commands ROOT's tools, in the order above, as
    settings and on PATH. A caller that names every tool needs no profile."""
    env, host = os.environ, host_pins()
    caller = {name: env[name] for name in PINS if name in env and env[name] != host.get(name)}
    if env.get('FONTCONFIG_FILE'):
        caller.setdefault('ROMACS_GATE_FONTCONFIG', env['FONTCONFIG_FILE'])
    tools = None if PINS.keys() <= caller.keys() else agent_tools(root)
    flake = agent_pins(tools.parent) if tools else {}
    env.update(host | flake | caller)
    if fonts := env.get('ROMACS_GATE_FONTCONFIG'):
        env.setdefault('FONTCONFIG_FILE', fonts)
    path = [*chosen_directories(env), *([str(tools)] if tools else []), env.get('PATH', os.defpath)]
    env['PATH'] = with_cargo_home(os.pathsep.join(dict.fromkeys(path)), env)
