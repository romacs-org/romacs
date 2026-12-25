# romacs-face tests

| file | proves |
|---|---|
| `live_view.rs` | the merge redisplay paints with: inheritance, remapping, window filters, aliases, loops, `reset`, stepwise heights, a 20,000-face chain on a 128 KiB stack |
| `cycles.rs` | cyclic and unbounded Lisp input is rejected at conversion |
| `readiness.rs` | depth and byte bounds, million-deep subprocess regressions, height scaling, a rejected attribute leaves its face alone |
| `compile_fail.rs` | the compiler refuses unchecked data and edits of a built record |

## Fixtures

`gnu/fixtures/rum-configured.eld` is the look the stock theme `default`
ports: modus-themes 5.3.0 (`etc/modus/modus-themes.el`, the copy Romacs adapts too), Omarchy's Rum
theme file (`gnu/inputs/rum-emacs.el`), the reference configuration's
Modus options and font faces, and notmuch's faces, captured by
`gnu/rum-configured.el` in `gnu/dump.el`'s regime. Regenerate with
`gnu/regenerate-rum.sh` (pinned GNU, `NOTMUCH_LISP` naming notmuch's Lisp).
`romacs-vm-gui/tests/romacs-theme-rum-test.el` compares every face.
`gnu/fixtures/rum-generator.eld` is a palette modus-themes generated, which
`romacs-vm-gui/tests/romacs-theme-custom-test.el` compares with Romacs's.

## Compile-fail contracts

`ui/*.stderr` are reviewed, tracked expectations for pinned rustc 1.96.1.
A failing run prints what rustc said beside the record. Copy it only after
inspecting the intended error; an unreviewed compile error is not red evidence.
