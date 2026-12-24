;;; romacs-manuals.el --- Every manual there is, in one list  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `romacs-manuals' lists what there is to read: the Romacs manual by
;; section, then the Info guides and man pages of this system, which a
;; worker reads (romacs-manuals-read.el) while the list shows.  Groups a
;; reader looks things up in rather than browses show as a heading alone
;; until the list is filtered.  Each manual opens in its own reader, in the
;; list's window, and leaving the reader comes back to the list.
;; help.el autoloads the command.

;;; Code:

(require 'cl-lib)
(require 'romacs-icons-roles)
(require 'romacs-key-hint)
(require 'romacs-list-rows)
(require 'romacs-manual)

(declare-function info-initialize "info" ())
(declare-function romacs-tutorial "romacs-tutorial" (&optional restart))
(defvar Info-directory-list)
(defvar Info-additional-directory-list)

(defconst romacs-manuals--groups
  '((romacs "Romacs" romacs) (guides "Guides" info) (commands "Commands" term)
    (administration "Administration" process) (formats "File formats" text) (concepts "Concepts" help)
    (more-guides "More guides" info t) (chapters "Guide chapters" document t) (programming "Programming" data t))
  "The groups in order: (GROUP TITLE ICON QUIET).
A QUIET one lists its manuals only when filtered.")

(defface romacs-manuals-heading '((t :inherit romacs-ui-section-heading))
  "The title of a group of manuals.")

(defface romacs-manuals-count '((t :inherit romacs-ui-row-muted))
  "How many manuals a group has.")

(defvar romacs-manuals--installed nil
  "The system's manuals as last read, what `romacs-manuals-read' returned.")
(defvar romacs-manuals--reading nil "What reads the system's manuals now, or nil.")
(defvar romacs-manuals--error nil "Why they could not be read, or nil.")
(defvar-local romacs-manuals--shown [] "The list's rows, as last filtered.")

;;;; Romacs's own

