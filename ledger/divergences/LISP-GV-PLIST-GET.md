## Observable by a package

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| LISP-GV-PLIST-GET | Return value and `gv-ref` cell tracking of the `plist-get` `gv-define-expander` when inserting a missing property | Pinned GNU 32.0.50 (`45b0f7699df`, `lisp/emacs-lisp/gv.el`) expands `(setf (plist-get plist prop) val)` into `(if p (setcar p val) (setter (cons key (cons val getter))))`. When `prop` is absent (`p` is nil), `setf` returns the updated plist instead of `val` (`push` returns the plist instead of the new list; `add-function` returns the plist instead of the advice function), and `p` stays nil so `(gv-deref ref)` on `(gv-ref (plist-get pl prop))` keeps returning nil while repeated writes through `ref` prepend duplicate entries. | `lisp/elisp/gv.el` ports upstream GNU commit `deb48a0969db` (Bug#82398): `plist-get`'s expander binds `val` once via `(macroexp-let2 nil v val ...)`, updates `p` with `(setq p (cons v getter))` on insertion (matching `alist-get`), and returns `v`. `setf`, `push`, and `add-function` return the assigned value on both present and missing properties, and `gv-ref`/`gv-deref` reads and updates an initially missing property in place without duplicating it. `test/romacs/lisp/gv-plist-get-tests.el` | **Upstream, newer than the oracle** (`deb48a0969db`, Bug#82398). **Package-observable:** callers inspecting the return value of `(setf (plist-get ...))`, `(push ... (plist-get ...))`, or `(add-function ... (plist-get ...))`, or reusing `(gv-ref (plist-get ...))` on an initially missing key, see the assigned value and updated cell rather than the whole plist and stale `nil` cell. | <!-- symbols: plist-get, gv-ref, gv-deref, setf, push, add-function -->

### Oracle comparison (pinned GNU `45b0f7699df` vs Romacs)

Pinned GNU `45b0f7699df` under `lexical-binding: t`:

- `(let ((pl (list :a 1))) (setf (plist-get pl :b) 2))` => `(:b 2 :a 1)` (Romacs: `2`)
- `(let ((pl nil)) (push 'x (plist-get pl :items)))` => `(:items (x))` (Romacs: `(x)`)
- `(let* ((pl nil) (ref (gv-ref (plist-get pl :a)))) (list (setf (gv-deref ref) 1) (gv-deref ref) (setf (gv-deref ref) 2) (gv-deref ref) pl))` => `((:a 1) nil (:a 2 :a 1) nil (:a 2 :a 1))` (Romacs: `(1 1 2 2 (:a 2))`)
- `(let ((pl nil)) (functionp (add-function :override (plist-get pl :fn) #'ignore)))` => `nil` (Romacs: `t`)
