#!/usr/bin/env python3
"""Random small regexps, well formed or not, in pinned GNU and in Romacs.

    tools/regex_random.py GNU ROMACS --seed 1 --cases 2000 [--kind tokens]

Both run the same Lisp over the same cases: `string-match`, its POSIX form,
`looking-at`, and searches of a buffer both ways, each answer with its whole
match data or its error. `trees` nests groups and loops. `tokens` strings the
syntax together at random, so much of it is invalid. Half the cases change the
syntax of a few characters first, with and without case folding.

A case GNU does not answer, because it overflows or takes over `--timeout`
seconds, is counted as unresolved, never as agreement. Each difference is
printed with the family of `ledger/divergences/RX1.md` it belongs to, and any
other makes the run fail.
"""
import argparse
import json
from pathlib import Path
import random
import re
import selectors
import subprocess
import tempfile

LISP = r"""
(setq print-escape-newlines t)
(defmacro answer (form)
  `(condition-case e (progn (set-match-data nil) (let ((v ,form)) (and v (cons v (match-data t))))) (error e)))
(set-language-environment "UTF-8")
(let ((cases (with-temp-buffer (insert-file-contents (getenv "CASES")) (json-parse-buffer :array-type 'list)))
      (n (string-to-number (getenv "FIRST"))))
  (message "ready")
  (dolist (case (nthcdr n cases))
    (let ((re (nth 0 case)) (s (nth 1 case)) (at (nth 2 case)) (case-fold-search (eq (nth 3 case) t))
          (table (copy-syntax-table (standard-syntax-table))))
      (dolist (change (nth 4 case)) (modify-syntax-entry (aref (nth 0 change) 0) (nth 1 change) table))
      (message "%d\t%S" n
        (with-temp-buffer
          (set-syntax-table table)
          (insert s)
          (append (list (answer (string-match re s)) (answer (posix-string-match re s)))
            (mapcar (lambda (search) (goto-char (1+ at)) (answer (funcall search)))
              (list (lambda () (looking-at re)) (lambda () (re-search-forward re nil t))
                    (lambda () (re-search-backward re nil t)) (lambda () (posix-search-backward re nil t))))))))
    (setq n (1+ n))))
"""

ATOMS = ["a", "a", "b", ".", "[ab]", "[^b]", r"\w", r"\W", r"\s-", r"\S-", r"\S_", "é", "k", "É", "_",
         "[[:space:]]", "[^[:space:]]", "[[:word:]]", "[^[:word:]]"]
BOUNDARIES = [r"\b", r"\B", r"\<", r"\>", r"\_<", r"\_>", "^", "$", r"\`", r"\'", r"\="]
LOOPS = ["*", "+", "+", "?", "*?", "+?", "??", r"\{2,\}", r"\{0,2\}", r"\{1,3\}", r"\{2\}", r"*\{2\}"]
TOKENS = [
    "a", "a", "b", "é", ".", "*", "+", "?", "^", "$", "[", "]", "[^", "-", "a-b", "b-a", ",", "1", ":", "[:alpha:]",
    "[:space:]", "[:word:]", "[[:space:]]", "[^[:space:]]", "[[:word:]]", "[:foo:]", "[:", ":]", "\\", r"\(", r"\)", r"\(", r"\)", r"\(?:", r"\(?2:", r"\(?0:", r"\(?", r"\|",
    r"\{", r"\}", r"\{2\}", r"\{1,2\}", r"\{,2\}", r"\{2,1\}", r"\{2", r"\{65536\}", r"\1", r"\2", r"\w", r"\s-",
    r"\s", r"\sz", r"\S_", r"\cl", r"\C", r"\_", r"\_<", r"\_>", r"\b", r"\B", r"\<", r"\`", r"\'", r"\=", r"\z", " ",
]


def tree(rng, depth):
    out = ""
    for _ in range(rng.randint(1, 3)):
        if depth and rng.random() < 0.4:
            arms = [tree(rng, depth - 1) if rng.random() < 0.9 else "" for _ in range(rng.choice([1, 1, 2, 3]))]
            out += rng.choice([r"\(", r"\(", r"\(?:"]) + r"\|".join(arms) + r"\)"
        elif rng.random() < 0.12:
            out += rf"\(?:{rng.choice(BOUNDARIES)}\)"
        else:
            out += rng.choice(ATOMS)
        if rng.random() < 0.5:
            out += rng.choice(LOOPS)
    return out


def pattern(rng, kind):
    if kind == "tokens":
        return "".join(rng.choice(TOKENS) for _ in range(rng.randint(1, 7)))
    source = tree(rng, 3)
    if rng.random() < 0.15 and re.search(r"\\\((?!\?)", source):
        source += r"\1"
    return source + rng.choice(["", "", "a", "b", "c", "c", r"\'", r"\="])


