# lisp/library

What there is to read, watch and hear, in one SQLite database: found by scans, searched as typed, opened where it was left.

## Boundary

- `lisp/library/library.el` owns the database, the only writes to it, the rows a
  search finds, ids, the user's tags, places, opening and `library:` links.
- `lisp/library/library-scan.el` is all that touches the disks items are on. It runs
  in a worker, takes and returns plain data and writes nothing.
- `lisp/library/library-query.el` is pure: the grammar of a search, its SQL as text
  and values, what completes it, and `library-types`.
- A screen, an agent tool and Gnosis use the functions without `--`. The core
  knows none of them.

## Contracts

- A new type is an entry of `library-types` and a new kind of source a `:scan`
  function in `library-sources`. Neither edits the core.
- The user's are tags that are `mine`, `place`, `opened`, `done` and `id`. A scan
  writes none of them, but a place where there is none. A tag may be both `mine`
  and `found`, and goes when it is neither.
- An item with a `digest` is kept: opened, linked, tagged or added by hand. It
  stays when its file is gone and is found again by its digest where it moved to.
  One nobody used has none, and is deleted and made anew. An empty digest is one
  still to be read, tried again after every scan and at every use.
- An id belongs to a row and is never made from a path, so what takes the path of
  a kept item that moved is another item. A kept item with no file left and a new
  one at its path is the same item, replaced.
- A move is told only when one item gone and one new have the same digest.
- A source that signals, or whose folder is not there, loses no item.
- A lookup makes no database: read by `library--select`. A write makes it, and so
  does `library-rows`, whose source needs one.
- A page of rows looks at one stretch of the items for each `library--budget`, so
  it may be short or empty with `:more`. No turn looks at them all.
- A title or year is read from a name only when its whole form is one of those
  in `library-scan-name`. Anything else stays as it is.
- What a worker read counts only if it is the last read of its item and the item is
  still at the path it read (`library--identified`, `library--probed`).
- What `library-open` was asked for last is what is shown. Each THEN is called once,
  also when another open, a quit or a failure ends it.
- A folder is played if it has parts to play, and else shown as a folder.
- Tags that begin as typed are one value, `(begins . TEXT)`, however many they are.

## Tests

`tools/test-ert` on `test/romacs/lisp/library/library-tests.el`. Workers' jobs run in
its own VM but for one test. The probes
`crates/romacs-vm-gui/harness/scaling/probes/library-rows.el` and
`crates/romacs-vm-gui/harness/scaling/probes/library-scan.el` hold the cost of a key and of a piece of a scan.

## Traps

- Tags hang on paths, and a trigger moves them. `counts` is kept by triggers too:
  delete and update rows in SQL and never write `counts`.
- A saved place holds `library-scan-mark` for the item's path, so it moves with it.
- Taking what a scan of 50,000 found as one message held the session for 126 ms.
  The worker sends a piece and waits until it is written.
- SQLite waits for the disk where one does not expect it: for what a statement may
  undo (`temp_store`), in a checkpoint, in the first write after one, and to cut
  the log then (`journal_size_limit`).
