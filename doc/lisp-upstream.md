# Tracking Upstream GNU Emacs Changes

`tools/lisp-upstream` reads GNU Emacs commits after `reviewed_through` in
`ledger/lisp-upstream.json`. The pinned GNU binary in
`ledger/gnu-tests-pin.json` remains the compatibility oracle.

Keep tracking decisions outside the repository. Branches never edit
`ledger/lisp-upstream.json`, and no scheduler lives in the repository.

## External decisions file

Store classifications outside the tree, for example at
`~/.local/state/romacs/gnu-upstream/decisions.json`, mapping each full 40-char
lowercase GNU commit SHA to `{"status", "reason"}` (optional `romacs_commit`,
`divergence`):

- `applicable`: needs porting or adaptation in Romacs (`--status actionable`
  aliases `applicable`)
- `already-solved`: already fixed or equivalent in Romacs
- `intentionally-divergent`: deliberate difference (cite a `ledger/divergences/` ID)
- `deferred`: postponed for a later session

Example:

```json
{
  "b063f1c8c0ee813607d4497979d86b3e61a9fd7f": {
    "status": "deferred",
    "reason": "needs Rust VM review of length<, length>, length= against nthcdr"
  }
}
```

## Source repository and scope

By default, `digest` fetches the GitHub mirror configured in
`ledger/lisp-upstream.json` into its own private bare clone
(`$XDG_CACHE_HOME/romacs-lisp-upstream/emacs.git`). To read a local GNU Emacs
checkout instead, set `ROMACS_GNU_UPSTREAM=/path/to/emacs` and pass
`--no-fetch` (`--no-fetch` never clones a missing path and never mutates a
working tree).

Include `--include-src` to cover commits touching `src/` alongside `lisp/`.
Leave `--ours-only` off by default: filtering out `absent` files can hide
upstream fixes to libraries Romacs replaced (for example, GNU `cc-mode` vs
`c-ts-mode`). Use `--ours-only` or `--path` (such as `--path 'src/*'`) only
when intentionally narrowing a pass.

## Start and resume

Start from `ledger/lisp-upstream.json`:

```sh
ROMACS_GNU_UPSTREAM=/path/to/emacs \
  tools/lisp-upstream digest --no-fetch --include-src
```

Resume with a read-only join (unclassified commits stay visible; `--status open`
shows `unclassified` and `applicable`; `--status actionable` shows `applicable`
only; pass `--since "$START_SHA"` to narrow the window without editing the
ledger):

```sh
ROMACS_GNU_UPSTREAM=/path/to/emacs \
  tools/lisp-upstream digest --no-fetch --include-src \
  --decisions ~/.local/state/romacs/gnu-upstream/decisions.json --status open
```

## Adaptation, review, and landing handoff

1. Keep `ledger/lisp-upstream.json` untouched on working branches.
2. Adapt each `applicable` fix in an isolated worktree branched from `beta`:
   port `lisp/` files with `tools/lisp-upstream port "$COMMIT" lisp/path.el [--to OURS]`,
   or adapt `src/` changes manually in Rust. Record package-visible changes
   newer than the pinned oracle in `ledger/divergences/`.
3. Run focused checks and a fresh independent read-only review after each fix.
4. Export the handoff window with explicit `--since` and `--no-fetch`:

   ```sh
   ROMACS_GNU_UPSTREAM=/path/to/emacs \
     tools/lisp-upstream digest --no-fetch --include-src \
     --since "$START_SHA" \
     --decisions ~/.local/state/romacs/gnu-upstream/decisions.json \
     --status actionable --format json
   ```

   Hand off `since..head`, scope flags, full GNU SHAs with classifications and
   any Romacs commit or divergence IDs, and the next-session resume command.
5. After integrating approved fixes, run a final independent review and
   acceptance checks on the frozen tree. Only at landing — once no
   `unclassified` or unresolved `applicable` gaps precede `"$TARGET_SHA"` —
   advance the ledger:

   ```sh
   tools/lisp-upstream mark "$TARGET_SHA"
   ```
