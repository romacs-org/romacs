"""Replay assertion-keyed reporter mutants without editing the shared tree."""
import io
import json
import pathlib
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[3]
OUT = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else pathlib.Path(tempfile.gettempdir()) / 'ert-reporter-mutants'
OUT.mkdir(parents=True, exist_ok=True)
sys.path[:0] = [str(ROOT / 'test/gnu/tests'), str(ROOT / 'tools/tests'), str(ROOT / 'tools/lib')]
import gnu_oracle
import test_ert_report
import test_module_ert

source = (ROOT / 'test/gnu/ert_report.py').read_text()
mutants = [
    ('accept-absent', '    names = None', '    if not output:\n        return {}\n    names = None', 'Parser.test_absent_truncated_and_garbled_reports'),
    ('accept-garbled', "raise ReportError('garbled ERT protocol', output, evidence()) from error", "yield {'event': 'done'}, None\n                continue", 'Parser.test_absent_truncated_and_garbled_reports'),
    ('accept-zero', '    if not names:', '    if False:', 'Parser.test_zero_registered_is_not_success'),
    ('ignore-death', "    names = None", "    returncode = 0 if returncode < 0 else returncode\n    names = None", 'Parser.test_death_even_with_complete_output'),
    ('ignore-status', "require(returncode == int(unexpected > 0),", 'require(True,', 'Parser.test_exit_status_must_match_unexpected_results'),
    ('missing-done', 'require(done and names is not None and native_summary is not None,', 'require(names is not None and native_summary is not None,', 'Parser.test_absent_truncated_and_garbled_reports'),
    ('ignore-native-total', 'require(total == len(results),', 'require(True,', 'Parser.test_missing_row_and_summary_mismatch'),
    ('ignore-native-counts', 'require((expected, unexpected, skipped) == (actual_expected, actual_unexpected, actual_skipped),', 'require(True,', 'Parser.test_missing_row_and_summary_mismatch'),
    ('accept-unknown-outcome', "row.get('outcome') in ('passed', 'failed', 'skipped', 'quit')", 'True', 'Parser.test_invalid_row_types_and_unknown_outcome'),
    ('expected-failure-is-pass', "passed=sum(row['outcome'] == 'passed' for row in results.values())", "passed=sum(row['as_expected'] for row in results.values())", 'Parser.test_expected_failure_and_skip_are_raw_outcomes',
     'ERT-RAW-OUTCOMES: expected failure must not become pass'),
    ('identity-count-only', ' and name == names[len(started)]', '', 'Parser.test_registered_identity_mismatch'),
    ('ignore-start', "require(started and name == started[-1] and len(started) == len(results) + 1,", 'require(True,', 'Parser.test_starts_are_required_once_and_in_order'),
    ('missing-absence-audit', "vacuous = row.get('vacuous_void_function')", "vacuous = row.get('vacuous_void_function', [])", 'Parser.test_missing_absence_audit_is_not_empty_evidence'),
    ('accept-short-run', 'require(set(results) == set(started) == set(names),', 'require(True,',
     'Parser.test_short_summary_cannot_hide_missing_selected_tests'),
    ('trust-empty-marker', "require(kind == ('done' if names else 'empty'), 'completion differs from inventory')",
     "if kind == 'empty':\n                    raise EmptySelection('filtered', output, evidence())",
     'Parser.test_nonempty_selection_cannot_end_as_empty', 'incomplete run classified as filtered'),
    ('empty-before-completion', 'names = _inventory(row, require)',
     "names = _inventory(row, require)\n                if not names:\n                    raise EmptySelection('filtered', output)",
     'Parser.test_only_completed_zero_runs_are_empty', 'incomplete run classified as filtered'),
    ('empty-before-status', 'summary = _summary(native_summary, results, returncode, require)',
     "if not names:\n        raise EmptySelection('filtered', output)\n    summary = _summary(native_summary, results, returncode, require)",
     'Parser.test_only_completed_zero_runs_are_empty', 'incomplete run classified as filtered'),
    ('lose-partial-evidence', "raise ReportError('garbled ERT protocol', output, evidence())",
     "raise ReportError('garbled ERT protocol', output)",
     'Parser.test_partial_execution_evidence_survives_death', 'lost partial execution evidence'),
    ('credit-invalid-result', "if 'defined_here' in row:", "results[name] = result\n    if 'defined_here' in row:",
     'Parser.test_suite_ownership_is_optional_and_boolean', 'invalid ownership credited a result'),
]
interruption = 'ModuleERT.test_interrupted_run_keeps_started_files_and_no_success_summary'
runner_mutants = [
    ('ignore-incomplete-file', "status='incomplete', reason=str(error)", "status='empty', reason=None",
     'ModuleERT.test_passing_sibling_cannot_hide_clean_early_exit', 'passing sibling hid an incomplete report'),
    ('drop-interrupted-log', 'if result is not None:', 'if result is not None and not interrupted():',
     interruption, 'interrupted suite lost its log'),
    ('report-queued-suite', '        return NOT_STARTED', '        log.touch()\n        return None',
     'ModuleERT.test_interruption_during_suite_setup_leaves_no_result_or_log',
     'queued suite reported after interruption'),
    ('summarize-interrupted', '    if interrupted():\n        return 1\n', '',
     interruption, 'interrupted run printed completion'),
    ('swallow-signal', 'return 128 + caught', 'return status',
     interruption, 'interruption lost signal status'),
]


