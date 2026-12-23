;;; romacs-theme-author-tests.el --- `def-romacs-theme' and the role table -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;; lisp/ui/themes/romacs-theme.el's author-facing macro and
;; lisp/ui/themes/romacs-theme-roles.el, and the blocks of doc/themes.org.

(require 'ert)
(require 'romacs-theme)
(require 'romacs-theme-roles)

(defconst romacs-theme-author-test--root
  (expand-file-name "../../../" (file-name-directory load-file-name))
  "The repository.")

(def-romacs-theme romacs-author-dark "A short dark palette." :mode dark :family romacs-author :style flat
  ((bg "#101418") (fg "#d8dee9") (red "#e06c75") (green "#98c379") (yellow "#e5c07b")
   (blue "#61afef") (magenta "#c678dd") (cyan "#56b6c2")
   (bg-alt (romacs-theme-lighten bg 0.05)) (keyword magenta) (comment "#7f8794"))
  ((region :background (romacs-theme-blend bg blue 0.3))
   (romacs-comment :foreground red)
   (show-paren-match &dark (:underline t) &light (:overline t))
   (font-lock-string-face :box (:line-width 1 :color green)))
  ((romacs-author-variable (romacs-theme-color 'red))))

(def-romacs-theme romacs-author-light "The same family, light." :family romacs-author
  ((bg "#fafafa") (fg "#2a2f38") (red "#c0343c") (green "#3e7d2f") (yellow "#8a6a00")
   (blue "#2a62c9") (magenta "#8b3fb5") (cyan "#1f7f8c"))
  ((show-paren-match &dark (:underline t) &light (:overline t))))

(defun romacs-theme-author-test--row (theme face)
  "THEME's rows' attributes for FACE."
  (romacs-theme-roles--attributes
   (nth 1 (assq face (plist-get (romacs-theme-rows theme) :faces)))))

(defun romacs-theme-author-test--strings (tree)
  "Every string in TREE, a hash table of them."
  (let ((found (make-hash-table :test 'equal)) (pending (list tree)))
    (while pending
      (let ((each (car pending)))
        (setq pending (cdr pending))
        (cond ((stringp each) (puthash each t found))
              ((vectorp each) (setq pending (append each pending)))
              ((consp each) (setq pending (cons (car each) (cons (cdr each) pending)))))))
    found))

(ert-deftest romacs-theme-author-helpers-are-oklab ()
  (should (equal (romacs-theme-lighten "#336699" 0.1) "#5084b9"))
  (should (equal (romacs-theme-darken "#336699" 0.1) "#14497a"))
  (should (equal (romacs-theme-blend "#000000" "#ffffff" 0.5) "#636363"))
  (should (equal (romacs-color-rotate "#336699" 29 12) "#44629b")))

(ert-deftest romacs-theme-author-a-theme-is-a-plain-theme ()
  (should (custom-theme-p 'romacs-author-dark))
  (should (eq (plist-get (get 'romacs-author-dark 'theme-properties) :kind) 'color-scheme))
  (should (eq (plist-get (get 'romacs-author-light 'theme-properties) :background-mode) 'light))
  (should (eq (plist-get (get 'romacs-author-light 'theme-properties) :family) 'romacs-author))
  (should (eq (get 'romacs-author-dark 'romacs-style) 'flat))
  (let ((before custom-enabled-themes))
    (unwind-protect
        (progn
          (enable-theme 'romacs-author-dark)
          (should (custom-theme-enabled-p 'romacs-author-dark))
          (should (equal (face-attribute 'default :background) "#101418"))
          (should (equal (face-attribute 'default :foreground) "#d8dee9"))
          (should (equal (face-attribute 'font-lock-keyword-face :foreground) "#c678dd"))
          (should (equal (face-attribute 'region :background) (romacs-theme-blend "#101418" "#61afef" 0.3)))
          (should (stringp (face-attribute 'mode-line :background)))
          (disable-theme 'romacs-author-dark)
          (should (not (custom-theme-enabled-p 'romacs-author-dark)))
          (enable-theme 'romacs-author-dark)
          (should (equal (face-attribute 'default :background) "#101418")))
      (disable-theme 'romacs-author-dark)
      (dolist (theme (reverse before)) (enable-theme theme)))))

(ert-deftest romacs-theme-author-a-style-is-checked ()
  (should (eq (romacs-theme--check-style 'modern) 'modern))
  (should (equal (romacs-theme--check-style '(:radius-pane 4)) '(:radius-pane 4)))
  (should-error (romacs-theme--check-style 'glossy)))

(ert-deftest romacs-theme-author-a-row-reads-earlier-rows ()
  (should (equal (romacs-theme--eval-palette '((bg "#101418") (bg-alt (romacs-theme-lighten bg 0.05))
                                               (other bg-alt) (third (romacs-theme-color 'other))))
                 (let ((alt (romacs-theme-lighten "#101418" 0.05)))
                   `((bg "#101418") (bg-alt ,alt) (other bg-alt) (third ,alt))))))

