;;; gnosis-backlinks.el --- Visit notes and cards citing a destination  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Only visible completions need their source text.  The index supplies
;; identity and title, and the same lookup locates a citation on arrival.

;;; Code:

(require 'gnosis-links)
(require 'gnosis-nodes)
(require 'gnosis-nodes-links)
(require 'gnosis-card)
(require 'gnosis-cloze)
(require 'library-query)
(require 'romacs-truncate)

(defun gnosis-backlinks--text (text)
  "Show TEXT with descriptions in place of targets, even for bare links."
  (string-clean-whitespace
   (replace-regexp-in-string org-link-bracket-re
                             (lambda (link) (or (match-string 2 link) "Link"))
                             (or text "") t t)))

(defun gnosis-backlinks--rows (key)
  "Return (ID TITLE FILE [BOUNDARIES]) per source of KEY, with integer card IDs."
  (pcase-let ((`(,notes . ,cards) (gnosis-link-sources key))
              (question (gnosis-card-question)))
    (append
     (gnosis-nodes--ancestor-rows notes)
     (cl-loop for (id text) in (gnosis-sqlite-select-batch
                                gnosis-db "SELECT id, keimenon FROM themata WHERE id IN (%s)" cards)
              for title = (if (equal id question) "Card in review"
                            (gnosis-backlinks--text (gnosis-cloze-remove-tags text)))
              collect (list id (if (string-empty-p title) "Card"
                                 (truncate-string-to-width title 60 nil nil "…")) "Card")))))

(defun gnosis-backlinks--position (id key)
  "Return (START . LABEL) of KEY in the source ID displayed here."
  (if (integerp id)
      (gnosis-org-bracket-position key (point-min) (point-max))
    (gnosis-org-link-position id key)))

(defun gnosis-backlinks--fit (before label after width &optional open close)
  "Fit LABEL in WIDTH with OPEN and CLOSE, then the words BEFORE and AFTER."
  (let* ((bold (propertize (gnosis-backlinks--words label width) 'face '(bold default)))
         (full (concat open bold close))
         (cite (if (<= (string-width full) width) full bold))
         (room (- width (string-width cite)))
         (left (reverse (split-string before nil t)))
         (right (split-string after nil t))
         (balance 0) prefix suffix)
    ;; Grow from the citation, reserving an ellipsis for each unfinished edge.
    (while (and (> room 0) (or left right))
      (let* ((back (and left (or (not right) (<= balance 0))))
             (words (if back left right))
             (word (if back (concat (car words) " ") (concat " " (car words))))
             (spare (- room (if (if back right left) 1 0)))
             (fits (<= (+ (string-width word) (if (cdr words) 1 0)) spare))
             (piece (if fits word "…"))
             (cost (string-width piece)))
        (cl-decf room cost)
        (if back (progn (push piece prefix) (cl-incf balance cost) (setq left (and fits (cdr left))))
          (push piece suffix) (cl-decf balance cost) (setq right (and fits (cdr right))))))
    (concat (apply #'concat prefix) cite (apply #'concat (nreverse suffix)))))

(defun gnosis-backlinks--sentence (before label after width)
  "Keep punctuation touching LABEL in the excerpt of WIDTH columns."
  (let* ((start (if (string-match "[([{«“]+\\'" before) (match-beginning 0) (length before)))
         (end (if (string-match "\\`[].,!?:;…)}»”]+" after) (match-end 0) 0)))
    (gnosis-backlinks--fit (gnosis-backlinks--text (substring before 0 start)) label
                           (gnosis-backlinks--text (substring after end)) width
                           (substring before start) (substring after 0 end))))

(defun gnosis-backlinks--context (link width)
  "Read bounded context around LINK, including wrapped descriptions."
  (save-restriction
    (narrow-to-region (max (point-min) (- (car link) 512)) (min (point-max) (+ (cdr link) 2048)))
    (goto-char (cdr link))
    (if-let* ((span (org-in-regexp org-link-any-re 4 t)))
        (let* ((label (string-clean-whitespace (or (match-string-no-properties 3) "Link")))
               (before (buffer-substring-no-properties (pos-bol) (car span)))
               (after (progn (goto-char (cdr span)) (buffer-substring-no-properties (point) (pos-eol)))))
          (cond ((string-match-p "\\`\\*+ " before) "heading")
                ((string-match-p "\\`[ \t]*:[^ \t:]+:" before)
                 (concat "property · " (gnosis-backlinks--fit "" label "" (max 1 (- width 11)))))
                (t (gnosis-backlinks--sentence before label after width))))
      "Citation unavailable")))

(defun gnosis-backlinks--parent-p (id key)
  "Is the implicit parent of ID one of the requested destinations?"
  (when-let* ((pos (org-find-entry-with-id id)))
    (goto-char pos)
    (unless (org-before-first-heading-p)
      (unless (org-up-heading-safe) (goto-char (point-min)))
      (when-let* ((parent (gnosis-org-get-id)))
        (member (romacs-link-node-key parent) (ensure-list key))))))

(defun gnosis-backlinks--line (id key width)
  "Describe the citation in source ID, distinguishing removed and implicit links."
  (if-let* ((pos (gnosis-backlinks--position id key)))
      (gnosis-backlinks--context pos width)
    (if (and (stringp id) (gnosis-backlinks--parent-p id key)) "Parent heading" "link removed")))

(defconst gnosis-backlinks--preview-limit (* 128 1024)
  "Skip whole-note Org parsing above this size for a visible row.")

(defun gnosis-backlinks--excerpt (row key &optional room)
  "Read only this visible ROW for KEY, preferring live text, within ROOM columns."
  (pcase-let ((`(,id ,_ ,file . ,_) row) (width (or room 60)))
    (if (integerp id)
        (if (equal id (gnosis-card-question)) ""
          (with-temp-buffer
            (pcase-let ((`(,prompt ,extra)
                         (car (gnosis-sqlite-select
                               gnosis-db "SELECT keimenon, parathema FROM themata LEFT JOIN extras USING(id) WHERE id=?"
                               (list id)))))
              (insert (gnosis-cloze-remove-tags (or prompt "")) "\n"
                      (gnosis-cloze-remove-tags (or extra ""))))
            (gnosis-backlinks--line id key width)))
      (let* ((path (expand-file-name file gnosis-nodes-dir))
             (live (get-file-buffer path)))
        (cond (live (with-current-buffer live
                      (org-with-wide-buffer
                       (if (> (buffer-size) gnosis-backlinks--preview-limit) ""
                         (gnosis-backlinks--line id key width)))))
              ((string-suffix-p ".gpg" path) "Encrypted note")
              ((not (file-readable-p path)) "Note unavailable")
              ((> (file-attribute-size (file-attributes path)) gnosis-backlinks--preview-limit) "")
              (t (with-temp-buffer
                   (insert-file-contents path)
                   (let ((org-element-use-cache nil))
                     (delay-mode-hooks (org-mode))
                     (gnosis-backlinks--line id key width)))))))))

(defun gnosis-backlinks--annotation (row key width gap)
  "Leave GAP before ROW's context and emphasize the words citing KEY within WIDTH."
  (let* ((text (condition-case nil (gnosis-backlinks--excerpt row key width)
                 (file-error "Note unavailable")))
         (line (concat (make-string gap ?\s) (truncate-string-to-width text width nil nil "…"))))
    (add-face-text-property 0 (length line) 'romacs-ui-muted t line)
    line))

(defun gnosis-backlinks--words (text width)
  "Keep the start of TEXT in WIDTH columns, stopping at a word boundary."
  (if (<= (string-width text) width) text
    (let* ((head (romacs-truncate-head text (max 0 (1- width))))
           (last (unless (eq (aref text (length head)) ?\s)
                   (string-match " [^ ]*\\'" head))))
      (concat (string-trim-right (substring head 0 last)) "…"))))

(defun gnosis-backlinks--shorten (text width)
  "Fit the first highlighted word and as many leading words of TEXT as possible."
  (let* ((match (and (> (string-width text) width) (text-property-not-all 0 (length text) 'face nil text)))
         (head (gnosis-backlinks--words text width)))
    (if (or (not match) (< match (1- (length head)))) head
      (let* ((start (or (string-match "[^ ]*\\'" (substring text 0 match)) match))
             (end (or (string-search " " text match) (length text)))
             (word (substring text start end))
             (part (if (< (string-width word) width) word
                     (romacs-truncate-head (substring text match) (1- width))))
             (room (- width (string-width part) 1))
             (prefix (and (> room 0) (romacs-truncate-head text room)))
             (cut (and prefix (string-match " [^ ]*\\'" (substring text 0 (1+ (length prefix)))))))
        (concat (and cut (substring text 0 cut)) "…" part)))))

(defun gnosis-backlinks--title (name row width)
  "Show NAME within WIDTH, separating a heading from its ancestors in ROW."
  (if-let* ((cuts (nth 3 row)))
      (let* ((child (substring name (1+ (car cuts))))
             (space (- width (string-width child) 3))
             (parent (substring name 0 (car cuts))))
        (dolist (cut (cdr cuts))
          (setq parent (concat (substring parent 0 cut) " › " (substring parent (1+ cut)))))
        (if (< width 13) (gnosis-backlinks--shorten child width)
          (when (< space (min (string-width parent) 5)) (setq space (max 5 (ceiling width 3))))
          (when (and (cdr cuts) (> (string-width parent) space))
            (setq parent (substring name (1+ (cadr cuts)) (car cuts))))
          (let* ((number (string-match "[0-9]+\\'" parent))
                 (room (if number (min (- width 4) (max space (1+ (* 2 (- (length parent) number))))) space))
                 (prefix (concat (if number (romacs-truncate-middle parent room)
                                   (gnosis-backlinks--shorten parent room)) " › ")))
            (add-face-text-property 0 (length prefix) 'romacs-ui-muted t prefix)
            (concat prefix (gnosis-backlinks--shorten child (- width (string-width prefix)))))))
    (gnosis-backlinks--shorten name width)))

(defun gnosis-backlinks--order (name)
  "Fold NAME for word order, sorting embedded numbers by digit count first."
  (replace-regexp-in-string "[0-9]+" (lambda (n) (format "%08d%s" (length n) n))
                            (library-query-fold name) t t))

(defun gnosis-backlinks--room ()
  "Estimate usable text columns before the floating panel is first laid out."
  (let* ((frame (frame-width))
         (fraction (bound-and-true-p romacs-complete-center-width)))
    (max 12 (min (- frame 3) (if fraction (1- (max 60 (floor (* frame fraction)))) 99)))))

(defun gnosis-backlinks--width (names rows room gap)
  "Use spare columns in ROOM to fit a whole title, keeping GAP and context."
  (let ((cap (/ room 2)))
    (min (max 8 (- room gap (min 25 (/ room 2))))
         (cl-loop for name in names for row in rows
                  for width = (+ (string-width name) (* 2 (length (nth 3 row))))
                  maximize (if (<= width (+ cap 3)) width cap)))))

(defun gnosis-backlinks--read (rows key title)
  "Read one of ROWS citing KEY, keeping the columns fixed while filtering."
  (let* ((lookup (make-hash-table :test #'equal))
         (lines (make-hash-table :test #'equal))
         (order (make-hash-table :test #'equal))
         (names (mapcar #'car (gnosis-nodes--completion-candidates rows)))
         (room (gnosis-backlinks--room))
         (gap (if (< room 40) 1 2))
         (width (gnosis-backlinks--width names rows room gap))
         (by-title (lambda (items)
                     (sort items :key (lambda (name) (gethash name order)) :lessp #'string<))))
    (cl-mapc (lambda (name row)
               (puthash name row lookup)
               (puthash name (concat (if (integerp (car row)) "1 " "0 ") (gnosis-backlinks--order name)) order))
             names rows)
    ;; Category defaults retain title order after fuzzy matching.
    (let* ((completion-category-defaults
            (cons `(gnosis-backlink (display-sort-function . ,by-title)
                                    (cycle-sort-function . ,by-title))
                  completion-category-defaults))
           (completion-extra-properties
            (list :category 'gnosis-backlink
                  :group-function
                  (lambda (name transform)
                    (let ((row (gethash name lookup)))
                      (if transform
                          (truncate-string-to-width (gnosis-backlinks--title name row width) width nil ?\s)
                        (if (integerp (car row)) "Cards" "Notes"))))
                  :annotation-function
                  (lambda (name)
                    (or (gethash name lines)
                        (puthash name (gnosis-backlinks--annotation (gethash name lookup) key (- room width gap) gap)
                                 lines)))))
           (subject (string-clean-whitespace (or title "")))
           (prompt (format "Links to %s: " (truncate-string-to-width
                                           (if (string-empty-p subject) "this item" subject)
                                           (max 4 (- room 21)) nil nil "…")))
           (choice (funcall gnosis-nodes-completing-read-func prompt names)))
      (or (gethash choice lookup) (user-error "No backlink selected")))))

(defun gnosis-backlinks (key &optional title)
  "Visit a note or read-only card citing index KEY or any key naming TITLE."
  (if-let* ((collection (gnosis-card-collection t))
            (rows (progn (gnosis-nodes-refresh) (gnosis-backlinks--rows key))))
      (let ((id (car (gnosis-backlinks--read rows key title))))
        (org-mark-ring-push)
        (if (integerp id)
            (gnosis-card-open (number-to-string id))
          (gnosis-nodes-visit id (or (gnosis-nodes-path id) (user-error "Note moved or removed"))))
        (when-let* ((pos (gnosis-backlinks--position id key)))
          (goto-char (cdr pos))
          (org-fold-show-context 'link-search))
        id)
    (message "No backlinks found")))

(provide 'gnosis-backlinks)
;;; gnosis-backlinks.el ends here
