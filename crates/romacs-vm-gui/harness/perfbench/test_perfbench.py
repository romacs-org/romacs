#!/usr/bin/env python3
"""Tests for perfbench's measurement math, build/fixture integrity, mail parity,
and README publication guards (without running an engine).

Run: python3 -B -m unittest discover -s crates/romacs-vm-gui/harness/perfbench -p 'test_perfbench*.py'
"""
import contextlib
import hashlib
import io
import json
import os
import re
import select
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

import headline
import perfbench as pb
import readme


def member_row(name, gnu, native, romacs, load=1.0):
    return pb.row(f'elb {name}', 'elb', 'run', gnu, romacs, 3) | {'gnu_native': native, 'load': load}


def results(rows):
    meta = {'started': '20261105T180000Z', 'commit': 'a' * 40, 'fixtures': {'commit': 'b' * 40},
            'runs': 3, 'max_load': 8.0, 'elb_native': True}
    return {'meta': meta, 'skipped': [], 'rows': pb.with_ratios(rows, None)}


def lead_results(*mutators):
    rows = [
        pb.row(readme.SYNTAX_XDISP_TS, 'batch', 'run', {'wall': .256}, {'wall': .00163}, 3),
        pb.row(readme.KEY_XDISP_TS, 'gui', 'run', {'wall': .0428}, {'wall': .0025}, 3),
        pb.row(readme.FONTIFY_XDISP_TS, 'batch', 'run', {'wall': 2.01}, {'wall': .749}, 3),
        pb.row(readme.OPEN_XDISP_TS, 'session', 'run', {'wall': 1.07}, {'wall': .58}, 3),
        pb.row(readme.OPEN_HEADER_TS, 'session', 'run', {'wall': 5.39, 'block': 5.26}, {'wall': 2.59, 'block': .139}, 3),
        pb.row(readme.VC_HISTORY, 'session', 'run', {'wall': 19.0, 'check': '183574 abc'},
               {'wall': 3.0, 'key': .005, 'check': '183574 abc'}, 3),
        pb.row(readme.FINDFILE_FIDO, 'gui', 'run', {'wall': .171}, {'wall': .115}, 3),
        pb.row(readme.FINDFILE_ROMACS, 'gui', 'run', None, {'wall': .00698}, 3),
    ]
    made = results(rows)
    made['meta'].update(header_bytes=15_600_000, history_commits=183574)
    for mutate in mutators:
        mutate(made)
    return made


def make_installation(prefix):
    """Lay out an install prefix with bin/, share/romacs/, and root symlinks."""
    share = prefix / 'share/romacs'
    for tree in ('lisp', 'etc/romacs-runtime-epoch.d', 'assets/fonts'):
        (share / tree).mkdir(parents=True)
    (share / 'lisp/bundled.json').write_text('{}')
    (share / 'etc/romacs-runtime-epoch.d/2026-11-26-perfbench-fixture').write_text('Fixture contract\n')
    (share / 'assets/fonts/a.ttf').write_text('font')
    (prefix / 'bin').mkdir()
    binary = prefix / 'bin/romacs-vm-gui'
    binary.write_text('#!/bin/sh\n'
                      'for tree in lisp etc; do [ -d "$ROMACS_RUNTIME_ROOT/$tree" ] || exit 2; done\n'
                      'echo \'{"files": 1, "source_only": [], "errors": [], "store_bytes": 7}\'\n')
    binary.chmod(0o755)
    for name in ('lisp', 'etc', 'assets'):
        (prefix / name).symlink_to('share/romacs/' + name)
    (prefix / 'romacs-vm-gui').symlink_to('bin/romacs-vm-gui')
    (prefix / 'build.json').write_text(json.dumps({'commit': 'c' * 40}))
    return prefix / 'romacs-vm-gui'


