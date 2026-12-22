"""tools/ci/hosted-checks: what counts as a commit's hosted checks passing."""
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
LOADER = SourceFileLoader('hosted_checks', str(ROOT / 'tools/ci/hosted-checks'))
checks = module_from_spec(spec_from_loader('hosted_checks', LOADER))
LOADER.exec_module(checks)


def run(number=7, **conclusions):
    """A run whose jobs all passed but those CONCLUSIONS names by first word."""
    jobs = []
    for name in checks.REQUIRED:
        said = conclusions.get(name.split()[-1], 'success')
        if said is None:
            continue
        job = dict(name=name, status='completed', conclusion=said, runner_id=3, steps=[{}])
        if said == 'no runner':
            job.update(conclusion='cancelled', runner_id=0, steps=[])
        elif said == 'in_progress':
            job.update(status=said, conclusion=None)
        jobs.append(job)
    return dict(id=number, html_url=f'runs/{number}'), jobs


class HostedChecksTests(unittest.TestCase):
    def judged(self, *runs):
        state, lines = checks.judge(list(runs))
        return state, '\n'.join(lines)

    def test_every_job_must_pass_in_one_run(self):
        self.assertEqual(self.judged(run())[0], checks.PASSED)
        # d6c679a8d4's run: only the macOS base job failed.
        state, text = self.judged(run(layer='failure'))
        self.assertEqual(state, checks.FAILED)
        self.assertIn('macOS base crates and host layer: failure', text)
        halves = self.judged(run(8, layer='cancelled'), run(7, helpers='cancelled'))
        self.assertEqual(halves[0], checks.INCOMPLETE)
        self.assertEqual(self.judged(run(8, layer='no runner'), run(7))[0], checks.PASSED)

    def test_what_did_not_run_never_passes(self):
        self.assertEqual(self.judged()[0], checks.INCOMPLETE)
        for said in (None, 'skipped', 'cancelled', 'in_progress', 'no runner'):
            self.assertEqual(self.judged(run(layer=said))[0], checks.INCOMPLETE, said)
        # 50892049697: no macOS runner. A job that failed is not hidden by one that never ran.
        self.assertIn('gh run rerun 7 --failed', self.judged(run(layer='no runner'))[1])
        self.assertEqual(self.judged(run(layer='no runner', helpers='failure'))[0], checks.FAILED)
        self.assertEqual(self.judged(run(8, layer='no runner'), run(7, layer='timed_out'))[0], checks.FAILED)

    def test_the_required_jobs_are_the_workflows(self):
        text = (ROOT / '.github/workflows/pr.yml').read_text()
        names = re.findall(r'^    name: (.+)$', text, re.M)
        names.remove('Protocol tests (${{ matrix.os }})')
        self.assertEqual(sorted(names), sorted(checks.REQUIRED))

    def test_routine_checks_cannot_qualify_a_release(self):
        self.assertFalse(checks.full_run(dict(event='push', head_branch='beta')))
        self.assertFalse(checks.full_run(dict(event='pull_request', head_branch='ci/full')))
        self.assertTrue(checks.full_run(dict(event='push', head_branch='ci/full')))
        self.assertTrue(checks.full_run(dict(event='workflow_dispatch', head_branch='beta')))
        self.assertIn('dispatch pr.yml', self.judged()[1])
        candidate, jobs = run()
        routine = [job for job in jobs if job['name'] == 'Source checks']
        for os in ('ubuntu-24.04', 'macos-15'):
            routine.append(dict(routine[0], name=f'Protocol tests ({os})'))
        self.assertEqual(self.judged((candidate, routine))[0], checks.INCOMPLETE)

    def test_a_release_waits_for_them(self):
        text = (ROOT / '.github/workflows/release.yml').read_text()
        publish = text[text.index('\n  publish:'):]
        self.assertRegex(publish, r'\n    needs: \[build, checks\]\n')
        self.assertNotIn('always()', text)
        self.assertIn('tools/ci/hosted-checks "$GITHUB_SHA"', text)


if __name__ == '__main__':
    unittest.main()
