#!/usr/bin/env python3
"""What Romacs shows calls it Romacs: find strings that name Emacs, GNU or the FSF.

    own_name.py [--count] [PATH...]    (default: lisp, etc/DOC and the etc files users read)

Romacs is its own project. Its strings (messages, prompts, menus, docstrings)
and the first line of a library, which package lists show, do not name another
program as this one. Comments, copyright and licence text are not looked at.
ALLOWED holds the names that are right: other programs, licences, and the
Emacs style of keys.
"""
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
NAMED = re.compile(r"\b(?:GNU|FSF|Free Software Foundation|X?Emacs|X?Emacsen)\b|(?<![\w.])gnu\.org|\(emacs\)")
ALLOWED = re.compile("|".join((
    # Programs, formats and licences that are GNU's.
    r"GNU (?:(?:['`‘]|\\\\=['`])?(?:make|tar|ls|find|grep|egrep|sed|diff3?|diffutils|coreutils|textutils|fileutils|findutils"
    r"|binutils|readline|gettext|global|ld|linker|assembler|g?awk|sort|prolog|octave|cp|df|du|locate|stow|parallel|indent"
    r"|g?roff|troff|screen|bash|bc|gdb|debugger|libc|libtool|autoconf|automake|m4|wget|aspell|ispell"
    r"|compiler|gcc|c library|c\+\+|c\b|ada|fortran|pascal|cobol|style|coding|patch|shar|enscript|idutils|id-utils"
    r"|pg\b|privacy guard|smalltalk|cpio|xargs|stat|tls|sasl|units|gv|ghostscript|plotutils|libidn|mailutils|apl|lilypond"
    r"|long options?|extensions?)(?![\w+]))",
    r"GNU (?:Affero |Lesser |Library )?General Public License", r"GNU (?:GPL|LGPL|AGPL|FDL)", r"GNU Free Documentation",
    r"(?:published by|from) the\s+(?:;+\s*)?Free Software\s+(?:;+\s*)?Foundation",
    # The keys, as other programs call them, and Evil's state for them.
    r"Emacs[- ](?:style )?(?:keys|key ?bindings|bindings)\b", r"Emacs[- ]style", r"Enlightened \(Emacs\)",
    # The archives are GNU's own.
    r"(?:Non)?GNU ELPA", r"(?:elpa\.gnu|elpa\.nongnu)\.org\S*",
)), re.IGNORECASE)
TOKEN = re.compile(r'"(?:\\.|[^"\\])*"|;[^\n]*|\?\\?.', re.S)
HEADER = re.compile(r"\A;;; \S+ --- (.*?)(?:-\*-.*)?$", re.M)
# Generated from the libraries, tables and data no one reads, or Gnosis,
# which is developed apart.
SKIPPED = re.compile(r"(?:^|/)(?:[\w-]*loaddefs|ldefs-boot|cus-load)\.el$|/tables/|^lisp/packages/gnosis/|^lisp/international/(?:leim|quail)/")
READ_IN_ETC = ("etc/DOC", "etc/DISTRIB", "etc/HELLO", "etc/manual.org", "etc/tutorial.org")
# (file, text the string holds): right as it is, and why.
EVIL = re.compile(r"^lisp/(?:evil|packages/evil)/")  # whose states include Emacs state
EXCEPTIONS = {
    ("lisp/elisp/compiler/bytecomp.el", ";;; in Emacs version "),  # the .elc header packages parse
    ("lisp/elisp/tools/checkdoc.el", "Free Software Foundation, Inc"),  # matched in licences
    ("lisp/elisp/tools/lisp-mnt.el", "Free Software Foundation"),
    ("lisp/elisp/tools/lisp-mnt.el", "NON-FSF-OK"),
    ("lisp/elisp/tools/lisp-mnt.el", "GNU ident(1)"),
    ("lisp/help/finder-inf.el", "GNU tools for C/C++"),  # as in flymake-cc.el
    ("lisp/help/help-mode.el", "\"(emacs)\""),  # the manual a node with no file is in
    ("lisp/help/info-xref.el", "\"(emacs)\""),
    ("lisp/help/info-look.el", "(emacs)"),  # manuals looked up when installed
    ("lisp/help/info.el", "\"Emacs\""),  # a heading of the Info directory
    ("lisp/ui/romacs-landing.el", "\"Emacs\""),  # the keys, beside Vim's
    ("lisp/ui/romacs-macos.el", "Carbon Emacs"),  # another program
    ("lisp/international/emoji.el", ";; Copyright"),  # Unicode's notice, in a generated file
    ("lisp/completion/pcmpl-gnu.el", "GNU project tools"),  # the GNU tools it completes for
    ("lisp/config/package.el", "\"gnu.org\""),  # the package archives' own addresses
    ("lisp/config/package.el", "emacs-devel@gnu.org"),  # and maintainers'
    ("lisp/config/package.el", "bug-gnu-emacs@gnu.org"),
    ("etc/HELLO", "Free Software Foundation"),  # its licence
    ("lisp/editing/autoinsert.el", "GNU Free"),  # licence texts
    ("lisp/editing/autoinsert.el", "GNU General"),
    ("lisp/editing/bookmark.el", "Bookmark Format Version"),  # the file format's header
    ("lisp/editing/highlighting/htmlfontify.el", "GNU E"),  # matched in etags's output
    ("lisp/languages/c/c-ts-mode.el", "GNU, K&R"),  # an indentation style
    ("lisp/languages/c/c-ts-mode.el", "Emacs source"),  # C code of GNU Emacs, which it can edit
    ("lisp/languages/c/c-ts-mode.el", "Emacs C source"),
    ("lisp/languages/c/c-ts-mode.el", "Emacs primitives"),
    ("lisp/languages/c/cc-align.el", "Emacs C source"),
    ("lisp/languages/c/flymake-cc.el", "GNU tools for C"),
    ("lisp/languages/c/flymake-cc.el", "GNU-"),  # the GNU compilers and their message format
    ("lisp/languages/c/hideif.el", "GNU variadic argument"),  # the C extension
    ("lisp/languages/conf-mode.el", "GNU Image Manipulation Program"),
    ("lisp/languages/elisp-mode.el", "\"Emacs-Lisp\""),  # a menu's key; its label is Lisp
    ("lisp/languages/perl-mode.el", "BLK  GNU  LW"),  # an indentation style
    ("lisp/languages/prolog.el", "[GNU]"),  # GNU Prolog
    ("lisp/languages/sh-script.el", "GNU Bourne Again Shell"),  # Bash
    ("lisp/projects/bug-reference.el", "-devel@gnu.org"),  # matched in mail headers
    ("lisp/projects/copyright.el", "the Free Software Foundation[,"),  # matched in licences
    ("lisp/projects/gdb-mi.el", "Emacs s-expression"),  # debugging GNU Emacs
    ("lisp/projects/gud.el", "debugging Emacs only"),
    ("lisp/vc/vc.el", "gnu.org/"),  # matched in repository addresses
    ("lisp/network/nsm.el", "FSF (Apr 2015)"),  # a cited paper
    ("lisp/org/babel/ob-octave.el", "Matlab Emacs Link"),  # Matlab's own feature
    ("lisp/org/export/ox-man.el", "GNU source highlight"),  # the program
}


