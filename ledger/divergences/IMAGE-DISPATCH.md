## Observable by a package

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| IMAGE-DISPATCH | Optional image formats | `auto-mode-alist` maps 46 candidate converter suffixes to `image-mode` unconditionally. | Native associations remain. Unclaimed converter candidates use `magic-fallback-mode-alist` only with `image-use-external-converter` enabled and a matching converter. | Avoid selecting an unavailable decoder on file visits. See `test/romacs/lisp/image-dispatch-tests.el`. | <!-- symbols: auto-mode-alist, magic-fallback-mode-alist, image-convert-p, image-use-external-converter -->
