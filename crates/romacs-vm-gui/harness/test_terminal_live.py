"""Observer controls for the native terminal exit and resize journey."""
import json
import unittest

from terminal_live import exited_transcript


def split_scene(top, bottom):
    glyphs = []
    for y, count in ((0, top), (500, bottom)):
        header = dict(x=0, y=y, width=1800, height=40)
        glyphs.extend(dict(role='TabLine', clip=header, x=x, y=y, char=c)
                      for x, c in enumerate('*romacs-term* :exited'))
        body = dict(x=0, y=y + 40, width=1800, height=460)
        for row in range(count):
            glyphs.extend(dict(role='Text', clip=body, x=x, y=y + 40 + row * 20, char=c)
                          for x, c in enumerate('FINAL_EXIT_OUTPUT'))
    return json.dumps(dict(diagnostic='submitted-scene', glyphs=glyphs))


class TerminalObserver(unittest.TestCase):
    def test_each_pane_owns_one_copy(self):
        self.assertTrue(exited_transcript(split_scene(1, 1), 2, 1800))
        self.assertFalse(exited_transcript(split_scene(2, 0), 2, 1800))
        self.assertFalse(exited_transcript(split_scene(0, 2), 2, 1800))


if __name__ == '__main__':
    unittest.main()
