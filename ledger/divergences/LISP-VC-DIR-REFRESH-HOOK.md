## Observable by a package

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| LISP-VC-DIR-REFRESH-HOOK | `vc-dir-refresh-hook` definition and invocation from `vc-dir-refresh-files` | Pinned GNU `45b0f7699df` leaves `vc-dir-refresh-hook` unbound until a caller adds to it and runs it only when `vc-dir-refresh` has no remaining files to pass to `vc-dir-refresh-files`, so `dired-vc-next-action` fails to mark directories and leaks its transient hook when an existing `*vc-dir*` buffer has clean entries | Defines `vc-dir-refresh-hook` with `defvar` and runs it in `vc-dir-refresh-files` once `more-to-come` is nil, so every completed `vc-dir-refresh` runs the hook (`test/romacs/lisp/vc-dir-tests.el`) | upstream, newer than the oracle: ported from GNU Emacs commit `adc0fbd4f7cb` | <!-- symbols: vc-dir-refresh-hook, vc-dir-refresh-files, vc-dir-refresh, dired-vc-next-action -->
