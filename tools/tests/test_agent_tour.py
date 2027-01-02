"""agent_tour: ordering invariants for the shared MCP tool tour."""
from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'crates/romacs-vm-gui/harness'))
import agent_tour  # noqa: E402


class AgentTour(unittest.TestCase):
    def test_task_reply_refusal_precedes_delegation(self):
        with tempfile.TemporaryDirectory() as tmp:
            registry = [('library', ['open', 'get', 'tag', 'search', 'add'])]
            steps = agent_tour.tour(Path(tmp), {'task': 'review this', 'target': {'provider': 'codex'}}, registry)
            self.assertEqual([agent_tour.step_key(t, a) for t, a, _ in steps if t == 'library'],
                             ['library add', 'library tag', 'library search', 'library get', 'library open'])
            with self.assertRaisesRegex(AssertionError, 'forget'):
                agent_tour.operation_steps(Path(tmp), registry + [('library', ['forget'])])
        names = [tool for tool, _, _ in steps]
        self.assertLess(names.index('romacs_task_reply'), names.index('romacs_delegate_task'))
        self.assertLess(names.index('romacs_task_reply'), names.index('romacs_task_send'))
        reply_args = dict(steps[names.index('romacs_task_reply')][1])
        self.assertNotIn('taskId', reply_args)


if __name__ == '__main__':
    unittest.main()
