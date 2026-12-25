#!/usr/bin/env python3
"""Non-evaluating Lisp measurements shared by Romacs workers and tools/lib/smells.py.

Read a JSON array of [file or null, source] snapshots on stdin. The installed
worker needs no repository, import path, or access to the files being judged.
"""
import bisect
import json
import re
import sys
from collections import namedtuple

LONG_FILE_LINES = 800
FILE_MARK = re.compile(r'\bSMELL\(long-file\):[ \t]*\S')
LONG_FUNCTION_LINES = 40
DEFINERS = frozenset(('defun', 'defmacro', 'defsubst', 'cl-defun', 'cl-defmacro', 'cl-defsubst',
                      'cl-defmethod', 'cl-defgeneric', 'cl-iter-defun', 'iter-defun', 'define-inline',
                      'define-minor-mode', 'define-globalized-minor-mode', 'define-derived-mode'))
# Where a definer's docstring is, when not after its argument list (the fourth element).
DOC_AT = {'define-minor-mode': 2, 'define-globalized-minor-mode': 4, 'define-derived-mode': 4}
MARK = re.compile(r'\bSMELL\(long-function\):[ \t]*\S')

# A node of the reader: KIND is 'list' (a vector, record or propertized string
# too: TEXT is its opener), 'atom' (TEXT is its name) or 'string'; START and END
# are offsets into the text; PREFIX the reader macros before it; KIDS a list's elements.
Node = namedtuple('Node', 'kind start end prefix kids text')
Function = namedtuple('Function', 'name kind line lines code data declared')

DELIMITERS = set('()[]";\'`,') | set(' \t\n\r\f')
CLOSER = {'(': ')', '#(': ')', '#s(': ')', '[': ']', '#[': ']'}


class ReadError(ValueError):
    pass


def skip_symbol(text, i):
    """The end of the symbol (or number) starting at I: `\\` escapes a character."""
    n = len(text)
    while i < n and text[i] not in DELIMITERS:
        i += 2 if text[i] == '\\' else 1
    return min(i, n)


def skip_string(text, i):
    """The end of the string whose opening quote is at I."""
    i += 1
    n = len(text)
    while i < n and text[i] != '"':
        i += 2 if text[i] == '\\' else 1
    if i >= n:
        raise ReadError(f'unterminated string at offset {i}')
    return i + 1


def skip_char(text, i):
    """The end of the character literal whose `?` is at I: its modifiers
    (`?\\C-\\M-x', `?\\^x'), one character or an escape, then what a symbol
    may hold (`?\\N{NAME}', `?\\u00e9')."""
    i += 1
    while re.match(r'\\[CMSHsA]-|\\\^', text[i:i + 3]):
        i += 2 if text[i + 1] == '^' else 3
    i += 2 if text.startswith('\\', i) else 1
    if i > len(text):
        raise ReadError('unfinished character literal')
    if text[i - 1] == 'N' and text.startswith('{', i):
        i = text.find('}', i) + 1 or len(text)
    return skip_symbol(text, min(i, len(text)))


OPENERS = ('#s(', '#(', '#[', '(', '[')
PREFIXES = (",@", "#'", "'", '`', ',')


def token(text, i):
    """(KIND, END) of the token at I of TEXT, past blanks and comments: KIND is
    'open' (then END covers the opener), 'close', 'prefix', 'string' or 'atom'."""
    c = text[i]
    if text.startswith(OPENERS, i):
        return 'open', i + next(len(o) for o in OPENERS if text.startswith(o, i))
    if c in ')]':
        return 'close', i + 1
    if text.startswith(PREFIXES, i):
        return 'prefix', i + next(len(p) for p in PREFIXES if text.startswith(p, i))
    if c == '"':
        return 'string', skip_string(text, i)
    if c == '?':
        return 'atom', skip_char(text, i)
    if text.startswith('#@', i):
        raise ReadError(f'#@ at offset {i} is not read here')
    return 'atom', max(skip_symbol(text, i + 1 if c == '#' else i), i + 1)


