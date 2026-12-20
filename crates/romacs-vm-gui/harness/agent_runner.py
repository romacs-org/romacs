"""Run agent_live.py's workflows, one at a time or JOBS at once, and write
what romacs-check and Forge read of a run.

Each workflow runs in OUT/NAME, its own base: its private trees, and the
prefix its processes are marked under, so the sweep after one never ends
another's.  With JOBS above 1 each runs in a fresh process of its own
(spawned: nothing of one workflow's process carries over to the next).
Every result prints as one line, `NAME {json}', as it ends; summary.json
holds the results in the order asked for, and report.json the status and
the failed workflows in that order.
"""
import concurrent.futures
import json
import multiprocessing
import os


def default_jobs():
    """ROMACS_AGENT_JOBS, else 2: the default inventory at two at once peaks
    near 1.9 GiB of anonymous and shared memory, inside a check's 4 GiB, and
    takes under half the time of one at a time; 1 runs them one at a time."""
    return int(os.environ.get('ROMACS_AGENT_JOBS', '2'))


def report(results):
    """What romacs-check reads of a live harness, from RESULTS in order."""
    failed = [name for name, result in results.items() if result.get('ok') is False]
    return {'status': 'FAIL' if failed else 'PASS', 'failed': failed}


def run(names, workflow, args, out):
    """Run each of NAMES as WORKFLOW(ARGS, NAME, OUT/NAME), a result dict,
    ARGS.jobs at once; write OUT/summary.json and OUT/report.json; return
    the exit status, 0 or 1."""
    def said(name, result):
        print(name, json.dumps(result), flush=True)
        return result

    if args.jobs <= 1:
        results = {name: said(name, workflow(args, name, out / name)) for name in names}
    else:
        pool = concurrent.futures.ProcessPoolExecutor(
            args.jobs, mp_context=multiprocessing.get_context('spawn'), max_tasks_per_child=1)
        with pool:
            futures = {pool.submit(workflow, args, name, out / name): name for name in names}
            done = {}
            for future in concurrent.futures.as_completed(futures):
                try:
                    result = future.result()
                except Exception as error:  # its process died: its failure is its result
                    result = {'ok': False, 'error': repr(error)}
                done[futures[future]] = said(futures[future], result)
        results = {name: done[name] for name in names}
    (out / 'summary.json').write_text(json.dumps(results, indent=2))
    verdict = report(results)
    (out / 'report.json').write_text(json.dumps(verdict))
    return 0 if verdict['status'] == 'PASS' else 1
