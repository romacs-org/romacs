"""A restored selection, dispatch of a real key and the final report are distinct."""
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import restart_profile as profile  # noqa: E402


class Restore(unittest.TestCase):
    window = ['example.el', '/work/example.el', 'emacs-lisp-mode', 1, 59]

    def setUp(self):
        self.engine = Mock(timeout=1)
        self.engine.process.poll.return_value = None

    def measure(self, *answers):
        self.engine.ask.side_effect = answers
        with patch.object(profile, 'proc', return_value=None), patch.object(profile.time, 'time', return_value=101):
            return profile.measure_restore(self.engine, self.window, pressed=100)

    def test_waits_for_selection_then_dispatch_then_completion(self):
        key = [self.window, [102, 300]]
        sent_after = []
        self.engine.keys.side_effect = lambda _: sent_after.append(self.engine.ask.call_count)
        result = self.measure(
            [None, None, None, None],
            [['*scratch*'], None, None, None],
            [self.window, None, None, None],
            [self.window, None, None, None],
            [self.window, key, None, None],
            [self.window, key, [105, 800], None])
        self.engine.keys.assert_called_once_with(profile.K('F12'))
        self.assertEqual(sent_after, [3])
        self.assertEqual(result['key_sent'], 1)
        self.assertEqual(result['first_usable'], 2)
        self.assertEqual(result['first_usable_instructions'], 300)
        self.assertEqual(result['restored'], 5)
        self.assertEqual(result['restored_instructions'], 800)

    def test_completion_can_come_before_the_key(self):
        done = [100.5, None]
        result = self.measure([self.window, None, done, None],
                              [self.window, [self.window, [102, None]], done, None])
        self.assertEqual(result['restored'], .5)
        self.assertEqual(result['first_usable'], 2)
        self.assertIsNone(result['restored_instructions'])

    def test_focus_changed_before_dispatch(self):
        with self.assertRaisesRegex(RuntimeError, 'key handled'):
            self.measure([self.window, None, None, None],
                         [None, [None, [102, 300]], [103, 400], None])

    def test_failed_restore_is_not_completion(self):
        with self.assertRaisesRegex(RuntimeError, 'bad image'):
            self.measure([None, None, [101, 200], 'bad image'])
        self.engine.keys.assert_not_called()

    def test_unverified_hidden_text_fails_the_run(self):
        self.engine.ask.return_value = None
        with self.assertRaisesRegex(RuntimeError, 'hidden unsaved text'):
            profile.hidden_text(self.engine, 1024)


class RestoreReport(unittest.TestCase):
    counted = [':buffers', 22, ':skipped', 1, ':records', 23, ':problems', 1]

    def test_counted_records_with_a_text_error_are_incomplete(self):
        # A :text problem makes warm-restart--keep-p true even when every record is counted.
        with self.assertRaisesRegex(RuntimeError, 'incomplete'):
            profile.checked_restore(self.counted + [':complete', None])

    def test_an_unrelated_problem_does_not_invalidate_the_profile(self):
        report = profile.checked_restore(self.counted + [':complete', 't'])
        self.assertEqual(report['problems'], 1)

    def test_totals_must_still_match(self):
        with self.assertRaisesRegex(RuntimeError, 'account'):
            profile.checked_restore([':buffers', 22, ':skipped', 0, ':records', 21, ':complete', 't'])


if __name__ == '__main__':
    unittest.main()
