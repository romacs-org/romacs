;;; romacs-icons-tests.el --- Icons for files, buffers and modes  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'dired)
(require 'ibuffer)
(require 'romacs-icons)
(require 'romacs-icons-surfaces)
(require 'romacs-complete)
(require 'nerd-icons)

(defmacro romacs-icons-tests--shown (&rest body)
  "BODY where Romacs Icons draws every icon, in every place."
  `(let ((romacs-icons-mode t) (romacs-icons--font t) (romacs-icons-source 'romacs) (romacs-icons-ascii nil)
         (romacs-icons-surfaces '(dired ibuffer completion)))
     ,@body))

(defun romacs-icons-tests--is (icon name)
  "Whether ICON is the glyph NAME, alone."
  (equal (substring-no-properties icon) (string (romacs-icons-glyph name))))

(ert-deftest romacs-icons-every-glyph-a-table-names-is-in-the-font ()
  (let (missing)
    (dolist (rows (seq-difference (romacs-icons--tables) (list romacs-icons-command-things romacs-icons-command-owners)))
      (dolist (row rows)
        (unless (romacs-icons--string row)
          (push (nth 1 row) missing))))
    (should-not missing)))

(ert-deftest romacs-icons-a-file-is-picked-by-name-then-affix-then-extension ()
  (romacs-icons-tests--shown
   ;; A whole name first: Cargo.toml is Rust's, not TOML's.
   (should (romacs-icons-tests--is (romacs-icons-for-file "/x/Cargo.toml") "nf-dev-rust"))
   ;; A prefix before the extension, as nerd-icons' patterns come first.
   (should (romacs-icons-tests--is (romacs-icons-for-file "README.md") "nf-oct-book"))
   (should (romacs-icons-tests--is (romacs-icons-for-file "Readme.org") "nf-oct-book"))
   (should (romacs-icons-tests--is (romacs-icons-for-file "notes.txt~") "nf-md-history"))
   ;; The extension whatever its case.
   (should (romacs-icons-tests--is (romacs-icons-for-file "init-x.EL") "nf-custom-emacs"))
   ;; Special dotfiles by exact name, and unknown dotfiles as `dotfile'.
   (should (romacs-icons-tests--is (romacs-icons-for-file ".bashrc") "nf-md-bash"))
   (should (romacs-icons-tests--is (romacs-icons-for-file ".DS_Store") "nf-fa-cogs"))
   (should (romacs-icons-tests--is (romacs-icons-for-file ".somethingrc") "nf-oct-gear"))
   (should (romacs-icons-tests--is (romacs-icons-for-file "plain") "nf-md-file_outline"))
   ;; Its face is a hue over `romacs-icon'.
   (should (equal (get-text-property 0 'face (romacs-icons-for-file "a.rs")) '(romacs-icons-red romacs-icon)))))

(ert-deftest romacs-icons-a-directory-is-picked-by-name ()
  (romacs-icons-tests--shown
   (should (romacs-icons-tests--is (romacs-icons-for-directory "/p/src/") "nf-oct-code"))
   (should (romacs-icons-tests--is (romacs-icons-for-directory "~/Downloads") "nf-md-folder_download"))
   (should (romacs-icons-tests--is (romacs-icons-for-directory "/p/other/") "nf-custom-folder_oct"))))

(define-derived-mode romacs-icons-tests-mode emacs-lisp-mode "Icons test")

(ert-deftest romacs-icons-a-mode-shows-its-nearest-parents ()
  (romacs-icons-tests--shown
   (should (romacs-icons-tests--is (romacs-icons-for-mode 'emacs-lisp-mode) "nf-custom-emacs"))
   (should (romacs-icons-tests--is (romacs-icons-for-mode 'romacs-icons-tests-mode) "nf-custom-emacs"))
   ;; A view's own name comes before the list it is made of.
   (derived-mode-set-parent 'vc-odd-mode 'romacs-list-mode)
   (should (romacs-icons-tests--is (romacs-icons-for-mode 'vc-odd-mode) "nf-dev-git"))
   (let ((romacs-icons-command-owners nil))
     (should (romacs-icons-tests--is (romacs-icons-for-mode 'vc-odd-mode) "nf-oct-list_unordered")))
   (should-not (romacs-icons-for-mode 'special-mode))))

(ert-deftest romacs-icons-a-buffer-shows-its-files-then-its-modes ()
  (romacs-icons-tests--shown
   (with-temp-buffer
     (setq buffer-file-name "/tmp/romacs-icons-tests/main.rs")
     (should (romacs-icons-tests--is (romacs-icons-for-buffer) "nf-dev-rust"))
     ;; A file no table names shows its mode's.
     (setq buffer-file-name "/tmp/romacs-icons-tests/plain")
     (emacs-lisp-mode)
     (setq buffer-file-name "/tmp/romacs-icons-tests/plain")
     (should (romacs-icons-tests--is (romacs-icons-for-buffer (current-buffer)) "nf-custom-emacs"))
     (setq buffer-file-name nil))
   (with-temp-buffer
     ;; A file nothing names is a blank page, a buffer without one a note, and
     ;; a view nothing names has Romacs's R.
     (should (romacs-icons-tests--is (romacs-icons-for-buffer) "nf-md-note_outline"))
     (special-mode)
     (should (equal (substring-no-properties (romacs-icons-for-buffer)) (string #xFE038)))
     (setq buffer-file-name "/tmp/romacs-icons-tests/plain")
     (should (romacs-icons-tests--is (romacs-icons-for-buffer) "nf-md-file_outline"))
     (setq buffer-file-name nil))))

(ert-deftest romacs-icons-a-table-changed-is-read-again ()
  (romacs-icons-tests--shown
   (let ((romacs-icons-file-extensions (cons '("rs" "nf-md-language_rust" romacs-icons-red) romacs-icons-file-extensions))
         (romacs-icons-file-names (cons '("CustomFile" "nf-oct-star" romacs-icons-yellow) romacs-icons-file-names))
         (romacs-icons-file-prefixes (cons '("" "nf-oct-star" romacs-icons-yellow)
                                           (cons '("MyPre" "nf-oct-flame" romacs-icons-orange) romacs-icons-file-prefixes))))
     (should (romacs-icons-tests--is (romacs-icons-for-file "a.rs") "nf-md-language_rust"))
     (should (romacs-icons-tests--is (romacs-icons-for-file "customfile") "nf-oct-star"))
     (should (romacs-icons-tests--is (romacs-icons-for-file "MYPRE-foo.txt") "nf-oct-flame")))
   (should (romacs-icons-tests--is (romacs-icons-for-file "a.rs") "nf-dev-rust"))))

(ert-deftest romacs-icons-fallback-without-font-or-in-text-mode ()
  (let ((romacs-icons-mode t) (romacs-icons--font nil) (romacs-icons-source 'romacs) (romacs-icons-ascii nil))
    (should-not (romacs-icons-p))
    (should-not (romacs-icons-p 'dired))
    (should-not (romacs-icons-for-file "a.el"))
    (should (equal (nerd-icons-icon-for-file "a.el") ""))
    (should (equal (nerd-icons-mdicon "nf-md-folder") ""))
    (should (equal (romacs-icon 'modified) "●"))
    (let ((romacs-icons-ascii t))
      (should (equal (romacs-icon 'modified) "*"))))
  (let ((romacs-icons-mode t) (romacs-icons--font t) (romacs-icons-source 'text) (romacs-icons-ascii nil))
    (should-not (romacs-icons-p))
    (should-not (romacs-icons-for-file "a.el"))
    (should (equal (nerd-icons-icon-for-file "a.el") ""))
    (should (equal (romacs-icon 'modified) "●"))))

(ert-deftest romacs-icons-off-shows-none ()
  (let ((romacs-icons-mode nil) (romacs-icons--font t))
    (should-not (romacs-icons-for-file "a.el"))
    (should-not (romacs-icons-for-directory "src/"))
    (should-not (romacs-icons-for-buffer))
    (should-not (romacs-icons-for-completion 'command "emacs-lisp-mode"))
    (should-not (romacs-icons-p 'dired))
    ;; A role falls back to its symbol, as without the font.
    (should (equal (romacs-icon 'modified) "●"))
    (should (equal (nerd-icons-icon-for-file "a.el") ""))
    (should (equal (nerd-icons-mdicon "nf-md-folder") ""))))

(ert-deftest romacs-icons-completion-shows-files-buffers-and-modes ()
  (romacs-icons-tests--shown
   (let ((icon (lambda (name) (concat (string (romacs-icons-glyph name)) " "))))
     (should (equal (substring-no-properties (romacs-icons-for-completion 'file "a.el")) (funcall icon "nf-custom-emacs")))
     (should (equal (substring-no-properties (romacs-icons-for-completion 'file "src/")) (funcall icon "nf-oct-code")))
     (should (equal (substring-no-properties (romacs-icons-for-completion 'recentf "~/x/Cargo.toml")) (funcall icon "nf-dev-rust")))
     ;; A mode command shows its mode's icon; other commands keep the column.
     (should (equal (substring-no-properties (romacs-icons-for-completion 'command "emacs-lisp-mode")) (funcall icon "nf-custom-emacs")))
     (should (equal (substring-no-properties (romacs-icons-for-completion 'command "find-file")) (funcall icon "nf-md-folder_open_outline")))
     ;; One that says nothing of itself has a quiet dot, so the column has
     ;; no holes; a menu, which shows icons only to tell rows apart, none.
     (let ((none (romacs-icons-for-completion 'command "ignore")))
       (should (equal (substring-no-properties none) "• "))
       (should (memq 'romacs-icons-dim (ensure-list (get-text-property 0 'face none)))))
     (let ((romacs-icons-ascii t)) (should (equal (substring-no-properties (romacs-icons-for-completion 'command "ignore")) ". ")))
     (should-not (romacs-icons-for-command 'ignore))
     (should (equal (romacs-icons-for-completion 'buffer "no such buffer") "  "))
     (should (equal (substring-no-properties
                     (romacs-icons-for-completion 'multi-category (propertize "x" 'multi-category '(file . "b.rs"))))
                    (funcall icon "nf-dev-rust")))
     ;; A category without icons shows nothing.
     (should-not (romacs-icons-for-completion 'symbol "car"))
     (should-not (romacs-icons-for-completion nil "anything")))))

(ert-deftest romacs-icons-completion-rows-take-the-icon-before-their-prefix ()
  (romacs-icons-tests--shown
   (with-temp-buffer
     (let* ((rows (list (list "a.el" "> " "") (list "b" "" " note")))
           (shown (romacs-complete--icons rows 'file)))
       (should (equal (mapcar (lambda (row) (substring-no-properties (nth 1 row))) shown)
                      (list (concat (string (romacs-icons-glyph "nf-custom-emacs")) " > ")
                            (concat (string (romacs-icons-glyph "nf-md-file_outline")) " "))))
       ;; The table's own rows are left as they were.
       (should (equal rows '(("a.el" "> " "") ("b" "" " note"))))
       (let ((romacs-icons-surfaces '(dired)))
         (should (eq (romacs-complete--icons rows 'file) rows)))
       (dlet ((nerd-icons-completion-mode t))
         (should (eq (romacs-complete--icons rows 'file) rows)))))))

(ert-deftest romacs-icons-dired-shows-an-icon-before-each-name ()
  (romacs-icons-tests--shown
   (let* ((dir (make-temp-file "romacs-icons-tests" t))
          (buffer nil))
     (unwind-protect
         (progn
           (make-directory (expand-file-name "src" dir))
           (write-region "" nil (expand-file-name "a.el" dir))
           (setq buffer (dired-noselect dir))
           (with-current-buffer buffer
             (should (memq #'romacs-icons-dired--fontify jit-lock-functions))
             ;; As redisplay asks for it.
             (jit-lock-fontify-now)
             (let ((icon-of (lambda (name)
                              (goto-char (point-min))
                              (search-forward (concat " " name "\n"))
                              (let ((at (- (point) (length name) 2)))
                                (substring-no-properties (get-text-property at 'display))))))
               (should (equal (funcall icon-of "a.el") (concat " " (string (romacs-icons-glyph "nf-custom-emacs")) " ")))
               (should (equal (funcall icon-of "src") (concat " " (string (romacs-icons-glyph "nf-oct-code")) " "))))
             ;; External nerd-icons-dired-mode steps aside and clears existing icons.
             (dlet ((nerd-icons-dired-mode t))
               (run-hooks 'nerd-icons-dired-mode-hook)
               (should-not (text-property-any (point-min) (point-max) 'romacs-icons t)))
             (run-hooks 'nerd-icons-dired-mode-hook)
             (jit-lock-fontify-now)
             (should (text-property-any (point-min) (point-max) 'romacs-icons t))
             ;; Narrowed clear still removes icons outside the restriction.
             (save-restriction
               (narrow-to-region (point-min) (min (point-max) (+ (point-min) 20)))
               (romacs-icons-dired--clear))
             (should-not (text-property-any (point-min) (point-max) 'romacs-icons t))
             (jit-lock-refontify)
             (jit-lock-fontify-now)
             ;; Off: taken away.
             (let ((romacs-icons-surfaces nil))
               (romacs-icons-dired--refresh))
             (should-not (text-property-any (point-min) (point-max) 'romacs-icons t))))
       (when (buffer-live-p buffer) (kill-buffer buffer))
       (delete-directory dir t)))))

(ert-deftest romacs-icons-dired-handles-relative-paths ()
  (romacs-icons-tests--shown
   (with-temp-buffer
     (insert "  /tmp/find:\n"
             "  -rw-r--r-- 1 u g 10 Jan  1 00:00 ./Makefile\n"
             "  -rw-r--r-- 1 u g 10 Jan  1 00:00 ./crates/a/Cargo.toml\n"
             "  drwxr-xr-x 2 u g 40 Jan  1 00:00 ./src\n")
     (dired-mode)
     (let ((inhibit-read-only t))
       (romacs-icons-dired--fontify (point-min) (point-max)))
     (let ((icon-of (lambda (name)
                      (goto-char (point-min))
                      (search-forward (concat " " name "\n"))
                      (let ((at (- (point) (length name) 2)))
                        (substring-no-properties (get-text-property at 'display))))))
       (should (equal (funcall icon-of "./Makefile") (concat " " (string (romacs-icons-glyph "nf-seti-makefile")) " ")))
       (should (equal (funcall icon-of "./crates/a/Cargo.toml") (concat " " (string (romacs-icons-glyph "nf-dev-rust")) " ")))
       (should (equal (funcall icon-of "./src") (concat " " (string (romacs-icons-glyph "nf-oct-code")) " ")))))))

(ert-deftest romacs-icons-ibuffer-has-an-icon-column ()
  (romacs-icons-tests--shown
   (with-temp-buffer
     (emacs-lisp-mode)
     (should (romacs-icons-tests--is (ibuffer-make-column-icon (current-buffer) nil) "nf-custom-emacs"))
     (let ((romacs-icons-surfaces '(dired)))
       (should (equal (ibuffer-make-column-icon (current-buffer) nil) " ")))
     (dlet ((nerd-icons-ibuffer-mode t))
       (should (equal (ibuffer-make-column-icon (current-buffer) nil) " "))))))

(ert-deftest romacs-icons-nerd-icons-user-alists-override ()
  (romacs-icons-tests--shown
   (let ((nerd-icons-extension-icon-alist '(("yyy" nerd-icons-octicon "nf-oct-star" :face nerd-icons-yellow)))
         (nerd-icons-regexp-icon-alist '(("^special\\.yyy$" nerd-icons-mdicon "nf-md-flask" :face nerd-icons-green)))
         (nerd-icons-dir-icon-alist '(("^vault$" nerd-icons-mdicon "nf-md-lock" :face nerd-icons-red)))
         (nerd-icons-mode-icon-alist '((romacs-icons-tests-mode nerd-icons-faicon "nf-fa-bolt" :face nerd-icons-orange)))
         (nerd-icons-url-alist '(("github\\.com" nerd-icons-octicon "nf-oct-mark_github" :face nerd-icons-blue))))
     (should (romacs-icons-tests--is (nerd-icons-icon-for-extension "yyy") "nf-oct-star"))
     (should (romacs-icons-tests--is (nerd-icons-icon-for-file "foo.yyy") "nf-oct-star"))
     (should (equal (get-text-property 0 'face (nerd-icons-icon-for-file "foo.yyy" :face 'error)) '(:inherit error)))
     (should (romacs-icons-tests--is (nerd-icons-icon-for-file "special.yyy") "nf-md-flask"))
     (should (romacs-icons-tests--is (nerd-icons-icon-for-dir "/tmp/vault/") "nf-md-lock"))
     (should (romacs-icons-tests--is (nerd-icons-icon-for-mode 'romacs-icons-tests-mode) "nf-fa-bolt"))
     (should (romacs-icons-tests--is (nerd-icons-icon-for-url "https://github.com/x") "nf-oct-mark_github"))
     (with-temp-buffer
       (setq buffer-file-name "/tmp/foo.yyy")
       (should (romacs-icons-tests--is (nerd-icons-icon-for-buffer) "nf-oct-star"))
       (setq buffer-file-name nil)
       (romacs-icons-tests-mode)
       (should (romacs-icons-tests--is (nerd-icons-icon-for-buffer) "nf-fa-bolt"))))))

(ert-deftest romacs-icons-nerd-icons-api-gives-romacs-icons ()
  (romacs-icons-tests--shown
   (let ((rust (nerd-icons-icon-for-file "main.rs")))
     (should (romacs-icons-tests--is rust "nf-dev-rust"))
     (should (equal (get-text-property 0 'face rust) '(:inherit romacs-icons-red))))
   (should (equal (get-text-property 0 'face (nerd-icons-icon-for-file "main.rs" :face 'error)) '(:inherit error)))
   (should (romacs-icons-tests--is (nerd-icons-mdicon "nf-md-folder") "nf-md-folder"))
   (should (romacs-icons-tests--is (nerd-icons-octicon "nf-oct-repo" :face 'nerd-icons-blue) "nf-oct-repo"))
   (should (romacs-icons-tests--is (nerd-icons-icon-for-mode 'emacs-lisp-mode) "nf-custom-emacs"))
   (should (romacs-icons-tests--is (nerd-icons-icon-for-dir "/p/src") "nf-oct-code"))
   (should (eq (nerd-icons--function-name 'mdicon) 'nerd-icons-mdicon))
   (should-error (nerd-icons-mdicon "nf-md-no_such_glyph"))
   ;; package.el installs no copy of it.
   (should (assq 'nerd-icons package--builtin-versions))))

(ert-deftest romacs-icons-native-romacs-modes-have-icons ()
  "Romacs's own major modes resolve to distinct Nerd Font glyphs."
  (romacs-icons-tests--shown
   (dolist (pair '((romacs-browser-mode . "nf-md-web")
                   (romacs-agent-log-mode . "nf-md-robot")
                   (romacs-agent-board-mode . "nf-md-view_dashboard_outline")
                   (romacs-agent-composer-mode . "nf-md-pencil_outline")
                   (romacs-agent-history-mode . "nf-md-history")
                   (romacs-agent-limits-mode . "nf-md-gauge")
                   (romacs-agent-ask-mode . "nf-md-help_circle_outline")
                   (romacs-term-mode . "nf-md-console")
                   (documents-mode . "nf-md-book_open_page_variant")
                   (romacs-pass-menu-mode . "nf-md-shield_key_outline")
                   (romacs-model-view-mode . "nf-md-cube_outline")
                   (romacs-live-ledger-mode . "nf-fa-bolt")
                   (gnosis-dashboard-mode . "nf-md-brain")
                   (gnosis-study-mode . "nf-md-cards_outline")))
     (should (romacs-icons-tests--is (romacs-icons-for-mode (car pair)) (cdr pair))))
   (should-not (assq 'eww-mode romacs-icons-modes))))

;; One face sizes every icon, coloured or not: a mode line or pane header
;; that reads only an icon's first face takes it from either, so no
;; buffer's band stands taller than another's.  The font makes icons
;; large, so the face leaves their height to the text.  A theme's spec
;; replaces the defface's, so the bundled themes' say it too.
(ert-deftest romacs-icons-hue-faces-inherit-the-icon-face ()
  (require 'romacs-theme)
  (should (equal (get 'romacs-icon 'face-defface-spec) '((t :weight normal))))
  (dolist (hue '(red orange yellow green cyan blue magenta dim))
    (let* ((face (intern (format "romacs-icons-%s" hue)))
           (spec (get face 'face-defface-spec)))
      (should spec)
      (dolist (clause spec)
        (should (eq (plist-get (cdr clause) :inherit) 'romacs-icon)))
      ;; The quiet one is derived, for a card as for the page: a theme's would win.
      (should (eq (plist-get (cdr (assq face romacs-theme-face-table)) :inherit) (and (not (eq hue 'dim)) 'romacs-icon))))))

(ert-deftest romacs-icons-one-glyph-has-one-hue ()
  "A worktree was a directory's filled folder in another hue.  Roles without
a hue take their text's.  Nerd Fonts draws that folder under several names."
  (let ((hues (make-hash-table :test #'equal)) shared)
    (dolist (role romacs-icons-default-roles)
      (when-let* ((face (nth 4 role)) (glyph (nth 1 role)))
        (when (and (stringp glyph) (string-match-p "-\\(?:folder\\(?:_oct\\)?\\|file_directory\\(?:_fill\\)?\\)\\'" glyph))
          (setq glyph "folder"))
        (cl-pushnew face (gethash glyph hues))))
    (maphash (lambda (glyph faces) (when (cdr faces) (push glyph shared))) hues)
    (should (equal (sort shared #'string<)
                   '("nf-md-alert_octagon_outline" ; Danger; the spam folder is no danger.
                     "nf-md-archive_outline"       ; A stash; an obsolete package is a warning.
                     "nf-md-check_circle_outline"  ; A command that checks; a package that is there.
                     "nf-md-link_variant"          ; A link; a package only others need is quiet.
                     "nf-md-trash_can_outline")))))  ; Deleting; a package already deleted is quiet.

(ert-deftest romacs-icons-a-folder-is-one-icon-in-every-view ()
  "A file's completion, a Dired buffer, the buffer list and the landing."
  (require 'romacs-landing)
  (romacs-icons-tests--shown
   (let ((folder (romacs-icons-for-kind 'directory)))
     (with-temp-buffer
       (setq major-mode 'dired-mode)
       (dolist (icon (list (romacs-icons-for-buffer) (romacs-icons-for-command 'dired-mode) (romacs-icons-for-role 'dired)
                           (romacs-landing--icon (seq-find (lambda (app) (equal (nth 2 app) "Open project")) romacs-landing--apps))))
         (should (equal-including-properties icon folder)))))))

(ert-deftest romacs-icons-red-and-near-red-are-for-danger ()
  "On dark themes orange is nearly danger's red: Git's mark is quiet, on its
views, its files and the many commands that are only Git's."
  (let ((face (lambda (icon) (car (ensure-list (get-text-property 0 'face icon))))))
    (romacs-icons-tests--shown
     (dolist (icon (list (romacs-icons-for-mode 'vc-status-mode) (romacs-icons-for-mode 'vc-dir-mode) (romacs-icons-for-file ".gitignore")))
       (should (eq (funcall face icon) 'romacs-icons-dim)))
     (dolist (command '(vc-dir vc-status vc-ignore))
       (should (eq (funcall face (romacs-icons-for-command command)) 'romacs-icons-dim))
       (should-not (romacs-icons-for-command command t)))
     (should (eq (funcall face (romacs-icons-for-mode 'lisp-interaction-mode)) (funcall face (romacs-icons-for-mode 'emacs-lisp-mode))))
     ;; A commit that undoes one loses nothing; dropping a file's edits does.
     (should (eq (funcall face (romacs-icons-for-command 'vc-ops-revert)) 'romacs-icons-yellow))
     (dolist (command '(vc-revert vc-revert-or-delete-revision))
       (should (eq (funcall face (romacs-icons-for-command command)) 'romacs-menu-danger))))))

(ert-deftest romacs-icons-every-role-names-a-private-use-glyph ()
  ;; Romacs Icons maps only Private Use codepoints.
  (should romacs-icons-alist)
  (should-not (mapcar #'car (seq-remove (lambda (entry)
                                          (and (integerp (cadr entry))
                                               (or (<= #xE000 (cadr entry) #xF8FF) (>= (cadr entry) #xF0000))))
                                        romacs-icons-alist))))

(ert-deftest romacs-icons-a-list-of-several-categories-keeps-one-column ()
  "A row whose category has no icon starts its text where the others do."
  (dolist (source '((romacs nil) (text nil) (romacs t)))
    (let ((romacs-icons-mode t) (romacs-icons--font t) (romacs-icons-source (car source)) (romacs-icons-ascii (cadr source))
          (widths (lambda ()
                    (delete-dups
                     (mapcar (lambda (real)
                               (string-width (or (romacs-icons-for-completion 'multi-category (propertize "x" 'multi-category real)) "")))
                             '((file . "b.rs") (command . "find-file") (bookmark . "b") (buffer . "no such buffer")))))))
      (should (equal (funcall widths) '(2)))
      (let ((romacs-icons-surfaces '((not completion)))) (should (equal (funcall widths) '(0)))))))

(ert-deftest romacs-icons-a-question-and-a-notice-lead-with-their-kind ()
  "Only as a glyph: the words of a question never change for a symbol."
  (romacs-icons-tests--shown
   (let ((lock (romacs-icons-question 'lock "Edit it?")))
     (should (romacs-icons-tests--is (substring lock 0 1) "nf-md-lock_outline"))
     (should (equal (substring-no-properties lock 1) " Edit it?")))
   (should (equal (romacs-icons-question 'no-such-role "Edit it?") "Edit it?"))
   (dolist (off '((romacs-icons-mode . nil) (romacs-icons-source . text) (romacs-icons-ascii . t)
                  (romacs-icons-surfaces . ((not question) (not toast)))))
     (cl-progv (list (car off)) (list (cdr off))
       (should (equal (romacs-icons-question 'delete "Delete it?") "Delete it?"))
       (should (equal (romacs-icons-lead 'delete "" 'toast) ""))))))

(ert-deftest romacs-icons-real-questions-lead-with-their-kind ()
  "What the callers ask, as it is asked: a call that lost its icon shows here."
  (require 'dired-aux)
  (require 'rmc)
  (require 'vc-ops-branch)
  (require 'org-table)
  (let* ((asked nil) (file (make-temp-file "romacs-icons-"))
         (is (lambda (name words)
               (let ((question (pop asked)))
                 (should (romacs-icons-tests--is (substring question 0 1) name))
                 (should (string-search words question))))))
    (unwind-protect
        (romacs-icons-tests--shown
         (cl-letf (((symbol-function 'y-or-n-p) (lambda (question) (push question asked) nil))
                   ((symbol-function 'discard-input) #'ignore)
                   ((symbol-function 'read-multiple-choice) (lambda (question &rest _) (push question asked) '(?p "proceed")))
                   ((symbol-function 'vc-ops-ask) (lambda (_ question _) (push question asked)))
                   ((symbol-function 'vc-ops-step)
                    (lambda (_ _ _ then &rest _) (funcall then '(:branches ((:name "topic" :id "abc" :ahead 2))) nil))))
           (dired--compress-over-p file)
           (funcall is "nf-md-trash_can_outline" "already exists")
           ;; Yes writes over the file that is there.
           (with-temp-buffer
             (org-mode)
             (insert "| a |\n")
             (goto-char (point-min))
             (cl-letf (((symbol-function 'read-file-name) (lambda (&rest _) file)))
               (should-error (org-table-export) :type 'user-error))
             (funcall is "nf-md-trash_can_outline" "Overwrite file"))
           (let ((noninteractive nil)) (ask-user-about-lock file "someone"))
           (funcall is "nf-md-lock_outline" "is locked by someone")
           (vc-ops--delete-step "/r" "topic" #'ignore)
           (funcall is "nf-md-trash_can_outline" "topic has 2 commits HEAD lacks")))
      (delete-file file))))

(defvar romacs-agent-log--end)          ; Of the chat's own file.

(ert-deftest romacs-icons-questions-that-lose-work-say-so ()
  "Killing a modified buffer, leaving with one, and taking an agent's turns back."
  (require 'rmc)
  (require 'romacs-agent-menu)
  (let* ((asked nil) (files nil) (ask (lambda (question &rest _) (push question asked) t))
         (is (lambda (name words)
               (let ((question (pop asked)))
                 (should (romacs-icons-tests--is (substring question 0 1) name))
                 (should (string-search words question))))))
    (romacs-icons-tests--shown
     (with-temp-buffer
       (insert "unsaved")
       (setq buffer-file-name "/nowhere/unsaved" romacs-agent-log--end (point-max))
       (goto-char (point-min))
       (cl-letf (((symbol-function 'read-multiple-choice) (lambda (question &rest _) (push question asked) '(?n "no")))
                 ((symbol-function 'save-some-buffers) #'ignore)
                 ((symbol-function 'kill-emacs) (lambda (&rest _) (error "Left")))
                 ((symbol-function 'yes-or-no-p) (lambda (question) (push question asked) nil))
                 ((symbol-function 'y-or-n-p) ask) ((symbol-function 'message) #'ignore)
                 ((symbol-function 'run-at-time) (lambda (_ _ function) (funcall function)))
                 ;; SMELL(test-stub): the question is what is tested, no session runs.
                 ((symbol-function 'romacs-agent-menu--session) #'ignore)
                 ((symbol-function 'romacs-agent-log-turns-here) (lambda () 4))
                 ((symbol-function 'romacs-agent-log-turns-text) #'ignore)
                 ;; SMELL(test-stub): with a checkpoint and without, no repository behind it.
                 ((symbol-function 'romacs-agent-diff--checkpoints) (lambda (_) files))
                 ((symbol-function 'romacs-agent-rollback) (lambda (_ _ then &rest _) (funcall then '(:clobbered ("a.txt"))))))
         (kill-buffer--possibly-save (current-buffer))
         (funcall is "nf-md-trash_can_outline" "modified; kill anyway?")
         (save-buffers-kill-emacs)
         (funcall is "nf-md-trash_can_outline" "exit anyway?")
         (romacs-agent-chat-rollback)
         (funcall is "nf-md-trash_can_outline" "Restore them anyway?")
         (funcall is "nf-md-robot" "its conversation only?")
         (setq files '((4 start)))
         (romacs-agent-chat-rollback)
         (pop asked)
         (funcall is "nf-md-trash_can_outline" "and its files?"))
       (set-buffer-modified-p nil)
       (setq buffer-file-name nil)))))

(ert-deftest romacs-icons-only-a-question-that-drops-edits-has-the-bin ()
  "A buffer whose file changed: rereading it drops its edits, if it has any."
  (require 'org)
  (require 'fileloop)
  (require 'ediff-util)
  (require 'view)
  (let* ((asked nil) (file (make-temp-file "romacs-icons-" nil ".txt" "old\n")) (buffer (find-file-noselect file))
         (ask (lambda (question) (push question asked) nil)) (fileloop-revert-buffers t))
    (unwind-protect
        (romacs-icons-tests--shown
         (with-temp-buffer
           (org-mode)
           (insert "No file to reread")
           (with-current-buffer buffer
             (org-mode)
             (cl-letf (((symbol-function 'yes-or-no-p) ask) ((symbol-function 'y-or-n-p) ask))
               (dolist (edited '(nil t))
                 (set-visited-file-modtime)
                 (set-buffer-modified-p edited)
                 (set-file-times file (time-add nil (if edited 120 60)))
                 (pcase-dolist (`(,call ,kept ,dropped)
                                `((,(lambda () (find-file-noselect file)) "Reread from disk" "Discard your edits")
                                  (,(lambda () (find-file-noselect file t t)) "revisit the file literally" "discard your changes")
                                  (,(lambda () (fileloop-initialize (list file) #'ignore #'ignore) (fileloop-next-file))
                                   ,(format "File %s changed on disk.  Reread" file) ,(format "File %s changed on disk.  Discard" file))
                                  (revert-buffer "Revert buffer from file" "Discard edits and reread")
                                  (ediff-verify-file-buffer "REVERT file" "REVERT file")
                                  (org-revert-all-org-buffers "Revert all Org buffers" "Revert all Org buffers")))
                   (setq asked nil)
                   (condition-case nil (funcall call) (error nil))
                   (let* ((words (if edited dropped kept)) (question (seq-find (lambda (q) (string-search words q)) asked)))
                     (should (equal (list words (and question (substring-no-properties question 0 1)))
                                    (list words (string (romacs-icons-glyph (if edited "nf-md-trash_can_outline" "nf-md-file_outline"))))))))
                 (kill-buffer-ask buffer)
                 (should (eq edited (romacs-icons-tests--is (substring (car asked) 0 1) "nf-md-trash_can_outline"))))
               ;; Paging at the end asks only about edits.  Batch shows no end.
               (setq asked nil)
               (cl-letf (((symbol-function 'pos-visible-in-window-p) #'always) ((default-value 'view-try-extend-at-buffer-end) t))
                 (view-really-at-end))
               (should (equal (mapcar (lambda (q) (romacs-icons-tests--is (substring q 0 1) "nf-md-trash_can_outline")) asked) '(t)))))))
      (with-current-buffer buffer (set-buffer-modified-p nil))
      (kill-buffer buffer)
      (delete-file file))))

(ert-deftest romacs-icons-a-notice-leads-with-its-kind-while-icons-show ()
  "An error has the icon of errors, and none where the options say so."
  (require 'romacs-layer)
  (let ((shown (lambda (kind)
                 (let ((romacs-layer--toasts nil))
                   (unwind-protect
                       (progn (romacs-layer-toast "News" kind)
                              (substring-no-properties (string-trim (nth 1 (car romacs-layer--toasts)))))
                     (romacs-layer-toast-clear))))))
    (cl-letf (((symbol-function 'display-graphic-p) #'always) ((symbol-function 'frame-creation-function) #'romacs--create-frame))
      (romacs-icons-tests--shown
       (dolist (kind '(agent error))
         (should (equal (funcall shown kind) (concat (romacs-icon-text kind) " News")))
         (let ((romacs-icons-mode nil)) (should (equal (funcall shown kind) "News")))
         (let ((romacs-icons-surfaces '((not toast)))) (should (equal (funcall shown kind) "News"))))))))

;;;; Commands, and an icon's column

(ert-deftest romacs-icons-a-mode-asked-for-too-early-is-asked-again ()
  "A command list names modes before their files load and give them parents."
  (romacs-icons-tests--shown
   (let ((mode 'romacs-icons-tests-late-mode))
     (unwind-protect
         (progn
           (should-not (romacs-icons-for-mode mode))
           (fset mode '(autoload "romacs-icons-tests-nowhere"))
           (should-not (romacs-icons-for-mode mode))
           (fset mode #'ignore)
           (derived-mode-set-parent mode 'emacs-lisp-mode)
           (should (romacs-icons-tests--is (romacs-icons-for-mode mode) "nf-custom-emacs")))
       (fmakunbound mode)
       (derived-mode-set-parent mode nil)))))

(ert-deftest romacs-icons-the-shipped-words-say-what-a-command-does ()
  "Each row was once read wrong: whose it is hid what it does, or a word in
its name stood for another act."
  (let ((read (mapcar (lambda (row) (cons (car row) (romacs-icons-command-role (car row))))
                      '((romacs-browser-menu-open-link) (romacs-browser-menu-copy-link) (romacs-browser-menu-save-image)
                        (dired) (dired-other-window) (dired-do-delete) (dired-do-flagged-delete) (dired-do-copy) (dired-do-rename)
                        (dired-kill-subdir) (dired-summary) (describe-mode) (flymake-goto-prev-error) (help-goto-previous-page)
                        (ibuffer-filter-by-mode) (eshell-kill-process) (message-kill-buffer) (diff-kill-ring-save)
                        (tab-bar-close-tab) (kmacro-start-macro) (org-edit-src-abort) (org-return)
                        ;; `scroll-down' goes back in the text, and a page of a document on.
                        (Info-scroll-down) (Info-scroll-up) (documents-scroll-down-page)
                        (ibuffer-do-save) (ibuffer-do-revert) (ibuffer-do-kill-lines) (ibuffer-do-kill-on-deletion-marks)
                        (ibuffer-do-delete) (bookmark-bmenu-execute-deletions) (orgtbl-tab)
                        ;; The verb of an owner nobody named, and a mode files open in.
                        (f90-comment-region) (lua-kill-process) (pascal-mode) (auto-fill-mode)))))
    (should (equal read
                   '((romacs-browser-menu-open-link . open) (romacs-browser-menu-copy-link . copy) (romacs-browser-menu-save-image . save)
                     (dired . open) (dired-other-window . window) (dired-do-delete . delete) (dired-do-flagged-delete . delete)
                     (dired-do-copy . copy) (dired-do-rename . rename)
                     (dired-kill-subdir . hide) (dired-summary . dired) (describe-mode . help) (flymake-goto-prev-error . previous) (help-goto-previous-page . previous)
                     (ibuffer-filter-by-mode . filter) (eshell-kill-process . stop) (message-kill-buffer . delete) (diff-kill-ring-save . copy)
                     (tab-bar-close-tab . close) (kmacro-start-macro . record) (org-edit-src-abort . close) (org-return . newline)
                     (Info-scroll-down . previous) (Info-scroll-up . next) (documents-scroll-down-page . next)
                     (ibuffer-do-save . save) (ibuffer-do-revert . delete) (ibuffer-do-kill-lines . hide) (ibuffer-do-kill-on-deletion-marks . delete)
                     (ibuffer-do-delete . delete) (bookmark-bmenu-execute-deletions . delete) (orgtbl-tab . table)
                     (f90-comment-region . comment) (lua-kill-process . stop) (pascal-mode . file) (auto-fill-mode . toggle))))))

