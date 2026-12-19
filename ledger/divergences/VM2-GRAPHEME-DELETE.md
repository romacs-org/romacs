## Observable by a package

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| VM2-GRAPHEME-DELETE | Interactive Backspace and Delete in `simple.el` | Backspace counts characters. Forward deletion for positive counts consults display compositions. | Both interactive commands count logical extended grapheme clusters in accessible multibyte text via `romacs--grapheme-char-count`. From within a cluster they delete up to the boundary in the requested direction. Direct Lisp calls retain their character and composition semantics. | Keep diacritics with their base and letters in ligatures separately editable, independent of display. See `test/romacs/lisp/grapheme-delete-tests.el`. | <!-- symbols: delete-backward-char delete-forward-char romacs--grapheme-char-count -->
