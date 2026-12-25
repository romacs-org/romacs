"""tools/lib/tool_env.py: whose tools the job of a real tools/gate gets."""
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('tool_env', ROOT / 'tools/lib/tool_env.py')
tool_env = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool_env)
DISPLAY = ('weston', 'Xvfb', 'xauth', 'xdpyinfo', 'labwc', 'wtype')
# In place of systemd-run: what the frozen gate it is given would run.
JOB = '''#!{python}
import json, os, pathlib, runpy, shutil, subprocess, sys
frozen = next(word for word in sys.argv if word.endswith('/gate'))
gate = runpy.run_path(frozen)
home = pathlib.Path(os.environ['HOME'])
found = {{name: gate[name] for name in ('TOOLCHAIN', 'NEXTEST', 'SCCACHE', 'LABWC', 'WTYPE', 'DISPLAY_TOOLS')}}
found['fonts'] = gate['test_env'](home, home / 'private')['FONTCONFIG_FILE']
# What cargo nextest is in each, told by the directory it was made in.
found['nextest'] = [subprocess.check_output(gate['nextest_options'](home)[:2], env=e, text=True).strip()
                    for e in (gate['env'](), gate['test_env'](home, home / 'private'))]
found['path'] = [str(pathlib.Path(shutil.which(name, path=gate['gate_path']())).resolve().parent)
                 for name in ('cargo', 'rustc', 'weston', 'Xvfb')]
(home / 'job.json').write_text(json.dumps(found))
'''