(ert-deftest romacs-icons-red-is-only-for-what-destroys ()
  "A command that clears a mark or a filter, takes a row off a list, marks a
row or edits text that undo brings back has no bin; what loses work has."
  (dolist (command '(org-remove-occur-highlights org-agenda-remove-filter org-agenda-remove-restriction-lock
                     edebug-remove-instrumentation gdb-delete-breakpoint gdb-delete-frame-or-window
                     eglot-forget-pending-continuations bookmark-bmenu-delete bookmark-bmenu-delete-all
                     recentf-list-remove project-forget-project library-forget-source org-remove-file
                     comint-delete-output org-babel-remove-result table-delete-row org-delete-property
                     delete-file-local-variable file-cache-delete-file kill-local-variable))
    (should-not (memq (romacs-icons-command-role command) '(delete danger))))
  (should (eq (romacs-icons-command-role 'org-remove-occur-highlights) 'hide))
  (dolist (command '(delete-file vc-ops-worktree-remove vc-review-remove-worktree vc-status-worktrees-remove
                     desktop-remove vc-status-discard vc-ops-stash-drop org-attach-delete-all bookmark-delete
                     kill-all-abbrevs message-kill-buffer package-delete archive-expunge tar-expunge
                     vc-revert vc-restore vc-revert-or-delete-revision vc-ops-reset-hard
                     ;; Of a draft nothing else keeps, and of a database saved at once.
                     gnosis-image-delete-target gnosis-image-delete-region gnosis-model-author-remove
                     image-dired-delete-tag image-dired-do-flagged-delete))
    (should (eq (romacs-icons-command-role command) 'delete))))

(defun romacs-icons-tests-command (name &optional role)
  "The command NAME, whose own icon is ROLE's."
  (let ((command (intern (concat "romacs-icons-tests--" name))))
    (put command 'romacs-icon role)
    command))

(ert-deftest romacs-icons-a-command-says-what-it-does-then-whose-it-is ()
  (let ((romacs-icons-command-actions '((refresh "refresh") (rebase "rebase") (delete "drop" "rebase-drop") (move odd-name)
                                        (message "vc-status-describe") (help "describe" describe-mode) (nil plain-refresh)))
        (romacs-icons-command-things '((vc-stash "vc-ops-stash" "stashes")))
        (romacs-icons-command-owners '((vc "vc" "vc-status" "vc-ops") (mail "mail"))))
    (pcase-dolist (`(,command ,role ,without-owner)
                   '((vc-status-refresh refresh refresh) (refresh-all refresh refresh)
                     ;; The reading of the most words wins, of whole words only.
                     (vc-rebase-drop-line delete delete) (vc-rebase-now rebase rebase) (vc-refreshing vc nil) (mailbox nil nil)
                     (vc-status-describe message message) (vc-describe help help)
                     (vc-status vc nil) (mail mail nil)
                     (vc-ops-stash vc-stash vc-stash) (vc-ops-stash-map vc-stash vc-stash) (vc-ops-stash-drop delete delete)
                     ;; Turning a mode on does not do what the mode does.
                     (refresh-all-mode toggle toggle) (describe-mode help help)
                     ;; The last word says what it is about, where nothing else does.
                     (odd-old-stashes vc-stash vc-stash) (vc-odd-stashes vc nil) (odd-vc vc nil)
                     ;; A name comes before its words, also for none.
                     (odd-name move move) (plain-refresh nil nil) (unknown nil nil)))
      (should (equal (list command (romacs-icons-command-role command) (romacs-icons-command-role command t))
                     (list command role without-owner)))))
  ;; The command's own word, given after its name was read once.
  (let ((command (romacs-icons-tests-command "delete-thing")))
    (romacs-icons-command-role command)
    (put command 'romacs-icon 'save)
    (should (eq (romacs-icons-command-role command) 'save))))

(ert-deftest romacs-icons-a-commands-icon-follows-the-options ()
  "Each option is bound here with no hook run, as `let' and `setopt' may."
  (romacs-icons-tests--shown
   (let ((command (romacs-icons-tests-command "x" 'new)))
     (should (romacs-icons-tests--is (romacs-icons-for-command command) "nf-md-plus"))
     (should (equal (get-text-property 0 'face (romacs-icons-for-command command)) '(romacs-icons-green romacs-icon)))
     (let ((romacs-icons-source 'text)) (should (equal (romacs-icons-for-command command) "+")))
     (let ((romacs-icons-mode nil)) (should-not (romacs-icons-for-command command)))
     (should (romacs-icons-for-command 'vc-status))
     ;; What a command does comes before whose it is, also where that names modes.
     (should (equal (romacs-icons-for-command 'vc-status-refresh) (romacs-icons-for-role 'refresh)))
     (let ((romacs-icons-command-owners nil)) (should-not (romacs-icons-for-command 'vc-status)))
     (should-not (romacs-icons-for-command 'vc-status t))
     ;; What is said of a mode's command itself comes before the mode's icon.
     (dolist (role '(nil search))
       (let ((romacs-icons-command-actions `((,role emacs-lisp-mode))))
         (should (equal (romacs-icons-for-command 'emacs-lisp-mode) (romacs-icons-for-role role)))))
     ;; A mode files open in is a kind of file, also once its name was read.
     (should (eq (romacs-icons-command-role 'romacs-icons-tests-odd-mode) 'toggle))
     (let ((auto-mode-alist (cons '("\\.odd\\'" . romacs-icons-tests-odd-mode) auto-mode-alist)))
       (should (eq (romacs-icons-command-role 'romacs-icons-tests-odd-mode) 'file)))
     (should-not (romacs-icons-for-command (lambda () (interactive))))
     (should-not (romacs-icons-for-command nil)))))

(ert-deftest romacs-icons-every-role-a-command-may-have-is-there ()
  (dolist (row (append romacs-icons-command-actions romacs-icons-command-things romacs-icons-command-owners))
    (when (car row) (should (assq (car row) romacs-icons-default-roles))))
  ;; A package's state is looked up by its word, in its status column.
  (require 'package)
  (dolist (status package-menu-status-faces)
    (should (assq (intern (concat "package-" (car status))) romacs-icons-default-roles))))

(ert-deftest romacs-icons-a-column-is-two-wide-or-not-there ()
  "Rows start at one place whatever the icon, and icons off leave no hole."
  (dolist (source '((romacs nil) (text nil) (romacs t)))
    (let ((romacs-icons-mode t) (romacs-icons--font t) (romacs-icons-source (car source)) (romacs-icons-ascii (cadr source))
          (romacs-icons-surfaces '(menu)))
      (dolist (icon (append '(nil "" "漢" "abc") (mapcar (lambda (role) (romacs-icons-for-role (car role))) romacs-icons-roles)))
        (should (= (string-width (romacs-icons-cell icon 'menu)) 2))
        (should (equal (romacs-icons-cell icon 'vc) "")))
      ;; A wide symbol that does not fit is cut, and what is left still padded.
      (should (equal (romacs-icons-cell " 🔹" 'menu) "  "))
      (let ((romacs-icons-mode nil)) (should (equal (romacs-icons-cell "x" 'menu) ""))))))

(ert-deftest romacs-icons-a-surface-a-saved-list-never-heard-of-is-on ()
  (let ((romacs-icons-mode t) (romacs-icons-surfaces '(dired completion)))
    (should (romacs-icons-show-p 'menu))
    (should (romacs-icons-show-p 'dired))
    (should-not (romacs-icons-show-p 'vc))
    (let ((romacs-icons-surfaces '(dired (not menu))))
      (should-not (romacs-icons-show-p 'menu))
      (should (romacs-icons-show-p 'list)))
    (let ((romacs-icons-surfaces nil)) (should-not (romacs-icons-show-p 'menu)))))

(ert-deftest romacs-icons-saved-roles-keep-the-new-ones ()
  "Roles saved before a role was new change theirs alone."
  (let ((roles romacs-icons-roles))
    (unwind-protect
        (romacs-icons-tests--shown
         (setopt romacs-icons-roles '((save "nf-oct-star" nil nil) (copy nil nil nil)))
         (should (romacs-icons-tests--is (romacs-icons-for-role 'save) "nf-oct-star"))
         (should-not (romacs-icons-for-role 'copy))
         (should (romacs-icons-tests--is (romacs-icons-for-role 'delete) "nf-md-trash_can_outline"))
         ;; A role's icon is that of the modes about it too, and of the name it had.
         (setopt romacs-icons-roles '((search "nf-oct-star" nil nil) (vc-branch "nf-oct-flame" nil nil)))
         (should (romacs-icons-tests--is (romacs-icons-for-mode 'grep-mode) "nf-oct-star"))
         (should (romacs-icons-tests--is (romacs-icon-text 'agent-search) "nf-oct-star"))
         (should (romacs-icons-tests--is (romacs-icon-text 'agent-warning) "nf-md-alert_outline"))
         (should (romacs-icons-tests--is (romacs-icon-text 'vc-branch) "nf-oct-flame"))
         ;; Text in place of the glyph shows for those modes and commands alike.
         (setopt romacs-icons-roles '((search nil "?" "/")))
         (dolist (icon (list (romacs-icons-for-mode 'grep-mode) (romacs-icons-for-command 'grep) (romacs-icons-for-command 'grep-mode)))
           (should (equal (substring-no-properties icon) "?"))))
      (setopt romacs-icons-roles roles))))

(ert-deftest romacs-icons-shipped-text-resolves-old-role-names ()
  "Shipped fallback text and user overrides resolve renamed roles."
  (let ((roles romacs-icons-roles)
        (romacs-icons-ascii t))
    (unwind-protect
        (progn
          (setopt romacs-icons-roles '((agent-attachment "nf-oct-star" nil "A")))
          (should (equal (romacs-icon-text 'attachment) "A"))
          (should (equal (romacs-icon-text 'agent-attachment) "A"))
          (setopt romacs-icons-roles '((agent-attachment "nf-oct-star" nil "A")
                                       (attachment "nf-oct-star" nil "B")))
          (should (equal (romacs-icon-text 'attachment) "B"))
          (setopt romacs-icons-roles '((agent-attachment "nf-oct-star" nil nil)))
          (should (equal (romacs-icons-shipped-text 'agent-attachment)
                         (romacs-icons-shipped-text 'attachment)))
          (should (stringp (romacs-icons-shipped-text 'agent-attachment))))
      (setopt romacs-icons-roles roles))))

;;; romacs-icons-tests.el ends here
