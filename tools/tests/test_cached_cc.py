"""tools/lib/cached_cc.py: a plain `cc` is cached and still links, and nothing
changes where sccache could not find a real compiler."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

LIB = Path(__file__).resolve().parents[1] / 'lib'
sys.path.insert(0, str(LIB))
import cached_cc

SCCACHE = shutil.which('sccache') or shutil.which('sccache', path=str(Path.home() / '.nix-profile/bin'))


class CachedCompilers(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.links = self.root / 'links'

    def program(self, name):
        path = self.root / name
        path.parent.mkdir(exist_ok=True)
        path.write_text('#!/bin/sh\n')
        path.chmod(0o755)
        return str(path)

    @unittest.skipUnless(SCCACHE, 'needs sccache')
    def test_a_makefiles_cc_shares_the_crates_entries_and_links(self):
        private = dict(PATH=os.defpath, HOME=str(self.root), SCCACHE_DIR=str(self.root / 'cache'),
                       SCCACHE_SERVER_UDS=str(self.root / 'socket'), SCCACHE_CONF='/dev/null')
        environment = cached_cc.through_sccache(private, SCCACHE, self.links)
        (self.root / 'answer.c').write_text('int main(void) { return 42; }\n')

        def run(*command):
            return subprocess.run(command, cwd=self.root, env=environment, stdout=subprocess.PIPE,
                                  timeout=60, check=True).stdout
        run(SCCACHE, '--start-server')
        self.addCleanup(run, SCCACHE, '--stop-server')
        run(SCCACHE, 'cc', '-c', 'answer.c', '-o', 'answer.o')  # as the cc crate calls it
        run('cc', '-c', 'answer.c', '-o', 'answer.o')
        run('cc', 'answer.o', '-o', 'answer')
        self.assertEqual(subprocess.run([self.root / 'answer']).returncode, 42)
        stats = json.loads(run(SCCACHE, '--show-stats', '--stats-format', 'json'))['stats']
        self.assertEqual((stats['cache_misses']['counts'], stats['cache_hits']['counts']),
                         ({'C/C++': 1}, {'C/C++': 1}))

    def test_no_sccache_or_no_real_compiler_changes_nothing(self):
        sccache, other = self.program('sccache'), self.program('other')
        self.program('bin/cc')
        only_cc = dict(PATH=str(self.root / 'bin'))
        for program, environment in ((str(self.root / 'absent'), dict(PATH=os.defpath)),
                                     (other, dict(PATH=os.defpath)), (sccache, only_cc)):
            with self.subTest(program=program, environment=environment):
                self.assertEqual(cached_cc.through_sccache(environment, program, self.links), environment)
                self.assertFalse(self.links.exists())


if __name__ == '__main__':
    unittest.main()