class GateTools(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.repo = self.root / 'repo'
        (self.repo / 'tools/lib').mkdir(parents=True)
        shutil.copy(ROOT / 'tools/gate', self.repo / 'tools/gate')
        shutil.copy(ROOT / 'tools/lib/tool_env.py', self.repo / 'tools/lib')
        self.programs('path', 'cargo', 'rustc', 'cargo-nextest', 'sccache', *DISPLAY)
        job = self.root / 'path/systemd-run'
        job.write_text(JOB.format(python=sys.executable))
        job.chmod(0o755)
        git = ('git', '-c', 'user.name=t', '-c', 'user.email=t@t', '-c', 'commit.gpgsign=false')
        for command in (('init', '-q', '-b', 'beta'), ('add', '.'), ('commit', '-q', '-m', 'base')):
            subprocess.run([*git, *command], cwd=self.repo, check=True)

    def programs(self, directory, *names):
        place = self.root / directory
        place.mkdir(parents=True, exist_ok=True)
        for name in names:
            # Cargo's own search for a subcommand is judged with a real cargo below.
            text = 'exec cargo-nextest' if name == 'cargo' else f'echo {directory}'
            (place / name).write_text(f'#!/bin/sh\n{text}\n')
            (place / name).chmod(0o755)
        return str(place)

    def flake(self, *names):
        """A profile of the flake's with NAMES and the fonts, which the fixture's agent-env names."""
        tools = self.programs('profile/bin', *names)
        fonts = self.root / 'profile/etc/fonts/fonts.conf'
        fonts.parent.mkdir(parents=True)
        fonts.touch()
        self.agent_env(f'[ "$1" = --wait ] && touch "$HOME/asked" && echo {tools}')
        return tools, str(fonts)

    def agent_env(self, body):
        script = self.repo / 'tools/agent-env'
        script.write_text(f'#!/bin/sh\n{body}\n')
        script.chmod(0o755)

    def pins(self, **settings):
        config = self.root / '.config/environment.d/40-romacs-pins.conf'
        config.parent.mkdir(parents=True, exist_ok=True)
        config.write_text(''.join(f'{name}={value}\n' for name, value in settings.items()))

    def gate(self, *args, **env):
        return subprocess.run([sys.executable, '-IB', str(self.repo / 'tools/gate'), *args], cwd=self.repo,
                              env={'HOME': str(self.root), 'PATH': f'{self.root}/path:{os.defpath}', **env},
                              text=True, capture_output=True)

    def job(self, **env):
        done = self.gate('build', **env)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        return json.loads((self.root / 'job.json').read_text())

    def test_the_flakes_tools_reach_the_job_without_and_before_host_pins(self):
        tools, fonts = self.flake('cargo', 'rustc', 'cargo-nextest', 'sccache', *DISPLAY)
        expected = {'TOOLCHAIN': tools, 'NEXTEST': tools, 'DISPLAY_TOOLS': tools, 'SCCACHE': f'{tools}/sccache',
                    'LABWC': f'{tools}/labwc', 'WTYPE': f'{tools}/wtype', 'fonts': fonts,
                    'nextest': ['profile/bin'] * 2, 'path': [tools] * 4}
        self.assertEqual(self.job(), expected)
        self.pins(ROMACS_TOOLCHAIN_BIN='/pinned', ROMACS_GATE_FONTCONFIG='/pinned/fonts.conf')
        self.assertEqual(self.job(), expected)

    def test_the_callers_settings_win(self):
        tools, _ = self.flake('cargo', 'rustc', 'cargo-nextest', 'sccache', *DISPLAY)
        rust, nextest = (self.programs(name, 'cargo', 'rustc', 'cargo-nextest') for name in ('rust', 'nextest'))
        for named, expected in (
                ({'ROMACS_TOOLCHAIN_BIN': rust}, {'TOOLCHAIN': rust, 'nextest': ['profile/bin'] * 2}),
                ({'ROMACS_NEXTEST_BIN': nextest}, {'TOOLCHAIN': tools, 'nextest': ['nextest'] * 2}),
                ({'ROMACS_TOOLCHAIN_BIN': rust, 'ROMACS_NEXTEST_BIN': nextest},
                 {'TOOLCHAIN': rust, 'nextest': ['nextest'] * 2}),
                ({'ROMACS_SCCACHE': '/mine/sccache', 'ROMACS_TEST_LABWC': '/mine/labwc'},
                 {'SCCACHE': '/mine/sccache', 'LABWC': '/mine/labwc', 'WTYPE': f'{tools}/wtype'}),
                ({'FONTCONFIG_FILE': '/mine/fonts'}, {'fonts': '/mine/fonts'}),
                ({'ROMACS_GATE_FONTCONFIG': '/gate/fonts', 'FONTCONFIG_FILE': '/mine/fonts'}, {'fonts': '/gate/fonts'})):
            with self.subTest(named=named):
                found = self.job(**named)
                self.assertEqual({name: found[name] for name in expected}, expected)

    @unittest.skipUnless(shutil.which('cargo'), 'no cargo here')
    def test_cargo_runs_the_chosen_nextest(self):
        # Beside the other's cargo, and before one that cargo install put in a Cargo home.
        self.programs('.cargo/bin', 'cargo-nextest')
        self.programs('other-home/bin', 'cargo-nextest')
        settings = {}
        for name in ('one', 'two'):
            settings[name] = self.programs(name, 'rustc', 'cargo-nextest')
            Path(settings[name], 'cargo').symlink_to(Path(shutil.which('cargo')).resolve())
        # A store's program need not be called what cargo looks for.
        Path(settings['two'], 'cargo-nextest').rename(self.root / 'nextest-0.9')
        Path(settings['two'], 'cargo-nextest').symlink_to(self.root / 'nextest-0.9')
        for rust, nextest in (('one', 'two'), ('two', 'one'), ('one', 'one')):
            for home in ({}, {'CARGO_HOME': str(self.root / 'other-home')}):
                with self.subTest(rust=rust, nextest=nextest, home=home):
                    named = {'ROMACS_TOOLCHAIN_BIN': settings[rust], 'ROMACS_NEXTEST_BIN': settings[nextest], **home}
                    found = self.job(**named)
                    self.assertEqual((found['TOOLCHAIN'], found['nextest']), (settings[rust], [nextest] * 2))
                    # Or no later gate could reuse this one's receipt.
                    self.assertEqual(self.job(**named), found)

    def test_a_setting_that_repeats_the_hosts_pin_is_no_choice(self):
        # systemd exports the host's file to every session.
        tools, fonts = self.flake('cargo', 'rustc', 'cargo-nextest', 'sccache', *DISPLAY)
        host = self.programs('pinned', 'cargo', 'rustc', 'cargo-nextest', 'sccache', *DISPLAY)
        pins = {'ROMACS_TOOLCHAIN_BIN': host, 'ROMACS_NEXTEST_BIN': host, 'ROMACS_DISPLAY_TOOLS': host,
                'ROMACS_TEST_LABWC': f'{host}/labwc', 'ROMACS_TEST_WTYPE': f'{host}/wtype',
                'ROMACS_SCCACHE': f'{host}/sccache', 'ROMACS_GATE_FONTCONFIG': '/pinned/fonts'}
        self.pins(**pins)
        found = self.job(**pins)
        self.assertEqual(found, self.job())
        self.assertEqual((found['TOOLCHAIN'], found['SCCACHE'], found['fonts']), (tools, f'{tools}/sccache', fonts))
        rust = self.programs('rust', 'cargo', 'rustc')
        found = self.job(**pins | {'ROMACS_TOOLCHAIN_BIN': rust, 'ROMACS_GATE_FONTCONFIG': '/mine/fonts'})
        self.assertEqual((found['TOOLCHAIN'], found['nextest'], found['fonts']), (rust, ['profile/bin'] * 2, '/mine/fonts'))
        self.assertEqual(self.job(**pins, FONTCONFIG_FILE='/mine/fonts')['fonts'], '/mine/fonts')
        self.agent_env('exit 1')
        found = self.job(**pins)
        self.assertEqual((found['TOOLCHAIN'], found['SCCACHE'], found['fonts']), (host, f'{host}/sccache', '/pinned/fonts'))

    def test_what_the_flake_lacks_comes_from_host_pins_then_path(self):
        on_path = str(self.root / 'path')
        rust = self.programs('rust', 'cargo', 'rustc')
        self.pins(ROMACS_TOOLCHAIN_BIN=rust, ROMACS_TEST_LABWC='/pinned/labwc', ROMACS_GATE_FONTCONFIG='/pinned/fonts')
        expected = {'TOOLCHAIN': rust, 'NEXTEST': on_path, 'LABWC': '/pinned/labwc', 'fonts': '/pinned/fonts'}
        for body in (None, 'exit 1', 'true', f'echo {self.root}/absent/bin'):
            with self.subTest(agent_env=body):
                if body:
                    self.agent_env(body)
                found = self.job()
                self.assertEqual({name: found[name] for name in expected}, expected)
        # macOS's profile has no display tools, and a cargo that cannot run is none.
        tools, _ = self.flake('cargo', 'rustc', 'cargo-nextest', 'sccache')
        Path(tools, 'cargo').chmod(0o644)
        found = self.job()
        self.assertEqual((found['TOOLCHAIN'], found['nextest'], found['LABWC'], found['WTYPE']),
                         (rust, ['profile/bin'] * 2, '/pinned/labwc', f'{on_path}/wtype'))

    def test_half_a_group_in_the_flake_hides_no_whole_one_on_path(self):
        on_path = str(self.root / 'path')
        # A cargo without its rustc, then a weston without its Xvfb.
        for missing, setting in (('rustc', 'TOOLCHAIN'), ('Xvfb', 'DISPLAY_TOOLS')):
            with self.subTest(missing=missing):
                shutil.rmtree(self.root / 'profile', ignore_errors=True)
                tools, _ = self.flake(*({'cargo', 'rustc', 'cargo-nextest', 'sccache', *DISPLAY} - {missing}))
                rust, display = (tools, on_path) if missing == 'Xvfb' else (on_path, tools)
                # .envrc puts the profile on PATH, by a link of its own.
                (self.root / 'link').unlink(missing_ok=True)
                (self.root / 'link').symlink_to(self.root / 'profile')
                for before in ('', f'{tools}:', f'{self.root}/link/bin/:{tools}:'):
                    with self.subTest(before=before):
                        found = self.job(PATH=f'{before}{on_path}:{os.defpath}')
                        self.assertEqual(found['path'], [rust, rust, display, display])
                        self.assertEqual((found[setting], found['nextest']), (on_path, ['profile/bin'] * 2))

    def test_an_agent_env_that_does_not_answer_is_stopped(self):
        tools = self.programs('profile/bin', 'cargo')
        self.agent_env(f'sleep 15 & wait; touch {self.root}/survived; echo {tools}')
        with mock.patch.object(tool_env, 'AGENT_ENV_SECONDS', 0.5, create=True), \
             mock.patch('sys.stderr') as stderr:
            self.assertIsNone(tool_env.agent_tools(self.repo))
        self.assertIn('tools/agent-env', ''.join(call.args[0] for call in stderr.write.call_args_list))
        self.assertFalse((self.root / 'survived').exists())

    def test_help_and_usage_errors_build_no_tools(self):
        self.flake('cargo')
        self.assertEqual(self.gate('--help').returncode, 0)
        for args in (['focused'], ['reuse'], ['reuse', 'dir', 'build'], ['reuse', 'dir', 'full', 'all()', 'more'],
                     ['--mem', 'lots', 'full'], ['--mem', '0', 'build']):
            with self.subTest(args=args):
                self.assertEqual(self.gate(*args).returncode, 2)
                self.assertFalse((self.root / 'asked').exists())
        self.gate('reuse', 'absent')
        self.assertTrue((self.root / 'asked').exists())


if __name__ == '__main__':
    unittest.main()
