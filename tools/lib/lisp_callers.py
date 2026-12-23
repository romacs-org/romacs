"""The ERT suites that reach a primitive: those naming it, or a Lisp function
at most DEPTH calls above it. Names are compared, not resolved, so a mention
counts as a call; a suite further off tests the Lisp between."""
import re

DEPTH = 2
SYMBOL = re.compile(r"[A-Za-z][\w/*+<>=!?-]*")
DEFINITION = re.compile(r'\((?:cl-)?def[a-z-]*\s+\(?([^\s()]+)')


def symbols(text):
    """The symbols TEXT names outside whole-line and trailing comments."""
    return set(SYMBOL.findall(re.sub(r'(?m)(?:^|\s);.*$', '', text)))


def definitions(texts):
    """{name: the symbols its top-level forms name} of the Lisp TEXTS."""
    found = {}
    for text in texts:
        for form in re.split(r'(?m)^(?=\()', text):
            if defined := DEFINITION.match(form):
                found.setdefault(defined[1], set()).update(symbols(form))
    return found


def reaching(primitives, texts, depth=DEPTH):
    """PRIMITIVES and the functions of TEXTS at most DEPTH calls above them."""
    reached, bodies = set(primitives), definitions(texts)
    for _ in range(depth):
        reached |= {name for name, body in bodies.items() if body & reached}
    return reached


def suites(root, declarations, lisp, tests):
    """The suites under TESTS that reach a primitive DECLARATIONS declares
    through the Lisp under LISP, all relative to ROOT."""
    primitives = re.findall(r'name = "([^"]+)"', (root / declarations).read_text())
    reached = reaching(primitives, [path.read_text() for path in sorted((root / lisp).rglob('*.el'))])
    return sorted(path.relative_to(root).as_posix() for path in (root / tests).glob('*-tests.el')
                  if symbols(path.read_text()) & reached)
