## Observable by a package

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| RX1 | a regexp search that needs a great deal of backtracking | "Stack overflow in regexp matcher", or no answer for minutes and longer | GNU's answer, or an error that says why there is none, in bounded memory and with `C-g` heard throughout | such a search is experienced as a frozen editor, and GNU's limit on failure points fails searches that have a cheap answer |  <!-- symbols: string-match, string-match-p, re-search-forward, re-search-backward, looking-at, looking-back, posix-search-forward, posix-search-backward, posix-looking-at, posix-string-match -->

## RX1 — searches GNU overflows on or never finishes

**GNU** (`regex-emacs.c`, `re_match_2_internal` with `ENSURE_FAIL_STACK`)
searches depth first until it matches, exhausts every path, or its fail
stack passes `emacs_re_max_failures` (40,000 failure points), when
`search.c` signals `(error "Stack overflow in regexp matcher")`. Nothing
bounds the paths tried below that depth: `a*a*a*b` is cubic in a run of
`a`s and `\(a*\)*b` exponential.

**romacs** tries the same paths in the same order, so a match and its
registers are GNU's. Three things differ:

- A search that has done much work for its text records the (state,
  position) pairs that failed and does not try them again while the record
  holds them. Most searches that take GNU forever then take time in
  proportion to the text, over all the starts together.
- A choice that can no longer matter is not kept, and the stack holds
  1,048,576 entries, not 40,000 failure points. Most searches that overflow
  in GNU are answered.
- What is still too much is an error with its reason:

| message | when |
|---|---|
| `Stack overflow in regexp matcher` | the choices to keep pass the stack's fixed size (GNU's wording, for the same event) |
| `Regexp search gave up: its back reference takes too many tries on this text` | a pattern with a back reference, whose tries cannot be recorded by position, passes a fixed amount of work |
| `Regexp search gave up: too much backtracking on this text` | the record does not hold enough of what failed, and work passed 64 units for each state and byte of text, or 2^28 and 4,096 a byte |

What is promised is no more than this: the right answer or an explicit
error, in bounded memory, interruptible throughout. The record has gaps, and
through each a search can still backtrack until its limit on work:

- It holds 16 MB and drops what it knew of one stretch of a long text for
  another.
- An instruction inside counted loops is a state for each combination of
  their counts. One with over 4,096 combinations, or past 16,384 states of
  the whole pattern, is not recorded. So on 30 `a`s
  `\(?:\(?:a\|aa\)\{1,K\}\)\{1,63\}b` is nil with K at 63 and gives up at 64.
- What fails after a loop inside a counted one ended on an empty iteration
  can hold for that path alone, and is not recorded.
- A pattern with a back reference records nothing.

`(string-match PATTERN (make-string N ?a))`, GNU 32.0.50 (45b0f7699df):

| pattern | N | GNU | romacs |
|---|---|---|---|
| `a*a*a*b` | 50,000 to 160,000 | no answer in 20 s | nil |
| `a*a*a*b` | 400,000 | overflow in 0.013 s | nil |
| `\(a*\)*b` | 40 | no answer in 20 s | nil |

**Compilation.** GNU refuses a pattern whose compiled code passes 32,768
bytes ("Regular expression too big"). Here the same error comes past 32,768
instructions, where 4,096 literal characters in a row are one, or past 65,536
ranges in one bracket expression, so more patterns compile: 70,000 literal
characters do. `C-g` stops a compilation.

**Captures.** The odd rule for a loop whose body matches empty (one empty
iteration runs and keeps its registers) is reproduced, and no pattern is
known whose registers differ from GNU's because of the matcher. Other
answers do differ, for what the host tells it:

- `\b`, `\B`, `\<` and `\>` see no boundary between word characters of two
  scripts (`a\>` does not match in "aλ").
- A character above 127 in a multibyte pattern does not match its Latin-1
  byte in a unibyte buffer.
- `[[:word:]]` always holds the ASCII letters and digits. GNU asks the
  current buffer's syntax table: where `b` is punctuation and case is not
  folded, `[[:word:]]+` stops before the `b` of "aab" there and not here.
- In a unibyte buffer the bytes above 127 also have other word boundaries,
  and other case pairs when case is folded.
- `[[:word:]]` and `[[:space:]]` read `syntax-table` text properties when
  `parse-sexp-lookup-properties` is set. GNU's classes never do.

Four answers differ because GNU's are wrong:

- GNU gives nothing back from a loop over `\W` or `\S_` that `\_<` follows
  (`mutually_exclusive_one`), so `(string-match "\\S_*\\_<foo" "  foo")` is
  nil there and 0 here.
- GNU's POSIX functions can answer for a pattern as an earlier search left it:
  `posix-looking-at` with `\<\b\|\cl` on "AA" matches one character, but none
  once `string-match` has used that pattern. Here it is always one, the longest.
- `\s` before a character from U+0080 to U+00FF reads an entry GNU's table never
  set, which means whitespace. Here it names no class, as other characters
  beyond ASCII do in both.
- Where the case table folds `I` out of ASCII, as Turkish does, GNU's matcher
  finds `[^I]` and `[[:lower:]]` in a unibyte "I", but a search that starts
  there does not: `x[^I]` matches "xI" and `[^I]` nothing in "I". Here both do.

**Observable?** By code that expects the overflow error, or that relies on
`condition-case` around a search to notice a hard pattern.

**Tests**: `loops_test` (GNU's empty iterations, searches GNU gives up),
`reference_test` (random patterns beside a plain second matcher),
`bound_test` (work and memory), `romacs-regex/tools/regex_oracle.py` (chosen
cases in live GNU) and `regex_random.py` (random ones, valid or not),
`test/romacs/lisp/regexp-host-tests.el`.
