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
(require 'romacs-manuals-read)

(declare-function info-initialize "info" ())
(declare-function romacs-tutorial "romacs-tutorial" (&optional restart))
(defvar Info-directory-list)
(defvar Info-additional-directory-list)
(defvar Man-notify-method)

(defconst romacs-manuals--groups
  '((romacs "Romacs" romacs) (guides "Guides" info) (commands "Commands" term)
    (administration "Administration" process) (formats "File formats" text) (concepts "Concepts" help)
    (more-guides "More guides" info t) (chapters "Guide chapters" tag t) (programming "Programming" data t))
  "The groups in order: (GROUP TITLE ICON QUIET).
A QUIET one lists its manuals only when filtered.")

(defface romacs-manuals-heading '((t :inherit (romacs-ui-mark-accent romacs-ui-section-heading)))
  "The title of a group of manuals.")

(defface romacs-manuals-count '((t :inherit romacs-ui-muted))
  "How many manuals a group has, and the title of one that lists none.")

(defvar romacs-manuals--installed nil
  "The system's manuals as last read, what `romacs-manuals-read' returned.")
(defvar romacs-manuals--reading nil "What reads the system's manuals now, or nil.")
(defvar romacs-manuals--error nil "Why they could not be read, or nil.")
(defvar-local romacs-manuals--shown [] "The list's rows, as last filtered.")
(defvar-local romacs-manuals--found 0 "How many manuals there are, or match the filter.")

;;;; Romacs's own

(defun romacs-manuals--romacs ()
  "The tutorial and the Romacs manual's main sections, as rows."
  (let* ((text (romacs-manual--text)) (sections (romacs-manual--sections text)) (start 0) rows)
    (while (string-match "^\\* \\(.+\\)$" text start)
      (let ((title (match-string 1 text)))
        (setq start (match-end 0))
        (push (romacs-manuals-read-row 'romacs title title nil (romacs-manuals--about (cdr (assoc title sections)))) rows)))
    (vconcat (list (romacs-manuals-read-row 'romacs nil "Tutorial" nil "Learn the everyday keys by using them"))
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
    (vector (list 'heading name) nil nil
            (unless shown (romacs-key-hints '((romacs-list-rows-filter . "to list")) 'romacs-ui-muted))
            (concat (propertize title 'face (if shown 'romacs-manuals-heading 'romacs-manuals-count)) "  "
                    (propertize (romacs-manuals--count count) 'face 'romacs-manuals-count))
            ;; Bold, a glyph is wider than its place.
            (romacs-icon icon (if shown 'romacs-ui-mark-accent 'romacs-manuals-count)))))

(defun romacs-manuals--part (group rows filter)
  "GROUP's part of a list filtered by FILTER, or nil: (RANK SHOWN . LINES).
ROWS are all its manuals, RANK the place of its best tier, SHOWN whether
the LINES after its heading's are listed."
  (let* ((tiers (and filter (romacs-manuals--tiers rows filter)))
         (found (if filter (apply #'append tiers) (append rows nil)))
         (shown (or filter (not (nth 3 group)))))
    (when found
      `(,(or (cl-position-if #'identity tiers) 0) ,shown
        ,(romacs-manuals--heading group (length found) shown) ,@(and shown found)))))

(defun romacs-manuals--rows (manuals filter)
  "The list's rows for MANUALS, (GROUP . ROWS) each, matching FILTER or nil.
Groups keep their order, but one that has what FILTER names comes first."
  (let ((parts (cl-loop for group in romacs-manuals--groups
                        for part = (romacs-manuals--part group (cdr (assq (car group) manuals)) filter)
                        when part collect part)))
    (vconcat (cl-loop for before = nil then part
                      for part in (sort parts :key #'car)
                      ;; Headings alone stand together.
                      when (and before (or (cadr before) (cadr part)))
                      collect (vector (list 'gap (caddr part)) nil nil nil nil nil)
                      append (cddr part)))))

(defun romacs-manuals--source (manuals)
  "The source of the list's rows for MANUALS."
  (let (filter rows)
    (romacs-rows-source
     (lambda (view anchor n land)
       (unless (and rows (equal filter (plist-get view :filter)))
         (setq filter (plist-get view :filter)
               romacs-manuals--shown (romacs-manuals--rows manuals filter)
               romacs-manuals--found (if filter (seq-count #'romacs-manuals--stop-p romacs-manuals--shown)
                                       (cl-loop for (_ . rows) in manuals sum (length rows)))
               rows (romacs-rows-sequence romacs-manuals--shown)))
       (romacs-rows-ask rows nil anchor n land))
     :filters t :current #'always :key (lambda (_row first n) (+ first n)))))

;;;; Reading the system's

(defun romacs-manuals--show (&optional keep)
  "Show the manuals there are in the current list.
With KEEP, its filter and each window's row stay."
  (romacs-manuals--fit)
  (romacs-list-rows-show
   (romacs-manuals--source (cons (cons 'romacs (romacs-manuals--romacs)) (cdr romacs-manuals--installed)))
   (and keep (list :filter (romacs-list-rows-filter-text))) keep))

(defun romacs-manuals--came (job)
  "JOB has read the system's manuals: show them."
  (unwind-protect
      (condition-case err
          (let ((manuals (isolate-await job)))
            (setq romacs-manuals--error nil)
            ;; Frozen, tens of thousands of rows are shown as they came.
            (when manuals
              (setq romacs-manuals--installed manuals)
              (when-let* ((buffer (get-buffer "*Manuals*")))
                (with-current-buffer buffer (romacs-manuals--show t)))))
        (error (setq romacs-manuals--error (error-message-string err))))
    ;; A quit too leaves it to be read again.
    (setq romacs-manuals--reading nil)
    (force-mode-line-update t)))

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
    ;; Another way to show a page is for one asked for elsewhere.
    (`(man ,page ,_) (let ((Man-notify-method 'friendly)) (man page)))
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
    (recenter 1)))

(defun romacs-manuals--stop-p (row)
  "Whether ROW is a manual, not a heading or the gap before it."
  (not (memq (car (aref row 0)) '(heading gap))))

(defun romacs-manuals--fit ()
  "Set the list's columns for its width."
  (setq romacs-list-rows-columns
        `(("" 5 2) ("Manual" 4 ,(max 20 (min 32 (/ (romacs-list-columns (current-buffer)) 3)))) ("About" 3 fill))))

(defun romacs-manuals--redraw (&rest _)
  "Draw the list again, as after its width changed."
  (romacs-manuals--fit)
  (romacs-list-rows-redraw))

(defun romacs-manuals--empty ()
  "What the list says when it has no row."
  (propertize "  No manual matches the filter." 'face 'shadow))

(defun romacs-manuals--said ()
  "How many manuals there are, or the filter and how many it found."
  (let ((count (romacs-manuals--count romacs-manuals--found)))
    (if-let* ((filter (romacs-list-rows-filter-text)))
        (concat (propertize (concat "/" (string-replace "%" "%%" filter)) 'face 'romacs-manuals-heading) "  "
                (propertize (concat count " found") 'face 'bold))
      (propertize (concat count " manuals") 'face 'bold))))

(defun romacs-manuals--header ()
  "The header line: what goes on, then hints in what is left."
  (romacs-key-hints-after
   (concat " "
           (cond (romacs-manuals--error (propertize (string-replace "%" "%%" romacs-manuals--error) 'face 'error))
                 (romacs-manuals--installed
                  (romacs-manuals--said))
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
  (setq-local romacs-list-redraw-function #'romacs-manuals--redraw
              romacs-list-filter-lighter-function #'ignore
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
