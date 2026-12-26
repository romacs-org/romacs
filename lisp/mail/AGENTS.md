# lisp/mail

Mail UI for the `romacs-mail` daemon (NDJSON, `doc/mail-protocol.org`); thread lists page its read-only SQLite index.

## Boundary

- `lisp/mail/romacs-mail.el` owns options, `romacs-mail-account` expansion to
  wire JSON, the non-blocking socket (`romacs-mail-runtime.el` says where) and the read-only SQLite connection.
  Modes with `romacs-mail-keep-index-open` can still page rows after disconnect.
- `lisp/mail/romacs-mail-look.el` owns `romacs-mail-glyphs`, dates, sender names, match marks,
  tag chips, notices and theme-derived faces. Selection uses `romacs-list-row` with a `minibuffer-prompt` bar.
  `romacs-mail-author-palette` separates senders of one hue in a thread.
- `lisp/mail/romacs-mail-commands.el`: shared commands (tags, `k`, `c` stash, raw,
  pipe, save, `s`, jump, sync); views set the buffer-local
  `romacs-mail-target-function`; `lisp/mail/romacs-mail-point.el`: the mail they act on.
- `lisp/mail/romacs-mail-tag.el`: tag changes, for the mail that showed: by name, or a list's `seen`.
- `lisp/mail/romacs-mail-home.el`: the `romacs-mail` home, a page (`lisp/ui/romacs-page.el`) of saved searches, async
  `count`, daemon Tags and accounts: news replaces the section it is about; a saved search's `:key`
  works under `j` (a popup of the searches), never as a top-level key.
- `lisp/mail/romacs-mail-search.el` pages threads in `romacs-list-rows-mode`. `s` previews
  as typed, `/` and `l` filter, `L` clears. `lisp/mail/romacs-mail-find.el` reads queries
  (`addresses`, `tag:`, `date:`), holds the index's tags and folders, and shares chips and hits with the tree.
- `lisp/mail/romacs-mail-show.el` opens single messages flat, others per `romacs-mail-thread-view`, and fetches `part`.
  `lisp/mail/romacs-mail-message.el` owns tags, headings, cached `mm-decode`/EPG bodies and folds.
- `lisp/mail/romacs-mail-html.el`: HTML email rendering in `romacs-browser` (`html` RPC, local PGP hardening, `romacs-mail-html-view-mode`).
- `lisp/mail/romacs-mail-tree.el` handles `tree` and `filter`. `RET` opens a message and marks it read.
  `lisp/mail/romacs-mail-tree-rows.el` folds, filters and pages rows, dimming context; `lisp/mail/romacs-mail-tree-format.el` draws them.
- `lisp/mail/romacs-mail-send.el`: `romacs-mail-user-agent`, compose, reply/forward
  account matching, non-blocking outbox spool sending; `lisp/mail/romacs-mail-bridge.el` exposes public mail helpers and, by its `romacs-mail-context-function`, what each view shows; `lisp/mail/romacs-mail-address.el` completes recipients (`addresses`) at point.

## Contracts

- Never block on the daemon: async RPCs; startup is detached `make-process` + retry. One from another install retires (`client`).
- Mail is named as `doc/mail-protocol.org` says, in queries through `romacs-mail-term` alone; the index's numbers only match events and list rows.
  A view draws first, then becomes what it drew in one step: a quit leaves the old view or the new one. Commands send `change` with the names shown, a list's `*` its `query` with `seen`: never for what came since.
- Commands get the mail at point from `romacs-mail-point` alone: it asks when that is not the one its window had as a command last finished there (under a menu, one that moved to another mail). A view calls `romacs-mail-point-drawn` once drawn; a command whose answer moves point calls `romacs-mail-view-await`. One that rids a view of its mail goes on by `romacs-mail-next-function`, in the same command; a thread and an opened message have none, as they still show it. Limits: coming back to a view (register, window configuration, a search given up) counts as seeing where point is; Lisp that moves point and then acts calls `romacs-mail-point-seen` between.
- Pass `search`'s SQL (`from`, `where`, `args`, `thread`) on unchanged: no SQL in Lisp.
- `lisp/session/romacs-defaults.el`: `C-x m` and `read-mail-command` run `romacs-mail`,
  `mail-user-agent` is `romacs-mail-user-agent`; accounts are `romacs-mail-account` forms in user init.
- Keys follow notmuch 0.40's maps and meanings; extras sit on keys notmuch
  leaves free; the keymaps are the reference.  Deviations: show's `TAB` is
  next button, `RET` opens/folds, `H` opens HTML; tree fold `H`/`TAB`, only-author `O`; clear filter `L`;
  flat/tree `T`; flag/spam under `k`; unread jumps `}` `{`.  Not done: `e`, `B` `F` `b`, `Z` `U`.

## Tests

`tools/test-ert` on `test/romacs/lisp/mail/romacs-mail-tests.el` (fake daemon: bind
`romacs-mail-tests--capabilities` for new requests), `...-e2e-tests.el`, `...-home-tests.el`, `...-identity-tests.el`,
`...-place-tests.el` (the rule, by draw and command) and `...-seen-tests.el` (`ROMACS_MAIL_PROGRAM`).

## Traps

- `h` is `keymap-popup`'s menu key (`?` too) in every map: binding it breaks `?`.
- `message-send-mail-function` gets `mail-header-separator` still in: call
  `mail-sendmail-undelimit-header`, strip `Fcc`; the daemon owns sent copies.
- Show a read immediately with `romacs-mail-tree-message-read`. Refresh once per burst of matching
  `changed` events. Failed or unchanged tags emit none, so the next event can belong to another change.
  Preserve point, selection, folds, marks and the viewer's window start.
- A `tree` reply reads the index only; `snippets` events fill rows later and
  survive refetches: a cold disk never delays rows.  No hard-coded face colours, nor the theme's dim/comment shade.
