"""scaling_live.py's pure parts: exponents, verdicts, overrides and parsing."""
import argparse
import itertools
import math
from pathlib import Path
import sys
import tempfile
import threading
import unittest
from unittest import mock

import scaling_live as s

PROBE = {'name': 'p', 'n': 100, 'k': 4, 'budget': 1.25, 'known': None, 'gui': False, 'steps': 1, 'stack': False,
         'idle': False}


def row(work_n, work_kn, **probe):
    return s.verdict({**PROBE, **probe}, {'instructions': work_n}, {'instructions': work_kn})


class Exponent(unittest.TestCase):
    def test_linear_nlogn_and_quadratic(self):
        self.assertAlmostEqual(s.exponent(10**7, 4 * 10**7, 4), 1.0)
        self.assertAlmostEqual(s.exponent(10**7, 16 * 10**7, 4), 2.0)
        n = 500
        nlogn = (4 * n * math.log(4 * n)) / (n * math.log(n))
        self.assertLess(s.exponent(10**7, nlogn * 10**7, 4), s.DEFAULT_BUDGET)


class Verdict(unittest.TestCase):
    def test_within_budget_passes(self):
        self.assertEqual(row(10**7, 4 * 10**7)['status'], 'PASS')

    def test_quadratic_fails_with_its_exponent(self):
        r = row(10**7, 16 * 10**7)
        self.assertEqual((r['status'], r['exponent']), ('FAIL', 2.0))
        self.assertIn('over budget', r['reason'])

    def test_a_known_debt_reports_known_not_fail(self):
        r = row(10**7, 16 * 10**7, known='tickets.md#x')
        self.assertEqual(r['status'], 'KNOWN')
        self.assertEqual(s.overall([r]), 'PASS')

    def test_a_known_probe_within_budget_says_its_override_can_go(self):
        r = row(10**7, 4 * 10**7, known='tickets.md#x')
        self.assertEqual(r['status'], 'PASS')
        self.assertIn('override can go', r['reason'])

    def test_a_probe_budget_overrides_the_default(self):
        self.assertEqual(row(10**7, 2 * 10**7, budget=0.25)['status'], 'FAIL')

    def test_no_counter_and_tiny_bodies_are_refused(self):
        self.assertIn('no instruction counter', row(None, 10**7)['reason'])
        self.assertIn('under', row(10, 40)['reason'])
        self.assertEqual(row(10, 40)['status'], 'FAIL')

    def test_stack_spread_fails_even_a_known_probe(self):
        probe = {**PROBE, 'stack': True, 'known': 'ticket'}
        flat = s.verdict(probe, {'instructions': 10**7}, {'instructions': 4 * 10**7, 'stack': [8 << 20] * 5})
        deep = s.verdict(probe, {'instructions': 10**7}, {'instructions': 4 * 10**7,
                                                          'stack': [8 << 20, 6 << 20, 4 << 20]})
        self.assertEqual((flat['status'], flat['stack_growth']), ('PASS', 0))
        self.assertEqual(deep['status'], 'FAIL')
        self.assertIn('native stack', deep['reason'])

    def test_bytes_gate_requires_equal_positive_reads_even_with_known(self):
        probe = {**PROBE, 'bytes': True, 'slope': 20.0, 'known': 'ticket'}
        same = s.verdict(probe, {'instructions': 10**7, 'bytes': 524288}, {'instructions': 10**7, 'bytes': 524288})
        grew = s.verdict(probe, {'instructions': 10**7, 'bytes': 524288}, {'instructions': 10**7, 'bytes': 1048576})
        none = s.verdict(probe, {'instructions': 10**7, 'bytes': None}, {'instructions': 10**7, 'bytes': 524288})
        self.assertEqual((same['status'], same['bytes_n'], same['bytes_kn']), ('PASS', 524288, 524288))
        self.assertIn('bytes 524288 vs 524288', s.table([same]))
        self.assertEqual(grew['status'], 'FAIL')
        self.assertIn('bytes read grew from 524288 at N to 1048576 at K*N', grew['reason'])
        self.assertEqual(none['status'], 'FAIL')
        self.assertIn('no bytes read recorded', none['reason'])
        self.assertTrue(s.probe_entry({'name': 'a', 'n': 3, 'bytes': True})['bytes'])
        self.assertFalse(s.probe_entry({'name': 'a', 'n': 3})['bytes'])

    def test_idle_steps_set_aside_for_a_paint_are_on_the_row(self):
        probe = {**PROBE, 'gui': True, 'idle': True}
        r = s.verdict(probe, {'instructions': 10**7, 'disturbed': 1}, {'instructions': 10**7, 'disturbed': 0})
        self.assertEqual((r['status'], r['disturbed']), ('PASS', 1))
        self.assertIn('1 idle steps set aside for a paint', s.table([r]))
        self.assertNotIn('disturbed', row(10**7, 4 * 10**7))
        self.assertIn('no instruction counter', s.verdict(probe, {'instructions': None, 'disturbed': 0}, {'instructions': 10**7})['reason'])

    def test_a_size_counts_the_median_of_its_heap_offsets(self):
        runs = [{'instructions': 30}, {'instructions': 10}, {'instructions': 20}]
        self.assertEqual(s.median_run(runs), {'instructions': 20})
        self.assertEqual(s.median_run([{'instructions': 5}, {'instructions': None}]), {'instructions': None})
        self.assertEqual(len(s.HEAP_OFFSETS) % 2, 1)

    def test_overall_needs_rows(self):
        self.assertEqual(s.overall([]), 'FAIL')


