;;; library-ui.el --- The Romacs Library screen  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `*Library*' screen over `romacs-list-rows', `romacs-ui-card',
;; `romacs-icons-roles', and `romacs-complete':
;; - Home shows the search line, type chips with icon and count,
;;   Continue as side-by-side cards (`romacs-ui-cards') with `━'
;;   progress bars only where progress is known, and every source.
;; - Filtering narrows live as you type via `completing-read' over
;;   `library-query-complete', completing field names and values
;;   (`type:', `tag:', `is:', `in:') with icons and counts.
;; - Results stay plain, fast-to-scan rows backed by `library-rows'
;;   (bounded lazy slices); a `romacs-ui-card' previews the selected
;;   item with tags, place, and Gnosis backlinks via
;;   `library-backlinks-functions'.
;; - Pure formatters live in `library-ui-format.el'.
;; - `library-info-command' chooses what `C-h i' opens.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'library)
(require 'library-ui-format)
(require 'keymap-popup)
(require 'romacs-key-hint)
(require 'romacs-layer)
(require 'romacs-list-rows)
(require 'romacs-mode-menu)
(require 'romacs-rows)
(require 'romacs-ui-card)

(declare-function library-query "library-query" (text))
(declare-function library-query-parse "library-query" (text))
(declare-function library-query-complete "library-query" (text pos))
(declare-function library-rows "library" (query))
(declare-function library-row-item "library" (row))
(declare-function library-item "library" (id-or-path))
(declare-function library-count-by "library" (field &optional query))
(declare-function library-continue "library" (limit))
(declare-function library-open "library" (id-or-path &optional fields))
(declare-function library-id "library" (path))
(declare-function library-add "library" (path title &rest plist))
(declare-function library-done "library" (id &optional undo))
(declare-function library-tag "library" (id add remove))
(declare-function library-refresh "library" ())
(declare-function romacs-manuals "romacs-manuals" ())
(declare-function info "info" (&optional file-or-node buffer))
(declare-function org-link-make-string "ol" (link &optional description))

(defvar library-sources)
(defvar library-types)
(defvar library-refresh-hook)
(defvar romacs-complete-position)
(defvar romacs-complete-preselect)
(defvar romacs-complete-count-format)

;;;; Customization

;;;###autoload
(defcustom library-info-command 'library-ui
  "What `library-info-dispatch' (`C-h i') opens."
  :type '(choice (const :tag "Romacs Library" library-ui)
                 (const :tag "Romacs Manuals" romacs-manuals)
                 (const :tag "Classic GNU Info" info))
  :group 'library-ui)

(defcustom library-ui-continue-limit 3
  "Maximum number of recently opened items shown in Continue on Home."
  :type 'natnum
  :group 'library-ui)

(defcustom library-ui-filter-limit 1000
  "Maximum rows shown for a filtered query; unfiltered browsing is uncapped."
  :type 'natnum
  :group 'library-ui)

(defcustom library-ui-inline-preview-max 12
  "Maximum result count for showing the preview card inline below results."
  :type 'natnum
  :group 'library-ui)

(defcustom library-ui-preview t
  "When non-nil, show a preview card for the selected result item."
  :type 'boolean
  :group 'library-ui)

;;;; Buffer-local state

(defvar-local library-ui--query "" "Active query text; empty string shows Home.")
(defvar-local library-ui--parsed nil "Parsed query plist for `library-ui--query'.")
(defvar-local library-ui--total 0 "Total item count across the library.")
(defvar-local library-ui--type-counts nil "Unfiltered `((TYPE . COUNT) ...)' alist.")
(defvar-local library-ui--source-counts nil "Unfiltered `((SOURCE . COUNT) ...)' alist.")
(defvar-local library-ui--sel-ov nil "Rounded selection overlay on the current result row.")
(defvar-local library-ui--preview-beg nil "Start marker of the inline preview card, or nil.")
(defvar-local library-ui--preview-id nil "Item path currently shown in the preview card.")
(defvar-local library-ui--preview-popup-open nil "Non-nil while the floating preview card is open.")
(defvar-local library-ui--preview-buf nil "Companion buffer for the floating preview card.")
(defvar-local library-ui--home-items nil "Vector of Continue items on Home.")
(defvar-local library-ui--home-card-idx 0 "Selected Continue card index on Home.")
(defvar-local library-ui--result-count nil "Exact count when all results fit on one page, else nil.")
(defvar-local library-ui--result-more nil "Non-nil when more result rows exist past the first page.")

(defun library-ui--window-columns (win)
  "Visible columns in WIN, accounting for `text-scale-mode'."
  (let* ((raw (window-body-width win))
         (amount (bound-and-true-p text-scale-mode-amount))
         (factor (if (and (bound-and-true-p text-scale-mode) (numberp amount) (/= amount 0))
                     (expt (or (bound-and-true-p text-scale-mode-step) 1.2) amount)
                   1.0)))
    (max 16 (floor (/ raw factor)))))

(defun library-ui--make-search-line (query parsed width)
  "Build the clickable search line with live filter key hint."
  (library-ui--search-line query parsed width #'library-ui-filter
                           (romacs-key-hints '((library-ui-filter . "filter")) 'library-ui-muted)))

(defun library-ui--make-preview-card (item width)
  "Build the preview card for ITEM with live action hints."
  (library-ui--preview-card item width
                            (romacs-key-hints '((library-ui-open . "open") (library-ui-cite . "cite")
                                                (library-ui-done . "done") (library-ui-tag . "tag"))
                                              'romacs-ui-card-note (max 20 (- width 8)))))

(defun library-ui--body-width ()
  "Body width in columns of the narrowest window showing `*Library*'."
  (let ((wins (romacs-list-windows (current-buffer))))
    (if wins
        (apply #'min (mapcar #'library-ui--window-columns wins))
      (romacs-list-columns (current-buffer)))))

;;;; Home view

(defun library-ui--insert-sources (sources)
  "Insert the Sources section on Home for SOURCES (`((NAME . COUNT) ...)')."
  (when sources
    (let ((name-w (apply #'max 12 (mapcar (lambda (p) (string-width (car p))) sources))))
      (insert "\n  " (propertize "Sources" 'face 'library-ui-heading)
              (propertize (format "  %d\n\n" (length sources)) 'face 'library-ui-muted))
      (dolist (pair sources)
        (let* ((name (car pair))
               (cnt (cdr pair))
               (spec (assoc name (bound-and-true-p library-sources)))
               (type (plist-get (cdr spec) :type))
               (icon (if type (library-ui--type-icon type 'romacs-ui-accent)
                       (library-ui--icon 'library 'romacs-ui-accent)))
               (query (if (string-match-p "[[:space:]\"]" name) (format "in:%S" name) (format "in:%s" name)))
               (row (list :id (cons 'source name) :kind 'source :source name :query query))
               (pad (make-string (+ 3 (max 0 (- name-w (string-width name)))) ?\s))
               (line (concat "   " icon "  " (propertize name 'face 'bold) pad
                             (propertize (library-ui--count cnt) 'face 'library-ui-muted))))
          (insert (propertize (library-ui--clickable line
                                                     (lambda (_e) (interactive "e") (library-ui--set-query query))
                                                     (format "Browse %s" name))
                              'romacs-list-row row 'romacs-list-id (cons 'source name))
                  "\n"))))))

(defun library-ui--insert-continue (continue width)
  "Insert the Continue heading and side-by-side cards for CONTINUE."
  (when continue
    (let* ((layout (romacs-ui-cards-layout (length continue) width 2 2 28 42 3))
           (card-w (cdr layout))
           (cards (cl-loop for item in continue for i from 0
                           collect (library-ui--continue-card item card-w (= i library-ui--home-card-idx)))))
      (insert "\n  " (propertize "Continue" 'face 'library-ui-heading)
              (propertize (format "  %d\n\n" (length continue)) 'face 'library-ui-muted)
              (romacs-ui-cards cards :width width :gap 2 :left 2 :min-width 28 :max-width 42 :max-columns 3 :id 'continue)
              "\n"))))

(defun library-ui--render-home ()
  "Render the calm Home view directly in `*Library*'."
  (romacs-list-rows-show (romacs-rows-sequence []))
  (library-ui--clear-overlays)
  (library-ui--hide-preview-popup)
  (let* ((width (library-ui--body-width))
         (continue (and (> library-ui--total 0)
                        (fboundp 'library-continue)
                        (library-continue library-ui-continue-limit)))
         (inhibit-read-only t))
    (setq library-ui--home-items (vconcat continue)
          library-ui--home-card-idx (min library-ui--home-card-idx (max 0 (1- (length continue))))
          library-ui--result-count nil
          library-ui--result-more nil
          romacs-list-drawn-width (romacs-list-columns (current-buffer)))
    (with-silent-modifications
      (erase-buffer)
      (insert "\n" (library-ui--make-search-line "" nil width) "\n\n")
      (if (= library-ui--total 0)
          (insert "\n"
                  (library-ui--empty-card
                   (romacs-key-hint "Then press \\[library-ui-refresh] to scan, or \\[library-ui-add] to add one item."
                                    'library-ui-muted))
                  "\n")
        (dolist (line (library-ui--type-chip-lines
                       library-ui--type-counts library-ui--total nil width
                       (lambda (type) (library-ui--set-query (if type (format "type:%s" type) "")))))
          (insert line "\n"))
        (library-ui--insert-continue continue width)
        (library-ui--insert-sources library-ui--source-counts)))
    (goto-char (point-min))
    (if (> (length library-ui--home-items) 0)
        (when-let* ((pos (text-property-not-all (point-min) (point-max) 'library-ui-card-path nil)))
          (goto-char pos))
      (library-ui--goto-first-stop))
    (library-ui--sync-selection)))

;;;; Results view over `romacs-list-rows' & `library-rows'

(defun library-ui--prefix-rows (query parsed width count more)
  "Prefix rows for Results view: search bar and status line."
  (vector (vector '(chrome top) "")
          (vector '(chrome search) (library-ui--make-search-line query parsed width))
          (vector '(chrome gap1) "")
          (vector '(chrome status) (library-ui--status-line query parsed count more))
          (vector '(chrome gap2) "")))

(defun library-ui--wrap-sql-row (row ctx)
  "Convert a `library-rows' ROW into a 4-cell vector `[PATH LINE ITEM RAW]'."
  (let* ((item (library-row-item row))
         (path (or (plist-get item :path) (car row))))
    (vector path (library-ui--result-row item (plist-get ctx :words) (plist-get ctx :width) ctx) item row)))

(defun library-ui--visible-cap (buf n)
  "Cap initial synchronous row count for BUF to visible rows plus margin."
  (let ((wins (and (buffer-live-p buf) (romacs-list-windows buf))))
    (if wins
        (min n (+ 6 (apply #'max (mapcar #'window-body-height wins))))
      (min n 45))))

(defun library-ui--ask-first (inner view n land query parsed ctx buf)
  "Handle `first' anchor for Results view."
  (let* ((cap (library-ui--visible-cap buf n))
         (page (romacs-rows-ask inner view 'first cap land))
         (raw (and (romacs-rows-page-p page) (plist-get page :rows)))
         (more (and (romacs-rows-page-p page) (plist-get page :more)))
         (wrapped (mapcar (lambda (r) (library-ui--wrap-sql-row r ctx)) raw))
         (cnt (length wrapped))
         (hdr (library-ui--prefix-rows query parsed (plist-get ctx :width) cnt more))
         (empty (list (vector '(chrome empty)
                              (propertize "   No matching items. Press / to edit the query or ^ for Home."
                                          'face 'library-ui-muted))))
         (all (append (append hdr nil) (or wrapped empty))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (setq library-ui--result-count cnt library-ui--result-more more)))
    (list :rows all :first '(header . 0)
          :last (if wrapped (cons 'sql (plist-get page :last)) `(header . ,(1- (length all))))
          :less nil :more more :stamp (plist-get page :stamp))))

(defun library-ui--ask-slice (inner view anchor n land query parsed ctx)
  "Handle non-initial ANCHOR for Results view."
  (let* ((page (romacs-rows-ask inner view anchor n land))
         (wrapped (mapcar (lambda (r) (library-ui--wrap-sql-row r ctx)) (plist-get page :rows)))
         (need-hdr (and (not (plist-get page :less))
                        (or (eq anchor 'last) (eq (car-safe anchor) 'before))))
         (hdr (and need-hdr (append (library-ui--prefix-rows query parsed (plist-get ctx :width)
                                                             (and (not (plist-get page :more)) (length wrapped))
                                                             (plist-get page :more))
                                    nil))))
    (list :rows (if hdr (append hdr wrapped) wrapped)
          :first (if hdr '(header . 0) (cons 'sql (plist-get page :first)))
          :last (cons 'sql (plist-get page :last))
          :less (if hdr nil (plist-get page :less))
          :more (plist-get page :more)
          :stamp (plist-get page :stamp))))

(defun library-ui--results-source (query parsed width)
  "Return a `romacs-rows-source' combining Results chrome with `library-rows'."
  (let* ((inner (library-rows parsed))
         (ctx (library-ui--row-ctx (plist-get parsed :words) width))
         (inner-key (romacs-rows-source-key inner))
         (buf (current-buffer)))
    (romacs-rows-source
     (lambda (view anchor n land)
       (pcase anchor
         ((or 'first `(at (chrome . ,_) . ,_))
          (library-ui--ask-first inner view n land query parsed ctx buf))
         (`(,(and dir (or 'after 'before 'at)) ,id sql . ,key)
          (library-ui--ask-slice inner view `(,dir ,id . ,key) n land query parsed ctx))
         ('last
          (library-ui--ask-slice inner view 'last n land query parsed ctx))
         (_ (list :rows nil :first '(header . 0) :last '(header . 0) :less nil :more nil))))
     :filters t
     :key (lambda (row first idx)
            (if (and (stringp (aref row 0)) (> (length row) 3))
                (cons 'sql (and inner-key (funcall inner-key (aref row 3) first idx)))
              (cons 'header idx)))
     :current (lambda (stamp read) (romacs-rows-current-p inner stamp read)))))

(defun library-ui--render-results (&optional keep)
  "Render Results view for `library-ui--query' via `romacs-list-rows'."
  (let* ((width (library-ui--body-width))
         (parsed (if (fboundp 'library-query)
                     (library-query library-ui--query)
                   (library-query-parse library-ui--query))))
    (setq library-ui--parsed parsed
          romacs-list-rows-columns '(("Row" 1 nil))
          romacs-list-rows-limit (if (string-empty-p library-ui--query)
                                     (default-value 'romacs-list-rows-limit)
                                   library-ui-filter-limit))
    (library-ui--clear-inline-preview)
    (romacs-list-rows-show (library-ui--results-source library-ui--query parsed width) nil keep)))

;;;; Selection & Preview card

(defun library-ui--clear-overlays ()
  "Delete selection overlay and inline preview."
  (when (overlayp library-ui--sel-ov) (delete-overlay library-ui--sel-ov))
  (setq library-ui--sel-ov nil)
  (library-ui--clear-inline-preview))

(defun library-ui--clear-inline-preview ()
  "Remove the inline preview card text from the buffer, if present."
  (when (and (markerp library-ui--preview-beg) (marker-position library-ui--preview-beg))
    (let ((inhibit-read-only t)
          (pos (marker-position library-ui--preview-beg)))
      (when (<= pos (point-max))
        (with-silent-modifications (delete-region pos (point-max)))))
    (set-marker library-ui--preview-beg nil))
  (setq library-ui--preview-beg nil library-ui--preview-id nil))

(defun library-ui--current-item ()
  "Return the Library item plist at point, or nil."
  (cond
   ((string-empty-p library-ui--query)
    (when-let* ((path (or (get-text-property (point) 'library-ui-card-path)
                          (and (< library-ui--home-card-idx (length library-ui--home-items))
                               (not (romacs-list-row))
                               (plist-get (aref library-ui--home-items library-ui--home-card-idx) :path)))))
      (or (seq-find (lambda (it) (equal (plist-get it :path) path)) library-ui--home-items)
          (library-item path))))
   (t
    (when-let* ((row (romacs-list-row))
                (cells (plist-get row :cells))
                ((vectorp cells))
                ((stringp (aref cells 0))))
      (or (and (> (length cells) 2) (aref cells 2))
          (library-item (aref cells 0)))))))

(defun library-ui--inline-preview-p ()
  "Whether Results view should show the preview card inline below results."
  (and library-ui-preview
       (not (string-empty-p library-ui--query))
       (not library-ui--result-more)
       (integerp library-ui--result-count)
       (> library-ui--result-count 0)
       (<= library-ui--result-count library-ui-inline-preview-max)))

(defun library-ui--sync-inline-preview (item)
  "Insert or update the inline preview card for ITEM."
  (if (not (and item (library-ui--inline-preview-p)))
      (library-ui--clear-inline-preview)
    (let ((path (plist-get item :path)))
      (unless (and (equal path library-ui--preview-id)
                   (markerp library-ui--preview-beg)
                   (marker-position library-ui--preview-beg))
        (library-ui--clear-inline-preview)
        (save-excursion
          (goto-char (point-max))
          (let ((inhibit-read-only t)
                (start (point))
                (card (library-ui--make-preview-card item (library-ui--body-width))))
            (with-silent-modifications
              (insert "\n\n" (propertize card 'library-ui-preview t) "\n"))
            (setq library-ui--preview-beg (copy-marker start)
                  library-ui--preview-id path)))))))

(defun library-ui--hide-preview-popup ()
  "Hide the floating preview card layer if visible."
  (setq library-ui--preview-popup-open nil)
  (when (buffer-live-p library-ui--preview-buf)
    (romacs-layer-hide library-ui--preview-buf)))

(defun library-ui--sync-preview-popup (item)
  "Update or hide the floating preview card for ITEM."
  (if (not (and library-ui--preview-popup-open item (display-graphic-p) (not noninteractive)))
      (when (buffer-live-p library-ui--preview-buf)
        (romacs-layer-hide library-ui--preview-buf))
    (let* ((win (or (get-buffer-window (current-buffer) t) (selected-window)))
           (width (max 36 (min 84 (- (window-body-width win) 4))))
           (buf (if (buffer-live-p library-ui--preview-buf) library-ui--preview-buf
                  (setq library-ui--preview-buf (get-buffer-create " *library-preview*"))))
           (card (library-ui--make-preview-card item width)))
      (with-current-buffer buf
        (let ((inhibit-read-only t))
          (erase-buffer)
          (setq-local cursor-type nil truncate-lines t)
          (insert "\n" card "\n")))
      (romacs-layer-show buf `(window-bottom ,win) :kind 'card :columns width))))

(defun library-ui--sync-selection (&rest _)
  "Highlight the current result row with `romacs-ui-row-box' and sync preview."
  (when (derived-mode-p 'library-ui-mode)
    (let* ((row (romacs-list-row))
           (id (plist-get row :id))
           (selectable (or (stringp id) (eq (car-safe id) 'source))))
      (if (not selectable)
          (when (overlayp library-ui--sel-ov) (delete-overlay library-ui--sel-ov))
        (let ((bol (pos-bol)) (eol (min (point-max) (1+ (pos-eol)))))
          (if (overlayp library-ui--sel-ov)
              (move-overlay library-ui--sel-ov bol eol)
            (setq library-ui--sel-ov (make-overlay bol eol)))
          (overlay-put library-ui--sel-ov 'priority -40)
          (overlay-put library-ui--sel-ov 'romacs-block
                       (romacs-ui-row-box 'library-sel 'romacs-ui-surface-selected
                                          :edge t :left 2 :inset-right 2 :bleed '(0 . -1)))))
      (let ((item (library-ui--current-item)))
        (library-ui--sync-inline-preview item)
        (library-ui--sync-preview-popup item)))))

;;;; Completion over `library-query-complete'

(defun library-ui--complete-rows (cands meta)
  "Format completion CANDS using META hash table `(COUNT . ICON)'."
  (let ((max-w (apply #'max 0 (mapcar #'string-width cands))))
    (mapcar (lambda (cand)
              (pcase-let* ((`(,count . ,icon) (gethash cand meta))
                           (glyph (library-ui--icon icon 'romacs-ui-accent))
                           (prefix (if (string-empty-p glyph) "  " (concat glyph " ")))
                           (pad (make-string (+ 2 (- max-w (string-width cand))) ?\s))
                           (suffix (if (integerp count)
                                       (concat pad (propertize (library-ui--count count) 'face 'completions-annotations))
                                     "")))
                (list cand prefix suffix)))
            cands)))

(defun library-ui--complete-table ()
  "Return a completion table backed by `library-query-complete'."
  (let ((meta (make-hash-table :test #'equal)))
    (lambda (string pred action)
      (pcase-let* ((`(,beg ,end ,cands) (library-query-complete string (length string)))
                   (beg (or beg (length string)))
                   (end (or end (length string)))
                   (values (mapcar #'car cands)))
        (pcase action
          ('metadata
           `(metadata (category . library-query)
                      (display-sort-function . identity)
                      (affixation-function . ,(lambda (cs) (library-ui--complete-rows cs meta)))))
          (`(boundaries . ,suffix)
           (let ((s-end (or (string-match-p "[[:space:]]" suffix) (length suffix))))
             `(boundaries ,beg . ,s-end)))
          (_
           (clrhash meta)
           (dolist (entry cands)
             (puthash (car entry) (cons (cadr entry) (caddr entry)) meta))
           (let ((token (substring string beg (min end (length string)))))
             (pcase action
               ('nil (if (member token values) t token))
               ('t (if pred (seq-filter pred values) values))
               ('lambda (and (member token values) t))))))))))

(defun library-ui--complete-style-try (string _table _pred point)
  "Keep STRING as typed with point at POINT."
  (cons string point))

(defun library-ui--complete-style-all (string table pred point)
  "Return every candidate TABLE computes for STRING's token at POINT."
  (let* ((before (substring string 0 point))
         (bounds (completion-boundaries before table pred ""))
         (all (all-completions before table pred)))
    (when all (nconc all (car bounds)))))

(add-to-list 'completion-styles-alist
             '(library-ui--complete-style library-ui--complete-style-try library-ui--complete-style-all
                                          "Library query tokens as `library-query-complete' returns them."))
(add-to-list 'completion-category-defaults '(library-query (styles library-ui--complete-style)))

;;;; Navigation, filtering & commands

(defun library-ui--stop-p (row)
  "Whether row motion stops on ROW."
  (let ((id (cond ((vectorp row) (aref row 0))
                  ((listp row) (plist-get row :id)))))
    (or (stringp id) (eq (car-safe id) 'source))))

(defun library-ui--goto-first-stop ()
  "Place point on the first selectable source or result row."
  (goto-char (point-min))
  (while (and (not (eobp)) (not (library-ui--stop-p (or (plist-get (romacs-list-row) :cells) (romacs-list-row)))))
    (forward-line 1))
  (when (eobp) (goto-char (point-min))))

(defun library-ui--load-counts ()
  "Refresh cached unfiltered counts (constant cost in core)."
  (setq library-ui--type-counts (and (fboundp 'library-count-by) (library-count-by 'type))
        library-ui--source-counts (and (fboundp 'library-count-by) (library-count-by 'source))
        library-ui--total (cl-loop for (_ . cnt) in library-ui--type-counts sum cnt)))

(defun library-ui--set-query (query &optional keep)
  "Switch `*Library*' to QUERY (empty string for Home)."
  (setq library-ui--query (string-trim (or query "")))
  (if (string-empty-p library-ui--query)
      (library-ui--render-home)
    (library-ui--render-results keep))
  (force-mode-line-update))

(defun library-ui-filter ()
  "Filter the Library live with completion for `type:', `tag:', `is:', `in:'."
  (interactive nil library-ui-mode)
  (let* ((buf (current-buffer))
         (before library-ui--query)
         (shown before)
         (done nil)
         (apply-live (lambda (text)
                       (when (buffer-live-p buf)
                         (with-current-buffer buf
                           (let ((trimmed (string-trim text)))
                             (unless (equal trimmed shown)
                               (setq shown trimmed)
                               (library-ui--set-query trimmed))))))))
    (unwind-protect
        (let ((result
               (minibuffer-with-setup-hook
                   (lambda ()
                     (setq-local romacs-complete-preselect 'prompt)
                     (add-hook 'post-command-hook
                               (lambda ()
                                 (with-demoted-errors "Library filter: %S"
                                   (funcall apply-live (minibuffer-contents-no-properties))))
                               nil t))
                 (let ((romacs-complete-position 'window)
                       (romacs-complete-count-format nil))
                   (completing-read "Library: " (library-ui--complete-table)
                                    nil nil before 'library-ui-query-history)))))
          (funcall apply-live result)
          (setq done t))
      (unless done (funcall apply-live before)))))

(defun library-ui-home ()
  "Return to the Library Home view."
  (interactive nil library-ui-mode)
  (library-ui--load-counts)
  (library-ui--set-query ""))

(defun library-ui-next (&optional n)
  "Move to the next item (stepping across Continue cards on Home, then sources)."
  (interactive "p" library-ui-mode)
  (let ((n (or n 1)))
    (cond
     ((and (string-empty-p library-ui--query)
           (> (length library-ui--home-items) 0)
           (not (romacs-list-row)))
      (let ((next (+ library-ui--home-card-idx n)))
        (if (< next (length library-ui--home-items))
            (progn (setq library-ui--home-card-idx (max 0 next))
                   (library-ui--render-home))
          (library-ui--goto-first-stop)
          (library-ui--sync-selection))))
     (t (romacs-list-next n)))))

(defun library-ui-previous (&optional n)
  "Move to the previous item (returning from sources to Continue cards on Home)."
  (interactive "p" library-ui-mode)
  (let ((n (or n 1))
        (before (point)))
    (cond
     ((and (string-empty-p library-ui--query)
           (> (length library-ui--home-items) 0)
           (not (romacs-list-row)))
      (setq library-ui--home-card-idx (max 0 (- library-ui--home-card-idx n)))
      (library-ui--render-home))
     (t
      (romacs-list-previous n)
      (when (and (= (point) before)
                 (string-empty-p library-ui--query)
                 (> (length library-ui--home-items) 0))
        (setq library-ui--home-card-idx (1- (length library-ui--home-items)))
        (library-ui--render-home))))))

(defun library-ui-next-card ()
  "Select the next Continue card on Home."
  (interactive nil library-ui-mode)
  (if (and (string-empty-p library-ui--query) (> (length library-ui--home-items) 0))
      (progn
        (setq library-ui--home-card-idx (mod (1+ library-ui--home-card-idx) (length library-ui--home-items)))
        (library-ui--render-home))
    (romacs-list-next 1)))

(defun library-ui-previous-card ()
  "Select the previous Continue card on Home."
  (interactive nil library-ui-mode)
  (if (and (string-empty-p library-ui--query) (> (length library-ui--home-items) 0))
      (progn
        (setq library-ui--home-card-idx (mod (1- library-ui--home-card-idx) (length library-ui--home-items)))
        (library-ui--render-home))
    (romacs-list-previous 1)))

(defun library-ui-open (&optional event)
  "Open the item at point (or mouse EVENT), or browse the selected source."
  (interactive (list last-nonmenu-event) library-ui-mode)
  (when (mouse-event-p event) (posn-set-point (event-end event)))
  (let ((row (romacs-list-row)))
    (cond
     ((eq (plist-get row :kind) 'source)
      (library-ui--set-query (plist-get row :query)))
     ((when-let* ((item (library-ui--current-item)))
        (library-open (or (plist-get item :id) (plist-get item :path)))
        t))
     (t (user-error "Nothing to open on this line")))))

(defun library-ui-toggle-preview ()
  "Toggle the preview card for the selected item."
  (interactive nil library-ui-mode)
  (if (library-ui--inline-preview-p)
      (progn (setq library-ui-preview (not library-ui-preview))
             (library-ui--sync-selection))
    (setq library-ui--preview-popup-open (not library-ui--preview-popup-open))
    (library-ui--sync-preview-popup (library-ui--current-item))))

(defun library-ui-cite ()
  "Copy a `library:' Org link for the item at point."
  (interactive nil library-ui-mode)
  (let ((item (library-ui--current-item)))
    (unless item (user-error "No library item selected"))
    (require 'ol)
    (let* ((id (or (plist-get item :id) (library-id (plist-get item :path))))
           (title (or (plist-get item :title) id))
           (link (org-link-make-string (concat "library:" id) title)))
      (kill-new link)
      (message "Copied %s" link))))

(defun library-ui-done (&optional undo)
  "Mark the selected item done, or with prefix arg UNDO mark it active."
  (interactive "P" library-ui-mode)
  (let ((item (library-ui--current-item)))
    (unless item (user-error "No library item selected"))
    (library-done (or (plist-get item :id) (library-id (plist-get item :path))) undo)
    (library-ui--redraw t)))

(defun library-ui-tag (add remove)
  "Add tags ADD and remove tags REMOVE on the selected item."
  (interactive
   (let ((item (library-ui--current-item)))
     (unless item (user-error "No library item selected"))
     (list (split-string (read-string "Add tags (space-separated): ") nil t)
           (split-string (read-string "Remove tags (space-separated): ") nil t)))
   library-ui-mode)
  (let ((item (library-ui--current-item)))
    (unless item (user-error "No library item selected"))
    (library-tag (or (plist-get item :id) (library-id (plist-get item :path))) add remove)
    (library-ui--redraw t)))

(defun library-ui-add (path title &optional type)
  "Add PATH (file, folder, or URL) with TITLE and optional TYPE."
  (interactive
   (list (read-string "File, folder, or URL: ")
         (read-string "Title: ")
         (let ((choice (completing-read "Type (optional): "
                                        (mapcar (lambda (e) (symbol-name (car e)))
                                                (or (bound-and-true-p library-types) library-ui--default-types))
                                        nil nil)))
           (unless (string-empty-p choice) (intern choice))))
   library-ui-mode)
  (let ((norm (if (string-match-p "\\`[[:alpha:]][[:alnum:]+.-]*:" path) path (expand-file-name path))))
    (apply #'library-add norm title (and type (list :type type)))
    (library-ui--redraw t)))

(defun library-ui-refresh ()
  "Refresh all configured Library sources in background workers."
  (interactive nil library-ui-mode)
  (library-refresh)
  (message "Refreshing library sources..."))

(defun library-ui--redraw (&optional _changed)
  "Redraw `*Library*' for the current width and data."
  (library-ui--load-counts)
  (library-ui--set-query library-ui--query t))

(defun library-ui--on-refresh ()
  "Refresh `*Library*' when a background scan finishes."
  (when-let* ((buf (get-buffer "*Library*")))
    (with-current-buffer buf
      (when (derived-mode-p 'library-ui-mode)
        (library-ui--redraw t)))))

(defun library-ui--teardown ()
  "Clean up overlays and floating preview card when `*Library*' closes."
  (library-ui--clear-overlays)
  (library-ui--hide-preview-popup)
  (when (buffer-live-p library-ui--preview-buf)
    (kill-buffer library-ui--preview-buf)))

(defun library-ui--header ()
  "Header line with status and live key hints."
  (let ((lead (concat " "
                      (if (string-empty-p library-ui--query)
                          (propertize (format "%s items" (library-ui--count library-ui--total)) 'face 'bold)
                        (propertize (concat "/" (string-replace "%" "%%" library-ui--query)) 'face 'romacs-ui-accent))
                      "   "))
        (hints (append '((library-ui-open . "open")
                         (library-ui-filter . "filter"))
                       (unless (string-empty-p library-ui--query) '((library-ui-home . "home")))
                       '((library-ui-toggle-preview . "preview")
                         (library-ui-cite . "cite")
                         (library-ui-done . "done")
                         (library-ui-tag . "tag")
                         (library-ui-refresh . "refresh")
                         (quit-window . "quit")))))
    (romacs-key-hints-after lead hints 'library-ui-muted)))

;;;; Mode & entry points

(defvar-keymap library-ui-mode-map
  :doc "Keymap for `library-ui-mode'."
  :parent romacs-list-rows-mode-map
  "n" #'library-ui-next
  "p" #'library-ui-previous
  "<remap> <next-line>" #'library-ui-next
  "<remap> <previous-line>" #'library-ui-previous
  "RET" #'library-ui-open
  "<mouse-2>" #'library-ui-open
  "<follow-link>" 'mouse-face
  "/" #'library-ui-filter
  "^" #'library-ui-home
  "DEL" #'library-ui-home
  "TAB" #'library-ui-next-card
  "<backtab>" #'library-ui-previous-card
  "v" #'library-ui-toggle-preview
  "c" #'library-ui-cite
  "d" #'library-ui-done
  "t" #'library-ui-tag
  "a" #'library-ui-add
  "g" #'library-ui-refresh
  "?" #'romacs-mode-menu)

(keymap-popup-annotate library-ui-mode-map
  :description "Library"
  :exit-key "C-g"
  :group "Find & Browse"
  library-ui-filter "Filter & search"
  library-ui-open "Open item"
  library-ui-home "Home view"
  library-ui-toggle-preview "Toggle preview"
  :group "Organize"
  library-ui-cite "Copy link"
  library-ui-done "Mark done"
  library-ui-tag "Edit tags"
  library-ui-add "Add item"
  :group "Session"
  library-ui-refresh "Refresh sources"
  quit-window "Quit")

(romacs-mode-menu-register 'library-ui-mode 'library-ui-mode-map)

(define-derived-mode library-ui-mode romacs-list-rows-mode "Library"
  "Browse, filter, and resume everything in the Romacs Library.
\\{library-ui-mode-map}"
  :interactive nil
  (setq-local romacs-list-redraw-function #'library-ui--redraw
              romacs-list-shown-function #'library-ui--redraw
              romacs-list-filter-lighter-function #'ignore
              romacs-list-rows-filter-command #'library-ui-filter
              romacs-list-stop-function #'library-ui--stop-p
              romacs-list-empty-function (lambda () (propertize "  No matching items." 'face 'library-ui-muted))
              header-line-format '((:eval (library-ui--header))))
  (add-hook 'library-ui-mode-hook (lambda () (hl-line-mode -1)) nil t)
  (add-hook 'romacs-list-highlight-hook #'library-ui--sync-selection nil t)
  (add-hook 'post-command-hook #'library-ui--sync-selection nil t)
  (add-hook 'kill-buffer-hook #'library-ui--teardown nil t)
  (add-hook 'change-major-mode-hook #'library-ui--teardown nil t)
  (add-hook 'text-scale-mode-hook #'library-ui--redraw nil t)
  (add-hook 'library-refresh-hook #'library-ui--on-refresh))

;;;###autoload
(defun library-ui (&optional query)
  "Open the Romacs Library screen, optionally filtered by QUERY."
  (interactive)
  (pop-to-buffer-same-window (get-buffer-create "*Library*"))
  (unless (derived-mode-p 'library-ui-mode) (library-ui-mode))
  (library-ui--load-counts)
  (library-ui--set-query (or query "")))

;;;###autoload
(defun library-info-dispatch ()
  "Open the Library, Manuals, or GNU Info per `library-info-command'."
  (interactive)
  (call-interactively library-info-command))

(provide 'library-ui)
;;; library-ui.el ends here
