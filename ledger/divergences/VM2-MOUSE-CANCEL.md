## Observable by a package

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| VM2-MOUSE-CANCEL | Button release over a child frame during tracking | GNU reports pointer positions in the frame under the pointer (VM2-MOUSE). | When the host has no window for a matching release, plain `read-key` under `track-mouse` receives the symbol `mouse-cancel`. Raw readers keep the release position. Queued Lisp events are unchanged. | A tracker must stop without consuming the next key or replaying a drag with an invalid endpoint. See Evil Normal in Gnosis image mode in `test/romacs/lisp/mouse-tracking-tests.el`. | <!-- symbols: track-mouse, read-key, mouse-cancel -->