class BatchSessions(unittest.TestCase):
    PROBE = {'name': 'a', 'n': 100, 'k': 4, 'budget': 1.25, 'gui': False, 'steps': 1}

    def run_probe(self, work, **probe):
        """The row of a probe whose session at N and OFFSET counts WORK(n, offset), and its sessions."""
        ran = []

        def session(probe, n, offset):
            ran.append((n, offset))
            return {'instructions': work(n, offset)}
        rows = s.run_batch_probes(session, [{**self.PROBE, **probe}], 2)
        return rows['a'], sorted(ran)

    ALL = [(n, offset) for n in (100, 400) for offset in s.HEAP_OFFSETS]

    def test_a_probe_s_sessions_run_side_by_side_and_each_size_keeps_its_median(self):
        together = threading.Barrier(2 * len(s.HEAP_OFFSETS), timeout=30)

        def session(probe, n, offset):
            together.wait()  # broken unless every session of the one probe is under way at once
            return {'instructions': n * 100_000 + (offset == 1000)}
        rows = s.run_batch_probes(session, [{**self.PROBE, 'slope': 200_000}], 2 * len(s.HEAP_OFFSETS))
        self.assertEqual((rows['a']['work_n'], rows['a']['work_kn'], rows['a']['status']), (10_000_000, 40_000_000, 'PASS'))

    def test_an_exponent_well_within_budget_needs_one_offset(self):
        row, ran = self.run_probe(lambda n, offset: n * 100_000)
        self.assertEqual((row['status'], ran), ('PASS', [(100, 0), (400, 0)]))
        self.assertEqual(self.run_probe(lambda n, offset: 10**7, budget=0.15)[1], [(100, 0), (400, 0)])
        self.assertEqual(self.run_probe(lambda n, offset: 10**7, budget=0.09)[1], self.ALL)

    def test_quadratic_work_fails_after_every_offset(self):
        row, ran = self.run_probe(lambda n, offset: n * n * 1000)
        self.assertEqual((row['status'], row['exponent'], ran), ('FAIL', 2.0, self.ALL))
        row, ran = self.run_probe(lambda n, offset: n * n * 1000, known='tickets.md#x')
        self.assertEqual((row['status'], ran), ('KNOWN', self.ALL))

    def test_one_offset_over_budget_is_corrected_by_the_median(self):
        row, ran = self.run_probe(lambda n, offset: n * 100_000 * (2 if (n, offset) == (400, 0) else 1))
        self.assertEqual((row['status'], row['exponent'], ran), ('PASS', 1.0, self.ALL))

    def test_an_exponent_just_within_budget_is_confirmed(self):
        # The first offset says 1.17, the other two 1.3: over budget.
        row, ran = self.run_probe(lambda n, offset: round(10**7 * (n / 100) ** (1.3 if offset else 1.17)))
        self.assertEqual((row['status'], row['exponent'], ran), ('FAIL', 1.3, self.ALL))
        # Unrounded 1.1504 rounds to 1.150, yet sits at/above budget - CONFIRM_BAND (1.15): must confirm.
        row, ran = self.run_probe(lambda n, offset: round(10**7 * (n / 100) ** (1.3 if offset else 1.1504)))
        self.assertEqual((row['status'], row['exponent'], ran), ('FAIL', 1.3, self.ALL))
        # Exact boundary budget - CONFIRM_BAND (1.15) is also confirmed.
        row, ran = self.run_probe(lambda n, offset: round(10**7 * (n / 100) ** (1.3 if offset else 1.15)))
        self.assertEqual((row['status'], row['exponent'], ran), ('FAIL', 1.3, self.ALL))
        self.assertEqual(self.run_probe(lambda n, offset: round(10**7 * (n / 100) ** 1.14))[1], [(100, 0), (400, 0)])

    def test_a_slope_probe_always_runs_every_offset(self):
        # The first offset alone would read no growth where the median's is over budget.
        row, ran = self.run_probe(lambda n, offset: 10**7 + (4 * n if offset else 0), slope=3.0)
        self.assertEqual((row['status'], row['slope'], ran), ('FAIL', 4.0, self.ALL))

    def test_a_refused_session_fails_its_probe_alone(self):
        def session(probe, n, offset):
            if probe['name'] == 'a' and n == 400:
                raise s.Refused('hung')
            return {'instructions': n * 100_000}
        rows = s.run_batch_probes(session, [self.PROBE, {**self.PROBE, 'name': 'b'}], 2)
        self.assertEqual((rows['a']['status'], rows['a']['reason'], rows['b']['status']), ('FAIL', 'hung', 'PASS'))


