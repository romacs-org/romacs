# lisp/library

What there is to read, watch and hear, in one SQLite database: found by scans, searched as typed, opened where it was left.

## Boundary

- `lisp/library/library-store.el` owns the database, scans, rows, ids and tags.
- `lisp/library/library.el`, on top of it, has places, opening, visits and links, and
  `lisp/library/library-parts.el` the files in an item: what they are called, which are done.
- `lisp/library/library-scan.el`, in a worker, alone touches the items' disks, and writes nothing.
- `lisp/library/library-query.el` is pure: the grammar of a search, its SQL as text
  and values, what completes it, and `library-types`.
- `lisp/library/library-ui.el` is the screen, the other `library-ui` files its text.
- A screen, an agent tool and Gnosis use the functions without `--`. The core
  knows none of them.

## Contracts

- A new type is an entry of `library-types`, a new source a `:scan` in `library-sources`.
- The user's are tags that are `mine`, `place`, `opened`, `done` and `id`. A scan
  writes none of them, but a place where there is none. A tag may be both `mine`
  and `found`, and goes when it is neither.
- An item with a `digest` is kept: opened, linked, tagged or added by hand. It
  stays when its file is gone. One nobody used has none, and is deleted and made
  anew. An empty digest is one still to be read, after a scan or at the next use.
- An id belongs to a row, never to a path: what takes the path of an item that moved
  is another item. A new file at the path of one that did not is that item, replaced.
- An id on another file is worse than one lost sight of. An item moves only if no
  source has its path and one new path has its digest. The worker looks at both files
  again before it sends the move, and the one UPDATE of `library--write-move` refuses
  if the new path has a row or another item, gone or not, has the digest.
- One plan compares all sources with the database at once, moves last. Each slice
  checks that its scan is alive. A source that fails or is not there loses no item.
- A lookup, by `library--select`, makes no database. A write and `library-rows` do.
- A page of rows looks at the items a stretch at a time, for `library--budget` or until
  a key waits, so it may be short or empty with `:more`. No turn looks at them all.
- A title or year is read from a name only when its whole form is one of those
  in `library-scan-name`. Anything else stays as it is.
- What a worker read counts only while `library--read-holds-p`: read last, nothing moved.
- `library--awaited`, asked last, is what is shown. Each ends once, in `library--finish`.
- Tags that begin as typed are one value, `(begins . TEXT)`, however many they are.
- A folder that is another source's own is not looked into: `library-scan--apart`.
- A command of the screen takes its item's id before it asks anything.

## Tests

`tools/test-ert` on `test/romacs/lisp/library-ui-tests.el`, the screen by its keys, and on
`library-tests.el` and `library-moves-tests.el` in `test/romacs/lisp/library`. The last does
random things to files during scans: `LIBRARY_SEED=N` runs the seed it tells alone. The probes
`library-rows.el` and `library-scan.el` in `crates/romacs-vm-gui/harness/scaling/probes`
hold the cost of a key and of a piece of a scan.

## Traps

- Tags hang on paths, and a trigger moves them. `counts` is kept by triggers too:
  delete and update rows in SQL and never write `counts`.
- A saved place holds `library-scan-mark` for the item's path, so it moves with it.
- SQLite waits for the disk where one does not expect it: for what a statement may
  undo (`temp_store`), in a checkpoint, in the first write after one, and to cut
  the log then (`journal_size_limit`).