class WorkedPublicationPaths(unittest.TestCase):
    def _table_rows(self, text):
        lines = [line for line in text.splitlines() if line.startswith('|')]
        self.assertGreater(len(lines), 2, 'expected markdown table with header, rule, and data rows')
        split = lambda line: [c.strip() for c in re.split(r'(?<!\\)\|', line)[1:-1]]  # noqa: E731
        headers = split(lines[0])
        rows = {}
        for idx, line in enumerate(lines[1:], start=2):
            cells = split(line)
            self.assertEqual(len(cells), len(headers), f'table line {idx} width {len(cells)} != header {len(headers)}: {line}')
            if idx > 2:
                rows[cells[0]] = dict(zip(headers, cells))
        return headers, rows

    def _assert_table_row(self, text, row_name, expected):
        _, rows = self._table_rows(text)
        self.assertIn(row_name, rows, f'missing row {row_name!r}; present: {sorted(rows)}')
        for col, want in expected.items():
            self.assertEqual(rows[row_name].get(col), want, f'{row_name} [{col}]')

    def test_worked_batch_and_elb_publication_path(self):
        # End-to-end batch/syntax/uncompiled + ELB run from skewed 3-round raw engine output through gate_walls to published tables.
        calls, round_idx = [], {}
        warm_setup = {'gnu': [1900, 1200, 1100], 'romacs': [800, 500, 450], 'neomacs': [1700, 1100, 1000]}
        plain_setup = {'gnu': [700, 400, 350], 'romacs': [350, 200, 180], 'neomacs': [500, 300, 270]}
        syntax_raw = {
            'key': {
                'gnu': [(5100, 1.80), (4200, 1.20), (3900, 1.10)],
                'romacs': [(3500, .70), (2300, .40), (2100, .35)],
                'neomacs': [(4700, 1.30), (3500, .80), (3200, .75)],
            },
            'scan-lists': {
                'gnu': [(4000, 1.40), (3200, 1.00), (3000, .90)],
                'romacs': [(3400, .95), (2500, .60), (2300, .55)],
                'neomacs': [(2900, 1.30), (2100, .90), (1900, .85)],
            },
            'font-lock-ensure': {
                'gnu': [(3100, 2.80), (2400, 2.00), (2200, 1.90)],
                'romacs': [(1800, 1.50), (1200, 1.00), (1100, .90)],
                'neomacs': [(2500, 2.10), (1800, 1.50), (1600, 1.40)],
            },
        }
        elb_setup = {'elc': [1600, 1000, 900], 'eln': [1300, 800, 750], 'store': [800, 500, 450]}
        elb_raw = {
            'alpha': {
                'elc': [(14000, 3.2, 'Window size: 23 x 80\nelb-alpha.el:1:1: Warning: unused\n'),
                        (11000, 2.0, ''), (10500, 1.8, '')],
                'eln': [(7500, .9, ''), (5800, .5, ''), (5500, .45, '')],
                'store': [(7000, 1.9, ''), (5500, 1.0, ''), (5200, .9, '')],
            },
            'beta': {
                'elc': [(26000, 6.0, ''), (21000, 4.0, ''), (20000, 3.8, '')],
                'eln': [(2600, 1.6, ''), (1800, 1.0, ''), (1700, .9, '')],
                'store': [(14000, 3.2, ''), (10500, 2.0, ''), (10000, 1.9, '')],
            },
            'tiny': {
                'elc': [(14000, 1.5, ''), (11000, 1.0, ''), (10500, .9, '')],
                'eln': [(830, .02, ''), (810, .01, ''), (805, .009, '')],
                'store': [(7000, .8, ''), (5500, .5, ''), (5200, .45, '')],
            },
            'floor': {
                'elc': [(14000, 1.5, ''), (11000, 1.0, ''), (10500, .9, '')],
                'eln': [(795, 2e-5, ''), (790, 1e-5, ''), (780, 9e-6, '')],
                'store': [(7000, .8, ''), (5500, .5, ''), (5200, .45, '')],
            },
            'broken': {
                'elc': [(9500, 9.5, ''), (9000, 9.0, ''), (8800, 8.8, '')],
                'eln': [(9500, 9.5, ''), (9000, 9.0, ''), (8800, 8.8, '')],
                'store': [(5500, .1, ''), (5500, .1, 'Error running: (void-function foo)\n'), (5500, .1, '')],
            },
            'voidsym': {
                'elc': [(9500, 9.5, ''), (9000, 9.0, ''), (8800, 8.8, '')],
                'eln': [(9500, 9.5, ''), (9000, 9.0, ''), (8800, 8.8, '')],
                'store': [(5500, .1, "benchmarks/elb-voidsym.el: Error: Symbol's function definition is void: x\n")] * 3,
            },
        }
        entries = list(elb_raw)

        def next_round(key):
            idx = round_idx.get(key, 0)
            round_idx[key] = idx + 1
            return idx

        def once(engine, workload, skip=False, extra=None):
            extra = extra or {}
            if workload == 'syntax':
                calls.append((engine, skip, extra.get('PERFBENCH_OP')))
                if engine == 'romacs' and not skip and sum(1 for c in calls if c[:2] == ('romacs', False)) == 1:
                    return {'instructions': 999_999_999, 'seconds': 9.9, 'check': 11, 'published': 17,
                            'loaded': ['/r/c.el'], 'compiled': {'/r/c.el'}}
                op = extra['PERFBENCH_OP']
                if skip:
                    kind = 'plain' if op == 'font-lock-ensure' else 'warm'
                    instr = (plain_setup if kind == 'plain' else warm_setup)[engine][next_round(('s-skip', engine, kind))]
                    return {'instructions': instr, 'seconds': .01, 'check': None, 'published': 0, 'loaded': [], 'compiled': set()}
                instr, sec = syntax_raw[op][engine][next_round(('s-run', engine, op))]
                return {'instructions': instr, 'seconds': sec, 'check': 11, 'published': 0,
                        'loaded': ['/r/c.el'], 'compiled': {'/r/c.el'}}
            if workload == 'micro':
                return {'instructions': 10 ** 6 if skip else 10 ** 6 + 300 * pb.MICRO_N, 'seconds': 1.0,
                        'loaded': [], 'compiled': set(), 'published': 0}
            if engine == 'neomacs':
                raise pb.Refused('neomacs: no result from elb-prepare')
            mode = extra['PERFBENCH_ELB_MODE']
            if workload == 'elb-prepare':
                return {'check': entries, 'instructions': 100, 'seconds': .1, 'output': '', 'loaded': [], 'compiled': set(), 'published': 0}
            if skip:
                instr = elb_setup[mode][next_round(('e-skip', mode))]
                return {'instructions': instr, 'seconds': .01, 'output': '', 'loaded': [], 'compiled': set(), 'published': 0}
            member = extra['PERFBENCH_ELB_ENTRY']
            instr, sec, out = elb_raw[member][mode][next_round(('e-run', mode, member))]
            return {'instructions': instr, 'seconds': sec, 'output': out, 'loaded': ['/r/e.el'], 'compiled': {'/r/e.el'}, 'published': 0}

        with tempfile.TemporaryDirectory() as directory:
            ctx = type('Ctx', (), {
                'runs': 3, 'cache': Path(directory), 'store': Path('/s'), 'compared': ('gnu', 'romacs', 'neomacs'),
                'attempt': staticmethod(lambda _, f: f()), 'log': staticmethod(lambda *_: None),
                'romacs_note': staticmethod(pb.store_note),
            })()
            batch = pb.Batch.__new__(pb.Batch)
            batch.ctx, batch.setups, batch.warmed, batch.once = ctx, {}, set(), once

            rows = [
                pb.syntax_row(batch, 'key in the middle fileio.c GNU cc-mode (reference)', 'src/fileio.c', 'c-mode', 'key', 'a | b'),
                pb.syntax_row(batch, 'scan-lists fileio.c GNU cc-mode (reference)', 'src/fileio.c', 'c-mode', 'scan-lists', 's'),
                pb.syntax_row(batch, 'font-lock-ensure fileio.c GNU cc-mode (reference)', 'src/fileio.c', 'c-mode', 'font-lock-ensure', 'f'),
            ]
            self.assertEqual(sum(1 for e, sk, _ in calls if e == 'romacs' and sk), 6)
            self.assertEqual(sum(1 for e, sk, _ in calls if e == 'romacs' and not sk), 10)

            uncomp = pb.uncompiled_rows(ctx, batch, {'uncompiled named call'})
            self.assertEqual(uncomp[0]['gnu']['instructions'], 300)
            rows += uncomp

            cols = {c: pb.elb_column(batch, eng, {'PERFBENCH_ELB_MODE': mode}, 3)
                    for c, eng, mode in (('gnu', 'gnu', 'elc'), ('gnu_native', 'gnu', 'eln'),
                                         ('romacs', 'romacs', 'store'), ('neomacs', 'neomacs', 'elc'))}
            elb_members = []
            for m in entries:
                samples = {c: pb.elb_samples(ctx, batch, cols[c], m) for c in cols}
                engines = {c: pb.elb_member(samples[c], cols[c].get('setup')) for c in cols}
                made_m = pb.row(f'elb {m}', 'elb', 'run', engines['gnu'], engines['romacs'], 3, pb.elb_note(engines))
                made_m.update(gnu_native=engines['gnu_native'], neomacs=engines['neomacs'], load=9.0 if m == 'beta' else 1.0)
                elb_members.append(made_m)
            rows += elb_members + [pb.elb_geomean_row(elb_members, list(cols), 3), pb.elb_median_row(elb_members, 3)]

        meta = {
            'started': '20261105T180000Z', 'commit': '1234abcd' + '0' * 32,
            'fixtures': {'commit': '9876fedc' + '0' * 32}, 'runs': 3, 'max_load': 8.0, 'elb_native': True,
            'romacs': '/opt/romacs', 'romacs_sha256': '5' * 64, 'runtime': '/opt/rt', 'gnu': '/opt/gnu',
            'load_start': 1.0, 'load_end': 1.0, 'previous': None, 'romacs_lisp': 'compiled store',
            'install': {'files': 100, 'not_compiled': 3},
            'gnu_build': {'version': '32.0.50', 'commit': 'cafe5555' + '0' * 32, 'package': 'emacs-git 1-1', 'native': True},
            'neomacs': {'version': 'Neomacs 1.2', 'commit': 'beef7777' + '0' * 32},
        }
        # Production order: gate_walls before with_ratios (beta load 9.0 > 8.0 excludes beta's walls -> native wall median 50.00x).
        made = {'meta': meta, 'skipped': [], 'rows': pb.with_ratios(pb.gate_walls(rows, meta['max_load']), None)}
        by_name = {r['row']: r for r in made['rows']}

        self.assertEqual((by_name['key in the middle fileio.c GNU cc-mode (reference)']['romacs']['instructions'],
                          by_name['key in the middle fileio.c GNU cc-mode (reference)']['romacs']['first_use']), (1800, 17))
        self.assertIsNone(by_name['elb floor']['gnu_native']['instructions'])
        self.assertIn('-10', by_name['elb floor']['note'])
        for bad in ('elb broken', 'elb voidsym'):
            self.assertEqual((by_name[bad]['romacs']['instructions'], by_name[bad]['romacs']['wall']), (None, None), bad)
        self.assertIsNone(by_name['elb beta']['wall_ratio'])
        self.assertIsNone(by_name['elb beta']['native_wall_ratio'])
        self.assertEqual(by_name['elb beta']['gnu_native']['wall_refused'], 1.0)
        self.assertAlmostEqual(by_name['elb geometric mean']['gnu']['wall_refused'], 8 ** (1 / 4))
        self.assertAlmostEqual(by_name['elb geometric mean']['romacs']['wall_refused'], .5 ** (1 / 4))
        self.assertNotIn('gnu_native', by_name['elb geometric mean'])
        self.assertEqual(by_name['elb geometric mean']['load'], 9.0)
        self.assertIn('4 of 6', by_name['elb geometric mean']['note'])
        self.assertIn('left out: broken, voidsym', by_name['elb geometric mean']['note'])
        self.assertEqual((by_name['elb median']['native_wall_ratio'], by_name['elb median']['native_instructions_ratio']), (50.0, 10.0))
        self.assertIsNone(by_name['elb median']['neomacs_wall_ratio'])
        self.assertIsNone(by_name['elb median']['neomacs_instructions_ratio'])

        editor = readme.section(made)
        self.assertNotIn('alpha', editor)
        for expected in ('on build `1234abcd`', 'emacs-git 1-1', '`cafe5555`', 'inputs are pinned at `9876fedc`',
                         '97 of the 100 files', '--compile-lisp-tree', 'Neomacs 1.2, commit `beef7777`'):
            self.assertIn(expected, editor)
        self._assert_table_row(editor, 'key in the middle fileio.c GNU cc-mode (reference)', {
            'Per': 'run', 'GNU instructions': '3k', 'Romacs instructions': '1.8k',
            'Romacs/GNU (instructions)': '0.60x', 'GNU time': '1.2 s', 'Romacs time': '400 ms',
            'Romacs/GNU (time)': '0.33x', 'neomacs time': '800 ms',
            'Romacs/neomacs (instructions)': '0.75x', 'Romacs/neomacs (time)': '0.50x',
        })

        elb = readme.elb_section(made)
        self.assertNotIn('key in the middle', elb)
        for expected in ('on build `1234abcd`', '97 of the 100 files', '--compile-lisp-tree'):
            self.assertIn(expected, elb)
        self._assert_table_row(elb, 'alpha', {
            'GNU .elc': '2 s', 'GNU native': '500 ms', 'Romacs': '1 s', 'neomacs': '-',
            'Romacs/GNU .elc (time)': '0.50x', 'Romacs/GNU native (time)': '2.00x',
            'Romacs/GNU .elc (instructions)': '0.50x', 'Romacs/GNU native (instructions)': '1.00x',
            'Romacs/neomacs (time)': '-', 'Romacs/neomacs (instructions)': '-',
        })
        self._assert_table_row(elb, 'beta', {
            'GNU .elc': '-', 'GNU native': '-', 'Romacs': '-',
            'Romacs/GNU .elc (time)': '-', 'Romacs/GNU native (time)': '-',
            'Romacs/GNU .elc (instructions)': '0.50x', 'Romacs/GNU native (instructions)': '10.00x',
        })
        self._assert_table_row(elb, 'median', {
            'Romacs/GNU .elc (time)': '0.50x', 'Romacs/GNU native (time)': '50.00x',
            'Romacs/GNU .elc (instructions)': '0.50x', 'Romacs/GNU native (instructions)': '10.00x',
            'Romacs/neomacs (time)': '-', 'Romacs/neomacs (instructions)': '-',
        })
        no_native = {'meta': {**meta, 'elb_native': False}, 'skipped': [], 'rows': made['rows']}
        self.assertNotIn('GNU native |', readme.elb_section(no_native))
        self.assertIn('built without it', readme.elb_section(no_native))

        hl = readme.headlines(made)
        self.assertIn('Build `1234abcd`', hl)
        self.assertNotIn('geometric mean', hl)
        self.assertIn('| key in the middle fileio.c GNU cc-mode (reference) | GNU | 0.60x | 0.33x | - | `1234abcd` |', hl)
        self.assertIn('| key in the middle fileio.c GNU cc-mode (reference) | neomacs | 0.75x | 0.50x | - | `1234abcd` |', hl)
        saved = pb.table(made)
        self.assertIn('# perfbench 1234abcd0000', saved)
        self.assertIn('| key in the middle fileio.c GNU cc-mode (reference) | 2.4k | 0.75x | 800 ms | 0.50x |', saved)

    def test_worked_gui_and_launch_publication_path(self):
        # Launch stat-only vs GL-recorded instructions -> launch_rows -> readme.section, plus real generated header + session + lead.
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            gnu_stat, rom_stat, neo_stat = root / 'gnu.stat', root / 'rom.stat', root / 'neo.stat'
            gnu_stat.write_text('8000000,,instructions:u,1000000,100.00,,\n')
            rom_stat.write_text('4000000,,instructions:u,1000000,100.00,,\n')
            neo_stat.write_text('6000000,,instructions:u,1000000,100.00,,\n')
            rom_data, neo_data = root / 'rom.data', root / 'neo.data'
            scripts = {
                str(rom_data): '      llvmpipe-0 1000000\n      llvmpipe-1 1000000\n          romacs 500000\n',
                str(neo_data): '      llvmpipe-0 1000000\n         neomacs 500000\n',
            }
            clean_stats = 'Aggregated stats:\n  TOTAL events: 100\n  SAMPLE events: 98\n'

            def fake_perf(argv, **_kw):
                data_path = argv[argv.index('-i') + 1]
                out = scripts[data_path] if argv[1] == 'script' else clean_stats
                return subprocess.CompletedProcess(argv, 0, stdout=out, stderr='')

            with mock.patch.object(pb.gui.subprocess, 'run', side_effect=fake_perf):
                gnu_instr = pb.recorded_instructions(gnu_stat, None)
                rom_instr = pb.recorded_instructions(rom_stat, rom_data)
                neo_instr = pb.recorded_instructions(neo_stat, neo_data)
        self.assertEqual((gnu_instr, rom_instr, neo_instr), (8_000_000, 2_000_000, 5_000_000))
        paint_s = pb.first_paint('romacs-startup: {"phase":"first-paint","at_ms":145}\n')
        self.assertEqual(paint_s, .145)

        fake_samples = {
            'gnu': [{'idle': .80, 'paint': None, 'instructions': gnu_instr, 'loaded': [], 'compiled': set(), 'published': 0}],
            'romacs': [{'idle': .40, 'paint': paint_s, 'instructions': rom_instr, 'loaded': [], 'compiled': set(), 'published': 0}],
            'neomacs': [{'idle': .50, 'paint': None, 'instructions': neo_instr, 'loaded': [], 'compiled': set(), 'published': 0}],
        }
        ctx = type('Ctx', (), {'runs': 1, 'compared': ('gnu', 'romacs', 'neomacs'),
                               'attempt': staticmethod(lambda _, f: f()),
                               'romacs_note': staticmethod(lambda _: 'Romacs: compiled store')})()
        with mock.patch.object(pb.gui, 'launch_samples', side_effect=lambda _c, e: fake_samples[e]):
            launch_rows = pb.launch_rows(ctx, {'launch to first paint', 'launch to idle'})

        header = pb.generated_header(pb.HEADER_LINES)
        self.assertEqual(header.count('\n'), pb.HEADER_LINES)
        made = lead_results()
        made['meta'].update(header_bytes=len(header), neomacs={'version': 'Neomacs 1.2', 'commit': 'beef7777' + '0' * 32})
        made['rows'].extend(pb.with_ratios(launch_rows, None))
        made['rows'][3]['gnu'].update(first=.2, key=.02, detail='c-mode')
        made['rows'][3]['romacs'].update(first=.1, key=.005, detail='c-ts-mode')
        made['rows'][3]['note'] = 'c | d'

        editor = readme.section(made)
        self.assertNotIn(readme.OPEN_XDISP_TS, editor)
        self._assert_table_row(editor, 'launch to idle', {
            'Per': 'run', 'GNU instructions': '8M', 'Romacs instructions': '2M',
            'Romacs/GNU (instructions)': '0.25x', 'GNU time': '800 ms', 'Romacs time': '400 ms',
            'Romacs/GNU (time)': '0.50x', 'neomacs time': '500 ms',
            'Romacs/neomacs (instructions)': '0.40x', 'Romacs/neomacs (time)': '0.80x',
        })
        self._assert_table_row(editor, 'launch to first paint', {
            'Per': 'run', 'GNU instructions': '-', 'Romacs instructions': '-', 'Romacs time': '145 ms',
        })

        sess = readme.session_section(made)
        self.assertNotIn('launch to idle', sess)
        self._assert_table_row(sess, readme.OPEN_XDISP_TS, {
            'Per': 'run', 'GNU': '1.07 s', 'Romacs': '580 ms',
            'Notes': 'first shown GNU 200 ms, Romacs 100 ms; median key GNU 20 ms, Romacs 5 ms; mode GNU c-mode, Romacs c-ts-mode; c \\| d',
        })
        self.assertEqual(readme.session_extras(pb.row('r', 'session', 'run', {}, {}, 3)), '')

        self.assertEqual(set(re.findall(r'\{\{([^{}]+)\}\}', readme.LEAD.read_text())), set(readme.lead_values(made)))
        lead = readme.lead_section(made)
        self.assertNotIn('{{', lead)
        for expected in ('15 MB', '1.63 ms', '256 ms', '157×', '6.98 ms', '171 ms', '24×',
                         '2.5 ms', '42.8 ms', '17×', '139 ms', '5.26 s', '38×'):
            self.assertIn(expected, lead)

    def test_worked_headline_typing_and_stream_publication_path(self):
        # Save (3 rounds -> max RSS, not median), stream (full chunk_wall + unresolved idle), typing (raw key_latencies + refusal).
        save_case = next(c for c in headline.ROWS if c.operation == 'save')
        rss_seq = {'gnu': iter([60_000, 62_000, 61_000]), 'romacs': iter([70_000, 95_000, 72_000])}

        class SaveBatch:
            def once(self, engine, workload, skip=False, **_kw):
                if skip:
                    return {'instructions': 1000, 'seconds': .01, 'output': '', 'check': None}
                return {'instructions': 1500 if engine == 'romacs' else 2000,
                        'seconds': .40 if engine == 'romacs' else .80,
                        'output': f'PERFBENCH_RSS {next(rss_seq[engine])}\n', 'check': 7}

        save_figs = pb.headline_rounds(mock.Mock(runs=3), save_case,
                                       lambda e: pb.headline_batch_sample(SaveBatch(), e, save_case, Path('/tmp/f')))
        save_row = pb.headline_row(save_case, 3, save_figs)

        stream_case = next(c for c in headline.ROWS if c.operation == 'stream')
        _, chunks = headline.stream_steps(stream_case)
        # Varied sync chunk durations: sum=6.424, mean=0.0100375, median=0.010, first=0.002, last=0.020, max=0.036.
        durations = [.002, .006, .036, *([.010] * (chunks - 4)), .020]
        report = [[0, 2 + (chunks - 1) * headline.STREAM_GAP, None, chunks, None],
                  None, durations, [stream_case.size + 50], [1280, 900]]
        counter = pb.headline_counters
        rom_cost = counter.cost(counter.Window(2, .8, 1000), counter.Window(1, .1, 100), chunks, net=True)
        gnu_unres = counter.cost(counter.Window(2, 1, 1600), counter.Window(2, .26, 400), chunks, net=True)
        rom_stream = pb.headline_gui_figures(stream_case, report, [], rom_cost)
        gnu_stream = pb.headline_gui_figures(stream_case, report, [], gnu_unres)
        stream_row = pb.headline_row(stream_case, 1, {'gnu': headline.figures([gnu_stream]),
                                                      'romacs': headline.figures([rom_stream])})
        report[0][3] -= 1
        with self.assertRaisesRegex(pb.Refused, f'expected {chunks} measured chunks'):
            pb.headline_gui_figures(stream_case, report, [], rom_cost)

        typing_case = next(c for c in headline.ROWS if c.operation == 'typing')
        sent = [10.0, 10.1, 10.2]
        received = [10.004, 10.111, 10.219]
        rom_typ = pb.headline_gui_figures(typing_case, [[10.0, 10.5, .03, 23, None], received], sent, {'instructions': 100})
        gnu_typ = pb.headline_gui_figures(typing_case, [[10.0, 10.25, .06, 23, None], [10.005, 10.105, 10.210]],
                                          sent, {'instructions': 125})
        typing_row = pb.headline_row(typing_case, 1, {'gnu': headline.figures([gnu_typ]), 'romacs': headline.figures([rom_typ])})

        refused_case = headline.ROWS[-1]
        refused_figs = pb.headline_rounds(mock.Mock(runs=2), refused_case,
                                          lambda e: (_ for _ in ()).throw(pb.Refused('owner cannot start')) if e == 'romacs'
                                          else {'wall': 1, 'instructions': 10, 'check': 20})
        refused_row = pb.headline_row(refused_case, 2, refused_figs)

        made = results([save_row, stream_row, typing_row, refused_row])
        made['meta']['romacs_profile'] = 'release'
        save_out, stream_out, typing_out, refused_out = made['rows']

        # Hand-worked results.json: max RSS (95000, not median 72000), full chunk_wall, raw key_latencies, unresolved clearing.
        self.assertEqual((save_out['gnu']['peak_rss_kib'], save_out['romacs']['peak_rss_kib']), (62_000, 95_000))
        self.assertAlmostEqual(stream_out['romacs']['wall'], .6 / chunks)
        self.assertEqual((stream_out['romacs']['instructions'], stream_out['romacs']['samples'][0]['idle_task_clock'],
                          stream_out['romacs']['samples'][0]['idle_instructions']), (800 / chunks, .2, 200))
        self.assertAlmostEqual(stream_out['romacs']['job_chunk_wall'], 2 / chunks)
        self.assertAlmostEqual(stream_out['romacs']['sync_wall'], .0100375)
        raw_chunks = stream_out['romacs']['samples'][0]['chunk_wall']
        self.assertEqual((len(raw_chunks), raw_chunks[0], raw_chunks[2], raw_chunks[-1]), (chunks, .002, .036, .020))
        self.assertIsNone(stream_out['wall_ratio'])
        self.assertAlmostEqual(stream_out['instructions_ratio'], 800 / 1200)
        self.assertEqual([round(x, 6) for x in typing_out['romacs']['samples'][0]['key_latencies']], [.004, .011, .019])
        self.assertIsNone(typing_out['romacs']['key_p99'])
        self.assertAlmostEqual(typing_out['romacs']['key_max'], .019)
        self.assertEqual((typing_out['wall_ratio'], typing_out['instructions_ratio']), (2.0, .8))
        self.assertEqual((len(refused_out['gnu']['samples']), refused_out['romacs']['wall'], refused_out['wall_ratio']), (2, None, None))
        self.assertIn('owner cannot start', refused_out['note'])
        self.assertEqual([m['row'] for m, *_ in readme.wins(made)], [save_case.name])
        nonpos = counter.cost(counter.Window(2, 1, 1600), counter.Window(2, 1, 1750), 1, net=True)
        self.assertEqual((nonpos['wall'], nonpos['instructions'], nonpos['process_instructions']), (None, None, 1600))

        table = '\n'.join(pb.headline_table(made))
        self._assert_table_row(table, save_case.name, {'Romacs RSS (KiB)': '95000', 'GNU RSS (KiB)': '62000'})
        self._assert_table_row(table, stream_case.name, {
            'GNU wall/CPU (s)': 'unresolved (idle 26% of gross)', 'Romacs sync (s)': '0.0100375',
        })
        self._assert_table_row(table, typing_case.name, {
            'Romacs key p99 or max (s)': 'max 0.019 (n=3, need 200 for p99)', 'R/G wall/CPU (s)': '2.00x',
        })

    def test_worked_mail_publication_path(self):
        # End-to-end mail_rows -> with_ratios -> report.table from faked notmuch/romacs-mail CLI output.
        nm_search = json.dumps([{'thread': 't0', 'subject': f'Re: Topic {i}', 'total': 5} for i in range(3)])
        rm_search = json.dumps([{'id': 'r0', 'subject': f'Topic {i}', 'total': 5} for i in range(3)])
        indexed = [0]

        def fake_run(argv, _env, _cwd, _timeout, _perf=None, *_a, **_kw):
            prog = Path(argv[0]).name
            if prog == 'notmuch' and argv[1] == 'new':
                return '', 2.00, 5_000_000
            if prog == 'romacs-mail' and argv[1] == 'index':
                indexed[0] += 1
                msgs, threads = (1000, 200) if indexed[0] == 1 else (1100, 300)
                return json.dumps({'messages': msgs, 'threads': threads}) + '\n', .80, 1_000_000
            if prog == 'notmuch' and argv[1] == 'count':
                msgs, threads = (1000, 200) if indexed[0] == 1 else (1100, 300)
                return f'{threads if "--output=threads" in argv else msgs}\n', .01, 1000
            if prog == 'notmuch' and argv[1] == 'search':
                return nm_search, .40, 800_000
            if prog == 'romacs-mail' and argv[1] == 'search':
                return rm_search, .10, 600_000
            raise AssertionError(f'unexpected mail argv: {argv}')

        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            ctx = mock.Mock(work=work, runs=1, engines={'romacs': '/opt/romacs'}, skipped=[],
                            args=mock.Mock(romacs_mail=None, quick=True))
            ctx.scratch.side_effect = lambda suffix: work / f'scratch{suffix}'
            daemon = mock.Mock()
            with mock.patch.object(pb.mail, 'discover_binaries', return_value=('/bin/notmuch', '/bin/romacs-mail')), \
                 mock.patch.object(pb.mail, '_start_daemon', return_value=daemon), \
                 mock.patch.object(pb.mail, 'write_maildir_batch'), \
                 mock.patch.object(pb.mail, 'path_bytes', side_effect=lambda p: 2 * 1024 * 1024 if '.notmuch' in str(p) else 1024 * 1024), \
                 mock.patch.object(pb.common, 'run', side_effect=fake_run):
                rows = pb.mail_rows(ctx, {'mail cold index', 'mail search rare FTS'})
            daemon.terminate.assert_called_once()

        made = results(rows)
        made['meta'].update(romacs='/opt/romacs', romacs_sha256='5' * 64, runtime='/opt/rt', gnu='/opt/gnu',
                            load_start=1.0, load_end=1.0, previous=None, romacs_lisp='compiled store')
        text = '\n'.join(pb.mail_table(made))
        self._assert_table_row(text, 'mail cold index', {
            'per': 'run', 'Ref instr': '5M', 'Romacs instr': '1M', 'R/Ref': '0.40x',
            'Ref wall': '2 s', 'Romacs wall': '800 ms',
            'note': '1000 msgs / 200 threads; DB size notmuch 2.00 MiB, romacs-mail 1.00 MiB',
        })
        self._assert_table_row(text, 'mail search rare FTS', {
            'per': 'query', 'Ref instr': '800k', 'Romacs instr': '600k',
            'Ref wall': '400 ms', 'Romacs wall': '100 ms', 'R/Ref': '0.25x',
            'note': 'rare FTS token (perfbenchunique77)',
        })
        # Also verify the two distinct R/Ref columns (instr vs wall) on both rows in pb.table(made).
        full = pb.table(made)
        self.assertIn('| mail cold index | run | 5M | 1M | 0.20x | - | 2 s | 800 ms | 0.40x | - |', full)
        self.assertIn('| mail search rare FTS | query | 800k | 600k | 0.75x | - | 400 ms | 100 ms | 0.25x | - |', full)


