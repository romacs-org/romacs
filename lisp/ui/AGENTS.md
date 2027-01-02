# lisp/ui

Romacs's native UI layer: pane chrome, layers, popups, themes, key hints, lists,
sections, icons and the in-buffer kit.  See “The UI language” and `7+1` in `doc/ui.org`.

## Boundary

- Chrome, themes, icons & menus: `lisp/ui/romacs-faces.el`, `lisp/ui/romacs-chrome.el`,
  `lisp/ui/romacs-pane-header.el` (tab lines, no mode lines), `lisp/ui/themes/romacs-theme.el`,
  `lisp/ui/themes/romacs-theme-roles.el`, `lisp/ui/icons/`, `lisp/ui/menus/`.
- Layers & popups: `lisp/ui/romacs-layer.el` (glass, toasts, workspace window),
  `lisp/ui/romacs-floater.el` (kinds, focus, hide seam, key-taking),
  `lisp/ui/romacs-popup.el` (menus, hints, cards, drawers), `lisp/ui/romacs-popup-view.el`,
  `lisp/ui/romacs-input.el`, `lisp/ui/romacs-attach.el` (`-core`, `-preview`, `-storage`); `lisp/ui/romacs-hover.el`, `lisp/ui/romacs-tip.el` (pointer help), `lisp/ui/mouse/romacs-drop.el` (files dropped); `lisp/ui/romacs-primary.el`.
- Buffer UI: `lisp/ui/romacs-key-hint.el`, `lisp/ui/romacs-list.el`, `lisp/ui/romacs-list-select.el` (the row
  at point of any view), `lisp/ui/romacs-fit.el` (text fitted to its windows), `lisp/ui/romacs-rows.el` (sources of rows), `lisp/ui/romacs-list-rows.el` (a list of one's),
  `lisp/ui/romacs-sections.el`, `lisp/ui/romacs-tree.el` (sections whose children come as they open),
  `lisp/ui/romacs-grid.el`, `lisp/ui/romacs-truncate.el`, `lisp/ui/romacs-quantity.el`, `lisp/ui/romacs-working.el`, `lisp/ui/romacs-film.el`, `lisp/ui/romacs-glow.el`.
- In-buffer kit: `lisp/ui/romacs-ui.el`, its `-card`, `-faces` and `-showcase`. `lisp/ui/romacs-page.el`: a screen as sections of items, `lisp/ui/romacs-page-draw.el` how each is drawn; `lisp/ui/romacs-ui-field-read.el`: typing in its field.
- Reusable UI only; never imports domains (`lisp/agents/`, `lisp/packages/gnosis/`,
  `lisp/mail/`, `lisp/browser/`, `lisp/search/`).

## Contracts

- Workspace buffers stay pure read-only views; transient prompts, menus, and
  inputs live in child-frame layers and never split or resize root windows.
- `7+1` floating surfaces: 7 non-focusing menu kinds and 1 focusable `input`,
  all tagged `romacs-popup-kind`, share `romacs-floater-hide-frame`, logical
  focus and `romacs-layer-workspace-window`.
- Theme face roles only (zero raw hex), live key hints; derived faces update on
  `romacs-chrome-faces-functions` and floor contrast against their own realized
  background (`romacs-color-legible`, `romacs-theme-roles-floors`).
- The centre owns what is read, a side (`lisp/ui/romacs-sides.el`) adds to it, and a drawer hides a side it overlaps (`doc/ui.org`, "The centre and its sides").
- Rules are `(space ... :rule STYLE)` stretches in a foreground-only face.
- A box behind text is one `romacs-block`, which `romacs-ui-card.el` alone writes. A page's text is the same whatever windows show it.
- A click in a layer runs only its own bindings (`doc/ui.org`, "The mouse on layers").
- `romacs-layer-glass` nil falls back to a 1px child frame (single-line
  `romacs-input`: `read-string`); `--batch` skips frames.

## Tests

- Focused ERT: `make check-romacs-input`, `make check-romacs-popup`,
  `make check-romacs-key-hint`, `make check-romacs-list`, `make check-romacs-sections`,
  `make check-romacs-ui`, `make check-romacs-glow`.
- Look: `romacs-ui-showcase` in `tools/romacs-headless` across themes.

## Traps

- `lisp/ui/romacs-layer.el` must not grow. Add floater mechanisms to `lisp/ui/romacs-floater.el`.
- Window-anchored layers derive frame, metrics and clamp rect from the anchor
  window's root frame, decide focus by `romacs-floater-focused-frame`, and hide
  their frame regardless of selection.
- Fringeless layers reserve a trailing column (`romacs-layer-display-table`),
  which `romacs-layer-text-size` counts;
  keep window-tracking hooks while any session needs tracking (visible input,
  visible or pending pill), removing them only when none remain.

## Decisions

- One floating input (`romacs-input`) replaces per-package child frames. It is there to write to a session without disturbing the visible window: opening it, typing in it or sending from it never scrolls its owner or moves point there. `test/romacs/lisp/romacs-input-stays-tests.el` holds every module that makes one to it: add yours there.