def mutate(source, name, old, new):
    if source.count(old) != 1:
        raise ValueError(f'{name}: expected one mutation site, found {source.count(old)}')
    mutated = source.replace(old, new)
    if name == 'ignore-death':
        mutated = mutated.replace('returncode in (0, 1)', '(returncode in (0, 1) or returncode < 0)')
    if name == 'identity-count-only':
        mutated = mutated.replace('set(results) == set(started) == set(names)', 'len(results) == len(started) == len(names)')
    if name == 'ignore-start':
        mutated = mutated.replace('set(results) == set(started) == set(names)', 'set(results) == set(names)')
    return mutated


def run(tests, name, keys):
    suite = unittest.defaultTestLoader.loadTestsFromNames(keys, tests)
    stream = io.StringIO()
    result = unittest.TextTestRunner(stream=stream, verbosity=2).run(suite)
    (OUT / (name + '.txt')).write_text(stream.getvalue())
    return result


def baseline(tests, name, cases):
    keys = sorted({case[3] for case in cases})
    result = run(tests, name, keys)
    if not result.wasSuccessful() or result.testsRun != len(keys) or result.skipped:
        raise SystemExit(f'failed baseline: {OUT / (name + ".txt")}')


def replay(tests, name, key, message='invalid ERT report accepted'):
    result = run(tests, name, [key])
    killed = (result.testsRun == 1 and not result.errors and bool(result.failures)
              and all(message in trace.partition('AssertionError: ')[2]
                      for _, trace in result.failures))
    return dict(mutant=name, assertion=key, killed_by_assertion=killed,
                failures=len(result.failures), errors=len(result.errors))


def replay_runner():
    # The CLI resolves its imports and Lisp from its own location.
    with tempfile.TemporaryDirectory(dir=OUT) as directory:
        root = pathlib.Path(directory).resolve()
        (root / 'tools').mkdir()
        for path in ('tools/lib', 'test', 'lisp'):
            (root / path).symlink_to(ROOT / path)
        test_module_ert.ROOT = root
        runner = root / 'tools/test-ert'
        original = (ROOT / 'tools/test-ert').read_text()
        runner.write_text(original)
        baseline(test_module_ert, 'runner-baseline', runner_mutants)
        for name, old, new, key, message in runner_mutants:
            runner.write_text(mutate(original, name, old, new))
            yield replay(test_module_ert, name, key, message)


gnu_oracle.require()
baseline(test_ert_report, 'parser-baseline', mutants)
rows = []
for name, old, new, key, *message in mutants:
    module = type(sys)('ert_report_mutant')
    exec(compile(mutate(source, name, old, new), str(OUT / (name + '.py')), 'exec'), module.__dict__)
    test_ert_report.ert_report = module
    rows.append(replay(test_ert_report, name, key, *message))
rows.extend(replay_runner())
(OUT / 'mutants.json').write_text(json.dumps(rows, indent=2) + '\n')
print(json.dumps(rows, indent=2))
if not all(row['killed_by_assertion'] for row in rows):
    raise SystemExit('Not all mutations were caught by the expected assertions')
