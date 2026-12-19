## Observable by a package

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| VM2-MINIBUF-UNDO | Minibuffer undo lifetime | `read_minibuf` in `src/minibuf.c` unconditionally enables undo after setup. Erasing the buffer on exit can leave the answer in its undo list. Partial undo can replace the caller's pending undo sequence. | Romacs honors a setup hook that disables undo, including the one in `read-passwd`. Each active minibuffer has its own `pending-undo-list` and `undo-in-region`. On return or quit it drops those locals and disables undo before erasing the answer. | Keep private reads out of undo and preserve both the caller's local undo state and the defaults. | <!-- symbols: read-from-minibuffer, minibuffer-setup-hook, read-passwd, buffer-undo-list, pending-undo-list, undo-in-region -->
