## Observable by a package

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| LISP-WHICH-KEY-EMPTY-HEIGHT | Which-key popup with no usable rows | On pinned GNU 45b0f7699df, `(which-key--partition-list 0 '(a))` cannot advance and loops. | A nonempty list and a nonpositive size signal `args-out-of-range`. The layout builder returns nil when no row fits and stops shrinking at one row. | Reserving a prefix line can exhaust the popup height. Let the caller handle insufficient space without hanging. See `test/romacs/lisp/which-key-partition-tests.el`. | <!-- symbols: which-key--partition-list, which-key--create-pages-1, which-key--create-pages -->
