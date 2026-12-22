"""Observer controls for the native terminal exit and resize journey."""
import json
import unittest

from terminal_live import exited_transcript


def split_scene(top, bottom, width=1800, state=':exited'):
    glyphs = []
    for y, count in ((0, top), (500, bottom)):
        header = dict(x=0, y=y, width=width, height=40)
        glyphs.extend(dict(role='TabLine', clip=header, x=x, y=y, char=c)
                      for x, c in enumerate('*romacs-term* ' + state))
        body = dict(x=0, y=y + 40, width=width, height=460)
        for row in range(count):
            glyphs.extend(dict(role='Text', clip=body, x=x, y=y + 40 + row * 20, char=c)
                          for x, c in enumerate('FINAL_EXIT_OUTPUT'))
    return json.dumps(dict(diagnostic='submitted-scene', glyphs=glyphs))


class TerminalObserver(unittest.TestCase):
    def test_each_pane_owns_one_copy(self):
        self.assertTrue(exited_transcript(split_scene(1, 1), 2, 1800))
        self.assertFalse(exited_transcript(split_scene(2, 0), 2, 1800))
        self.assertFalse(exited_transcript(split_scene(0, 2), 2, 1800))

    def test_a_pane_is_as_wide_as_the_output_but_for_its_borders(self):
        self.assertTrue(exited_transcript(split_scene(1, 1, width=1790), 2, 1800))
        self.assertFalse(exited_transcript(split_scene(1, 1, width=2532), 2, 1800))

    def test_each_header_says_its_program_exited(self):
        self.assertFalse(exited_transcript(split_scene(1, 1, state=':running'), 2, 1800))


if __name__ == '__main__':
    unittest.main()