def tokens(text):
    """(KIND, START, END) of each token of TEXT, comments and blanks dropped."""
    i, n = 0, len(text)
    while i < n:
        if text[i] in ' \t\n\r\f':
            i += 1
        elif text[i] == ';':
            i = n if text.find('\n', i) < 0 else text.find('\n', i)
        else:
            kind, end = token(text, i)
            yield kind, i, end
            i = end


def read(text):
    """The top-level nodes of Elisp TEXT; ReadError when it does not balance."""
    stack, opened, prefix = [[]], [], ''
    for kind, start, end in tokens(text):
        if kind == 'prefix':
            prefix += text[start:end]
            continue
        if kind == 'open':
            opened.append((start, prefix, text[start:end]))
            stack.append([])
        elif kind == 'close':
            if not opened or CLOSER[opened[-1][2]] != text[start]:
                raise ReadError(f'unbalanced {text[start]!r} at offset {start}')
            begin, pre, opener = opened.pop()
            kids = stack.pop()
            stack[-1].append(Node('list', begin, end, pre, kids, opener))
        else:
            stack[-1].append(Node(kind, start, end, prefix, (), text[start:end]))
        prefix = ''
    if opened:
        raise ReadError(f'unclosed list at offset {opened[-1][0]}')
    return stack[0]


def head(node):
    """The symbol NODE, a list, starts with, or None."""
    if node.kind == 'list' and node.text == '(' and node.kids and node.kids[0].kind == 'atom':
        return node.kids[0].text
    return None


def unquoted(node):
    """Whether NODE, inside a backquote, evaluates something: an unquote in it."""
    return ',' in node.prefix or any(unquoted(k) for k in node.kids)


def literal(node):
    """Whether NODE is literal data: a quoted list or vector, a backquoted one
    without an unquote, a vector, or `(quote X)'."""
    if node.kind != 'list':
        return False
    if "'" in node.prefix.replace("#'", ''):
        return True
    if '`' in node.prefix:
        return not any(unquoted(k) for k in node.kids)
    return node.text != '(' or head(node) == 'quote'


def docstring(form):
    """The docstring node of the definition FORM, or None."""
    kind = head(form)
    at = DOC_AT.get(kind, 3)
    if kind == 'cl-defmethod':
        at = next((j + 1 for j, k in enumerate(form.kids[2:], 2) if k.kind == 'list'), len(form.kids))
    body = 0 if kind in DOC_AT or kind == 'cl-defgeneric' else 1     # a defun's lone string is its value
    return form.kids[at] if at + body < len(form.kids) and form.kids[at].kind == 'string' else None


def spanned(line_of, node):
    """The lines NODE spans."""
    return range(line_of(node.start), line_of(node.end - 1) + 1)


def code_and_data(line_of, form, doc):
    """(code lines, data lines) of FORM, its DOC node aside.  A list holds code
    on its first and last line; its elements say what the lines between hold."""
    code, data = set(), set()
    pending = [form]
    while pending:
        node = pending.pop()
        if node is doc:
            continue
        if literal(node):
            data.update(spanned(line_of, node))
        elif node.kind == 'list':
            code.update((line_of(node.start), line_of(node.end - 1)))
            pending.extend(node.kids)
        else:
            code.update(spanned(line_of, node))
    return code, data - code


def line_index(text):
    """A function from an offset of TEXT to its 1-based line."""
    starts = [0] + [m.end() for m in re.finditer('\n', text)]
    return lambda offset: bisect.bisect_right(starts, offset)


def declared(lines, first, mark=MARK):
    """Whether the comment lines directly above line FIRST hold MARK, by default that of a long function."""
    j = first - 2
    while j >= 0 and lines[j].lstrip().startswith(';'):
        if mark.search(lines[j]):
            return True
        j -= 1
    return False


def name_of(form):
    """The name of definition FORM: its symbol, a method's with its qualifiers and arguments."""
    if len(form.kids) < 2:
        return '?'
    name = written(form.kids[1])
    if head(form) != 'cl-defmethod':
        return name
    at = next((j for j, k in enumerate(form.kids[2:], 2) if k.kind == 'list'), len(form.kids))
    dispatch = [written(k) for k in form.kids[2:at]] + [specializers(form.kids[at])] if at < len(form.kids) else []
    return ' '.join([name, *dispatch])


