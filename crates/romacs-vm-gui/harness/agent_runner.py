"""Run agent_live.py's workflows, one at a time or JOBS at once, and write
what romacs-check and Forge read of a run.

Each workflow runs in OUT/NAME, its own base, in a spawned process and a
session of its own: one that crashes, exits or is killed fails alone, and
nothing of one workflow's process carries over to another's.  Once that
process has ended, however it ended, what it left is ended too: the rest
of its session, and the processes marked under its base (detached ones
leave the session).  Any left fails the workflow.

Every result prints as one line, `NAME {json}', as it ends; summary.json
holds the results in the order asked for, and report.json the status and
the failed workflows in that order.
"""
import concurrent.futures
import json
import multiprocessing
import os
from pathlib import Path
import signal
import time


def default_jobs():
    """ROMACS_AGENT_JOBS, else 2: the default inventory at two at once peaks
    near 1.9 GiB of anonymous and shared memory, inside a check's 4 GiB, and
    takes under half the time of one at a time; 1 runs them one at a time."""
    return int(os.environ.get('ROMACS_AGENT_JOBS', '2'))


def report(results):
    """What romacs-check reads of a live harness, from RESULTS in order."""
    failed = [name for name, result in results.items() if result.get('ok') is False]
    return {'status': 'FAIL' if failed else 'PASS', 'failed': failed}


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


def child(workflow, args, name, base, result):
    """The workflow's process: a session of its own, its result sent on RESULT."""
    os.setsid()
    result.send(workflow(args, name, base))


def isolated(workflow, sweep, args, name, base):
    """WORKFLOW(ARGS, NAME, BASE) in a process and session of its own, then
    what it left ended: its session, and SWEEP(BASE), the processes marked
    under BASE.  Its result, failed when its process gave none or left any."""
    context = multiprocessing.get_context('spawn')
    receive, send = context.Pipe(duplex=False)
    process = context.Process(target=child, args=(workflow, args, name, base, send), name=f'agent-{name}')
    result, left, ended = None, [], False
    try:
        process.start()
        send.close()
        try:
            result = receive.recv()
        except EOFError:  # it ended without a result
            pass
        # Ended but not reaped (no is_alive or exitcode till joined): its pid,
        # its session's id, is not reused while its session is ended.
        os.waitid(os.P_PID, process.pid, os.WEXITED | os.WNOWAIT)
        ended = True
    finally:
        if process.pid is not None:
            if not ended:
                os.kill(process.pid, signal.SIGKILL)
                os.waitid(os.P_PID, process.pid, os.WEXITED | os.WNOWAIT)
            try:
                left += end_group(process.pid)
            except RuntimeError as error:
                left.append(repr(error))
            process.join()
        left += sweep(base)
        receive.close()
    if result is None:
        result = {'ok': False, 'error': f'its process ended (exit code {process.exitcode}) with no result'}
    return {**result, 'ok': False, 'outlived': left} if left else result


def run(names, workflow, sweep, args, out):
    """Run each of NAMES as WORKFLOW(ARGS, NAME, OUT/NAME), a result dict,
    ARGS.jobs at once, each `isolated' with SWEEP; write OUT/summary.json and
    OUT/report.json; return the exit status, 0 or 1.  OUT must be new."""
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
