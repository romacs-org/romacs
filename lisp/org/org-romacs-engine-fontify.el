;;; org-romacs-engine-fontify.el --- Font Lock for Org from the native engine -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Routes Font Lock in Org buffers through the native fontifier.  A buffer whose
;; keywords, hooks or faces it does not know goes to the default fontifier.

;;; Code:

(require 'org-romacs-engine)

(defvar org-done-keywords)
(defvar org-link-parameters)
(defvar org-highlight-latex-and-related)
(defvar org-hide-macro-markers)
(defvar org-block-faces)
(defvar org-font-lock-hook)
(defvar org-font-lock-set-keywords-hook)
(defvar org-font-lock-keywords)
(defvar org-pretty-entities)
(defvar org-link-abbrev-alist)
(defvar org-link-abbrev-alist-local)
(defvar org-link-translation-function)
(defvar org-target-link-regexp)
(defvar org-tag-groups-alist)
(defvar org-todo-keyword-faces)
(defvar org-priority-faces)
(defvar org-tag-faces)
(defvar org-emphasis-alist)
(defvar org-highlight-links)
(defvar org-src-fontify-natively)
(defvar org-src-block-faces)
(defvar org-src-lang-modes)
(defvar font-lock-keywords)
(defvar font-lock-keywords-alist)
(defvar font-lock-keywords-case-fold-search)
(defvar font-lock-fontify-region-function)
(defvar font-lock-extend-region-functions)

(declare-function org-presentation-blocks--box "org-presentation-blocks" (type beg lang close))
(declare-function org-presentation-blocks--info "org-presentation-blocks" (key hash value))
(declare-function org-presentation-blocks--properties "org-presentation-blocks" (beg end line-end))
(declare-function romacs-ui-unbox-code "romacs-ui-card" (beg end &optional shown))
(declare-function romacs-org--fontify-region "org.rs" (beg end config))
(declare-function romacs-treesit-code-language-p "romacs-treesit-code" (language))
(declare-function romacs-treesit-fontify-code "romacs-treesit-code" (language block-beg block-end &optional start end replace))
(declare-function org-activate-links "org" (limit))
(declare-function org-src-font-lock-fontify-block "org-src" (lang start end))
(declare-function org--fontify-block-end "org" (type beg head-end lang body close end))

(defvar-local org-romacs-engine--base-kw-len nil
  "Number of default `org-font-lock-keywords' when font-lock was initialized.")

(defconst org-romacs-engine--ts-lang-aliases
  '(("rs" . rust) ("py" . python) ("python3" . python) ("sh" . bash)
    ("shell" . bash) ("zsh" . bash) ("js" . javascript) ("jsx" . javascript)
    ("ts" . typescript) ("c++" . cpp) ("cc" . cpp) ("yml" . yaml))
  "Lower-case Org src language aliases mapped to tree-sitter language symbols.")

(defconst org-romacs-engine--standard-extenders
  '(font-lock-extend-region-wholelines
    font-lock-extend-region-multiline
    org-fontify-extend-region)
  "Standard `font-lock-extend-region-functions' handled natively.")

(defconst org-romacs-engine--supported-highlight-links
  '(bracket angle plain radio tag date footnote)
  "Full `org-highlight-links' set handled natively by the Rust fontifier.")

;;;; Eligibility

(defun org-romacs-engine--default-keywords-p ()
  "Return non-nil when `font-lock-keywords' has not been extended externally."
  (and org-romacs-engine--base-kw-len
       (not (assq major-mode font-lock-keywords-alist))
       (if (eq (car-safe font-lock-keywords) t)
           (and (consp (cdr font-lock-keywords))
                (= (length (cadr font-lock-keywords))
                   org-romacs-engine--base-kw-len))
         (= (length font-lock-keywords) org-romacs-engine--base-kw-len))))

(defun org-romacs-engine--standard-extenders-p ()
  "Return non-nil when `font-lock-extend-region-functions' has no custom hooks."
  (let ((fns (bound-and-true-p font-lock-extend-region-functions))
        (ok t))
    (while (and ok fns)
      (unless (memq (pop fns) org-romacs-engine--standard-extenders)
        (setq ok nil)))
    ok))

(defun org-romacs-engine--standard-link-params-p ()
  "Return non-nil when no `org-link-parameters' entry overrides link display."
  (let ((params (bound-and-true-p org-link-parameters))
        (ok t))
    (while (and ok params)
      (let ((plist (cdr (pop params))))
        (when (or (plist-member plist :face)
                  (plist-member plist :help-echo)
                  (plist-member plist :keymap)
                  (plist-member plist :mouse-face)
                  (plist-member plist :htmlize-link)
                  (plist-member plist :display)
                  (plist-member plist :activate-func))
          (setq ok nil))))
    ok))