(ert-deftest romacs-theme-author-eight-colours-make-a-palette ()
  (let ((resolved (plist-get (romacs-theme-rows 'romacs-author-light) :palette)))
    (dolist (entry resolved)
      (should (or (eq (car entry) 'mode) (eq (cdr entry) 'unspecified) (stringp (cdr entry)))))
    (should (eq (cdr (assq 'mode resolved)) 'light))))

(ert-deftest romacs-theme-author-the-mode-is-inferred ()
  (should (eq (romacs-theme--infer-mode '((bg "#fafafa"))) 'light))
  (should (eq (romacs-theme--infer-mode '((bg "#101418"))) 'dark)))

(ert-deftest romacs-theme-author-faces-win-on-any-face ()
  ;; Romacs's own rows included, and over a floor.
  (should (equal (plist-get (romacs-theme-author-test--row 'romacs-author-dark 'romacs-comment) :foreground)
                 "#e06c75"))
  ;; An override merges: what it does not name stays.
  (let ((string (romacs-theme-author-test--row 'romacs-author-dark 'font-lock-string-face)))
    (should (equal (plist-get string :box) '(:line-width 1 :color "#98c379")))
    (should (stringp (plist-get string :foreground)))))

(ert-deftest romacs-theme-author-faces-reach-every-selectable-clause ()
  ;; A graphic display selects the first clause, not the `t' one.
  (let ((spec (romacs-theme--with-attributes '((default :inherit base) (((supports :box t)) :box 1) (t :underline t))
                                             '(:foreground "#e06c75"))))
    (should (equal spec '((default :inherit base)
                          (((supports :box t)) :box 1 :foreground "#e06c75")
                          (t :underline t :foreground "#e06c75")))))
  ;; A spec with no clause for every display gains one.
  (should (equal (romacs-theme--with-attributes '((default :inherit base)) '(:weight bold))
                 '((default :inherit base) (t :weight bold))))
  (should (equal (romacs-theme--with-attributes '((t (:foreground "#000000"))) '(:weight bold))
                 '((t :foreground "#000000" :weight bold)))))

(ert-deftest romacs-theme-author-a-floor-reads-the-default-clause ()
  ;; `romacs-theme-button' keeps its colours in a `default' clause.
  (let* ((rows '((button ((default :foreground "#858585" :background "#808080")
                          (((class color)) :box 1))))))
    (should (equal (nth 3 (car (romacs-theme-roles-floors rows '((bg . "#101418"))))) "#808080")))
  (dolist (theme '(romacs-author-dark romacs-author-light))
    (let* ((attributes (romacs-theme-author-test--row theme 'romacs-theme-button))
           (fg (plist-get attributes :foreground)) (bg (plist-get attributes :background)))
      (should (and fg bg (>= (romacs-color-contrast fg bg) 4.5))))))

(ert-deftest romacs-theme-author-rum-s-names-read-as-modus-s ()
  ;; `romacs-theme-modus-retrieve-palette-value's answers.
  (let* ((palette '((a nil) (a "#111111") (b c) (c "#222222") (d 12) (e (list)) (f unspecified) (g missing)))
         (bindings (romacs-theme--modus-bindings palette)))
    (dolist (name '(a b c d e f g))
      (should (equal (cdr (assq name bindings))
                     (romacs-theme-modus-retrieve-palette-value name palette))))))

(ert-deftest romacs-theme-author-a-branch-follows-the-mode ()
  (should (plist-get (romacs-theme-author-test--row 'romacs-author-dark 'show-paren-match) :underline))
  (should (plist-get (romacs-theme-author-test--row 'romacs-author-light 'show-paren-match) :overline)))

(ert-deftest romacs-theme-author-attributes-other-than-colours-stay ()
  ;; `error' is a slot as well as a face.
  (should (equal (romacs-theme--override '(some-face :inherit error :foreground error) 'dark
                                               '((error . "#ff0000")))
                 '(some-face :inherit error :foreground "#ff0000"))))

(ert-deftest romacs-theme-author-no-modus-colour-shows ()
  ;; Faces and variables, not only the palette: distinct inputs share no
  ;; value with the vivendi core, and no colour is a literal of the table.
  (let* ((rows (romacs-theme-rows 'romacs-author-dark))
         (shown (romacs-theme-author-test--strings (list (plist-get rows :faces) (plist-get rows :variables))))
         (core (delq nil (mapcar (lambda (row) (and (stringp (nth 1 row)) (nth 1 row)))
                                 romacs-theme-modus-vivendi-palette))))
    ;; Black and white are readable foregrounds the org-habit faces compute
    ;; from their backgrounds, not the core's.
    (should (null (seq-remove (lambda (colour) (member colour '("#000000" "#ffffff")))
                              (seq-filter (lambda (colour) (gethash colour shown)) core))))
    (dolist (row (plist-get rows :faces))
      (let ((strings (romacs-theme-author-test--strings row)))
        (when (or (gethash "#000000" strings) (gethash "#ffffff" strings))
          (should (string-prefix-p "org-habit-" (symbol-name (car row)))))))
    (should (not (gethash "gray50" shown)))))

(ert-deftest romacs-theme-author-a-name-reaches-what-reads-it ()
  (let* ((red "#ee1122")
         (resolved (romacs-theme-roles-resolve '((mode dark) (bg "#101418") (fg "#d8dee9") (red "#ee1122") (green "#98c379")
                                                 (yellow "#e5c07b") (blue "#61afef") (magenta "#c678dd") (cyan "#56b6c2")))))
    (dolist (name '(red bg-graph-red-0 ansi-1 fg-term-red bg-term-red))
      (should (equal (cdr (assq name resolved)) red)))))

(ert-deftest romacs-theme-author-one-authority ()
  ;; A common override moves every reader together.
  (let* ((romacs-theme-common-palette-overrides '((comment red-faint)))
         (rows (romacs-theme-roles-rows '((mode dark) (bg "#101418") (fg "#d8dee9") (red "#e06c75") (green "#98c379")
                                          (yellow "#e5c07b") (blue "#61afef") (magenta "#c678dd") (cyan "#56b6c2"))
                                        nil nil))
         (faces (plist-get rows :faces))
         (colour (cdr (assq 'comment (plist-get rows :palette))))
         (read (lambda (face) (plist-get (romacs-theme-roles--attributes (nth 1 (assq face faces))) :foreground))))
    (should (equal colour (cdr (assq 'red-faint (plist-get rows :palette)))))
    (should (equal (funcall read 'font-lock-comment-face) colour))
    (should (equal (funcall read 'romacs-comment) colour))))

(ert-deftest romacs-theme-author-the-terminal-has-its-sixteen ()
  (let* ((palette '((mode dark) (bg "#101418") (fg "#d8dee9") (red "#e06c75") (green "#98c379") (yellow "#e5c07b")
                    (blue "#61afef") (magenta "#c678dd") (cyan "#56b6c2") (ansi-9 "#ff1234") (ansi-8 "#445566") (ansi-7 "#aabbcc")))
         (rows (romacs-theme-roles-rows palette nil nil))
         (attribute (lambda (face) (plist-get (romacs-theme-roles--attributes (nth 1 (assq face (plist-get rows :faces)))) :foreground)))
         (vector (nth 1 (assq 'ansi-color-names-vector (plist-get rows :variables)))))
    (should (equal (funcall attribute 'ansi-color-bright-red) "#ff1234"))
    (should (equal (aref vector 0) "#445566"))
    (should (equal (aref vector 7) "#aabbcc"))))

(ert-deftest romacs-theme-author-text-reads-at-its-floor ()
  (let* ((rows (romacs-theme-rows 'romacs-author-light))
         (resolved (plist-get rows :palette)))
    ;; The pass reaches a fixed point: no pair is left to move.
    (should (null (romacs-theme-roles-floors (plist-get rows :faces) resolved)))
    (dolist (move (plist-get rows :floors))
      (should (>= (romacs-color-contrast (nth 2 move) (nth 3 move)) (nth 4 move))))))

(ert-deftest romacs-theme-author-a-floor-reads-through-inherit ()
  (let ((rows '((parent ((t :background "#101418")))
                (child ((t :inherit parent :foreground "#202428")))
                (tint ((t :background "#303438")))
                (shown ((t :inverse-video t :foreground "#202428")))))
        (canvas '((bg . "#fafafa"))))
    (let ((moves (romacs-theme-roles-floors rows canvas)))
      (should (equal (mapcar #'car moves) '(child)))
      (should (equal (nth 3 (car moves)) "#101418")))))

(ert-deftest romacs-theme-author-the-value-is-custom-s-source ()
  (let* ((rows (romacs-theme-rows 'romacs-author-dark))
         (settings (get 'romacs-author-dark 'theme-settings)))
    (dolist (row (plist-get rows :faces))
      ;; Custom keeps an obsolete alias under the face it names.
      (let* ((face (or (get (car row) 'face-alias) (car row)))
             (setting (seq-find (lambda (each) (and (eq (car each) 'theme-face) (eq (nth 1 each) face))) settings)))
        (should (equal (nth 3 setting) (nth 1 row)))))
    (dolist (row (plist-get rows :variables))
      (let ((setting (seq-find (lambda (each) (and (eq (car each) 'theme-value) (eq (nth 1 each) (car row)))) settings)))
        (should (equal (eval (nth 3 setting) t) (nth 1 row)))))))

(ert-deftest romacs-theme-author-variables-belong-to-the-value ()
  (let ((one (plist-get (romacs-theme-rows 'romacs-author-dark) :variables)))
    (should (equal (assq 'romacs-author-variable one) '(romacs-author-variable "#e06c75")))
    ;; A theme's own row wins over the table's, each variable once.
    (let ((rows (romacs-theme-roles-rows (get 'romacs-author-dark 'romacs-palette) nil '((frame-background-mode 'light)))))
      (should (equal (seq-filter (lambda (row) (eq (car row) 'frame-background-mode)) (plist-get rows :variables))
                     '((frame-background-mode light)))))))

(ert-deftest romacs-theme-author-coverage-is-the-same-for-every-theme ()
  (should (equal (romacs-theme-uncovered 'romacs-author-dark) (romacs-theme-uncovered 'romacs-author-light))))

(ert-deftest romacs-theme-author-a-floored-slot-is-one-colour ()
  ;; A text slot under its floor moves in the palette, so the reader and
  ;; every face that shows it agree.
  (let* ((rows (romacs-theme-roles-rows '((mode light) (bg "#fdf6e3") (fg "#657b83") (red "#dc322f") (green "#859900")
                                          (yellow "#b58900") (blue "#268bd2") (magenta "#d33682") (cyan "#2aa198"))
                                        nil nil))
         (palette (plist-get rows :palette))
         (read (lambda (face) (plist-get (romacs-theme-roles--attributes (nth 1 (assq face (plist-get rows :faces))))
                                         :foreground))))
    (should (>= (romacs-color-contrast (cdr (assq 'fg palette)) "#fdf6e3") 4.5))
    (should (equal (funcall read 'default) (cdr (assq 'fg palette))))
    (should (equal (cdr (assq 'fg-main palette)) (cdr (assq 'fg palette))))))

;;;; The ported schemes

(defconst romacs-theme-author-test--ported
  (seq-remove (lambda (theme) (or (memq theme '(default rum)) (string-prefix-p "omarchy-" (symbol-name theme))))
              (mapcar #'car romacs-theme-bundled))
  "The schemes ported as Romacs's own: every shipped theme but the stock
ones and Omarchy's.")

(defconst romacs-theme-author-test--variants
  '((tokyonight tokyonight-night tokyonight-day) (catppuccin catppuccin-mocha catppuccin-latte)
    (gruvbox gruvbox-dark gruvbox-light) (everforest everforest-dark everforest-light)
    (kanagawa kanagawa-wave kanagawa-lotus) (rose-pine rose-pine-main rose-pine-dawn)
    (one one-dark one-light) (solarized solarized-dark solarized-light)
    (homage homage-black homage-white) (winter-is-coming winter-is-coming-dark-blue winter-is-coming-light))
  "Each family with an upstream light variant, dark first.")

(defun romacs-theme-author-test--load-ported ()
  "Load every ported theme, without enabling it."
  (dolist (theme romacs-theme-author-test--ported)
    (unless (custom-theme-p theme) (load-theme theme t t))))

(defun romacs-theme-author-test--grey-p (colour)
  "Whether COLOUR, #rrggbb, is a neutral grey."
  (and (equal (substring colour 1 3) (substring colour 3 5))
       (equal (substring colour 3 5) (substring colour 5 7))))

(ert-deftest romacs-theme-ported-the-table-agrees-with-the-files ()
  (romacs-theme-author-test--load-ported)
  (dolist (theme romacs-theme-author-test--ported)
    (let ((row (assq theme romacs-theme-bundled)) (properties (get theme 'theme-properties)))
      (should row)
      (should (eq (plist-get properties :kind) 'color-scheme))
      (should (eq (plist-get properties :background-mode) (nth 1 row)))
      (should (eq (plist-get properties :family) (nth 2 row))))))

(ert-deftest romacs-theme-ported-a-family-has-its-light-variant ()
  (romacs-theme-author-test--load-ported)
  (dolist (family romacs-theme-author-test--variants)
    (should (eq (plist-get (get (nth 1 family) 'theme-properties) :background-mode) 'dark))
    (should (eq (plist-get (get (nth 2 family) 'theme-properties) :background-mode) 'light))
    (should (eq (plist-get (get (nth 1 family) 'theme-properties) :family) (car family)))
    (should (eq (plist-get (get (nth 2 family) 'theme-properties) :family) (car family)))))

(ert-deftest romacs-theme-ported-a-mode-is-what-the-palette-is ()
  (romacs-theme-author-test--load-ported)
  (dolist (theme romacs-theme-author-test--ported)
    (should (equal (list theme (plist-get (get theme 'theme-properties) :background-mode))
                   (list theme (romacs-theme--infer-mode (get theme 'romacs-palette)))))))

(ert-deftest romacs-theme-ported-text-reads-at-its-floor ()
  (romacs-theme-author-test--load-ported)
  (dolist (theme romacs-theme-author-test--ported)
    (let* ((rows (romacs-theme-rows theme)) (resolved (plist-get rows :palette)))
      ;; A text slot is at its floor in the palette itself.
      (dolist (slot romacs-theme-roles--text-slots)
        (should (>= (romacs-color-contrast (cdr (assq (car slot) resolved)) (cdr (assq 'bg resolved)))
                    (cdr slot))))
      ;; What another pass would still move is de-emphasised text that a
      ;; move took off its slot's colour, at 3:1 on its own background.
      (dolist (move (romacs-theme-roles-floors (plist-get rows :faces) resolved))
        (should (>= (romacs-color-contrast (nth 1 move) (nth 3 move)) 3.0))))))

(ert-deftest romacs-theme-ported-shows-no-modus-colour ()
  ;; Colours the upstream palette itself has are its own.  A neutral grey
  ;; can coincide: an Oklab mix of a theme's greys lands on the core's.  No
  ;; hue of the core shows.
  (romacs-theme-author-test--load-ported)
  (let ((core (delq nil (mapcar (lambda (row) (and (stringp (nth 1 row)) (nth 1 row)))
                                romacs-theme-modus-vivendi-palette))))
    (dolist (theme romacs-theme-author-test--ported)
      (let* ((rows (romacs-theme-rows theme))
             (own (romacs-theme-author-test--strings (get theme 'romacs-palette)))
             (shown (romacs-theme-author-test--strings (list (plist-get rows :faces) (plist-get rows :variables))))
             (leaks (seq-remove (lambda (colour)
                                  (or (gethash colour own) (romacs-theme-author-test--grey-p colour)))
                                (seq-filter (lambda (colour) (gethash colour shown)) core))))
        (should (equal (list theme leaks) (list theme nil)))
        (should (not (gethash "gray50" shown)))))))

(ert-deftest romacs-theme-ported-the-whole-table-is-themed ()
  (romacs-theme-author-test--load-ported)
  (let ((faces (mapcar #'car (plist-get (romacs-theme-rows 'nord) :faces))))
    (dolist (face '(default region mode-line font-lock-keyword-face font-lock-comment-face org-level-1
                    diff-added magit-section-heading notmuch-tag-face message-header-name
                    completions-common-part line-number romacs-comment ansi-color-red))
      (should (memq face faces)))
    (dolist (theme romacs-theme-author-test--ported)
      (should (equal (list theme (length (plist-get (romacs-theme-rows theme) :faces)))
                     (list theme (length faces)))))))

(ert-deftest romacs-theme-ported-a-file-names-its-source ()
  (dolist (theme romacs-theme-author-test--ported)
    (with-temp-buffer
      (insert-file-contents (expand-file-name (format "etc/themes/%s-theme.el" theme) romacs-theme-author-test--root))
      (should (re-search-forward "^;; Palette: .+, \\(MIT\\|Apache-2\\.0\\), https://github\\.com/" nil t))
      (should (re-search-forward "^;; ([0-9a-f]\\{12\\}, " nil t)))))

(ert-deftest romacs-theme-author-the-doc-s-blocks-run ()
  (with-temp-buffer
    (insert-file-contents (expand-file-name "doc/themes.org" romacs-theme-author-test--root))
    (goto-char (point-min))
    (let ((blocks 0))
      (while (re-search-forward "^#\\+begin_src emacs-lisp\n\\(\\(?:.*\n\\)*?\\)#\\+end_src" nil t)
        (setq blocks (1+ blocks))
        (let ((text (match-string 1)) (end (point)))
          (with-temp-buffer
            (insert text)
            (goto-char (point-min))
            (condition-case nil
                (while t (eval (read (current-buffer)) t))
              (end-of-file nil)))
          (goto-char end)))
      (should (> blocks 2)))))

;;; romacs-theme-author-tests.el ends here
