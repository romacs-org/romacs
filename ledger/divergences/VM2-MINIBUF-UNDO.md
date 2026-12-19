## Observable by a package

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| VM2-MINIBUF-UNDO | Minibuffer undo lifetime | `read_minibuf` in `src/minibuf.c` unconditionally enables undo after setup. Erasing the buffer on exit can leave the answer in its undo list. | Romacs honors a setup hook that disables undo, including the one in `read-passwd`. On return or quit it discards the undo list and disables recording before erasing the buffer. | Keep private reads out of undo and avoid retaining answers in idle minibuffers. | <!-- symbols: read-from-minibuffer, minibuffer-setup-hook, read-passwd, buffer-undo-list -->