def specializers(args):
    """A method's dispatch: its required arguments' specializers and its
    `&context' ones: `((x string) y &optional z)' -> `(string t)'."""
    kept, section = [], 'required'
    for k in args.kids:
        if k.kind == 'atom' and k.text.startswith('&'):
            section = k.text
            kept += [k.text] if section == '&context' else []
        elif section == 'required':
            kept.append(written(k.kids[1]) if k.kind == 'list' and len(k.kids) > 1 else 't')
        elif section == '&context':
            kept.append(written(k))
    return '(' + ' '.join(kept) + ')'


def written(node):
    """NODE as one line of text, its spacing and comments dropped."""
    if node.kind != 'list':
        return node.prefix + node.text.replace('\r', '\\r').replace('\n', '\\n')
    return node.prefix + node.text + ' '.join(written(k) for k in node.kids) + CLOSER[node.text]


def definitions(nodes, definers=DEFINERS):
    """The outermost forms among NODES and their descendants that one of DEFINERS starts."""
    found, pending = [], list(reversed(nodes))
    while pending:
        node = pending.pop()
        if node.kind == 'list' and not literal(node):
            if head(node) in definers:
                found.append(node)
            else:
                pending.extend(reversed(node.kids))
    return found


def functions(text, nodes=None):
    """TEXT's functions, each a Function, NODES what `read' gives of it; ReadError when TEXT does not read."""
    nodes = read(text) if nodes is None else nodes
    line_of = line_index(text)
    lines = text.splitlines()
    out = []
    for form in definitions(nodes):
        first, last = line_of(form.start), line_of(form.end - 1)
        code, data = code_and_data(line_of, form, docstring(form))
        out.append(Function(name_of(form), head(form), first, last - first + 1, len(code), len(data),
                            declared(lines, first)))
    return out


def lisp_comments(src):
    """The `;` comment text of Elisp SRC, string and character literals skipped."""
    out, i, n = [], 0, len(src)
    while i < n:
        c = src[i]
        if c == ';':
            end = src.find('\n', i)
            end = n if end < 0 else end
            out.append(src[i:end])
            i = end
        elif c in ('"', '?'):
            try:
                i = skip_string(src, i) if c == '"' else skip_char(src, i)
            except ReadError:
                break
        else:
            i += 1
    return '\n'.join(out)


def lisp_long(src, limit=LONG_FILE_LINES):
    """Line count of Elisp SRC when over LIMIT and undeclared, else None."""
    lines = len(src.splitlines())
    if lines <= limit:
        return None
    return None if FILE_MARK.search(lisp_comments(src)) else lines


def over_limit(fn, limit=LONG_FUNCTION_LINES):
    """Whether FN exceeds LIMIT without a declaration."""
    return fn.code > limit and not fn.declared


def findings(path, text):
    """Report undeclared sizes for one snapshot, independent of Git ownership."""
    def item(rule, line, symbol, message):
        result = dict(rule=rule, level='hint', line=line, symbol=symbol, message=message)
        if path is not None:
            result['file'] = path
        return result

    lines = lisp_long(text)
    if lines:
        yield item('long-file', 1, 'file', f'{lines} lines, over {LONG_FILE_LINES}; '
                   'fix: split out a cohesive module.')
    try:
        for fn in functions(text):
            if over_limit(fn):
                yield item('long-function', fn.line, fn.name,
                           f'{fn.code} code lines, over {LONG_FUNCTION_LINES}; '
                           'fix: extract a separate job into a named helper.')
    except (ReadError, RecursionError):
        yield item('style-incomplete', 1, 'read', 'Could not measure definitions; fix: check reader syntax.')


if __name__ == '__main__':
    sources = json.load(sys.stdin.buffer)
    json.dump([f for path, text in sources for f in findings(path, text)], sys.stdout)
