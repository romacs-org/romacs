## Observable by a package

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| LISP-JSONRPC-SHUTDOWN | JSON-RPC process cleanup | With cleanup requested, `jsonrpc-shutdown` passes both stream buffers directly to `kill-buffer`. A missing stream passes nil, selecting the current buffer. | `lisp/data/jsonrpc.el` checks each stream independently and keeps the current buffer even if explicitly attached. | Shutting down a server must preserve the caller's work. See `test/romacs/lisp/jsonrpc-shutdown-tests.el`. | <!-- symbols: jsonrpc-shutdown -->