class NumbersAndRatios(unittest.TestCase):
    def test_ratios_reject_non_positive_and_compute_per_rival(self):
        for label, romacs, gnu, want in (
            ('valid', 1, 2, .5), ('neg-romacs', -1, 2, None), ('neg-gnu', 1, -2, None),
            ('both-neg', -1, -2, None), ('zero-romacs', 0, 2, None), ('zero-gnu', 1, 0, None),
            ('none-romacs', None, 2, None), ('none-gnu', 1, None, None),
        ):
            with self.subTest(case=label):
                self.assertEqual(pb.ratio(romacs, gnu), want)
        elb = pb.with_ratios([member_row('a', {'wall': 1.0}, {'wall': .5}, {'wall': 2.0})], None)[0]
        self.assertEqual((elb['wall_ratio'], elb['native_wall_ratio']), (2.0, 4.0))
        sess = pb.with_ratios([pb.row('session x', 'session', 'run', {'wall': 1.0, 'block': 1.0},
                                      {'wall': .5, 'block': .1}, 3)], None)[0]
        self.assertEqual(sess['block_ratio'], .1)

    def test_load_gate_refuses_wall_metrics_and_keeps_non_wall(self):
        save_case = next(c for c in headline.ROWS if c.size)
        hl_fig = headline.figures([{'wall': 1, 'instructions': 10, 'peak_rss_kib': 70, 'check': 20}])
        hl_row = pb.headline_row(save_case, 1, {'gnu': hl_fig, 'romacs': dict(hl_fig)}) | {'load': 10}
        elb_row = member_row('a', {'wall': 1.0}, {'wall': .5}, {'wall': 2.0}, load=12)
        sess_row = pb.row('session x', 'session', 'run', {'wall': 1.0, 'block': .5},
                          {'wall': 2.0, 'block': .1, 'first': .1, 'key': .005}, 3) | {'load': 12}

        pb.gate_walls([hl_row, elb_row, sess_row], 8)
        with self.subTest(case='headline-preserves-rss-and-raw-sample'):
            self.assertIsNone(hl_row['gnu']['wall'])
            self.assertEqual((hl_row['gnu']['samples'][0]['wall'], hl_row['gnu']['peak_rss_kib']), (1, 70))
        with self.subTest(case='elb-refuses-gnu-native-wall'):
            self.assertEqual([elb_row[c].get('wall') for c in ('gnu', 'gnu_native', 'romacs')], [None] * 3)
            self.assertEqual(elb_row['gnu_native']['wall_refused'], .5)
        with self.subTest(case='session-refuses-block-first-and-key'):
            self.assertEqual((sess_row['romacs'].get('block'), sess_row['romacs'].get('first'),
                              sess_row['romacs'].get('key')), (None, None, None))
            self.assertEqual(sess_row['romacs']['block_refused'], .1)

    def test_deltas_use_newest_non_refused_prior_figure(self):
        newest = {'rows': [pb.row('a', 'batch', 'run', {}, {'instructions': 200, 'wall': None}, 3)]}
        older = {'rows': [pb.row('a', 'batch', 'run', {}, {'instructions': 50, 'wall': 2.0}, 3),
                          pb.row('b', 'batch', 'run', {}, {'instructions': 100}, 3)]}
        rows = pb.with_ratios([pb.row('a', 'batch', 'run', {}, {'instructions': 100, 'wall': 1.0}, 3),
                               pb.row('b', 'batch', 'run', {}, {'instructions': 50}, 3)], [newest, older])
        self.assertEqual(([r['instructions_change'] for r in rows], rows[0]['wall_change']), ([-.5, -.5], -.5))

    def test_campaign_baseline_loads_dir_or_file_and_classifies_deltas(self):
        with tempfile.TemporaryDirectory() as directory:
            run_dir = Path(directory) / 'base'
            run_dir.mkdir()
            base_file = run_dir / 'results.json'
            base_rows = [pb.row(n, 'micro', 'it', {'instructions': 100, 'wall': 1.0}, {'instructions': i, 'wall': w}, 1)
                         for n, i, w in (('micro named call', 200, 2.0), ('prim gethash', 100, 1.0), ('startup', 100, 1.0))]
            base_file.write_text(json.dumps({'meta': {'commit': '1' * 12, 'started': '20261201T000000Z'}, 'rows': base_rows}))
            loaded, path_dir = pb.load_baseline(run_dir)
            self.assertEqual((path_dir, pb.load_baseline(base_file)[1]), (base_file, base_file))
            after = [pb.row(n, 'micro', 'it', {'instructions': 100, 'wall': 1.0}, {'instructions': i, 'wall': w}, 1)
                     for n, i, w in (('micro named call', 150, 1.5), ('prim gethash', 110, 1.1), ('startup', 101, 1.01))]
            summary = '\n'.join(pb.campaign_delta_summary({'meta': {'baseline_label': 'base'},
                                                           'rows': pb.with_ratios(after, [loaded])}))
            for expected in ('1 improved, 1 regressed, 1 unchanged', 'Improved: `micro named call`',
                             'Regressed: `prim gethash`', 'Unchanged (1): `startup`'):
                self.assertIn(expected, summary)
        with self.assertRaises(SystemExit):
            pb.parse_args(['--baseline', 'a.json', '--previous', 'b.json'])

    def test_batch_non_positive_net_instructions_become_none(self):
        batch = pb.Batch.__new__(pb.Batch)
        batch.ctx = type('Ctx', (), {'runs': 3, 'compared': ('gnu', 'romacs'), 'attempt': staticmethod(lambda _, f: f()),
                                     'romacs_note': staticmethod(lambda _: 'Romacs: source')})
        for count in (0, -5):
            with self.subTest(count=count):
                batch.figures = lambda engine, *_, c=count: {
                    'gnu': {'instructions': 100, 'wall': 1.0, 'check': 1, 'samples': []},
                    'romacs': {'instructions': c, 'wall': 1.0, 'check': 1, 'samples': []},
                }[engine]
                made = batch.workload('r', 'w')
                self.assertIsNone(made['romacs']['instructions'])
                self.assertIn('not above the setup run', made['note'])

    def test_less_llvmpipe_subtracts_software_gl_and_refuses_corrupt_perf_stats(self):
        script = ''.join(f'{name:>16}    1000000 \n' for name in
                         ('python3', 'llvmpipe-0', 'gpu adapters', 'llvmpipe-1', 'gpu adapters'))
        stats = 'Aggregated stats:\n  TOTAL events: 1316\n  SAMPLE events: 1284 (97.6%)\n'
        for label, total, sc, st, want in (
            ('subtracts-llvmpipe', 5_400_000, script, stats, 3_400_000),
            ('keeps-other-threads', 5_400_000, script.replace('llvmpipe', 'glycin'), stats, 5_400_000),
            ('none-total', None, script, stats, None),
            ('throttled', 5_400_000, script, stats + '  THROTTLE events: 175 (3.5%)\n', None),
            ('lost-samples', 5_400_000, script, stats + '  LOST_SAMPLES events: 8 (0.2%)\n', None),
            ('empty-script', 5_400_000, '', stats, None),
        ):
            with self.subTest(case=label):
                self.assertEqual(pb.less_llvmpipe(total, sc, st), want)
        self.assertEqual(pb.GL_ENGINES, {'romacs', 'neomacs'})
        stat_cmd = ['perf', 'stat', '-x,', '-e', 'instructions:u', '-o', 's', '--', 'emacs']
        rec_cmd = ['perf', 'record', '-q', '-N', '-B', '-e', 'instructions:u', '-c', '1000000', '-o', 'd', '--']
        self.assertEqual(pb.recorded(['emacs'], 's'), stat_cmd)
        self.assertEqual(pb.recorded(['emacs'], 's', 'd'), rec_cmd + stat_cmd)

    def test_thread_instructions_excludes_llvmpipe_and_partial_shares(self):
        for label, text, req, want in (
            ('sums-and-drops-llvmpipe',
             'romacs-10,100,,instructions:u,5,100.00,,\nllvmpipe-11,999,,instructions:u,5,100.00,,\nworker-12,<not counted>,,instructions:u,0,100.00,,\n',
             (10,), 100),
            ('partial-share-refused', 'romacs-10,100,,instructions:u,5,50.00,,\n', (10,), None),
            ('missing-required-pid', 'romacs-10,100,,instructions:u,5,100.00,,\n', (10, 99), None),
        ):
            with self.subTest(case=label):
                self.assertEqual(pb.thread_instructions(text, req), want)
        session = pb.Session.__new__(pb.Session)
        session.ask = lambda *_: None
        session.engine = type('E', (), {'process': type('P', (), {'pid': 1})})
        real = subprocess.Popen
        started = []
        line = rb"import os,time; os.write(2, b'caf\xd2-1,12,,instructions:u,5,100.00,,\n'); time.sleep(5)"

        def popen(_a, **kw):
            started.append(real([sys.executable, '-S', '-c', line.decode()], **kw))
            return started[-1]

        def wait_ready():
            ready, _, _ = select.select([started[0].stderr], [], [], 10)
            self.assertTrue(ready, 'counter child did not write stderr within 10s')

        with mock.patch.object(pb.gui.subprocess, 'Popen', side_effect=popen), \
             mock.patch.object(pb.gui.time, 'sleep'):
            instructions, _ = session.counted(wait_ready, 1)
        self.assertEqual(instructions, 12)

    def test_with_neomacs_flags_failure_and_result_mismatch(self):
        for label, neo, note_part, check_none_ratio in (
            ('failed', {'instructions': None, 'wall': None, 'failed': 'not run: x'}, 'neomacs: not run: x', True),
            ('mismatch', {'check': 4}, 'neomacs result differs: 4', False),
            ('match', {'check': 3}, None, False),
            ('absent', None, None, False),
        ):
            with self.subTest(case=label):
                made = pb.row('r', 'batch', 'run', {'wall': 1.0, 'check': 3}, {'wall': 1.0, 'check': 3}, 3, 'n')
                pb.with_neomacs(made, {'gnu': made['gnu']} | ({'neomacs': neo} if neo is not None else {}))
                if neo is None:
                    self.assertNotIn('neomacs', made)
                elif note_part is None:
                    self.assertEqual(made['note'], 'n')
                else:
                    self.assertIn(note_part, made['note'])
                if check_none_ratio:
                    self.assertIsNone(pb.with_ratios([made], None)[0]['neomacs_wall_ratio'])

    def test_session_medians_refuse_differing_round_checks(self):
        samples = [{'wall': 1.0, 'block': 1.0, 'instructions': 1}] * 3
        self.assertEqual(pb.session_medians(samples, [2000, 2000, 2000])['check'], 2000)
        with self.assertRaises(pb.Refused):
            pb.session_medians(samples, [0, 0, 2000])


