## Observable by a package

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| RX2 | a regexp loop that can match empty, inside another loop | when the outer loop enters it again, it remembers where its last round began, and may run no further round there | it begins anew each time it is entered | what can follow then depends on the place in the pattern and the counts alone, which a search linear in the text needs |  <!-- symbols: string-match, string-match-p, re-search-forward, re-search-backward, looking-at, looking-back, posix-search-forward, posix-search-backward, posix-looking-at, posix-string-match -->

## RX2 — a loop entered again begins anew

A loop whose body can match empty runs one empty round at a position and no
second (`CHECK_INFINITE_LOOP`). GNU looks for the last round on its fail stack,
where one of an earlier entry of the same loop still lies. Romacs forgets it on
entry. GNU 32.0.50 (45b0f7699df), where the match ends:

```text
pattern                                          text  GNU romacs
\(\(^\)\(a\|\)*\)\{2\}                           a     0   1
\(\(b*?\)*a?\(c\|\)\)\{3\}c                      bcac  4   2
\(\(\(.*?\)*\|.b\)+\).a                          cbaa  4   3
\(\(c\{,\}\|ab\)\{,2\}\2\)*, posix-string-match  abc   2   3
```

More often only the groups inside such loops differ.

**Observable?** Only with a loop that can match empty inside another. All
matches of 6,977 patterns of shipped Lisp in ten texts, both ways, were the same
under either rule.

**Tests**: `loops_test` (the four above), `reference_test`.
`tools/regex_random.py` reports such a difference as unexplained.
