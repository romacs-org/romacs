# lisp/agents

Agent sessions, chat, the board and the MCP bridge.

## Boundary
- `romacs-agent.el` starts the package. Keep imports acyclic. Other packages
  read sessions through `romacs-agent-api.el`. Keep private helpers here.
- `lisp/agents/session/` starts and stops sessions: `romacs-agent-attempt.el` holds a launch to its deadline, `romacs-agent-attach.el` joins its supervisor, `romacs-agent-catch-up.el` reads what one left, `romacs-agent-late.el` folds what a replaced run sent (whose it is: `romacs-agent-lease.el`), `romacs-agent-line.el` writes to it and `romacs-agent-asks.el` keeps what a run asks. `romacs-agent-run-state.el` decides a run's state and `romacs-agent-supervisor.el` a supervisor's start and stop; only `romacs-agent--set-run-state` writes live state (init exceptions: `romacs-agent-remote.el`, `romacs-agent-store.el`, `romacs-agent-wake.el`).
  Follow a prompt through `romacs-agent-submit.el`, `romacs-agent-queue.el` and `romacs-agent-delivery.el`.
  The queue chooses the next item. `romacs-agent-delivery-state.el` decides eligibility, draft retries and write outcomes.
- `lisp/agents/chat/` draws events and edits drafts. In `lisp/agents/board/`,
  see `romacs-agent-board-mode.el` for commands, `romacs-agent-board-view.el`
  for rows, `romacs-agent-board-row.el` for their lines and `romacs-agent-history-read.el` for saved transcripts.
- `lisp/agents/storage/` recovers queued messages. `romacs-agent-fold.el`
  checks delivery through `romacs-agent-events.el` and restores pending items.
  If a ring lost evidence of a write, keep the item and warn before resending.
- `lisp/agents/tasks/`: `romacs-agent-wake.el` wakes parents in the order `romacs-agent-wake-state.el` decides, `romacs-agent-tools--flush`
  batches results, `romacs-agent-colleagues.el` states shared files and never asks.
- `lisp/agents/accounts/` selects providers and tracks usage. Each harness in
  `lisp/agents/drivers/` owns its options and its transcript format.
- `lisp/agents/service/` serves remote clients. Find the request method in
  `romacs-agent-service.el` and the wire format in `doc/agent-protocol.org`.
- For MCP, follow `romacs-mcp.el` → `romacs-mcp-protocol.el` → `romacs-mcp-peer.el`
  for admission, dispatch and replies. `romacs-mcp-deferred.el` decides a waiting call's
  next state. `lisp/agents/tools/` implements editor tools. `romacs-agent-calls.el` records outcomes for retries after a restart.

## Contracts
- The startup image holds these files: at load, read no clock, pid, directory or environment.
- Agent tools must keep Romacs responsive under concurrent use. Run costly
  snapshot work in pooled worker VMs. Defer waits, support cancellation
  and page complete results instead of capping work. Keep live state on
  the main VM. Test responsiveness on large inputs and concurrent calls.
- Register each driver with `romacs-agent-define-harness`. Keep `:decode` pure.
  Read session state in `:decode-context`. Add its glyph in `romacs-agent-glyphs.el`
  and require it in `romacs-agent-session.el`. Workers use `romacs-agent--driver-features`.
- Register context lazily with `romacs-agent-register-context-provider`
  and text rows with `romacs-agent-rows-define`. Keep bridges out of session code.
- Run hooks through `romacs-agent--run-hook` so draft admission can defer observers.
- `romacs-agent-composer.el` owns floating drafts, `romacs-agent-composer-foot.el` their words,
  `romacs-agent-composer-tray.el` the card of their attachments. Use `romacs-agent-log--draft-raw` and `romacs-agent-log--edit-draft` in `romacs-agent-log-draft.el`
  for either view, and `romacs-agent-log--draft-saved` for what reaches a disk.
- A chat opens for what it shows, not its ring (`romacs-agent-ring-page`) or the session list.
- A chat is a list of turns (`romacs-agent-log-work.el`): their work is hidden by overlays, never moved or erased.
  Preserve reasoning bodies: `romacs-agent-log-blocks.el` folds them with `buffer-invisibility-spec`.
- Read harness logs through their drivers. Keep the old SQLite store read-only.
  Romacs owns the answers, messages, queue, titles and objectives.

## Tests
- For every new or changed agent feature, test every supported harness (Codex, Claude
  and Agy today). Exercise the user action through each driver and check the outgoing request
  or visible result. Cover unsupported capabilities' fallback. Report any untested harness.
- Run `make check-romacs-agent` or `tools/test ert --module romacs-agent`.
- Require `romacs-agent-test-state` in a test file, or a run by hand uses the user's sessions.
- See `romacs-agent-submit-admission-tests.el` for hooks, `romacs-agent-ring-tests.el`
  for reconnects, `romacs-agent-delegate-tests.el` for delivery during a busy turn, `romacs-agent-log-golden-tests.el` for transcripts.

## Traps
- Desktop restore needs `romacs-agent-chat-mode` as an alias of `romacs-agent-log-mode`.
  Use `romacs-agent-chat-permission-mode` to change permission mode.
- `romacs-agent--restart` commits `pending-selection`. Restart otherwise with `romacs-agent--relaunch`.