(defun romacs-manuals--romacs ()
  "The tutorial and the Romacs manual's main sections, as rows."
  (let* ((text (romacs-manual--text)) (sections (romacs-manual--sections text)) (start 0) rows)
    (while (string-match "^\\* \\(.+\\)$" text start)
      (let ((title (match-string 1 text)))
        (setq start (match-end 0))
        (push (vector (list 'romacs title title) title nil (romacs-manuals--about (cdr (assoc title sections))) nil) rows)))
    (vconcat (vector (vector '(romacs nil "Tutorial") "Tutorial" nil "Learn the everyday keys by using them" nil))
             (nreverse rows))))

(defun romacs-manuals--about (body)
  "The first sentence of BODY, a section, as plain text."
  (let ((line (replace-regexp-in-string "=\\([^=]+\\)=\\|~\\([^~ ]+\\)~" "\\1\\2" (string-replace "\n" " " body))))
    (substring line 0 (string-match-p "\\.\\(?: \\|\\'\\)" line))))

;;;; Rows

(defun romacs-manuals--tiers (rows filter)
  "Those of ROWS that match FILTER, best first: a list of four lists.
They are those named so, those whose name starts so, those whose name
has it, and the others.  A FILTER of more than a word has no best."
  (let ((found (romacs-match-rows rows filter '(1 2 3))))
    (if (not (string-match-p "\\`[[:alnum:]_.+-]+\\'" filter)) (list nil nil nil found)
      (mapcar (lambda (query) (romacs-match-rows found (string-replace "W" filter query) '(1)))
              '("^W$" "^W !^W$" "W !^W" "!W")))))

(defun romacs-manuals--count (n)
  "N with a comma between its thousands."
  (replace-regexp-in-string "\\B\\(?:[0-9]\\{3\\}\\)+\\'" ",\\&" (number-to-string n)))

(defun romacs-manuals--heading (group count shown)
  "The row of GROUP's heading, with COUNT manuals, SHOWN or not."
  (pcase-let ((`(,name ,title ,icon . ,_) group))
    (vector (list 'heading name)
            (concat (propertize title 'face 'romacs-manuals-heading) "  "
                    (propertize (romacs-manuals--count count) 'face 'romacs-manuals-count))
            nil (unless shown "Listed when you filter")
            (romacs-icon icon))))

(defun romacs-manuals--group-rows (group rows filter)
  "GROUP's part of a list filtered by FILTER, or nil: (RANK . LINES).
ROWS are all its manuals and RANK the place of its best tier."
  (let* ((tiers (and filter (romacs-manuals--tiers rows filter)))
         (found (if filter (apply #'append tiers) (append rows nil)))
         (shown (or filter (not (nth 3 group)))))
    (when found
      (cons (or (cl-position-if #'identity tiers) 0)
            `([(gap ,(car group)) nil nil nil nil]
              ,(romacs-manuals--heading group (length found) shown)
              ,@(and shown found))))))

(defun romacs-manuals--rows (manuals filter)
  "The list's rows for MANUALS, (GROUP . ROWS) each, matching FILTER or nil.
Groups keep their order, but one that has what FILTER names comes first."
  (let ((parts (cl-loop for group in romacs-manuals--groups
                        for part = (romacs-manuals--group-rows group (cdr (assq (car group) manuals)) filter)
                        when part collect part)))
    ;; The first group has no gap before it.
    (vconcat (cdr (mapcan #'cdr (sort parts :key #'car))))))

(defun romacs-manuals--source (manuals)
  "The source of the list's rows for MANUALS."
  (let (filter rows)
    (romacs-rows-source
     (lambda (view anchor n land)
       (unless (and rows (equal filter (plist-get view :filter)))
         (setq filter (plist-get view :filter)
               romacs-manuals--shown (romacs-manuals--rows manuals filter)
               rows (romacs-rows-sequence romacs-manuals--shown)))
       (romacs-rows-ask rows nil anchor n land))
     :filters t :current #'always :key (lambda (_row first n) (+ first n)))))

;;;; Reading the system's

(defun romacs-manuals--show (&optional keep)
  "Show the manuals there are in the current list.
With KEEP, its filter and each window's row stay."
  (romacs-list-rows-show
   (romacs-manuals--source (cons (cons 'romacs (romacs-manuals--romacs)) (cdr romacs-manuals--installed)))
   (and keep (list :filter (romacs-list-rows-filter-text))) keep))

(defun romacs-manuals--came (job)
  "JOB has read the system's manuals: show them."
  (condition-case err
      (let ((manuals (isolate-await job)))
        (setq romacs-manuals--error nil)
        ;; Frozen, tens of thousands of rows are shown as they came.
        (when manuals
          (setq romacs-manuals--installed manuals)
          (when-let* ((buffer (get-buffer "*Manuals*")))
            (with-current-buffer buffer (romacs-manuals--show t)))))
    (error (setq romacs-manuals--error (error-message-string err))))
  (setq romacs-manuals--reading nil)
  (force-mode-line-update t))

(defun romacs-manuals-refresh ()
  "Read again which manuals the system has."
  (interactive nil romacs-manuals-mode)
  (unless romacs-manuals--reading
    (require 'info)
    (info-initialize)
    (setq romacs-manuals--reading
          (isolate-spawn 'romacs-manuals-read (append Info-directory-list Info-additional-directory-list)
                         (or (bound-and-true-p manual-program) "man")
                         (car romacs-manuals--installed) :require '(romacs-manuals-read)))
    (isolate-on-done romacs-manuals--reading #'romacs-manuals--came)))

;;;; Commands

(defun romacs-manuals--open (id)
  "Open the manual ID names in its reader."
  (pcase id
    (`(romacs nil ,_) (romacs-tutorial))
    (`(romacs ,section ,_) (romacs-manual section))
    (`(info ,node ,_) (info node))
    (`(man ,page ,_) (man page))
    (_ (user-error "No manual on this line"))))

(defun romacs-manuals-open (&optional event)
  "Read the manual at point, or at mouse EVENT, in this window."
  (interactive (list last-nonmenu-event) romacs-manuals-mode)
  (when (mouse-event-p event) (posn-set-point (event-end event)))
  (let ((display-buffer-overriding-action '(display-buffer-same-window (inhibit-same-window . nil))))
    (romacs-manuals--open (plist-get (romacs-list-row) :id))))

;;;; The view

(defun romacs-manuals--firsts ()
  "The places in the list's rows of each group's first manual."
  (cl-loop for row across romacs-manuals--shown for place from 0
           for after = nil then heading
           for heading = (eq (car (aref row 0)) 'heading)
           when (and after (romacs-manuals--stop-p row)) collect place))

(defun romacs-manuals-next-group ()
  "Move to the first manual of the next group."
  (interactive nil romacs-manuals-mode)
  (romacs-manuals--to-group #'>))

(defun romacs-manuals-previous-group ()
  "Move to the first manual of this group, or of the one before."
  (interactive nil romacs-manuals-mode)
  (romacs-manuals--to-group #'<))

(defun romacs-manuals--to-group (after)
  "Move to the nearest group's first manual whose place is AFTER point's."
  (let* ((here (or (cl-position (plist-get (romacs-list-row) :cells) romacs-manuals--shown :test #'eq) 0))
         (places (seq-filter (lambda (place) (funcall after place here)) (romacs-manuals--firsts)))
         (place (if (eq after #'<) (car (last places)) (car places))))
    (unless place (user-error "No more groups"))
    (romacs-list-rows-find (aref (aref romacs-manuals--shown place) 0) place)
    ;; Its heading shows above it.
    (recenter 2)))

(defun romacs-manuals--stop-p (row)
  "Whether ROW is a manual, not a heading or the gap before it."
  (not (memq (car (aref row 0)) '(heading gap))))

(defun romacs-manuals--empty ()
  "What the list says when it has no row."
  (propertize "  No manual matches the filter." 'face 'shadow))

(defun romacs-manuals--said ()
  "How many manuals there are, and when filtered how many match."
  (let ((all (cl-loop for (_ . rows) in (cdr romacs-manuals--installed) sum (length rows))))
    (concat (and (romacs-list-rows-filter-text)
                 (concat (romacs-manuals--count (seq-count #'romacs-manuals--stop-p romacs-manuals--shown)) " of "))
            (romacs-manuals--count all) " manuals")))

(defun romacs-manuals--header ()
  "The header line: what goes on, then hints in what is left."
  (romacs-key-hints-after
   (concat " "
           (cond (romacs-manuals--error (propertize (string-replace "%" "%%" romacs-manuals--error) 'face 'error))
                 (romacs-manuals--installed
                  (propertize (romacs-manuals--said) 'face 'bold))
                 (t (propertize "Looking for installed manuals..." 'face 'shadow)))
           "   ")
   '((romacs-manuals-open . "read") (romacs-list-rows-filter . "filter") (romacs-manuals-next-group . "next group")
     (romacs-manuals-refresh . "refresh") (quit-window . "quit"))
   'shadow))

(defvar-keymap romacs-manuals-mode-map
  :doc "Keys of the list of manuals, besides a list's."
  :parent romacs-list-rows-mode-map
  "RET" #'romacs-manuals-open
  "<mouse-2>" #'romacs-manuals-open
  "<follow-link>" 'mouse-face
  "TAB" #'romacs-manuals-next-group
  "<backtab>" #'romacs-manuals-previous-group
  "g" #'romacs-manuals-refresh)

(define-derived-mode romacs-manuals-mode romacs-list-rows-mode "Manuals"
  "Every manual there is to read: Romacs's, guides and man pages.
\\{romacs-manuals-mode-map}"
  :interactive nil
  (setq-local romacs-list-rows-columns '(("" 4 2) ("Manual" 1 28) ("In" 2 10 :face romacs-ui-row-muted)
                                         ("About" 3 fill :face romacs-ui-muted))
              romacs-list-stop-function #'romacs-manuals--stop-p
              romacs-list-empty-function #'romacs-manuals--empty
              header-line-format '((:eval (romacs-manuals--header)))))

(defun romacs-manuals ()
  "List every manual: Romacs's, and this system's guides and man pages."
  (interactive)
  (pop-to-buffer-same-window (get-buffer-create "*Manuals*"))
  (romacs-manuals-mode)
  (romacs-manuals--show)
  (romacs-manuals-refresh))

(provide 'romacs-manuals)
;;; romacs-manuals.el ends here