class Shards(unittest.TestCase):
    def test_the_shards_of_the_probe_files_hold_each_probe_once(self):
        names = [path.stem for path in (s.HERE / 'scaling/probes').glob('*.el')]
        probes = [{'name': name} for name in names]
        shards = [[p['name'] for p in s.sharded(probes, s.shard_of(f'{i}/4'))] for i in range(4)]
        self.assertEqual(sorted(sum(shards, [])), sorted(names))
        self.assertLessEqual(max(map(len, shards)) - min(map(len, shards)), 1)
        self.assertEqual(s.sharded(probes[::-1], (1, 4)), s.sharded(probes, (1, 4)))
        for subsystem in ('agent-', 'gc-'):
            counts = [sum(name.startswith(subsystem) for name in shard) for shard in shards]
            self.assertLessEqual(max(counts) - min(counts), 1, subsystem)

    def test_a_shard_outside_its_count_is_refused(self):
        for text in ('4/4', '-1/4', '1', '1/', '/4', 'a/4', '0/0'):
            with self.subTest(text), self.assertRaises(argparse.ArgumentTypeError):
                s.shard_of(text)


class Parsing(unittest.TestCase):
    def test_scaling_lines_and_probe_entries(self):
        text = 'noise\nSCALING {"name":"a","n":3,"k":4,"budget":1.25,"known":null,"gui":false,"steps":1,"stack":true}\n'
        (raw,) = s.scaling_lines(text)
        probe = s.probe_entry(raw)
        self.assertEqual((probe['name'], probe['n'], probe['known'], probe['stack'], probe['gui'], probe['idle']),
                         ('a', 3, None, True, False, False))

    def test_every_step_paints_and_a_tenth_of_idle_steps_may(self):
        painting, idle = {**PROBE, 'steps': 2}, {**PROBE, 'steps': 10, 'idle': True}
        self.assertIsNone(s.paints_problem(painting, [1, 2]))
        self.assertIn('[1, 0]', s.paints_problem(painting, [1, 0]))
        self.assertIn('[1]', s.paints_problem(painting, [1]))
        self.assertIsNone(s.paints_problem(idle, [0] * 10))
        self.assertIsNone(s.paints_problem(idle, [0] * 9 + [1]))
        self.assertIn('10 idle steps: [0, 0, 0, 0, 0, 0, 0, 0, 2, 1]', s.paints_problem(idle, [0] * 8 + [2, 1]))
        self.assertIn('idle steps: [0]', s.paints_problem(idle, [0]))

    def test_idle_work_is_the_unpainted_steps_scaled_to_all(self):
        self.assertEqual(s.idle_work([100, 100, 100, 100], [0, 0, 0, 0]), (400, 0))
        # The painted step's 900 is no idle work: the three others stand for four.
        self.assertEqual(s.idle_work([100, 900, 100, 100], [0, 1, 0, 0]), (400, 1))
        self.assertEqual(s.idle_work([100, None], [0, 0]), (None, 0))
        self.assertEqual(s.idle_work([100, 100], [1, 1]), (None, 2))

    def test_step_paints_counts_each_steps_submitted_paints_before_the_next_mark(self):
        text = '\n'.join(['{"diagnostic":"paint-submitted","presentation":1}', '{"scaling":"start"}',
                          '{"scaling":"step","i":0}', 'noise', '{"diagnostic":"paint-submitted","presentation":2}',
                          '{"diagnostic":"paint","presentation":1}',
                          '{"scaling":"step","i":1}', '{"diagnostic":"paint","presentation":2}',
                          '{"scaling":"step","i":2}', '{"diagnostic":"paint-submitted","presentation":3}',
                          '{"scaling":"end"}', '{"diagnostic":"paint-submitted","presentation":4}'])
        self.assertEqual(s.step_paints(text), [1, 0, 1])

    def test_a_mark_opens_its_own_line_after_another_writers_unended_one(self):
        # `scaling--mark' writes a newline first: a report another writer
        # left unended (its newline still to come) does not take the mark in.
        text = '\n'.join(['{"scaling":"start"}', '{"scaling":"step","i":0}', '{"diagnostic":"paint-submitted","presentation":1}',
                          'romacs-stall: {"ms":1362}', '{"scaling":"step","i":1}', '',
                          '{"diagnostic":"paint-submitted","presentation":2}', '{"scaling":"end"}'])
        self.assertEqual(s.step_paints(text), [1, 1])

    def test_a_slope_probe_is_held_by_its_slope_not_its_exponent(self):
        # 10 M of fixed work and 2 instructions per unit of N a step, 4 steps
        # at N 100 and 400: the exponent says it grows, the slope that it is
        # within 3 a unit.
        flat = row(10**7 + 2 * 100 * 4, 10**7 + 2 * 400 * 4, slope=3.0, steps=4, gui=True, budget=0.0)
        self.assertEqual((flat['status'], flat['slope'], flat['slope_budget']), ('PASS', 2.0, 3.0))
        steep = row(10**7, 10**7 + 5 * 300 * 4, slope=3.0, steps=4, gui=True)
        self.assertEqual(steep['status'], 'FAIL')
        self.assertIn('slope 5.0 over budget 3.0', steep['reason'])
        self.assertEqual(row(10**7, 10**7 + 5 * 300 * 4, slope=3.0, steps=4, gui=True, known='tickets.md#y')['status'], 'KNOWN')
        # A batch body runs once, whatever its :steps.
        self.assertEqual(row(10**7, 10**7 + 2 * 300, slope=3.0, steps=4)['slope'], 2.0)
        self.assertNotIn('slope', row(10**7, 4 * 10**7))
        text = s.table([flat])
        self.assertIn('| slope 3.0 | PASS', text)
        self.assertIn('slope 2.0 a unit of N a step', text)
        entry = s.probe_entry({'name': 'a', 'n': 3, 'slope': 2})
        self.assertEqual((entry['slope'], s.probe_entry({'name': 'a', 'n': 3})['slope']), (2.0, None))

    def test_table_names_status_and_reason(self):
        text = s.table([row(10**7, 16 * 10**7, known='tickets.md#x')])
        self.assertIn('KNOWN', text)
        self.assertIn('known: tickets.md#x', text)



