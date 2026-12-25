"""The ERT report parser; runnable without the Rust runner."""
import inspect
import json
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / 'lib'))
import ert_report


def event(kind, **fields):
    if kind == 'result':
        fields.setdefault('vacuous_void_function', [])
    return 'ERT-SCOREBOARD ' + json.dumps(dict(event=kind, **fields)) + '\n'


def report(rows=None):
    rows = rows if rows is not None else [('a', 'passed', True)]
    skipped = sum(outcome == 'skipped' for _, outcome, _ in rows)
    expected = sum(ok and outcome != 'skipped' for _, outcome, ok in rows)
    unexpected = len(rows) - expected - skipped
    return (event('selected', names=[name for name, _, _ in rows])
            + ''.join(event('started', test=name)
                      + event('result', test=name, outcome=outcome, as_expected=ok)
                      for name, outcome, ok in rows)
            + f'Ran {len(rows)} tests, {expected} results as expected, {unexpected} unexpected'
              + (f', {skipped} skipped' if skipped else '') + ' (date, 0.001 sec)\n'
            + event('done'))


class Parser(unittest.TestCase):
    def test_missing_absence_audit_is_not_empty_evidence(self):
        self.rejects(report().replace(', "vacuous_void_function": []', ''))

    def rejects(self, text, rc=0):
        message = f'{inspect.stack()[1].function}: invalid ERT report accepted'
        with self.assertRaises(ert_report.ReportError, msg=message) as caught:
            ert_report.parse_report(text, rc)
        self.assertEqual(caught.exception.output, text)
        self.assertNotIsInstance(caught.exception, ert_report.EmptySelection,
                                 'incomplete run classified as filtered')
        return caught.exception.evidence

    def test_suite_ownership_is_optional_and_boolean(self):
        def marked(value):
            return report().replace('"outcome":', f'"defined_here": {value}, "outcome":')
        self.assertNotIn('defined_here', ert_report.parse_report(report(), 0)['results']['a'])
        self.assertIs(ert_report.parse_report(marked('false'), 0)['results']['a']['defined_here'], False)
        timed = lambda value: report().replace('"outcome":', f'"cpu": {value}, "outcome":')
        self.assertEqual(ert_report.parse_report(timed('1.5'), 0)['results']['a']['cpu'], 1.5)
        self.rejects(timed('"1.5"'))
        evidence = self.rejects(marked('1'))
        self.assertEqual(evidence['terminal'], [], 'invalid ownership credited a result')
        self.assertEqual(evidence['results'], {})

    def test_valid_report(self):
        value = ert_report.parse_report(report(), 0)
        self.assertEqual(value['results'], {'a': {'outcome': 'passed', 'as_expected': True}})
        self.assertEqual(value['summary'], dict(passed=1, failed=0, skipped=0, total=1))
        self.assertEqual(value['registered'], 1)
        self.assertEqual(value['execution'], dict(selected=1, started=1, terminal=1))
        self.assertEqual(value['selected'], ['a'])
        self.assertEqual(value['started'], ['a'])
        self.assertEqual(value['terminal'], ['a'])
        self.assertIs(value['complete'], True)

    def test_expected_failure_and_skip_are_raw_outcomes(self):
        value = ert_report.parse_report(report([('xfail', 'failed', True), ('skip', 'skipped', False)]), 0)
        self.assertEqual(value['summary'], dict(passed=0, failed=1, skipped=1, total=2),
                         'ERT-RAW-OUTCOMES: expected failure must not become pass')
        self.assertTrue(value['results']['xfail']['as_expected'])

    def test_completed_unexpected_failure_is_valid(self):
        self.assertEqual(ert_report.parse_report(report([('bad', 'failed', False)]), 1)['summary']['failed'], 1)

    def test_zero_registered_is_not_success(self):
        self.rejects(report([]))
        empty = report([]).replace(event('done'), event('empty'))
        with self.assertRaises(ert_report.EmptySelection, msg='invalid ERT report accepted') as caught:
            ert_report.parse_report(empty, 0)
        self.assertEqual(caught.exception.output, empty)

    def test_nonempty_selection_cannot_end_as_empty(self):
        self.rejects(report().replace(event('done'), event('empty')))

    def test_only_completed_zero_runs_are_empty(self):
        empty = report([]).replace(event('done'), event('empty'))
        for text, status in [(empty.split('Ran ')[0], 0), (empty.split(event('empty'))[0], 0),
                             (empty, -9), (empty, 1),
                             (empty.replace('Ran 0', 'Aborted: Ran 0'), 0)]:
            with self.subTest(text=text, status=status):
                self.rejects(text, status)

    def test_short_summary_cannot_hide_missing_selected_tests(self):
        partial = report().replace('["a"]', '["a", "b"]')
        self.rejects(partial)
        self.rejects(partial.replace('Ran 1', event('started', test='b') + 'Ran 1'))

    def test_death_even_with_complete_output(self):
        self.rejects(report(), -9)

    def test_partial_execution_evidence_survives_death(self):
        text = (event('selected', names=['a', 'b'])
                + event('started', test='a')
                + event('result', test='a', outcome='passed', as_expected=True)
                + event('started', test='b'))
        for suffix, status in [('', -9), ('', 0), ('ERT-SCOREBOARD {"event":"result",', 0)]:
            with self.subTest(suffix=suffix, status=status):
                evidence = self.rejects(text + suffix, status)
                self.assertEqual(evidence['execution'], dict(selected=2, started=2, terminal=1),
                                 'lost partial execution evidence')
                self.assertEqual(evidence['terminal'], ['a'])
                self.assertFalse(evidence['complete'])

    def test_starts_are_required_once_and_in_order(self):
        start = event('started', test='a')
        self.rejects(report().replace(start, ''))
        self.rejects(report().replace(start, start * 2))
        self.rejects(report().replace(start, event('started', test='b')))
        self.rejects(start + report())
        self.rejects(report().replace(event('done'), start + event('done')))
        second = report([('a', 'passed', True), ('b', 'passed', True)])
        self.rejects(second.replace(event('started', test='b'), '')
                     .replace(start, start + event('started', test='b')))
        self.rejects(second.replace('"names": ["a", "b"]', '"names": ["b", "a"]'))

    def test_exit_status_must_match_unexpected_results(self):
        self.rejects(report(), 1)
        self.rejects(report([('bad', 'failed', False)]), 0)
        self.rejects(report(), 2)

    def test_absent_truncated_and_garbled_reports(self):
        for text in ['', 'random chatter', report().split('Ran ')[0],
                     report().replace(event('done'), ''),
                     report().replace(event('done'), 'ERT-SCOREBOARD {oops}\n'),
                     report().replace('1 results as expected', 'garbage results as expected')]:
            with self.subTest(text=text):
                self.rejects(text)

    def test_registered_identity_mismatch(self):
        self.rejects(report().replace('"test": "a"', '"test": "b"'))

    def test_duplicate_rows_and_inventory(self):
        self.rejects(report() + event('result', test='a', outcome='passed', as_expected=True))
        self.rejects(report([('a', 'passed', True), ('a', 'passed', True)]))
        self.rejects(report().replace(event('done'), event('done') * 2))

    def test_missing_row_and_summary_mismatch(self):
        self.rejects(report().replace(event('result', test='a', outcome='passed', as_expected=True), ''))
        self.rejects(report().replace('Ran 1 tests', 'Ran 2 tests'))
        self.rejects(report().replace('1 results as expected, 0 unexpected', '0 results as expected, 1 unexpected'), 1)

    def test_invalid_row_types_and_unknown_outcome(self):
        for old, new in [('"passed"', '"unknown"'), ('true', '1')]:
            self.rejects(report().replace(old, new))
        self.rejects(report().replace('"names": ["a"]', '"names": "a"'))

    def test_protocol_order_and_duplicate_summary(self):
        self.rejects(event('done') + report())
        self.rejects(report() + 'Ran 1 tests, 1 results as expected, 0 unexpected (date, 0.1 sec)\n')
        self.rejects(report().replace('Ran 1', 'Aborted: Ran 1'))


if __name__ == '__main__':
    unittest.main()
