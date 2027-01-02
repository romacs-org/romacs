# lisp/research

Per-project research journal: append-only Org records, SQLite search index,
worker execution and interactive browser.

## Boundary
- `romacs-agent-research.el` dispatches requests off the main VM via `isolate`.
- `romacs-agent-research-org.el` (marked pure core) encodes and decodes
  canonical Org records.
- `romacs-agent-research-project.el` binds local checkouts and restored
  journals by filesystem creation identity.
- `romacs-agent-research-store.el` publishes numbered Org records and
  synchronizes the per-project SQLite index under a transaction, calling
  `romacs-agent-project-of` for project root resolution.
- `romacs-agent-research-search.el` validates requests and serves paged search,
  read and lookup results from the synchronized database.
- `romacs-agent-research-view.el` renders the interactive journal buffer.
- The thin MCP tool adapter stays in `lisp/agents/tools/romacs-agent-research-tools.el`.

## Contracts
- Keep `romacs-agent-research*` library and public symbol names stable.
- Keep on-disk journals under XDG_STATE_HOME/romacs/agents/research (or
  ~/.local/state/romacs/agents/research when unset or relative).
- Numbered Org files are authoritative; the SQLite index is a rebuildable cache.
- Never block the main VM on store or filesystem work; run operations in a worker.

## Tests
- Run `tools/test ert --file FILE` on `test/romacs/lisp/romacs-agent-research-tests.el`,
  `test/romacs/lisp/romacs-agent-research-store-tests.el`,
  `test/romacs/lisp/romacs-agent-research-search-tests.el`,
  `test/romacs/lisp/romacs-agent-research-project-tests.el` and
  `test/romacs/lisp/romacs-agent-research-view-tests.el`.
