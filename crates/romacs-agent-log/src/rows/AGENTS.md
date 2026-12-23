# crates/romacs-agent-log/src/rows

The recorded agent sessions as rows. `rows.rs` beside this directory reads
one session's files; `index.rs` holds every session of a VM's state root,
and the primitives in `crates/romacs-vm/src/prim/leaf/agent_log/store.rs`
answer from it.

## Contracts

- A question costs what it answers. It reads the files of the sessions
  written since the last one, and no other's.
- Not read yet, the index says so (t in Lisp), never none, and never reads
  the whole store on the main VM. A turn that can wait parks; C-g ends its
  wait and leaves the look running.
- A held question (NOW `held`) is answered as of the last look and says so
  when one is due: a board keeps its rows and draws again after it.
- `crates/romacs-agent-log/src/rows/index/view.rs` ranks and matches as
  `romacs-agent-board--sorted` and `romacs-agent-board--matches-p` do. A
  state either of them learns is told to the other.
- `crates/romacs-agent-log/src/rows/index/feed.rs` is drained on the asking thread, so a write made before
  a question, by any process, is in its answer.
- An index is a process's own: read once on a worker, never in a saved
  image, dropped when its root is replaced.

## Tests

- `cargo test -p romacs-agent-log --lib rows` and
  `cargo test -p romacs-vm --lib leaf::agent_log`.
- `test/romacs/lisp/romacs-agent-index-window-tests.el` compares the board's
  views of random stores with a full read, watched and not.
- `crates/romacs-vm-gui/harness/scaling/probes/agent-store-unloaded.el`
  grows the sessions not loaded.

## Decisions

- inotify, one watch a session, rather than stamps compared at each
  question: 5,600 sessions cost nothing while none is written. A journal's
  appends are watched only where no host status says the session's time.
- Where there is no watch (macOS, or past the system's limit) stamps are
  compared on the worker, at most each 10 s while asked, and at once when a
  board opens or is refreshed. A row asked for by id, or a request, is
  looked at then.
