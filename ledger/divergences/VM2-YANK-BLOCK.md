## Observable by a package

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| VM2-YANK-BLOCK | A yank drops the box behind copied text | `yank-excluded-properties` has no `romacs-block`, a property GNU does not know | `lisp/elisp/subr.el` adds `romacs-block` to `yank-excluded-properties`, and `insert-for-yank` takes a box and its prefixes off the string before it is inserted, so code copied from a chat, a Markdown file or an Org file is yanked without its box and without the `line-prefix` and `wrap-prefix` that inset it there | **Package-observable:** the variable's default has one more entry. A box belongs to the view that drew it (`test/romacs/lisp/romacs-document-boxes-tests.el`) | <!-- symbols: yank-excluded-properties, insert-for-yank -->
