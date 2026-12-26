;;; org-romacs-engine.el --- Native Rust Org-mode engine wiring -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Bridges Org mode to the native Org parser and heading index
;; (`crates/romacs-vm/src/prims/org.rs'): whether a buffer is eligible, the
;; configuration the primitives take, element answers and heading navigation.
;; `org-romacs-engine-fontify' and `org-romacs-engine-map' build on it.
;;
;; Text and settings the native engine does not know fall back to the Lisp
;; implementation.

;;; Code:

(require 'org-macs)

(defgroup org-romacs-engine nil
  "Native Rust Org-mode engine integration."
  :group 'org
  :prefix "org-romacs-")

;;;###autoload
(defcustom org-romacs-native-engine t
  "When non-nil, accelerate Org-mode with Romacs's native Rust engine.
Controls native fontification, O(log N) heading navigation and queries,
zero-hook typing when the Elisp element cache is empty, and fast local
`org-element-at-point' / `org-element-context' / `org-element-parse-buffer'."
  :type 'boolean
  :group 'org-romacs-engine)

(defvar org-romacs-engine--read-only-cache-map nil
  "Non-nil inside read-only callers like `org-scan-tags' where native
headline mapping is safe without exposing cached element identity.
For agenda planning, [SCHEDULED FIRST LAST] limits the candidate days.")

(defvar org-not-done-keywords)
(defvar org-done-keywords)
(defvar org-hide-leading-stars)
(defvar org-hide-emphasis-markers)
(defvar org-link-descriptive)
(defvar org-fontify-quote-and-verse-blocks)
(defvar org-fontify-done-headline)
(defvar org-fontify-todo-headline)
(defvar org-fontify-whole-heading-line)
(defvar org-fontify-whole-block-delimiter-line)
(defvar org-mouse-map)
(defvar org-archive-tag)
(defvar org-footnote-section)
(defvar org-link-abbrev-alist)
(defvar org-link-abbrev-alist-local)
(defvar org-link-translation-function)
(defvar org-target-link-regexp)
(defvar org-element--cache-size)
(defvar org-element--cache-sync-requests)
(defvar org-element--headline-deferred)
(defvar org-element--headline-parse-title-parse)
(defvar org-element--headline-parse-title-raw)
(defvar org-element--get-global-node-properties)

(declare-function romacs-org--fontify-region "org.rs" (beg end config))
(declare-function romacs-org--heading-nav "org.rs" (op pos))
(declare-function romacs-org--element-at "org.rs" (pos &optional config))
(declare-function romacs-org--context-at "org.rs" (pos &optional element config))
(declare-function romacs-org--parse-region "org.rs" (beg end granularity &optional config))
(declare-function org-link-types "ol" ())
(declare-function org-element-put-property "org-element-ast" (node property value))
(declare-function org-element-at-point "org-element" (&optional epom cached-only))
(declare-function org-back-to-heading-or-point-min "org" (&optional invisible-ok))
(declare-function org-element--default-syntax-p "org-element" ())
(declare-function org-element-type "org-element-ast" (node &optional anonymous))
(declare-function org-element-begin "org-element" (node))
(declare-function org-element-map "org-element" (data types fun &optional info first-match no-recursion with-affiliated no-undefer))
(declare-function org-element-parent "org-element-ast" (node))
(declare-function org-element-restriction "org-element" (element))
(declare-function org-element-type-p "org-element-ast" (node types))
(declare-function org-element--parse-elements "org-element" (beg end mode structure granularity visible-only acc))
(declare-function org-element--parse-objects "org-element" (beg end acc restriction &optional parent))
(declare-function org-element-properties-resolve "org-element-ast" (node &optional force-undefer))
(declare-function org-element-property "org-element-ast" (property node &optional dflt force-undefer))

;;;; Eligibility & Configuration

;;;###autoload
(defun org-romacs-engine--active-p ()
  "Return non-nil when the native Rust Org engine is eligible in current buffer."
  (and org-romacs-native-engine
       (fboundp 'romacs-org--fontify-region)
       (derived-mode-p 'org-mode)
       enable-multibyte-characters
       (org-element--default-syntax-p)))

(defun org-romacs-engine--link-abbrev-p ()
  "Return non-nil when link abbreviation or translation rules are active."
  (or (bound-and-true-p org-link-abbrev-alist)
      (bound-and-true-p org-link-abbrev-alist-local)
      (bound-and-true-p org-link-translation-function)))

(defun org-romacs-engine--fontify-flags ()
  "Pack buffer-local Org fontification booleans into an integer bitmask."
  (logior (if (bound-and-true-p org-hide-leading-stars) 1 0)
          (if (bound-and-true-p org-hide-emphasis-markers) 2 0)
          (if (bound-and-true-p org-link-descriptive) 4 0)
          (if (bound-and-true-p org-fontify-quote-and-verse-blocks) 8 0)
          (if (bound-and-true-p org-fontify-done-headline) 16 0)
          (if (bound-and-true-p org-fontify-todo-headline) 32 0)
          (if (bound-and-true-p org-fontify-whole-heading-line) 64 0)
          (if (or (not (boundp 'org-fontify-whole-block-delimiter-line))
                  org-fontify-whole-block-delimiter-line)
              128 0)
          (if (bound-and-true-p org-display--active) 256 0)))

(defun org-romacs-engine--config (&optional for-fontify pure-abbrevs parse-titles keep-deferred)
  "Build the 13-slot CONFIG vector for `romacs-org--*' primitives.
PARSE-TITLES says that Lisp, where it reads a headline, parses the
objects of its title.  KEEP-DEFERRED leaves deferred what Lisp does."
  (vector (bound-and-true-p org-not-done-keywords)
          (bound-and-true-p org-done-keywords)
          (and (fboundp 'org-link-types) (org-link-types))
          ;; The blocks are told of whatever the look: each has its box.
          (if for-fontify (logior 256 (org-romacs-engine--fontify-flags)) 0)
          nil
          (and for-fontify (boundp 'org-mouse-map) org-mouse-map)
          (and (boundp 'org-archive-tag) org-archive-tag)
          (and (boundp 'org-footnote-section) org-footnote-section)
          (and (boundp 'org-element--headline-deferred)
               org-element--headline-deferred)
          pure-abbrevs
          (and (boundp 'org-element--get-global-node-properties)
               org-element--get-global-node-properties)
          (if parse-titles
              (bound-and-true-p org-element--headline-parse-title-parse)
            (bound-and-true-p org-element--headline-parse-title-raw))
          keep-deferred))

;;;; Zero-Hook Typing Guard

;;;###autoload
(defun org-romacs-engine--skip-cache-hooks-p ()
  "Return non-nil when Elisp cache change hooks can be skipped in O(1)."
  (and (org-romacs-engine--active-p)
       (zerop org-element--cache-size)
       (null org-element--cache-sync-requests)))

(defun org-romacs-engine--element-buffer (node)
  "Return the buffer recorded on Org syntax NODE or its ancestors, or nil."
  (let ((cur node) buf)
    (while (and cur (not buf))
      (setq buf (org-element-property :buffer cur)
            cur (org-element-property :parent cur)))
    buf))

;;;###autoload
(defun org-romacs-engine--resolve-cache-element (epom)
  "Resolve EPOM to the canonical cached element in its owning buffer's cache."
  (let ((org-romacs-native-engine nil)
        (type (org-element-type epom t)))
    (if (and type (org-element-begin epom))
        (let ((raw-buf (org-romacs-engine--element-buffer epom)))
          (if (and raw-buf (not (buffer-live-p raw-buf)))
              epom
            (with-current-buffer (or raw-buf (current-buffer))
              (let ((cached (org-element-at-point (org-element-begin epom) 'cached-only)))
                (while (and cached (not (eq cached epom)))
                  (setq cached (org-element-property :parent cached)))
                (if (eq cached epom)
                    epom
                  (let ((cur (org-element-at-point (org-element-begin epom))))
                    (while (and cur (not (eq (org-element-type cur) type)))
                      (setq cur (org-element-property :parent cur)))
                    (or cur epom)))))))
      (org-element-at-point epom))))

;;;; O(log N) Element / Context / Parse-Buffer Wiring

(defun org-romacs-engine--cache-empty-p ()
  "Return non-nil when the base buffer's Elisp `org-element' cache is empty."
  (org-with-base-buffer nil
    (and (zerop (or (bound-and-true-p org-element--cache-size) 0))
         (null (bound-and-true-p org-element--cache-sync-requests)))))

;;;###autoload
(defun org-romacs-engine--at-point (epom cached-only)
  "Native fast path for `org-element-at-point' at EPOM.
Return `fallback' when CACHED-ONLY or ineligible."
  (let ((pos (or epom (point))))
    (if (or cached-only
            (< pos (point-min))
            (> pos (point-max)))
        'fallback
      ;; A node read in an indirect buffer belongs to the base buffer.
      (org-with-base-buffer nil
        (if (and (org-romacs-engine--active-p)
                 (org-romacs-engine--cache-empty-p))
            (romacs-org--element-at pos (org-romacs-engine--config))
          'fallback)))))

;;;###autoload
(defun org-romacs-engine--context (element)
  "Native fast path for `org-element-context'; return `fallback' if ineligible."
  (unless (or element (null (buffer-base-buffer)))
    ;; Its element is the base buffer's, the object at point is this one's.
    (setq element (org-element-at-point)))
  (if (or (not (org-romacs-engine--active-p))
          (bound-and-true-p org-target-link-regexp)
          (not (org-romacs-engine--cache-empty-p)))
      'fallback
    (let ((res (romacs-org--context-at (point) element (org-romacs-engine--config))))
      (if (and (not (eq res 'fallback))
               (org-romacs-engine--link-abbrev-p)
               (eq (org-element-type res) 'link))
          'fallback
        res))))

(defun org-romacs-engine--resolve-all (data)
  "Resolve the deferred properties of every node in DATA in place."
  (org-element-map data t
    (lambda (node) (org-element-properties-resolve node t)) nil nil nil t))

(defun org-romacs-engine--resolve-deferred (node)
  "Resolve any deferred `org-data' and `headline' properties in NODE in place.
The objects of a title that only Lisp reads come with deferred ones."
  (let ((stack (list node)))
    (while stack
      (let* ((cur (pop stack))
             (type (car-safe cur)))
        (when (memq type '(org-data headline))
          (let ((lisp-title (vectorp (plist-get (nth 1 cur) :title))))
            (org-element-properties-resolve cur t)
            (when lisp-title
              (org-romacs-engine--resolve-all (org-element-property :title cur))))
          (dolist (child (cddr cur))
            (when (eq (car-safe child) 'headline)
              (push child stack))))))))

(defun org-romacs-engine--whole-lines-p ()
  "Return non-nil unless narrowing cuts a line or shows only blanks.
What is left of that line can read as another element, even as a
headline, and blanks without a newline as a paragraph."
  (let ((beg (point-min)) (end (point-max)))
    (org-with-wide-buffer
     (and (progn (goto-char beg) (< (+ (point) (skip-chars-forward " \t\r\n" end)) end))
          (progn (goto-char beg) (bolp))
          (progn (goto-char end) (or (bolp) (eolp)))))))

(defun org-romacs-engine--fill-hole (granularity keep-deferred node beg end)
  "Give NODE what it lacks, in BEG..END, from the Lisp parser at GRANULARITY.
A section lacks its elements, an item the objects of its tag, any other
node its objects.  Resolve deferred properties unless KEEP-DEFERRED."
  (let* ((type (org-element-type node))
         (filled
          (if (eq type 'section)
              (org-element--parse-elements
               beg end
               (if (org-element-type-p (org-element-parent node) 'headline)
                   'planning
                 'top-comment)
               nil granularity nil node)
            ;; Lisp reads a tag while it reads the item, whatever the case.
            (let ((case-fold-search (or (eq type 'item) case-fold-search)))
              (org-element--parse-objects
               beg end (unless (eq type 'item) node) (org-element-restriction type) node)))))
    (when (eq type 'item)
      (org-element-put-property node :tag filled))
    (unless keep-deferred
      (org-romacs-engine--resolve-all filled))))

;;;###autoload
(defun org-romacs-engine--parse-buffer (granularity visible-only keep-deferred)
  "Native fast path for `org-element-parse-buffer' at GRANULARITY.
Return `fallback' when VISIBLE-ONLY or ineligible; KEEP-DEFERRED keeps thunks.
What only Lisp reads right, the Lisp parser fills in."
  (if (or visible-only
          (not (org-romacs-engine--active-p))
          (not (org-romacs-engine--whole-lines-p))
          (and (memq granularity '(nil object))
               (or (org-romacs-engine--link-abbrev-p)
                   (bound-and-true-p org-target-link-regexp))))
      'fallback
    (pcase-let ((`(,tree . ,holes)
                 (romacs-org--parse-region
                  (point-min) (point-max) granularity
                  (org-romacs-engine--config
                   nil nil (memq granularity '(nil object)) keep-deferred)))
                (gc-cons-threshold #x40000000))
      (dolist (hole holes)
        (apply #'org-romacs-engine--fill-hole granularity keep-deferred hole))
      (unless keep-deferred
        (org-romacs-engine--resolve-deferred tree))
      tree)))

;;;; O(log N) Heading Navigation Wiring

(defun org-romacs-engine--match-heading-at (pos limit)
  "Match an Org heading at POS before LIMIT, setting match data on success."
  (save-excursion
    (save-restriction
      (narrow-to-region (point-min) limit)
      (goto-char pos)
      (looking-at "^\\*+ "))))

(defun org-romacs-engine--before-first-heading-p ()
  "Native O(log N) implementation of `org-before-first-heading-p'.
Caller must ensure `org--nav-index-eligible-p' holds."
  (if (and (boundp 'org-element--cache-non-modifying-commands)
           (memq this-command org-element--cache-non-modifying-commands))
      (let ((h (romacs-org--heading-nav 'at-or-before (point))))
        (or (null h) (< (car h) (point-min))))
    (let* ((pmin (point-min))
           (eol (line-end-position))
           (h (romacs-org--heading-nav 'at-or-before eol)))
      (not
       (or (and h (>= (car h) pmin)
                (or (org-romacs-engine--match-heading-at (car h) eol)
                    (let ((prev (romacs-org--heading-nav 'prev (car h))))
                      (and prev (>= prev pmin)
                           (org-romacs-engine--match-heading-at prev eol)))))
           (and (> pmin 1)
                (org-romacs-engine--match-heading-at pmin eol)))))))

(defun org-romacs-engine--back-to-heading (&optional invisible-ok)
  "Native O(log N) ancestor search for `org-back-to-heading'.
Assumes point is at line start and not already at a matching heading.
Return t when moved to a matching heading, nil when none exists, or
`fallback' when an invisible ancestor reaches level 255."
  (let ((orig (point))
        (h (romacs-org--heading-nav 'at-or-before (point)))
        found)
    (while (and h (not found))
      (goto-char (car h))
      (cond
       ((or invisible-ok (not (org-invisible-p)))
        (setq found t))
       ((>= (nth 2 h) 255)
        (goto-char orig)
        (setq found 'fallback))
       (t
        (setq h (romacs-org--heading-nav 'parent (car h))))))
    found))

;;;###autoload
(defun org-romacs-engine--up-heading-safe ()
  "Native O(log N) implementation of `org-up-heading-safe'."
  (let* ((pmin (point-min))
         (cur (romacs-org--heading-nav 'at-or-before (point)))
         (par (and cur (romacs-org--heading-nav 'parent (car cur)))))
    (cond
     ((and par (<= pmin (car par)))
      (goto-char (car par))
      (nth 2 par))
     ((and cur (<= pmin (car cur)))
      (goto-char (car cur))
      nil)
     (t nil))))

;;;###autoload
(defun org-romacs-engine--end-of-subtree (&optional invisible-ok to-heading)
  "Native O(log N) implementation of `org-end-of-subtree' (when ELEMENT is nil)."
  (org-back-to-heading-or-point-min invisible-ok)
  (let ((cur (romacs-org--heading-nav 'at-or-before (point))))
    (if (and cur (= (car cur) (point)))
        (goto-char (min (point-max) (nth 1 cur)))
      (goto-char (point-max))))
  (unless to-heading
    (when (memq (preceding-char) '(?\n ?\^M))
      (forward-char -1)
      (skip-chars-backward "\n\r\t ")))
  (point))

(provide 'org-romacs-engine)
;;; org-romacs-engine.el ends here