class Bounded(unittest.TestCase):
    """A session is bounded by CPU, which load does not spend; wall time only
    ends one that waits without working."""
    def test_a_session_that_ends_returns_its_output(self):
        done = s.bounded('quick', [sys.executable, '-c', 'print("SCALING {}")'], 5)
        self.assertEqual(done.stdout.strip(), 'SCALING {}')

    def test_a_session_that_keeps_computing_is_refused_by_its_cpu_bound(self):
        with self.assertRaisesRegex(s.Refused, r'spin: used its 1s of CPU'):
            s.bounded('spin', [sys.executable, '-c', 'while True: pass'], 1)

    def test_a_session_past_its_hard_limit_says_so(self):
        ignore = 'import signal; signal.signal(signal.SIGXCPU, signal.SIG_IGN)\nwhile True: pass'
        with self.assertRaisesRegex(s.Refused, r'ignore: killed \(SIGKILL\) under a CPU limit of 1s, hard 2s'):
            s.bounded('ignore', [sys.executable, '-c', ignore], 1)

    def test_a_session_that_waits_without_working_is_refused_by_the_wall_clock(self):
        with self.assertRaisesRegex(s.Refused, r'sleep: no end after 2s, within 1s of CPU: hung'):
            s.bounded('sleep', [sys.executable, '-c', 'import time; time.sleep(60)'], 0.2)