def changes(rng, source, letters):
    """A few characters' new syntax. `[:word:]` holds every ASCII letter and
    digit in Romacs whatever their syntax (RX1), so there they keep it."""
    if rng.random() < 0.5:
        return []
    free = [c for c in letters if not ("[:word:]" in source and c.isascii() and c.isalnum())]
    return [[rng.choice(free), rng.choice("w  _.")] for _ in range(rng.randint(1, 3))] if free else []


def make_cases(seed, count, kind):
    rng = random.Random(f"{seed} {kind}")
    cases = []
    for _ in range(count):
        letters = rng.choice(["aabxc", "aAbéÉkKc \n_-,1"])
        subject = "".join(rng.choice(letters) for _ in range(rng.randint(0, 12)))
        source = pattern(rng, kind)
        cases.append([source, subject, rng.randint(0, len(subject)), rng.random() < 0.4, changes(rng, source, letters)])
    return cases


def answers(binary, cases, home, timeout):
    """The answer to each case, or None where BINARY did not give it in time."""
    (home / "cases.json").write_text(json.dumps(cases))
    (home / "run.el").write_text(";;; -*- lexical-binding: t -*-\n" + LISP)
    found = []
    while len(found) < len(cases):
        run = subprocess.Popen(
            [binary, "-Q", "--batch", "-l", str(home / "run.el")], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
            env=dict(PATH="/usr/bin:/bin", LANG="C.UTF-8", HOME=str(home), TMPDIR=str(home), CASES=str(home / "cases.json"),
                     FIRST=str(len(found)), **ROOT))
        wait, pending = 60.0, b""
        with selectors.DefaultSelector() as ready:
            ready.register(run.stderr, selectors.EVENT_READ)
            while ready.select(wait) and (read := run.stderr.read1()):
                *lines, pending = (pending + read).split(b"\n")
                for line in lines:
                    number, tab, answer = line.decode("utf-8", "replace").partition("\t")
                    if tab and number == str(len(found)):
                        found.append(answer)
                    elif number == "ready":
                        wait = timeout
        run.kill()
        run.wait()
        if wait != timeout:
            raise RuntimeError(f"{binary} did not start")
        if len(found) < len(cases):
            found.append(None)
    return found


ROOT = {}


GREEDY = "GNU's loop before \\_< gives nothing back"


def family(gnu):
    """Why GNU has no answer to compare with."""
    if gnu is None:
        return "unresolved: GNU timed out"
    if "Stack overflow" in gnu:
        return "unresolved: GNU overflowed"
    return None


def given_back(binary, cases, home, timeout):
    """GNU's answers to CASES when its compiler cannot tell that the
    characters of a loop and `\\_<` after it exclude each other: that has a
    second arm, which begins with such characters and never matches."""
    return answers(binary, [[case[0].replace(r"\_<", r"\(?:\_<\|[, a]\`\)"), *case[1:]] for case in cases], home, timeout)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("gnu")
    parser.add_argument("romacs")
    parser.add_argument("--root", help="ROMACS_RUNTIME_ROOT for a binary outside its tree")
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--cases", type=int, default=2000)
    parser.add_argument("--kind", choices=["trees", "tokens"], default="trees")
    parser.add_argument("--timeout", type=float, default=2.0)
    args = parser.parse_args()
    if args.root:
        ROOT["ROMACS_RUNTIME_ROOT"] = args.root
    cases = make_cases(args.seed, args.cases, args.kind)
    with tempfile.TemporaryDirectory() as home:
        gnu, romacs = (answers(binary, cases, Path(home), args.timeout) for binary in (args.gnu, args.romacs))
        apart = [i for i, case in enumerate(cases)
                 if gnu[i] != romacs[i] and family(gnu[i]) is None and r"\_<" in case[0]]
        again = given_back(args.gnu, [cases[i] for i in apart], Path(home), args.timeout) if apart else []
    greedy = {i for i, answer in zip(apart, again) if answer == romacs[i] is not None}
    tally = {}
    for i, (case, expected, actual) in enumerate(zip(cases, gnu, romacs)):
        if expected == actual is not None and "Stack overflow" not in expected:
            kind = "same, invalid" if "invalid-regexp" in expected else "same"
        else:
            kind = family(expected) or (GREEDY if i in greedy else "UNEXPLAINED")
            if not kind.startswith("unresolved"):
                print(json.dumps(dict(family=kind, case=case, gnu=expected, romacs=actual), ensure_ascii=False))
        tally[kind] = tally.get(kind, 0) + 1
    print(json.dumps(dict(seed=args.seed, kind=args.kind, **tally), ensure_ascii=False))
    raise SystemExit("UNEXPLAINED" in tally)


if __name__ == "__main__":
    main()
