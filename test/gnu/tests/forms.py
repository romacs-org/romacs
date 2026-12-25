"""The runner's plan of a Lisp test file whose top-level forms each start a
line, made without the GNU Emacs that extracts one in `run.py`."""
import json
import re

import run


def plan(rel, scratch):
    """REL's top-level forms as `run.extract` gives them, written in SCRATCH."""
    text = (run.RUN_TESTS / rel).read_text()
    # The names a file's own shorthands expand (fns-tests.el's `ft-').
    declared = re.search(r'^;; read-symbol-shorthands: .*', text, re.M)
    shorthands = re.findall(r'\("([^"]+)" \. "([^"]+)"\)', declared[0]) if declared else []
    forms = []
    for start in re.finditer(r'^\(', text, re.M):
        # Up to the next form, less the comments and blank lines before it.
        source = re.split(r'^\(', text[start.start() + 1:], maxsplit=1, flags=re.M)[0]
        source = re.sub(r'(?:\n(?:;.*)?)+\Z', '', '(' + source)
        defined = re.match(r'\(ert-deftest (\S+)', source)
        name = defined and defined[1]
        for short, long in shorthands:
            if name and name.startswith(short):
                name = long + name.removeprefix(short)
        forms.append({'ordinal': len(forms) + 1, 'line': text.count('\n', 0, start.start()) + 1,
                      'deftest': name, 'source': source})
    out = scratch / (rel.replace('/', '__') + '.plan.json')
    made = {'file': str(run.RUN_TESTS / rel), 'forms': forms, 'shorthands': shorthands}
    out.write_text(json.dumps(made))
    return dict(made, path=str(out))
