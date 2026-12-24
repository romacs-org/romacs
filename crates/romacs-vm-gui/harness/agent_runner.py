"""Run agent_live.py's workflows, one at a time or JOBS at once, and write
the files a caller reads the results from.

Each workflow runs in OUT/NAME, its own base, in a process and a session
of its own: this script, given the workflow's file and function, which
writes the result to OUT/NAME/runner-result.json.  One that crashes,
exits or is killed fails alone; a process that ends with a status other
than 0 fails its workflow whatever result it wrote.  Once it has ended,
however it ended, what it left is ended too: the rest of its session, and
the processes marked under its base (detached ones leave the session).
Any left fails the workflow.

Every result prints as one line, `NAME {json}', as it ends; summary.json
holds the results in the order asked for, and report.json the status and
the failed workflows in that order.

usage (the workflow's process): agent_runner.py FILE FUNCTION NAME BASE
"""
import concurrent.futures
import importlib.util
import inspect
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time
import types

ARGS = 'runner-args.json'
RESULT = 'runner-result.json'


def default_jobs():
    """ROMACS_AGENT_JOBS, else 2: the default inventory at two at once peaks
    near 1.9 GiB of anonymous and shared memory, inside a check's 4 GiB, and
    takes under half the time of one at a time; 1 runs them one at a time."""
    return int(os.environ.get('ROMACS_AGENT_JOBS', '2'))


def passed(result):
    """True for an explicit boolean pass or an intentional skip."""
    return isinstance(result, dict) and (result.get('ok') is True
                                         or (result.get('ok') is None and bool(result.get('skipped'))))


def report(results):
    """What a caller reads of a live harness, from RESULTS in order: a run
    passes when none failed and at least one did more than skip. `skipped'
    names those that did not, only when there are some: a caller may compare
    the report of a run without skips whole."""
    failed = [name for name, result in results.items() if not passed(result)]
    skipped = [name for name, result in results.items() if name not in failed and result.get('ok') is None]
    verdict = {'status': 'FAIL' if failed or len(skipped) == len(results) else 'PASS', 'failed': failed}
    return {**verdict, 'skipped': skipped} if skipped else verdict


def group(pgid):
    """The live (not zombie) processes of process group PGID."""
    found = []
    for stat in Path('/proc').glob('[0-9]*/stat'):
        try:
            state, _, pgrp = stat.read_text().rpartition(')')[2].split()[:3]
        except (OSError, ValueError):
            continue
        if int(pgrp) == pgid and state != 'Z':
            found.append(int(stat.parent.name))
    return found


def end_group(pgid, seconds=10):
    """End process group PGID's processes; the pids it ended, all gone when it returns."""
    ended, deadline = [], time.time() + seconds
    while (found := group(pgid)):
        if time.time() > deadline:
            raise RuntimeError(f'process group {pgid} not ended: {found}')
        try:
            os.killpg(pgid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        ended += [pid for pid in found if pid not in ended]
        time.sleep(0.05)
    return ended


def outcome(written, code):
    """A workflow's result from what its process WROTE (None: nothing) and its exit CODE."""
    if code == 0 and isinstance(written, dict):
        if type(written.get('ok')) is bool or (written.get('ok') is None and bool(written.get('skipped'))):
            return written
        return {**written, 'ok': False, 'error': f'non-boolean ok: {written.get("ok")!r}'}
    failed = {**(written if isinstance(written, dict) else {}), 'ok': False, 'exit_code': code}
    return failed if isinstance(written, dict) else {**failed, 'error': f'its process ended (exit code {code}) with no result'}


def isolated(workflow, sweep, args, name, base):
    """WORKFLOW(ARGS, NAME, BASE) in a process and session of its own, then
    what it left ended: its session, and SWEEP(BASE), the processes marked
    under BASE, each whatever became of the other.  Its result, failed when
    its process exited other than 0, gave none, or left any process."""
    base.mkdir()
    (base / ARGS).write_text(json.dumps(vars(args)))
    process, code, left = None, None, []
    try:
        process = subprocess.Popen([sys.executable, '-B', __file__, inspect.getfile(workflow), workflow.__name__,
                                    name, str(base)], start_new_session=True)
        # Ended but not reaped: its pid, its session's id, is not reused while its session is ended.
        os.waitid(os.P_PID, process.pid, os.WEXITED | os.WNOWAIT)
    finally:
        try:
            if process is not None:
                try:
                    left += end_group(process.pid)
                except RuntimeError as error:
                    left.append(repr(error))
                code = process.wait()
        finally:
            left += sweep(base)
    try:
        written = json.loads((base / RESULT).read_text())
    except (OSError, ValueError):
        written = None
    result = outcome(written, code)
    return {**result, 'ok': False, 'outlived': left} if left else result


def run(names, workflow, sweep, args, out):
    """Run each of NAMES as WORKFLOW(ARGS, NAME, OUT/NAME), a result dict,
    ARGS.jobs at once, each `isolated' with SWEEP; write OUT/summary.json and
    OUT/report.json; return the exit status, 0 or 1.  OUT must be new, and
    a name given twice is refused: its runs would share OUT/NAME."""
    names = list(names)
    twice = sorted({name for name in names if names.count(name) > 1})
    if twice:
        raise ValueError(f'workflows given more than once: {", ".join(twice)}')
    out.mkdir(parents=True, exist_ok=False)
    done = {}
    with concurrent.futures.ThreadPoolExecutor(max(1, args.jobs)) as pool:
        futures = {pool.submit(isolated, workflow, sweep, args, name, out / name): name for name in names}
        for future in concurrent.futures.as_completed(futures):
            name = futures[future]
            try:
                done[name] = future.result()
            except Exception as error:  # the runner's own failure for it
                done[name] = {'ok': False, 'error': repr(error)}
            print(name, json.dumps(done[name]), flush=True)
    results = {name: done[name] for name in names}
    (out / 'summary.json').write_text(json.dumps(results, indent=2))
    verdict = report(results)
    (out / 'report.json').write_text(json.dumps(verdict))
    return 0 if verdict['status'] == 'PASS' else 1


def child(path, function, name, base):
    """The workflow's process: FUNCTION of the module at PATH, its result in BASE."""
    base = Path(base)
    sys.path.insert(0, str(Path(path).resolve().parent))
    spec = importlib.util.spec_from_file_location(Path(path).stem, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    result = getattr(module, function)(types.SimpleNamespace(**json.loads((base / ARGS).read_text())), name, base)
    partial = base / f'{RESULT}.partial'
    partial.write_text(json.dumps(result))
    partial.replace(base / RESULT)


if __name__ == '__main__':
    child(*sys.argv[1:])
