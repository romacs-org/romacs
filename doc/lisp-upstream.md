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

## Start, resume, and filter

Set `ROMACS_GNU_UPSTREAM` to a local GNU Emacs checkout and pass `--no-fetch`
(`--no-fetch` never clones a missing path and never mutates a working tree).
Pass `--include-src` to include commits touching `src/` alongside `lisp/`
(add `--path 'src/*'` for `src/` only).

Start from `ledger/lisp-upstream.json`:

```sh
ROMACS_GNU_UPSTREAM=/path/to/emacs \
  tools/lisp-upstream digest --no-fetch --include-src --ours-only
```

Resume with a read-only join (unclassified commits stay visible; `--status open`
shows `unclassified` and `applicable`; `--status actionable` shows `applicable`
only; pass `--since <FULL_SHA>` to narrow the window without editing the ledger):

```sh
ROMACS_GNU_UPSTREAM=/path/to/emacs \
  tools/lisp-upstream digest --no-fetch --include-src --ours-only \
  --decisions ~/.local/state/romacs/gnu-upstream/decisions.json --status open
```

Port Lisp files with `tools/lisp-upstream port COMMIT lisp/path.el [--to OURS]`;
adapt `src/` commits manually in Rust. Record package-visible changes newer than
the pinned oracle in `ledger/divergences/`.

## Review and landing handoff

1. Keep `ledger/lisp-upstream.json` untouched on working branches.
2. Export the reviewed window with explicit `--since` and `--no-fetch`:

   ```sh
   ROMACS_GNU_UPSTREAM=/path/to/emacs \
     tools/lisp-upstream digest --no-fetch --include-src --ours-only \
     --since <START_SHA> \
     --decisions ~/.local/state/romacs/gnu-upstream/decisions.json \
     --status actionable --format json
   ```

3. Hand off `since..head`, scope flags, full GNU SHAs with classifications and
   any Romacs commit or divergence IDs, and the next-session resume command.
4. Only at landing — after review and checks pass with no unclassified or
   unresolved `applicable` gaps before `TARGET_SHA` — advance the ledger:

   ```sh
   tools/lisp-upstream mark <TARGET_SHA>
   ```
