# lisp/mail

Mail UI for the `romacs-mail` daemon (NDJSON, `doc/mail-protocol.org`); thread lists page its read-only SQLite index.

## Boundary

- `lisp/mail/romacs-mail.el` owns options, `romacs-mail-account` expansion to
  wire JSON, the non-blocking socket (`romacs-mail-runtime.el` says where) and the read-only SQLite connection. The pure `lisp/mail/romacs-mail-core.el` decides what each event does to it. `lisp/mail/romacs-mail-error.el` tells a reader of a failed request, once per cause.
  Modes with `romacs-mail-keep-index-open` can still page rows after disconnect, but not a search's that the daemon keeps by number.
- `lisp/mail/romacs-mail-look.el` owns `romacs-mail-glyphs`, dates, sender names, match marks,
  tags (a dot and a name), notices and theme-derived faces. Selection uses `romacs-list-row` with a `minibuffer-prompt` bar. `romacs-mail-author-palette` separates senders of one hue in a thread.
- `lisp/mail/romacs-mail-commands.el`: shared commands (tags, `k`, `c` stash, raw,
  pipe, save, `s`, jump, sync); views set the buffer-local
  `romacs-mail-target-function`; `lisp/mail/romacs-mail-point.el`: the mail they act on;
  `lisp/mail/romacs-mail-view.el`: what a view shows and asks the daemon, which gives up a search it asked before.
- `lisp/mail/romacs-mail-tag.el`: tag changes, for the mail that showed: by name, or a list's `seen`.
- `lisp/mail/romacs-mail-home.el`: the `romacs-mail` home, a page (`lisp/ui/romacs-page.el`) of saved searches, async
  `count`, daemon Tags and accounts: news replaces the section it is about; a saved search's `:key`
  works under `j` (a popup of the searches), never as a top-level key.
- `lisp/mail/romacs-mail-search.el` pages threads in `romacs-list-rows-mode`, rows read by `lisp/mail/romacs-mail-search-rows.el` and drawn by `lisp/mail/romacs-mail-search-format.el`; `lisp/mail/romacs-mail-search-core.el` owns search state, preview, hit and place decisions. `lisp/mail/romacs-mail-search-state.el` formats counts and errors. `lisp/mail/romacs-mail-search-slot.el` owns the rows the daemon keeps for it: a list that ends or takes other rows releases them.
  Over the rows is a field with its query and filter (`lisp/mail/romacs-mail-search-field.el`), the list's head and no row. `s`, `E`, `/` and `l` type in it, home's `s` in home's, else over the header line; `L` clears the filter. `lisp/mail/romacs-mail-search-typing.el` has the window, page and preview as one value, and the rules: no list changes while anything is typed over it, whose it is until then, and its size. `lisp/mail/romacs-mail-find.el` reads queries
  (`addresses`, `tag:`, `date:`), cutting them only as `tokenize` in `crates/romacs-mail/src/query/parser.rs` does, holds the index's tags and folders, and shares chips and hits with the tree.
- `lisp/mail/romacs-mail-show.el` opens single messages flat, others per `romacs-mail-thread-view`, and fetches `part`. `lisp/mail/romacs-mail-buffer.el` finds the buffer of a mail by the mail's name, never the buffer's, and names it.
  `lisp/mail/romacs-mail-message.el` owns tags, headings, cached `mm-decode`/EPG bodies and folds.
- `lisp/mail/romacs-mail-html.el`: HTML email rendering in `romacs-browser` (`html` RPC, local PGP hardening, `romacs-mail-html-view-mode`).
- `lisp/mail/romacs-mail-tree.el` handles `tree` and `filter`. `RET` opens a message and marks it read.
  `lisp/mail/romacs-mail-tree-rows.el` folds, filters and pages rows, dimming context; `lisp/mail/romacs-mail-tree-format.el` draws them.
- `lisp/mail/romacs-mail-send.el`: `romacs-mail-user-agent`, compose, reply/forward
  account matching, non-blocking outbox spool sending; `lisp/mail/romacs-mail-bridge.el` exposes public mail helpers and `romacs-mail-context-function`; `lisp/mail/romacs-mail-address.el` completes recipients (`addresses`) and matches sent accounts; `lisp/mail/romacs-mail-api-{core,query,compose,ops,read}.el` own the headless mail API. A send that may have gone is said (`message-romacs-mail-unconfirmed`) and asked about, whatever a later try fails for, until the daemon says that one went.

## Contracts

- Never block on the daemon: async RPCs; startup is detached `make-process` + retry. One from another install retires (`client`).
- Mail is named as `doc/mail-protocol.org` says, in queries through `romacs-mail-term` alone; the index's numbers only match events and list rows, none kept past the index they are of.
  A view draws first, then becomes what it drew in one step: a quit leaves the old view or the new one. Commands send `change` with the names shown, a list's `*` its `query` with `seen`: never for what came since.
- Commands get mail from `romacs-mail-point`. It asks once if point differs from the mail seen as a command ended in that window (under a menu, a command that moved to another mail). Call `romacs-mail-point-drawn` after drawing and placing all window points. A replacement drawn in another window or under a prompt stays guarded. A cut (`romacs-list-rows-cut-hook`) guards all windows. Returning by register or window configuration counts as seeing point unless the same window still has that guarded replacement (`LEFT`). Lisp that moves then acts calls `romacs-mail-point-seen` between.
  A filter accepted in its window calls `romacs-mail-point-chosen` for the displayed result or `romacs-mail-view-await` for its pending answer. Canceling a search or filter restores by name via `romacs-mail-point-keep`, using `romacs-mail-point-saved` for pending rows. A command that removes its mail advances by `romacs-mail-next-function` in the same command, except in a thread or opened message that still shows it.
- Pass `search`'s SQL (`from`, `where`, `args`, `thread`) on unchanged: no SQL in Lisp.
- `lisp/session/romacs-defaults.el`: `C-x m` and `read-mail-command` run `romacs-mail`,
  `mail-user-agent` is `romacs-mail-user-agent`; accounts are `romacs-mail-account` forms in user init.
- Keys follow notmuch 0.40's maps and meanings; extras sit on keys notmuch
  leaves free; the keymaps are the reference.  Deviations: show's `TAB` is
  next button, `RET` opens/folds, `H` opens HTML; tree fold `H`/`TAB`, only-author `O`; clear filter `L`;
  flat/tree `T`; flag/spam under `k`; unread jumps `}` `{`.  Not done: `e`, `B` `F` `b`, `Z` `U`.

## Tests

Run `tools/test ert --module mail` for `test/romacs/lisp/mail`. In `romacs-mail-tests.el` bind `romacs-mail-tests--capabilities` for new requests to the fake daemon. See
`romacs-mail-place-tests.el` and `romacs-mail-place-window-tests.el` for draw and command. The helper is beside the host or in `ROMACS_MAIL_PROGRAM`, never on `PATH`.

## Traps

- `h` is `keymap-popup`'s menu key (`?` too) in every map: binding it breaks `?`.
- `message-send-mail-function` gets `mail-header-separator` still in: call
  `mail-sendmail-undelimit-header`, strip `Fcc`; the daemon owns sent copies.
- Show a read immediately with `romacs-mail-tree-message-read`. Refresh once per burst of matching
  `changed` events. Failed or unchanged tags emit none, so the next event can belong to another change.
  Preserve point, selection, folds, marks and the viewer's window start.
- A `tree` reply reads the index only; `snippets` events fill rows later and
  survive refetches: a cold disk never delays rows.  No hard-coded face colours, nor the theme's dim/comment shade.