(defun org-romacs-engine--full-highlight-links-p ()
  "Return non-nil when `org-highlight-links' matches the full supported set."
  (let ((cur (bound-and-true-p org-highlight-links)))
    (and (listp cur)
         (= (length cur) (length org-romacs-engine--supported-highlight-links))
         (let ((rem org-romacs-engine--supported-highlight-links)
               (ok t))
           (while (and ok rem)
             (unless (memq (pop rem) cur)
               (setq ok nil)))
           ok))))

(defun org-romacs-engine--fontify-eligible-p ()
  "Return non-nil when native Rust fontification preserves exact Org parity."
  (and (org-romacs-engine--active-p)
       (null org-block-faces)
       (null (bound-and-true-p org-hidden-keywords))
       (org-romacs-engine--default-keywords-p)
       (org-romacs-engine--standard-extenders-p)
       (org-romacs-engine--standard-link-params-p)
       (org-romacs-engine--full-highlight-links-p)
       (null org-font-lock-hook)
       (null org-font-lock-set-keywords-hook)
       (null org-pretty-entities)
       (null (bound-and-true-p org-hide-macro-markers))
       (null (bound-and-true-p org-target-link-regexp))
       (null (bound-and-true-p org-link-translation-function))
       (null (bound-and-true-p org-highlight-latex-and-related))
       (null org-tag-groups-alist)
       (null org-todo-keyword-faces)
       (null org-priority-faces)
       (null org-tag-faces)
       (null font-lock-keywords-case-fold-search)
       (equal org-emphasis-alist (default-value 'org-emphasis-alist))))

(defun org-romacs-engine-fontify-settings ()
  "Return display and face settings for comparing Font Lock workers."
  (list (org-romacs-engine--fontify-flags)
        (bound-and-true-p org-pretty-entities)
        (bound-and-true-p org-src-fontify-natively)
        (bound-and-true-p org-todo-keyword-faces)
        (bound-and-true-p org-done-keywords)
        (bound-and-true-p org-faces-easy-properties)
        (bound-and-true-p org-priority-faces)
        (bound-and-true-p org-tag-faces) (bound-and-true-p org-src-block-faces) line-prefix))

(defun org-romacs-engine--partition-link-abbrevs ()
  "Split active link abbrevs into `(PURE-ALIST . DYNAMIC-KEYS)'."
  (let ((all (append (bound-and-true-p org-link-abbrev-alist-local)
                     (bound-and-true-p org-link-abbrev-alist)))
        seen pure dyn)
    (dolist (entry all)
      (let ((k (car-safe entry))
            (v (cdr-safe entry)))
        (when (and (stringp k) (not (member k seen)))
          (push k seen)
          (if (and (stringp v) (not (string-match-p "%(" v)))
              (push (cons k v) pure)
            (push k dyn)))))
    (cons (nreverse pure) (nreverse dyn))))

;;;; Font-Lock Wiring

;;;###autoload
(defun org-romacs-engine--setup-font-lock ()
  "Route both fontifiers through Org so presentation can change at run time."
  (setq-local org-romacs-engine--base-kw-len (length org-font-lock-keywords))
  (setq-local font-lock-fontify-region-function #'org-romacs-engine--fontify-region))

(defun org-romacs-engine--treesit-lang (lang)
  "Return tree-sitter language symbol for Org src LANG, or nil if unavailable."
  (when (and lang (not (string-empty-p lang))
             (not org-src-block-faces)
             (fboundp 'romacs-treesit-code-language-p))
    (let* ((key (downcase lang))
           (custom-mode (cdr (assoc lang org-src-lang-modes)))
           (sym (or (cdr (assoc key org-romacs-engine--ts-lang-aliases))
                    (intern key))))
      (when (and (not (and custom-mode
                           (not (memq custom-mode '(c c++ sh shell bash python rust js javascript typescript json css html yaml go java ruby)))))
                 (romacs-treesit-code-language-p sym))
        sym))))

(defun org-romacs-engine--fontify-src (lang beg end)
  "Fontify one source body from BEG to END using LANG."
  (when (and org-src-fontify-natively (< beg end))
    (require 'org-src)
    (let ((ts (and lang (require 'romacs-treesit-code nil t)
                   (not (save-excursion (goto-char beg) (search-forward "\t" end t)))
                   (org-romacs-engine--treesit-lang lang))))
      (if ts
          (romacs-treesit-fontify-code ts beg end)
        (org-src-font-lock-fontify-block (or lang "") beg end)))
    (put-text-property beg end 'src-block t)))

(defun org-romacs-engine--fontify-block (type beg head-end lang body close end)
  "Fontify a block as `org--fontify-block-end' does; return its box's place."
  (if (not org-display--active)
      (org-presentation-blocks--box type beg lang close)
    (when (member type '("export" "example"))
      (org-romacs-engine--fontify-src lang body close))
    (org--fontify-block-end type beg head-end lang body close end)))

(defun org-romacs-engine--fontify-spans (records start stop)
  "Apply syntax and presentation to the native fontifier's RECORDS.
Boxes in START..STOP that are none of theirs go; one still right is kept."
  (dolist (span records)
    (pcase (car span)
      (:block (pcase (apply #'org-romacs-engine--fontify-block (cdr span))
                ((and `(,beg . ,end) (guard (< start end)))
                 (when (< start beg) (romacs-ui-unbox-code start beg)) (setq start end))))
      ((guard (and (not org-display--active) (keywordp (car span)))))
      (:info (apply #'org-presentation-blocks--info (cdr span)))
      (:properties (apply #'org-presentation-blocks--properties (cdr span)))
      (lang (org-romacs-engine--fontify-src lang (nth 1 span) (nth 2 span)))))
  (when (< start stop) (romacs-ui-unbox-code start stop)))

(defun org-romacs-engine--extend-fontify-region (beg end)
  "Widen fontify bounds BEG..END to whole lines, multiline spans, and emphasis."
  (save-excursion
    (save-match-data
      (let ((pmin (point-min))
            (pmax (point-max)))
        (goto-char (max pmin (min beg pmax)))
        (setq beg (line-beginning-position))
        (goto-char (max beg (min end pmax)))
        (when (or (= beg end) (not (bolp)))
          (setq end (min pmax (line-beginning-position 2))))
        (when (and (> beg pmin) (get-text-property (1- beg) 'font-lock-multiline))
          (goto-char (or (previous-single-property-change beg 'font-lock-multiline nil pmin) pmin))
          (setq beg (line-beginning-position)))
        (when (and (> end pmin) (< end pmax)
                   (get-text-property (1- end) 'font-lock-multiline)
                   (get-text-property end 'font-lock-multiline))
          (goto-char (or (next-single-property-change end 'font-lock-multiline nil pmax) pmax))
          (setq end (if (bolp) (point) (min pmax (line-beginning-position 2)))))
        (when (> beg pmin)
          (goto-char beg)
          (when (and (zerop (forward-line -1)) (not (looking-at-p "^[ \t]*$")))
            (setq beg (point))))
        (when (< end pmax)
          (goto-char end)
          (unless (looking-at-p "^[ \t]*$")
            (setq end (min pmax (line-beginning-position 2)))))
        (cons beg end)))))

(defun org-romacs-engine--expand-abbrev-links (start stop dyn-keys)
  "Re-activate dynamic abbreviated links matching DYN-KEYS in START..STOP."
  (when dyn-keys
    (let ((re (concat "\\[\\[" (regexp-opt dyn-keys) "\\(?::\\|\\]\\)")))
      (save-excursion
        (save-match-data
          (goto-char start)
          (while (re-search-forward re stop t)
            (let ((end (match-end 0)))
              (goto-char (match-beginning 0))
              (unless (org-activate-links (min stop (line-end-position)))
                (goto-char end)))))))))

;;;###autoload
(defun org-romacs-engine--fontify-region (beg end &optional loudly)
  "Fontify Org region BEG..END via Rust, falling back to default font-lock."
  (let ((bounds (if (org-romacs-engine--fontify-eligible-p)
                    (org-romacs-engine--fontify-native beg end)
                  (font-lock-default-fontify-region beg end loudly))))
    (when (bound-and-true-p org-display--active)
      (org-display--finish (cadr bounds) (cddr bounds)))
    bounds))

(defun org-romacs-engine--fontify-native (beg end)
  "Fontify BEG to END with the native engine, returning jit-lock bounds."
  (with-silent-modifications
    (pcase-let* ((`(,w-beg . ,w-end) (org-romacs-engine--extend-fontify-region beg end))
                 (`(,pure-abbrevs . ,dyn-keys) (org-romacs-engine--partition-link-abbrevs))
                 (`(,start ,stop . ,blocks)
                  (romacs-org--fontify-region w-beg w-end (org-romacs-engine--config t pure-abbrevs))))
      (when (bound-and-true-p org-display--active)
        (org-display--clear start stop))
      (when dyn-keys
        (org-romacs-engine--expand-abbrev-links start stop dyn-keys))
      (remove-text-properties start stop '(src-block nil syntax-table nil))
      (org-romacs-engine--fontify-spans blocks start stop)
      `(jit-lock-bounds ,start . ,stop))))

(provide 'org-romacs-engine-fontify)
;;; org-romacs-engine-fontify.el ends here