def named(text):
    """The names in TEXT that are not allowed."""
    return NAMED.findall(ALLOWED.sub("", re.sub(r"\s+", " ", text)))


def shown(path, text):
    """Each (line, text) of a file that a user can be shown."""
    if not path.endswith(".el"):
        yield from enumerate(text.split("\n"), 1)
        return
    if header := HEADER.match(text):
        yield 1, header[1]
    text = text.replace(";;;###autoload", " " * 14)  # the form after it runs
    line = at = 0
    for token in TOKEN.finditer(text):
        if token[0][0] == '"':
            line += text.count("\n", at, token.start())
            at = token.start()
            yield line + 1, token[0]


def findings(paths):
    """(file, line, text) of each string that names another program."""
    for path in paths:
        text = (ROOT / path).read_text(encoding="utf-8", errors="replace")
        if not NAMED.search(text):
            continue
        if EVIL.search(path):
            text = re.sub(r"Emacs([- ]states?\b)", r"Evil\1", text)
        for line, string in shown(path, text):
            if named(string) and not any(path == f and part in string for f, part in EXCEPTIONS):
                yield path, line, re.sub(r"\s+", " ", string)


def files(paths):
    listed = subprocess.run(["git", "ls-files", "--", *(paths or ("lisp/*.el", *READ_IN_ETC))],
                            cwd=ROOT, capture_output=True, text=True, check=True).stdout.split("\n")
    return [f for f in listed if f and (f.endswith(".el") or f in READ_IN_ETC) and not SKIPPED.search(f)]


def main(arguments):
    count = "--count" in arguments
    found = list(findings(files([a for a in arguments if a != "--count"])))
    if not count:
        for path, line, text in found:
            print(f"{path}:{line}: {text[:200]}")
    print(f"own-name: {len(found)} strings")
    return bool(found)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
