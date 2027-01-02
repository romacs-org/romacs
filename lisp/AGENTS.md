# lisp
Lisp is the glue of Romacs. Agents write nearly all of it, and people read,
steer and change it. Good Lisp here is simple, composable and idiomatic.
- Rust or another program does the heavy work. Lisp says what should happen
  and joins the results. Ask once for the whole result, not once per item.
- Data before functions, functions before macros. Write small functions that
  take plain values and return them. Keep effects at the edge, in the command.
- One thing in one obvious way. Reuse what exists and delete before adding.
  Add no layer, option or abstraction for a need that may come later.
- Prefer familiar Elisp to clever Elisp. Let names carry the meaning, so a
  reader follows a function without opening five others.
- A wrong call fails at once and says what was wrong and what to do instead.

Put libraries together by job. See `lisp/README.md` for the directory map.
Keep the root free of .el files. Keep library names stable when moving files.
- List each search directory in `lisp/bundled.json`. Input methods under
  `lisp/international/quail/` load by qualified name through their parent.
- The first directory under `lisp/` owns its private helpers. Public functions
  connect domains. Keep data transforms pure and effects in commands.
- Libraries with a romacs- prefix and the manifest's runtime list install
  autoloads after startup loadup. The owned list adds libraries to lint
  whose autoloads stay in loaddefs. Packages and VM helpers load separately.

## Boundary
- Ask `romacs_dev_guide` or evaluate `(romacs-dev-guide "QUERY")` before
  writing Lisp. Look up names, docstrings, primitive effects and owners.
- Read `tools/lisp-upstream digest` and port useful changes with
  `tools/lisp-upstream port`. Port what Romacs or its packages need.

## Contracts
- Put `;;;###autoload` directly above a defun with `(declare (operation SUBJECT (ARG TYPE)...))`.
  Its first paragraph is tool help. Keep prompts and selection in `interactive`. See `lisp/elisp/operation.el`.
- For a new view or reader see “The UI language” in `doc/ui.org`.
- Give public definitions and commands in Romacs Lisp accurate docstrings.
  Declare a function only when its library is not loaded. Name the defining
  library or primitive's Rust file. Put caller guidance beside the better
  definition with `(put 'FUNCTION 'romacs-lint-hint "...")`.
- Beside a function that waits, starts a process or rewrites a file, declare
  `(put 'FUNCTION 'romacs-lint-cost '(wait . "waits for the helper"))`. For a
  hook of yours that runs often, `(put 'HOOK 'romacs-lint-hot "on every event")`.
  Lint then warns callers in other files. Kinds: `lisp/elisp/tools/romacs-lint-reach.el`.
- Mark a file of pure functions `;; Purity: core` in its header. Lint then holds
  it to values in, values out: no state read or changed, no signal. The rule
  and what it cannot see: `lisp/elisp/tools/romacs-lint-pure.el`.
- Use named faces inheriting theme faces for status and mode-line text.
  Name commands in hints, messages and popups. Resolve keys live from the
  showing buffer's maps in `help-key-binding`. Use `romacs-key-hints` from
  `lisp/ui/romacs-key-hint.el` for command rows with keymap-popup labels.
  In sentences use `romacs-key-hint` or `substitute-command-keys` with a
  bare `\\[COMMAND]`. Use `\\<MAP>` only for an active transient or property
  map. Declare mode-specific commands with `(interactive nil some-mode)`.
- After changing autoload cookies or autoloaded definitions outside Romacs
  runtime files, run `tools/lisp-loaddefs`.

## Tests
- `python3 tools/romacs-lint FILE` checks touched files against the machine
  and merge-base. No new findings. Check actual behavior with ERT.
- Run `python3 tools/lib/smells.py report-inherited` to find long functions
  and files in inherited libraries. Check their callers before extracting
  a pure operation. Preserve observable results and side effects in tests.