class HeadlineMeasurements(unittest.TestCase):
    def test_only_typing_loads_the_stall_timer(self):
        ctx = mock.Mock(headline={'packages': []})
        for case in headline.ROWS:
            if case.operation in headline.GUI:
                with self.subTest(operation=case.operation, name=case.name):
                    session = mock.Mock()
                    with mock.patch.object(pb, 'Session', return_value=session):
                        pb.headline_gui_setup(ctx, 'gnu', case, mock.Mock())
                    self.assertEqual(str(pb.SESSION_LISP) in session.ask.call_args.args[0], case.operation != 'stream')

    def test_paired_counters_refuse_partial_thread_coverage_or_dead_editor(self):
        counter = pb.headline_counters
        pairs = {123: (5, 6), 124: (7, 8), 125: (9, 10)}
        reads = {5: (40_000_000, 40, 40), 6: (200, 40, 40),
                 7: (20_000_000, 20, 20), 8: (300, 20, 20), 9: (0, 0, 0), 10: (0, 0, 0)}
        with mock.patch.object(counter, 'read_event', side_effect=reads.__getitem__):
            self.assertEqual(counter.read_window(pairs, 123, .5), counter.Window(.5, .06, 500))
            for incomplete in ((300, 20, 19), (300, 19, 19)):
                reads[8] = incomplete
                with self.assertRaisesRegex(RuntimeError, 'paired counters on thread 124'):
                    counter.read_window(pairs, 123, .5)
            reads[8], reads[5], reads[6] = (300, 20, 20), (0, 0, 0), (0, 0, 0)
            self.assertEqual(counter.read_window(pairs, 123, .5), counter.Window(.5, .02, 300))
            reads[7] = reads[8] = (0, 0, 0)
            with self.assertRaisesRegex(RuntimeError, 'live editor process'):
                counter.read_window(pairs, 123, .5)
            self.assertEqual(counter.read_window(pairs, 123, .5, allow_idle=True), counter.Window(.5, 0, 0))

    def test_stream_window_includes_post_stream_settle(self):
        counter = pb.headline_counters
        case = next(c for c in headline.ROWS if c.operation == 'stream')
        session, actions = mock.Mock(), []

        def counted(_pid, action, *, allow_idle=False):
            actions.append('enable idle' if allow_idle else 'enable')
            action()
            actions.append('disable')
            return counter.Window(2, .5, 200)

        with mock.patch.object(counter, 'counted', side_effect=counted), \
             mock.patch.object(counter, 'settle', side_effect=lambda _c, idle=None, **_: actions.append('armed settle' if idle is None else 'final settle') or .2), \
             mock.patch.object(pb.time, 'sleep', side_effect=lambda _: actions.append('idle')):
            pb.headline_stream_counts(session, case, lambda: actions.append('chunks'))
        self.assertEqual(actions, ['armed settle', 'enable idle', 'idle', 'disable', 'enable', 'chunks', 'final settle', 'disable'])
        session.engine.keys.assert_called_once_with(['-k', 'F9'])

    def test_settle_waits_for_stability_and_refuses_unsettled_cpu(self):
        counter = pb.headline_counters
        for label, rates, target, outcome in (
            ('armed-cluster', [1, .1, .1, .1, .1], None, .1),
            ('post-stream-band', [2, 2, .2, .2, .2, .2], .2, .2),
            ('never-settles', [2] * 10, .1, None),
        ):
            with self.subTest(case=label):
                clock = [0]
                cumulative = iter([0] + [sum(rates[:i]) * .5 for i in range(1, len(rates) + 1)])
                with mock.patch.object(counter.time, 'monotonic', side_effect=lambda: clock[0]), \
                     mock.patch.object(counter.time, 'sleep', side_effect=lambda s: clock.__setitem__(0, clock[0] + s)):
                    if outcome is None:
                        with self.assertRaisesRegex(TimeoutError, 'did not settle'):
                            counter.settle(lambda: next(cumulative), target, timeout=3)
                        self.assertEqual(clock[0], 3)
                    else:
                        self.assertAlmostEqual(counter.settle(lambda: next(cumulative), target, timeout=4), outcome)
                        self.assertGreaterEqual(clock[0], 2.5)

    def test_p99_requires_200_overlapping_keys(self):
        for n in (199, 200):
            with self.subTest(n=n):
                metrics = headline.key_metrics(list(range(1, n + 1)))
                self.assertEqual((metrics['key_count'], metrics['key_max'], metrics['key_p99']),
                                 (n, n, 198 if n == 200 else None))

    def test_stopped_editor_resumes_with_sigcont_on_attach_failure(self):
        counter = pb.headline_counters
        with mock.patch.object(counter.os, 'kill') as send, mock.patch.object(counter.os, 'waitid', return_value=True) as wait:
            with self.assertRaisesRegex(RuntimeError, 'attachment failed'):
                with counter.stopped(123):
                    raise RuntimeError('attachment failed')
            self.assertEqual(send.call_args_list, [mock.call(123, counter.signal.SIGSTOP), mock.call(123, counter.signal.SIGCONT)])
            wait.assert_called_once_with(os.P_PID, 123, os.WSTOPPED | os.WNOHANG)

    def test_save_peak_rss_runs_without_gnu_time(self):
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            ctx = mock.Mock(fixtures=work, engines={'gnu': '/bin/true'}, memory={}, store=None)
            ctx.scratch.return_value = work / 'test.stat'
            ctx.store_since.return_value = {}
            batch = pb.Batch.__new__(pb.Batch)
            batch.ctx, batch.env, batch.world_ceiling = ctx, {'gnu': {}}, None
            pb_run = pb.common.run

            def run(argv, env, cwd, timeout, *_args, **_options):
                self.assertEqual(argv[0], sys.executable)
                output, _, _ = pb_run(argv, env, cwd, timeout, check=True)
                self.assertRegex(output, r'PERFBENCH_RSS [1-9][0-9]*')
                return output + '\nPERFBENCH (:workload headline :skipped t :loaded nil)\n', 0, 1

            with mock.patch.object(pb.common, 'run', side_effect=run):
                batch.once('gnu', 'headline', skip=True, headline_run=True, rss=True)


