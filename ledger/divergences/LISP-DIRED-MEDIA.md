## Observable by a package

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| LISP-DIRED-MEDIA | `v` in `dired-mode-map` | Pinned GNU `45b0f7699df` binds `dired-view-file`. | `romacs-dired-view-or-play` plays marked local media or a directory and falls back to `dired-view-file`. | Dired can start a native playlist without changing ordinary file viewing. Covered by `romacs-media-dired-selection`. |
