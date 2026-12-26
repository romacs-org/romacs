"""Run ERT files for tools/test with the file runner of tools/test-ert, until that command goes."""
import os
from types import SimpleNamespace

import compat_ert
from ert_report import ReportError, parse_report
import impact

CRASHED = 'abnormal ERT process exit'  # What parse_report says of a host that ended by a signal or an error.


def every(root):
    """Every ERT file under ROOT."""
    return compat_ert.test_ert(root).all_suites()


def related(root, paths):
    """{the Lisp and mapped sources among PATHS that exist: the ERT files that test each}."""
    named = {root / path for path in impact.quick_ert(paths)}
    return impact.ert_suites({path for path in named if path.is_file()}, root / 'lisp',
                             [root / tests for tests in impact.ERT_ROOTS])


def rows(output, status):
    """({test: its result}, the tests that had started and gave none) of a file's OUTPUT."""
    try:
        return parse_report(output, status)['results'], []
    except ReportError as error:
        return error.evidence['results'], sorted(set(error.evidence['started']) - set(error.evidence['results']))


def outcome(root, result):
    """(tests run, failed ones, those without a verdict) of a file's RESULT. A crash or a hang is a failure of the
    test it was in, beside those before it. A hang and a report that is not whole leave the others unjudged."""
    path, status, reason = result['path'], result['status'], result['reason']
    name = path.relative_to(root) if path.is_relative_to(root) else path
    results, running = rows(result['output'], int(status == 'fail'))
    ran = {test: row for test, row in results.items() if row['outcome'] != 'skipped'}
    failed = [f'{name} {test}' for test, row in ran.items() if not row['as_expected']]
    if status not in ('timeout', 'incomplete'):
        return len(ran), failed, []
    why = f"{name} {' '.join(running)}: {reason}"
    if status == 'incomplete' and reason != CRASHED:
        return len(ran), [] if reason.startswith('storage ran out') else failed, [why]
    return len(ran), [*failed, why], [why] if status == 'timeout' else []


def run(root, files, binary, store, logs, jobs, interrupted):
    """The sum of the `outcome' of each of FILES on BINARY, with this tree's Lisp and worlds kept in STORE."""
    runner = compat_ert.test_ert(root)
    options = SimpleNamespace(store=store, logs=logs, jobs=jobs, timeout=runner.TIMEOUT_DEFAULT,
                              selector=runner.SELECTOR_DEFAULT, compiled=False)
    tree = dict(ROMACS_LISP_DIR=str(root / 'lisp'), ROMACS_RUNTIME_ROOT=str(root))
    os.environ.update(tree)
    try:
        results = runner.run_files(options, files, binary, runner.directories(root), interrupted)
    finally:
        for name in tree:
            del os.environ[name]
    outcomes = [outcome(root, result) for result in results]
    failed, unjudged = ([name for each in outcomes for name in each[column]] for column in (1, 2))
    return sum(each[0] for each in outcomes), failed, unjudged