class HostSafety(unittest.TestCase):
    def test_run_enforces_timeout_and_hides_directories(self):
        with self.assertRaises(pb.Refused) as refused:
            pb.run(['sh', '-c', 'sleep 2', '/home/Some User/tree/perfbench.el'], None, None, .05)
        self.assertNotIn('Some User', str(refused.exception))
        self.assertIn('perfbench.el', str(refused.exception))

    def test_memory_cap_enforces_address_space_limit_and_covers_neomacs_compile(self):
        grow = [sys.executable, '-S', '-c', 'import mmap; mmap.mmap(-1, 256 << 20); print("ALLOC" + "ATED")']
        capped, _, _ = pb.run(grow, dict(os.environ), None, 60, memory=128 << 20)
        self.assertNotIn('ALLOCATED', capped)
        self.assertRegex(capped, r'Cannot allocate memory|MemoryError')
        self.assertIn('ALLOCATED', pb.run(grow, dict(os.environ), None, 60)[0])

        seen = []
        with tempfile.TemporaryDirectory() as directory, \
             mock.patch.object(pb.common, 'run', side_effect=lambda *a, **k: seen.append(k.get('memory')) or ('', 0, 0)):
            source = Path(directory) / 'm.el'
            source.write_text('')
            ctx = type('Ctx', (), {'work': Path(directory), 'engines': {'neomacs': 'n'}, 'memory': {'neomacs': 7}})
            pb.neomacs_compiled(ctx, type('Batch', (), {'env': {'neomacs': {}}}), source)
        self.assertEqual(seen, [7])

    def test_failed_or_interrupted_engine_start_leaves_nothing_running(self):
        for exc_type in (TimeoutError, KeyboardInterrupt):
            with self.subTest(exc=exc_type.__name__):
                started = []

                class Failing(pb.parity_live.Engine):
                    def launch(self, tools):
                        started.append(subprocess.Popen(['sleep', '60']))
                        self.processes.append(started[-1])
                        raise exc_type('launch aborted')

                def reap(procs=started):
                    for proc in procs:
                        if proc.poll() is None:
                            proc.kill()
                            proc.wait(timeout=5)

                self.addCleanup(reap)
                with tempfile.TemporaryDirectory() as directory:
                    engine = Failing('neomacs', [], Path(directory), None, {}, 1)
                    with self.assertRaises(exc_type):
                        engine.start('tools')
                self.assertIsNotNone(started[0].poll())
                self.assertEqual(engine.processes, [])

    def test_failed_or_interrupted_session_counter_stops_perf_child(self):
        real = subprocess.Popen
        for exc_type in (TimeoutError, KeyboardInterrupt):
            with self.subTest(exc=exc_type.__name__):
                started = []

                def popen(*_args, **_kwargs):
                    started.append(real(['sleep', '30'], stderr=subprocess.PIPE, text=True))
                    return started[-1]

                def reap(procs=started):
                    for proc in procs:
                        if proc.poll() is None:
                            proc.kill()
                            proc.wait(timeout=5)

                self.addCleanup(reap)
                session = pb.Session.__new__(pb.Session)
                session.ask = lambda *_: None
                session.engine = type('E', (), {'process': type('P', (), {'pid': 1})})
                with mock.patch.object(pb.gui.subprocess, 'Popen', side_effect=popen), \
                     mock.patch.object(pb.gui.time, 'sleep'):
                    with self.assertRaises(exc_type):
                        session.counted(lambda e=exc_type: (_ for _ in ()).throw(e('aborted')), 1)
                self.assertIsNotNone(started[0].poll())

    def test_gui_cleanup_escalates_on_stuck_editor(self):
        session = mock.Mock()
        editor = session.engine.process
        editor.poll.return_value = None
        editor.wait.side_effect = subprocess.TimeoutExpired('editor', 3)
        pb.headline_stop(session)
        editor.terminate.assert_called_once_with()
        editor.wait.assert_called_once_with(timeout=3)
        editor.kill.assert_called_once_with()
        session.stop.assert_called_once_with()

    def test_minibuffer_prompt_and_session_error_record_refuse_immediately(self):
        session = mock.Mock()
        session.ask.return_value = 'Apply local variables? (y or n)'
        with self.assertRaisesRegex(pb.Refused, 'Apply local variables'):
            pb.check_minibuffer_free(session, 'code_keys xdisp.c')
        session.ask.return_value = None
        pb.check_minibuffer_free(session, 'code_keys xdisp.c')
        with self.assertRaisesRegex(pb.Refused, 'open-xdisp-ts: unexpected minibuffer prompt'):
            pb.parse_session_result('open-xdisp-ts', '(:error "unexpected minibuffer prompt")\n')
        self.assertEqual(pb.parse_session_result('ok', '(0.5 0.01 nil nil 0)\n'), [0.5, 0.01, None, None, 0])

    def test_session_row_recovers_or_stops_subsequent_rows_on_dead_engine(self):
        for err in (TimeoutError('no result'), pb.Refused('rounds differ'), pb.parity_live.LispError('gnu', 'f', 'void')):
            with self.subTest(recoverable=type(err).__name__):
                sent, asked = [], []
                session = type('S', (), {'engine': type('E', (), {'keys': staticmethod(sent.append), 'name': 'gnu'}),
                                         'stopped': None, 'ask': staticmethod(lambda form, *_: asked.append(form))})
                with contextlib.redirect_stdout(io.StringIO()):
                    got = pb.session_row(session, 'x', lambda e=err: (_ for _ in ()).throw(e), '(abort-x)')
                self.assertEqual((got['wall'], got['block']), (None, None))
                self.assertIn('not run', got['failed'])
                self.assertEqual((len(sent), asked, session.stopped), (3, ['(abort-x)'], None))

        with self.subTest(case='dead-engine-short-circuits-later-rows'):
            def dead(*_):
                raise RuntimeError('editor exited')

            session = type('S', (), {'engine': type('E', (), {'keys': staticmethod(lambda _: None), 'name': 'romacs'}),
                                     'stopped': None, 'ask': staticmethod(dead)})
            with contextlib.redirect_stdout(io.StringIO()):
                got1 = pb.session_row(session, 'x', dead, pb.RECOVER)
            self.assertIn('editor exited', got1['failed'])
            self.assertIn('stopped answering in x', session.stopped)
            ran = []
            got2 = pb.session_row(session, 'y', lambda: ran.append(1), pb.RECOVER)
            self.assertEqual(ran, [])
            self.assertIn('stopped answering in x', got2['failed'])

    def test_context_attempt_isolates_neomacs_and_reraises_gnu_or_romacs(self):
        ctx = pb.Context.__new__(pb.Context)
        ctx.log = lambda *_: None
        for error in (subprocess.TimeoutExpired('x', 1), subprocess.CalledProcessError(1, 'x'), pb.Refused('x')):
            with self.subTest(error=type(error).__name__):
                fail = lambda e=error: (_ for _ in ()).throw(e)
                self.assertIn('not run', ctx.attempt('neomacs', fail)['failed'])
                for engine in ('gnu', 'romacs'):
                    with self.assertRaises(type(error)):
                        ctx.attempt(engine, fail)


