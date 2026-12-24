"""Record what each named stage of a run costs its cgroup (v2).

    stages = Stages(run_dir / 'stages.json', report=print)
    with stages('build'):
        ...

The file lists for each stage its wall and CPU seconds and its peak anonymous
and total memory in bytes, sampled once a second. It is rewritten with each
sample, so a run killed in a stage leaves the figures up to then, with
`ended` false. A figure the cgroup does not give is null. Nothing that fails
here stops a stage or replaces its result: a sample that cannot be kept is
skipped.
"""
import contextlib
import json
import os
from pathlib import Path
import threading
import time

INTERVAL = 1.0
CGROUPS = Path('/sys/fs/cgroup')


def cgroup_path(text, root=CGROUPS):
    """The v2 cgroup under ROOT that /proc/PID/cgroup's TEXT names, or None."""
    names = [line[3:] for line in text.splitlines() if line.startswith('0::')]
    return root / names[0].lstrip('/') if names else None


def counter(text, name):
    """The value of NAME in a flat keyed cgroup file's TEXT, or None."""
    return next((attempt(int, line[len(name):]) for line in text.splitlines() if line.startswith(name + ' ')), None)


def peak(old, new):
    return max((value for value in (old, new) if value is not None), default=None)


def updated(record, start, now):
    """RECORD with the sample NOW of a stage that began at the sample START."""
    known = start['cpu'] is not None and now['cpu'] is not None
    return dict(record, wall_seconds=round(now['wall'] - start['wall'], 1),
                cpu_seconds=round((now['cpu'] - start['cpu']) / 1e6, 1) if known else None,
                peak_anon_bytes=peak(record['peak_anon_bytes'], now['anon']),
                peak_total_bytes=peak(record['peak_total_bytes'], now['total']))


def summary(record):
    def gib(size):
        return 'unknown' if size is None else f'{size / 1024 ** 3:.1f} GiB'
    cpu = 'unknown' if record['cpu_seconds'] is None else f"{record['cpu_seconds']:.0f}s"
    return (f"stage {record['stage']}: {record['wall_seconds']:.0f}s wall, {cpu} CPU, "
            f"peak {gib(record['peak_anon_bytes'])} anonymous, {gib(record['peak_total_bytes'])} total")


def read(path):
    return attempt(path.read_text) or ''


def attempt(action, *args):
    """ACTION's result, or None if it failed: no measurement may fail a run."""
    try:
        return action(*args)
    except Exception:
        return None


def sample(cgroup):
    """The time and the use of CGROUP now, None for what it does not give."""
    def text(name):
        return read(cgroup / name) if cgroup else ''
    return {'wall': time.monotonic(), 'cpu': counter(text('cpu.stat'), 'usage_usec'),
            'anon': counter(text('memory.stat'), 'anon'), 'total': attempt(int, text('memory.current'))}


class Stages:
    """The stages of one run in order, kept in the file PATH."""

    def __init__(self, path, report, cgroup=None):
        self.path, self.report, self.records = path, report, []
        self.cgroup = cgroup or cgroup_path(read(Path('/proc/self/cgroup')))

    @contextlib.contextmanager
    def __call__(self, name):
        start, stop = sample(self.cgroup), threading.Event()
        self.records.append({'stage': name, 'ended': False, 'peak_anon_bytes': None, 'peak_total_bytes': None})
        self._record(start, start)
        sampler = threading.Thread(target=self._follow, args=(start, stop), daemon=True)
        attempt(sampler.start)
        try:
            yield
        finally:
            stop.set()
            if sampler.is_alive():
                sampler.join()
            self._record(start, sample(self.cgroup), ended=True)
            attempt(self.report, summary(self.records[-1]))

    def _follow(self, start, stop):
        while not stop.wait(INTERVAL):
            self._record(start, sample(self.cgroup))

    def _record(self, start, now, ended=False):
        self.records[-1] = dict(updated(self.records[-1], start, now), ended=ended)
        attempt(self._write)

    def _write(self):
        partial = self.path.with_suffix('.tmp')
        partial.write_text(json.dumps(self.records, indent=1) + '\n')
        os.replace(partial, self.path)
