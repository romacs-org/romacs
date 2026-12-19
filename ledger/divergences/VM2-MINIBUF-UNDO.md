## Observable by a package

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| VM2-MINIBUF-UNDO | Minibuffer undo lifetime | `read_minibuf` in `src/minibuf.c` unconditionally enables undo after setup. Erasing the buffer on exit can leave the answer in its undo list. Partial undo can replace the caller's pending undo sequence. | Romacs honors a setup hook that disables undo, including the one in `read-passwd`. Each read binds `pending-undo-list` and `undo-in-region` to nil. On return or quit it discards the buffer's undo list before erasing the answer and restores the caller's undo sequence. | Keep private reads out of undo and avoid retaining answers in idle minibuffers. | <!-- symbols: read-from-minibuffer, minibuffer-setup-hook, read-passwd, buffer-undo-list, pending-undo-list, undo-in-region -->
