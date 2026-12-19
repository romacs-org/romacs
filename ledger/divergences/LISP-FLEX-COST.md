## Observable by a package: upstream, newer than the oracle

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| LISP-FLEX-COST | `completion--flex-cost` non-match return and arity | Pinned GNU (`45b0f7699df`, `lisp/minibuffer.el`) defines `(cl-defun completion--flex-cost (pat str &optional dont-error) ...)` which signals `(error "Pattern %s does not match %s" pat str)` on non-match unless `dont-error` is non-nil. | `(defun completion--flex-cost (pat str) ...)` returns `nil` on non-match without a `cl-block` or non-local exit, matching upstream GNU Emacs `a7bf774ebf3` (bug#82333). **To a package:** a direct caller receives `nil` instead of an error on non-match, and passing a 3rd `dont-error` argument signals `wrong-number-of-arguments`. | Upstream, newer than the oracle; removes per-candidate block allocation and per-miss `throw` in `flex` completion, verified by `test/romacs/lisp/minibuffer-flex-cost-tests.el`. | <!-- symbols: completion--flex-cost -->