class BuildAndFixtureIntegrity(unittest.TestCase):
    def test_previous_results_compares_only_same_romacs_lisp_mode(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name, started, lisp in (('a/1', '1', 'compiled store'), ('a/2', '2', 'source'), ('a/3', '3', 'compiled store')):
                (root / name).mkdir(parents=True)
                (root / name / 'results.json').write_text(json.dumps({'meta': {'started': started, 'romacs_lisp': lisp}, 'rows': []}))
            self.assertEqual([r['meta']['started'] for r in pb.previous_results(root, None, root / 'a/3', 'compiled store')], ['1'])

    def test_batch_world_refuses_stale_boot_and_passes_held_or_other_engines(self):
        for label, engine, boots, should_refuse in (
            ('stale-romacs', 'romacs', 10 ** 6, True),
            ('held-romacs', 'romacs', 50, False),
            ('other-engine', 'neomacs', 10 ** 6, False),
        ):
            with self.subTest(case=label):
                batch = pb.Batch.__new__(pb.Batch)
                batch.ctx, batch.env, batch.world_ceiling = None, {'romacs': {}}, 100
                waited = []
                with mock.patch.object(pb.staging, 'boot_instructions', return_value=boots), \
                     mock.patch.object(pb.staging, 'wait_for_world', side_effect=lambda *a: waited.append(a)):
                    if should_refuse:
                        with self.assertRaises(pb.Refused):
                            batch.check_world(engine)
                        self.assertEqual(len(waited), 1)
                    else:
                        batch.check_world(engine)
                        self.assertEqual(waited, [])

    def test_prepare_batch_world_recognizes_prebuilt_worlds(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            binary = root / 'romacs-vm-gui'
            binary.write_text('')
            (root / 'romacs-vm-gui.worlds').mkdir()
            (root / 'romacs-vm-gui.worlds/batch.rwi').write_bytes(b'world')
            ctx = mock.Mock(engines={'romacs': str(binary)})
            with mock.patch.object(pb.staging, 'boot_instructions', return_value=10_000_000), \
                 mock.patch.object(pb.staging, 'wait_for_world', side_effect=AssertionError('must not wait')):
                self.assertEqual(pb.prepare_batch_world(ctx, {'XDG_CACHE_HOME': str(root / 'cache')}), 20_000_000)

    def test_headline_corpus_order_filtering_and_sha256_verification(self):
        with tempfile.TemporaryDirectory() as directory:
            tree = Path(directory)
            for name, data in [('src/z.h', b'z\n'), ('src/a.c', b'a\n'), ('src/b.c', b'b'),
                               ('lisp/sub/bad.el', b'\xc3\xa9\n'), ('lisp/sub/x.el', b'x\n'),
                               ('lisp/sub.el', b's\n'), ('lisp/y.el', b'y\n'), ('lib-src/a.c', b'c\n'), ('test/z.el', b'last\n')]:
                path = tree / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(data)
            got = headline.corpus(tree, minimum=11)
            self.assertEqual(got, b'a\nz\ns\nx\ny\nc\n')
            digest = headline.sha256(got).hexdigest()
            self.assertEqual(headline.verify_corpus(got, digest), digest)
            with self.assertRaisesRegex(ValueError, 'pinned SHA-256'):
                headline.verify_corpus(got + b'!', digest)

    def test_headline_package_uses_local_mirror_and_refuses_wrong_pin(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / 'perfbench-packages/gptel'
            source.mkdir(parents=True)
            pb.git('init', '-q', cwd=source)
            (source / 'gptel.el').write_text("(provide 'gptel)\n")
            pb.git('add', 'gptel.el', cwd=source)
            pb.git('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.org', 'commit', '-qm', 'pkg', cwd=source)
            pin = pb.git('rev-parse', 'HEAD', cwd=source).strip()
            work = root / 'work'
            work.mkdir()
            env = {'PATH': os.environ['PATH'], 'HOME': str(root / 'home'), 'GIT_ALLOW_PROTOCOL': 'file',
                   'ROMACS_GNU_SOURCE': str(root / 'mirror')}
            with mock.patch.dict(os.environ, env, clear=True):
                checkout = pb.headline_package(work, 'gptel', 'https://invalid.example/gptel', pin)
                with self.assertRaisesRegex(pb.Refused, 'does not match its pinned checkout'):
                    pb.headline_package(work, 'gptel', 'https://invalid.example/gptel', '0' * 40)
            self.assertEqual(pb.git('rev-parse', 'HEAD', cwd=checkout).strip(), pin)

    def test_gnu_build_records_version_commit_and_sha256(self):
        for label, commit_sexp, want_commit, pkg in (('with-commit', '"abc"', 'abc', 'emacs-x 1-1'),
                                                     ('without-commit', 'nil', None, None)):
            with self.subTest(case=label), tempfile.TemporaryDirectory() as directory, \
                 mock.patch.object(pb.common, 'package_of', return_value=pkg):
                path = Path(directory) / 'emacs'
                path.write_text(f'#!/bin/sh\necho noise\necho \'("32.0.50" {commit_sexp} t)\'\n')
                path.chmod(0o755)
                build = pb.gnu_build(str(path))
                self.assertEqual((build['version'], build['commit'], build['native'], build['package'], len(build['sha256'])),
                                 ('32.0.50', want_commit, True, pkg, 64))

    def test_neomacs_build_resolves_wrapper_program(self):
        with tempfile.TemporaryDirectory() as directory:
            program = Path(directory) / '.neomacs-wrapped'
            program.write_text('#!/bin/sh\necho Neomacs 1.2\n')
            program.chmod(0o755)
            wrapper = Path(directory) / 'neomacs'
            wrapper.write_text(f'#!/bin/sh\nexec -a "$0" "{program}" "$@"\n')
            wrapper.chmod(0o755)
            build = pb.neomacs_build(type('Args', (), {'neomacs': str(wrapper), 'neomacs_commit': 'abc'}))
        self.assertEqual((build['program'], build['version'], build['commit']), (str(program), 'Neomacs 1.2', 'abc'))

    def test_installed_binary_resolves_runtime_and_stages_copies(self):
        with tempfile.TemporaryDirectory() as directory, mock.patch.dict(os.environ):
            os.environ.pop('ROMACS_RUNTIME_ROOT', None)
            prefix = Path(directory) / 'build'
            current = make_installation(prefix)
            args = type('Args', (), {'romacs': str(current), 'runtime': None, 'commit': None})
            self.assertEqual((pb.runtime_of(args), pb.commit_of(args)), ((prefix / 'share/romacs').resolve(), 'c' * 40))
            cache = Path(directory) / 'cache'
            cache.mkdir()
            with contextlib.redirect_stdout(io.StringIO()):
                staged, made = pb.stage_install(cache, current.resolve(), prefix)
            for tree in pb.INSTALL_TREES:
                self.assertTrue((staged.parent / tree).is_dir() and not (staged.parent / tree).is_symlink(), tree)
            self.assertEqual((made['files'], (staged.parent / 'assets/fonts/a.ttf').is_file()), (1, True))

    def test_compile_report_rejects_failed_exit_or_non_json(self):
        self.assertEqual(pb.compile_report(2, 'compiling\n{"files": 3}\n', ''), {'files': 3})
        for label, code, out, err, pat in (
            ('code-2-no-json', 2, '', 'no usable runtime tree', r'\(2\), with no report:\nno usable runtime tree'),
            ('code-1-with-json', 1, '{"files": 1}', 'boom', r'\(1\)'),
            ('code-0-bad-json', 0, 'not json', 'not json', 'not json'),
        ):
            with self.subTest(case=label):
                with self.assertRaisesRegex(SystemExit, pat):
                    pb.compile_report(code, out, err)

    def test_store_note_reports_source_fallback_compiles_and_unreported_runs(self):
        for label, samples, expected in (
            ('missed-source-load',
             [{'loaded': ['/r/org.el', '/r/ox.el'], 'compiled': {'/r/org.el'}, 'published': 0},
              {'loaded': ['/r/org.el', '/r/ox.el'], 'compiled': {'/r/org.el', '/r/ox.el'}, 'published': 0}],
             '1 of 2 loads compiled, read as source: ox.el'),
            ('all-compiled', [{'loaded': ['/r/a.el'], 'compiled': {'/r/a.el'}, 'published': 0}], '1 of 1 loads compiled'),
            ('no-loads', [{'loaded': None, 'compiled': set(), 'published': 0}], '0 of 0 loads compiled'),
            ('compiled-during-row', [{'loaded': ['/r/a.el'], 'compiled': {'/r/a.el'}, 'published': 2}],
             '2 artifacts compiled during this row'),
            ('harness-excluded', [{'loaded': [str(pb.HARNESS / 'parity-probe.el'), '/h/.config/romacs/init.el', '/r/a.el'],
                                   'compiled': {'/r/a.el'}, 'published': 0}], '1 of 1 loads compiled'),
            ('unreported', [{'loaded': [], 'compiled': set(), 'published': 0, 'unreported': True},
                            {'loaded': ['/r/a.el'], 'compiled': {'/r/a.el'}, 'published': 0}],
             'loads not checked in 1 of 2 runs'),
        ):
            with self.subTest(case=label):
                self.assertIn(expected, pb.store_note(samples))

    def test_store_since_tracks_use_log_mark_compaction_and_pruned_compiles(self):
        with tempfile.TemporaryDirectory() as directory:
            store = Path(directory)
            (store / 'gen/old').mkdir(parents=True)
            (store / 'gen/old/a.rlc').write_text('')
            os.utime(store / 'gen/old/a.rlc', ns=(1, 1))
            log = store / 'gen/use.log'
            log.write_text('a/1\t/r/old.el\n')
            marks = pb.store_marks(store)
            with log.open('a') as out:
                out.write('a/2\t/r/new.el\n')
            (store / 'gen/old/a.rlc').unlink()
            (store / 'gen/new').mkdir()
            (store / 'gen/new/b.rlc').write_text('')
            self.assertEqual(pb.store_since(store, marks), {'compiled': {'/r/new.el'}, 'published': 1})
            log.write_text('a/3\t/r/x.el\n')
            self.assertEqual(pb.store_since(store, {'logs': {log: 10 ** 6}, 'at': time.time_ns() + 10 ** 12}),
                             {'compiled': set(), 'published': 1})

    def _make_verified_install(self, root, *, with_build_json=True, sha_override=None):
        prefix = root / 'build'
        binary = make_installation(prefix).resolve()
        lisp_dir = prefix / 'share/romacs/lisp'
        os.utime(lisp_dir / 'bundled.json', (1000.0, 1000.0))
        store = binary.with_name(f'{binary.name}.lisp')
        ids_dir = store / 'ids'
        ids_dir.mkdir(parents=True)
        rlcs, total_bytes = {}, 0
        for idx, (rel, body) in enumerate({'subr.el': "(provide 'subr)\n", 'extra.el': "(provide 'extra)\n"}.items()):
            path = lisp_dir / rel
            path.write_text(body)
            os.utime(path, (1000.0, 1000.0))
            (ids_dir / pb.staging._id_cache_name(path.stat())).write_text(hashlib.sha256(path.read_bytes()).hexdigest())
            key_dir = store / '0123456789abcdef' / f'key{idx}'
            key_dir.mkdir(parents=True)
            rlc = key_dir / f'{rel}.rlc'
            payload = b'\x00/lisp/' + rel.encode() + b'\x00' + (b'P' * 640)
            checksum = pb.rlc_checksum(payload)
            assert checksum is not None, 'libxxhash required for RLC7 fixture'
            rlc.write_bytes(b'RLC7\n' + checksum + payload)
            os.utime(rlc, (2000.0, 2000.0))
            total_bytes += rlc.stat().st_size
            rlcs[rel] = rlc
        if with_build_json:
            sha = sha_override if sha_override is not None else hashlib.sha256(binary.read_bytes()).hexdigest()
            (prefix / 'build.json').write_text(json.dumps({'commit': 'c' * 40, 'binary_sha256': sha}))
        else:
            (prefix / 'build.json').unlink(missing_ok=True)
        (prefix / 'compile-lisp.log').write_text(json.dumps({
            'files': 2, 'compiled': 2, 'compiled_before': 0, 'source_only': [], 'errors': [], 'failed': [],
            'artifact_bytes': total_bytes, 'store_bytes': total_bytes, 'store': str(store),
        }) + '\n')
        return prefix, binary, store, lisp_dir / 'subr.el', rlcs

    def test_reuse_runtime_uses_verified_compiled_store_without_staging(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            prefix, binary, store, _, _ = self._make_verified_install(root)
            (root / 'cache').mkdir()
            with mock.patch.object(pb.staging, 'stage_install', side_effect=AssertionError('must not stage')), \
                 contextlib.redirect_stdout(io.StringIO()):
                got_bin, got_rt, got_store, meta = pb.resolve_romacs_runtime(
                    root / 'cache', binary, prefix / 'share/romacs', reuse_runtime=True)
            self.assertEqual((got_bin, got_rt, got_store, meta['reused'], meta['files']),
                             (binary, (prefix / 'share/romacs').resolve(), store, True, 2))

    def test_reuse_runtime_refuses_stale_or_corrupt_install_and_stages_anew(self):
        def corrupt_rlc_tail(_s, _l, rlcs):
            raw = bytearray(rlcs['subr.el'].read_bytes())
            raw[600] ^= 0x01
            rlcs['subr.el'].write_bytes(bytes(raw))
            os.utime(rlcs['subr.el'], (2000.0, 2000.0))

        cases = [
            ('missing-build-json', {'with_build_json': False}, None, 'build.json'),
            ('binary-sha-mismatch', {'sha_override': '0' * 64}, None, 'sha256'),
            ('newer-el-source', {}, lambda _s, f, _r: os.utime(f, (3000.0, 3000.0)), 'subr.el is newer than compiled store'),
            ('deleted-rlc', {}, lambda _s, _f, r: r['extra.el'].unlink(), '.rlc'),
            ('modified-el-same-mtime', {}, lambda _s, f, _r: (f.write_text("(provide 'SUBR)\n"), os.utime(f, (1000.0, 1000.0))), 'subr.el'),
            ('ids-content-sha-mismatch', {}, lambda s, f, _r: (s / 'ids' / pb.staging._id_cache_name(f.stat())).write_text('0' * 64), 'content sha256 disagrees'),
            ('corrupt-rlc-past-512', {}, corrupt_rlc_tail, 'corrupt artifact checksum'),
        ]
        for label, kwargs, tamper, expected_reason in cases:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                prefix, binary, store, lisp_file, rlcs = self._make_verified_install(root, **kwargs)
                if tamper is not None:
                    tamper(store, lisp_file, rlcs)
                reused, reason = pb.verify_reusable_runtime(binary, prefix / 'share/romacs')
                self.assertIsNone(reused)
                self.assertIn(expected_reason, reason)
                (root / 'cache').mkdir()
                staged_bin = root / 'staged/romacs-vm-gui'
                with mock.patch.object(pb.staging, 'stage_install', return_value=(staged_bin, {'files': 2})) as stage, \
                     contextlib.redirect_stderr(io.StringIO()):
                    got_bin, *_ = pb.resolve_romacs_runtime(root / 'cache', binary, prefix / 'share/romacs', reuse_runtime=True)
                stage.assert_called_once()
                self.assertEqual(got_bin, staged_bin)


class ReadmeAndPublication(unittest.TestCase):
    def test_readme_refuses_partial_only_runs(self):
        with tempfile.TemporaryDirectory() as directory:
            data = Path(directory) / 'results.json'
            made = results([])
            made['meta']['only'] = ['syntax']
            data.write_text(json.dumps(made))
            with self.assertRaises(SystemExit) as stopped:
                readme.main([str(data), str(Path(directory) / 'README.md')])
        self.assertIn('whole run', str(stopped.exception))

    def test_readme_failed_lead_leaves_file_untouched(self):
        with self.subTest(case='refused-quoted-value-leaves-file-untouched'):
            made = lead_results(lambda m: m['rows'][3]['romacs'].update(wall_refused=m['rows'][3]['romacs'].pop('wall')))
            self.assertEqual(readme.lead_missing(made), ['open-xdisp-romacs', 'open-xdisp-speedup'])
            with self.assertRaisesRegex(SystemExit, 'open-xdisp-romacs'):
                readme.lead_section(made)
            with tempfile.TemporaryDirectory() as directory:
                path, data = Path(directory) / 'README.md', Path(directory) / 'results.json'
                original = ('<!-- perfbench-lead-begin -->\nOLD\n<!-- perfbench-lead-end -->\n'
                            '<!-- perfbench-session-begin -->\nOLD\n<!-- perfbench-session-end -->\n')
                path.write_text(original)
                data.write_text(json.dumps(made))
                with self.assertRaises(SystemExit):
                    readme.main([str(data), str(path)])
                self.assertEqual(path.read_text(), original)
        with self.subTest(case='refused-unquoted-value-allowed'):
            def refuse_unquoted(made):
                made['rows'].append(pb.row('session vc-dir', 'session', 'run', {'wall_refused': 1.0}, {'wall_refused': 1.0}, 3))
                made['rows'][3]['romacs']['block_refused'] = 1.0
                made['rows'][4]['gnu']['first_refused'] = 1.0
            self.assertEqual(readme.lead_missing(lead_results(refuse_unquoted)), [])
        with self.subTest(case='unknown-placeholder-reported'):
            self.assertEqual(readme.lead_missing(lead_results(), 'a {{no-such-number}} b'), ['no-such-number'])

    def test_readme_preserves_unmeasured_blocks(self):
        with tempfile.TemporaryDirectory() as directory:
            path, data = Path(directory) / 'README.md', Path(directory) / 'results.json'
            path.write_text('<!-- perfbench-lead-begin -->\nOLD LEAD\n<!-- perfbench-lead-end -->\n'
                            '<!-- perfbench-table-begin -->\nOLD EDITOR\n<!-- perfbench-table-end -->\n'
                            '<!-- perfbench-elb-begin -->\nOLD ELB\n<!-- perfbench-elb-end -->\n')
            data.write_text(json.dumps(results([member_row('fibn', {'wall': 2.0}, {'wall': 1.0}, {'wall': 1.0})])))
            with contextlib.redirect_stderr(io.StringIO()):
                readme.main([str(data), str(path)])
            text = path.read_text()
        self.assertIn('OLD LEAD', text)
        self.assertIn('OLD EDITOR', text)
        self.assertNotIn('OLD ELB', text)
        self.assertIn('| fibn |', text)

    def test_readme_commits_requires_matching_engines_and_full_git_count(self):
        self.assertNotEqual(pb.UPSTREAM, pb.PIN)
        self.assertEqual(len(pb.UPSTREAM), 40)
        by_name = {r['row']: r for r in lead_results()['rows']}
        for label, rows_map, history, want in (
            ('matching-full', by_name, 183574, '183,574'),
            ('short-of-git', by_name, 194171, None),
            ('engine-mismatch', {**by_name, readme.VC_HISTORY: {**by_name[readme.VC_HISTORY], 'romacs': {'check': '2000 def'}}}, 183574, None),
        ):
            with self.subTest(case=label):
                self.assertEqual(readme.commits(rows_map, history), want)

    def test_readme_wins_qualification_rules(self):
        hl_case = headline.ROWS[0]
        hl_row = pb.headline_row(hl_case, 1, {'gnu': headline.figures([{'wall': 1, 'instructions': 100, 'check': 20}]),
                                              'romacs': headline.figures([{'wall': .1, 'instructions': 10, 'check': 20}])})
        for label, rows, meta_extra, want in (
            ('all-metrics-clear-margin',
             [member_row('win', {'instructions': 100, 'wall': 1.0}, {'instructions': 10, 'wall': .1}, {'instructions': 50, 'wall': .5}),
              member_row('split', {'instructions': 100, 'wall': 1.0}, {'instructions': 100, 'wall': 1.0}, {'instructions': 50, 'wall': 1.5}),
              member_row('close', {'instructions': 100, 'wall': 1.0}, {'instructions': 100, 'wall': 1.0}, {'instructions': 90, 'wall': .9}),
              member_row('no-wall', {'instructions': 100}, {'instructions': 100}, {'instructions': 50})],
             {}, {('elb win', 'GNU', .5, .5, None), ('elb no-wall', 'GNU', .5, None, None),
                  ('elb no-wall', 'GNU native', .5, None, None)}),
            ('negative-and-summaries-disqualified',
             [pb.row('key C-f', 'gui', 'key', {'instructions': -100, 'wall': 1.0}, {'instructions': -10, 'wall': .5}, 3),
              member_row('noise', {'instructions': 100}, {'instructions': 100}, {'instructions': -5}),
              member_row('geometric mean', {'instructions': 100}, {'instructions': 100}, {'instructions': 5})],
             {}, set()),
            ('session-ignores-instructions-and-keeps-ratio-order',
             [pb.row('session vc-dir', 'session', 'run', {'wall': 1.0, 'block': 1.0, 'instructions': 100},
                     {'wall': .5, 'block': .1, 'instructions': 500}, 3)],
             {}, {('session vc-dir', 'GNU', 5.0, .5, .1)}),
            ('session-slower-wall-disqualified',
             [pb.row('session vc-dir', 'session', 'run', {'wall': 1.0, 'block': 1.0}, {'wall': 2.0, 'block': .1}, 3)], {}, set()),
            ('headline-gate-disqualified', [dict(hl_row)], {'romacs_profile': 'gate'}, set()),
            ('headline-release-qualifies', [dict(hl_row)], {'romacs_profile': 'release'}, {(hl_case.name, 'GNU', .1, .1, None)}),
        ):
            with self.subTest(case=label):
                made = results(rows)
                made['meta'].update(meta_extra)
                got = {(m['row'], rival, instr, wall, block) for m, rival, instr, wall, block in readme.wins(made)}
                self.assertEqual(got, want)

    def test_readme_headers_distinguish_source_install_and_gnu_engine(self):
        base = results([pb.row('startup', 'batch', 'run', {'wall': .05}, {'wall': .1}, 3),
                        member_row('fibn', {'wall': 2.0}, {'wall': 1.0}, {'wall': 1.0})])
        for label, meta_extra, must_have, must_not in (
            ('source-run', {}, ('from source', 'not how an installation runs'), ('--compile-lisp-tree',)),
            ('compiled-install', {'install': {'files': 100, 'not_compiled': 3}},
             ('97 of the 100 files', '--compile-lisp-tree'), ('not how an installation runs',)),
            ('installed-gnu-with-commit-and-pkg',
             {'gnu_build': {'version': '32.0.50', 'commit': 'c' * 40, 'package': 'emacs-x 1-1', 'native': True}},
             ('the installed GNU Emacs 32.0.50, commit `cccccccc`, package emacs-x 1-1, natively compiled; the inputs are pinned at `bbbbbbbb`',),
             ('pinned at commit',)),
            ('pinned-oracle',
             {'gnu_build': {'version': '32.0.50', 'commit': 'b' * 40, 'package': None, 'native': True}},
             ('GNU Emacs 32.0.50 pinned at commit `bbbbbbbb`, natively compiled, the inputs pinned there too',),
             ('the installed GNU',)),
            ('installed-gnu-without-commit',
             {'gnu_build': {'version': '32.0.50', 'commit': None, 'package': None, 'native': True}},
             ('the installed GNU Emacs 32.0.50, natively compiled',), ('pinned at commit',)),
            ('legacy-run-without-gnu-build', {}, ('pinned GNU Emacs `bbbbbbbb`',), ('the installed GNU',)),
        ):
            with self.subTest(case=label):
                made = {'meta': {**base['meta'], **meta_extra}, 'skipped': [], 'rows': base['rows']}
                text = readme.section(made) + '\n' + readme.elb_section(made)
                for expected in must_have:
                    self.assertIn(expected, text)
                for forbidden in must_not:
                    self.assertNotIn(forbidden, text)

    def test_readme_public_strips_local_paths_without_mangling_ratios(self):
        self.assertEqual(readme.public('refused: timed out after 900s: -Q --batch -l /home/someone/tree/perfbench.el'),
                         'refused: timed out after 900s: -Q --batch -l perfbench.el')
        self.assertEqual(readme.public('wall refused: load 9.0 > 8.0; '), 'wall refused: load 9.0 > 8.0')
        self.assertEqual(readme.public('GNU 927/929 expected, Romacs 890/929 expected'),
                         'GNU 927/929 expected, Romacs 890/929 expected')


class SelectionAndMailParity(unittest.TestCase):
    def test_catalogue_names_are_unique_without_commas(self):
        names = [name for name, _ in pb.catalogue()]
        self.assertEqual((len(names), [n for n in names if ',' in n]), (len(set(names)), []))

    def test_selection_filters_opt_in_areas_globs_and_unknown_words(self):
        cat = pb.catalogue()
        names = [name for name, _ in cat]
        opt_in = {c.name for c in headline.ROWS} | {n for n, _ in pb.MAIL_ROWS}
        with self.subTest(case='default-excludes-opt-in'):
            self.assertEqual(pb.selection(None, cat), ([n for n in names if n not in opt_in], False))
        with self.subTest(case='areas-and-globs'):
            chosen, every = pb.selection(['syntax,typing'], cat)
            self.assertFalse(every)
            self.assertEqual(chosen, [n for n in names if n in chosen])
            self.assertIn('key self-insert text', chosen)
            self.assertNotIn('prim gethash', chosen)
            self.assertEqual(pb.selection(['stream 100-byte chunk into * MB chat'], cat),
                             ([c.name for c in headline.ROWS if c.operation == 'stream'], False))
        with self.subTest(case='elb-elisp-and-opt-in-areas'):
            for word in ('elb', 'elisp'):
                self.assertTrue(pb.selection([word], cat)[1])
            self.assertIn('elb fibn', pb.selection(['elb fibn'], cat)[0])
            self.assertNotIn('elb *', pb.selection(['elb *'], cat)[0])
            self.assertEqual(pb.selection(['headline'], cat), ([c.name for c in headline.ROWS], False))
            self.assertEqual(pb.selection(['mail'], cat), ([n for n, _ in pb.MAIL_ROWS], False))
        with self.subTest(case='unknown-word-stops-run'):
            with self.assertRaisesRegex(SystemExit, 'no-such-row'):
                pb.selection(['syntax', 'no-such-row'], cat)

    def test_plan_includes_only_runners_with_wanted_rows(self):
        steps = pb.plan(None, {'prim gethash', 'key C-f text'}, False)
        self.assertEqual(len(steps), 2)
        self.assertTrue(all(any(n in ('prim gethash', 'key C-f text') for n in names) for names, _ in steps))
        self.assertFalse(any('visit edit save 1 GB' in names for names, _ in steps))
        mail_names = [n for n, _ in pb.MAIL_ROWS]
        self.assertEqual([names for names, _ in pb.plan(None, set(mail_names), False)], [mail_names])
        hl_names = [c.name for c in headline.ROWS]
        self.assertEqual([names for names, _ in pb.plan(None, set(hl_names), False)], [[n] for n in hl_names])

    def test_mail_index_parity(self):
        rm_ok = 'indexed 1000/1000\n{"messages": 1000, "threads": 200}\n'
        self.assertEqual(pb.verify_index_parity('cold', 1000, 200, rm_ok, 1000, 200), '1000/200')
        for label, nm_m, rm_out, pat in (
            ('notmuch-count-mismatch', 999, rm_ok, 'index count mismatch'),
            ('romacs-thread-mismatch', 1000, '{"messages": 1000, "threads": 199}', 'index count mismatch'),
            ('missing-json-summary', 1000, 'not json', 'no JSON summary'),
        ):
            with self.subTest(case=label):
                with self.assertRaisesRegex(pb.Refused, pat):
                    pb.verify_index_parity('cold', nm_m, 200, rm_out, 1000, 200)

    def test_mail_search_parity(self):
        nm_ok = json.dumps([{'subject': 'Re: Perfbench topic 1', 'total': 5}, {'subject': 'Perfbench topic 2', 'total': 1}])
        rm_ok = json.dumps([{'subject': 'Perfbench topic 1', 'total': 5}, {'subject': 'Perfbench topic 2', 'total': 1}])
        self.assertEqual(pb.verify_search_parity('search', nm_ok, rm_ok, 2), '2 threads')
        for label, nm_out, rm_out, pat in (
            ('row-count-mismatch', '[]', rm_ok, 'row count mismatch'),
            ('subject-mismatch', nm_ok, json.dumps([{'subject': 'Different', 'total': 5}, {'subject': 'Perfbench topic 2', 'total': 1}]), 'differ'),
            ('total-mismatch', nm_ok, json.dumps([{'subject': 'Perfbench topic 1', 'total': 4}, {'subject': 'Perfbench topic 2', 'total': 1}]), 'differ'),
        ):
            with self.subTest(case=label):
                with self.assertRaisesRegex(pb.Refused, pat):
                    pb.verify_search_parity('search', nm_out, rm_out, 2)

    def test_mail_show_parity(self):
        def make_pair(count=5, rm_id0='msg-0@bench', body0=f'hello {pb.RARE_TOKEN}', rm_body1=None):
            nm = [{'id': f'msg-{i}@bench', 'headers': {'Subject': 'S'},
                   'body': [{'content': body0 if i == 0 else f'body {i}'}]} for i in range(count)]
            rm = [{'message_id': rm_id0 if i == 0 else f'msg-{i}@bench',
                   'body': body0 if i == 0 else (rm_body1 if i == 1 and rm_body1 is not None else f'body {i}')}
                  for i in range(count)]
            return json.dumps([[[[m, []] for m in nm]]]), json.dumps({'messages': rm})

        self.assertEqual(pb.verify_show_parity(*make_pair(), 5, pb.RARE_TOKEN), '5 msgs')
        for label, kwargs, pat in (
            ('count-mismatch', {'count': 4}, 'message count mismatch'),
            ('message-id-mismatch', {'rm_id0': 'wrong@bench'}, 'Message-ID mismatch'),
            ('empty-body', {'body0': '   '}, 'empty message body'),
            ('body-mismatch', {'rm_body1': 'corrupted body 1'}, 'body mismatch for msg-1@bench'),
            ('missing-token', {'body0': 'plain text without token'}, pb.RARE_TOKEN),
        ):
            with self.subTest(case=label):
                with self.assertRaisesRegex(pb.Refused, pat):
                    pb.verify_show_parity(*make_pair(**kwargs), 5, pb.RARE_TOKEN)

    def test_mail_tag_parity(self):
        self.assertEqual(pb.verify_tag_parity('tag', 300, 0, 299, 1, 300, 0), 'inbox 300->299->300')
        for label, args, pat in (
            ('mutation-not-applied', (300, 0, 300, 0, 300, 0), 'tag mutation did not apply'),
            ('restore-not-applied', (300, 0, 299, 1, 299, 1), 'tag restore did not apply'),
        ):
            with self.subTest(case=label):
                with self.assertRaisesRegex(pb.Refused, pat):
                    pb.verify_tag_parity('tag', *args)

    def test_prepare_batch_world_takes_the_default_store_the_build_makes(self):
        """An older build keeps its worlds in `worlds', a newer in `worlds-2'."""
        with tempfile.TemporaryDirectory() as directory:
            binary = Path(directory) / 'romacs-vm-gui'
            ctx = mock.Mock(engines={'romacs': str(binary)})
            def prepare(name, status=0):
                make = f'mkdir -p "$XDG_CACHE_HOME/romacs/{name}" && : > "$XDG_CACHE_HOME/romacs/{name}/a.rwi"' if name else ':'
                binary.write_text(f'#!/bin/sh\n[ "$*" = "--world-build --batch" ] || exit 9\n{make}\necho said >&2\nexit {status}\n')
                binary.chmod(0o700)
                cache = tempfile.mkdtemp(dir=directory)
                with mock.patch.object(pb.staging, 'boot_instructions', return_value=100), \
                     mock.patch.object(pb.staging, 'wait_for_world') as wait:
                    ceiling = pb.prepare_batch_world(ctx, {'XDG_CACHE_HOME': cache, 'PATH': '/usr/bin:/bin'})
                wait.assert_called_once()
                return ceiling
            self.assertEqual([prepare('worlds'), prepare('worlds-2')], [25, 25])
            for name, status in ((None, 0), ('elsewhere', 0), ('worlds-2', 1)):
                with self.assertRaisesRegex(SystemExit, 'built no batch world .*said'):
                    prepare(name, status)


if __name__ == '__main__':
    unittest.main()