class SessionResult(unittest.TestCase):
    """A GUI session's error ends it at once: what it wrote says why."""
    def test_a_lisp_error_is_the_reason(self):
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory) / 'p-3.json'
            out.write_text('{"error": "Wrong type argument: windowp, nil"}')
            with self.assertRaisesRegex(s.Refused, r'^p-3: Lisp error: Wrong type argument: windowp, nil$'):
                s.session_result('p-3', 1, out, 'paint noise')

    def test_a_count_is_returned_and_a_silent_failure_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory) / 'p-3.json'
            with self.assertRaisesRegex(s.Refused, r'^p-3: exit 1: tail$'):
                s.session_result('p-3', 1, out, 'tail')
            out.write_text('{"name": "p", "n"')
            with self.assertRaisesRegex(s.Refused, r'^p-3: exit -9: killed$'):
                s.session_result('p-3', -9, out, 'killed')
            out.write_text('{"name": "p", "n": 3, "instructions": 7}')
            self.assertEqual(s.session_result('p-3', 0, out, '')['instructions'], 7)


class Home(unittest.TestCase):
    def test_a_session_leaves_nothing_to_the_next(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory) / 'home-0'
            s.make_home(home)
            (home / 'tmp/big.jsonl').write_text('x')
            (home / 'state/romacs').mkdir()
            s.empty_home(home)
            self.assertEqual(sorted(p.name for p in home.rglob('*')), ['cache', 'config', 'data', 'run', 'state', 'tmp'])

    def test_cleanup_failure_propagates_and_never_reuses_dirty_home(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            counter = itertools.count()
            seen = []

            def fake_batch(binary, own, form, timeout, **kw):
                seen.append(own)
                (own / 'tmp/dirty').write_text('x')
                return [{'instructions': 10**7}]

            with mock.patch.object(s, 'batch', side_effect=fake_batch), \
                 mock.patch.object(s.shutil, 'rmtree', side_effect=OSError('busy')):
                with self.assertRaisesRegex(OSError, 'busy'):
                    s.run_in_session_home(root, counter, Path('bin'), root / 'store', 5, PROBE, 10, 0)
            with mock.patch.object(s, 'batch', side_effect=fake_batch):
                s.run_in_session_home(root, counter, Path('bin'), root / 'store', 5, PROBE, 10, 0)
            self.assertEqual(len(seen), 2)
            self.assertNotEqual(seen[0], seen[1])
            self.assertTrue((seen[0] / 'tmp/dirty').exists())
            self.assertFalse(seen[1].exists())

    def test_gui_world_preparation_runs_after_batch_probes(self):
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory) / 'out'
            order = []
            probes = [{'name': 'b', 'n': 10, 'k': 4, 'budget': 1.25, 'gui': False},
                      {'name': 'g', 'n': 10, 'k': 4, 'budget': 1.25, 'gui': True}]

            def fake_prepare(binary, home, timeout, store=None, gui=True):
                order.append(('prepare', gui, home.name))

            def fake_batch(binary, home, form, timeout, **kw):
                if form == '(scaling-list)':
                    return probes
                order.append(('batch', home.name))
                return [{'instructions': 10**7}]

            def fake_gui(binary, homes, gui_probes, timeout):
                order.append(('gui', [h.name for h in homes]))
                return {'g': {'name': 'g', 'n': 10, 'k': 4, 'budget': 1.25, 'known': None, 'gui': True, 'status': 'PASS'}}

            argv = ['scaling_live.py', '--binary', '/bin/true', '--output', str(out), '--mode', 'all', '--jobs', '2']
            with mock.patch.object(sys, 'argv', argv), \
                 mock.patch.object(s, 'prepare', side_effect=fake_prepare), \
                 mock.patch.object(s, 'batch', side_effect=fake_batch), \
                 mock.patch.object(s, 'run_gui_probes', side_effect=fake_gui):
                self.assertEqual(s.main(), 0)
            batch_idx = max(i for i, item in enumerate(order) if item[0] == 'batch')
            gui_prep_idx = order.index(('prepare', True, 'home-0'))
            gui_run_idx = order.index(('gui', ['home-0']))
            self.assertLess(batch_idx, gui_prep_idx)
            self.assertLess(gui_prep_idx, gui_run_idx)


class World(unittest.TestCase):
    """A measured session runs from its HOME's batch world: one that fell
    back to source, which a session tells only with its diagnostics on, is
    refused rather than measured."""
    def stub(self, directory):
        binary = Path(directory) / 'romacs'
        binary.write_text('#!/bin/sh\n'
                          'if [ "$ROMACS_DIAGNOSTICS" = 1 ]; then\n'
                          '  echo \'romacs-world: {"mode":"source","reason":"stale"}\' >&2\n'
                          'fi\n'
                          'echo \'SCALING {"instructions": 1}\'\n')
        binary.chmod(0o755)
        return binary

    def test_a_measured_session_from_source_is_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            binary, home = self.stub(directory), Path(directory)
            with self.assertRaisesRegex(s.Refused, r'ran from source, not its world'):
                s.batch(binary, home, '(scaling-run (quote p) 1)', 5, world=True)

    def test_an_unmeasured_session_may_run_from_source(self):
        with tempfile.TemporaryDirectory() as directory:
            binary, home = self.stub(directory), Path(directory)
            self.assertEqual(s.batch(binary, home, '(scaling-list)', 5), [{'instructions': 1}])


if __name__ == '__main__':
    unittest.main()
