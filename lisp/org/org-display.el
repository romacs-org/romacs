;;; org-display.el --- Org document and agenda display  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'face-remap)
(require 'romacs-ui-faces)

(defvar org-hide-emphasis-markers)
(defvar org-agenda-prefix-format)
(defvar org-display-agenda-functions nil
  "What presents the current agenda, or with nil shows it as Org made it.
A library that has a part in it adds its function as it loads.")
(defvar-local org-display--active nil)
(defvar-local org-display--hide-markers nil)
(defvar-local org-display--wraps nil
  "Non-nil when `visual-wrap-prefix-mode' is on because of us.")
(defvar org-list-item-mark-re)
(defvar visual-wrap-line-prefix-function)
(declare-function org-item-re "org-list" ())
(declare-function org-display-headings-mark "org-display-headings" (stars))

(defun org-display--set (option value)
  (set-default option value)
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (derived-mode-p 'org-mode 'org-agenda-mode)
        (org-display-refresh)))))

(defcustom org-presentation nil
  "Use the built-in Org document and agenda presentation.
Romacs enables this by default in interactive sessions.  Set it to
nil to supply your own appearance.  Use \\[org-display-refresh] to
apply a local change in an existing buffer."
  :group 'org-appearance
  :type 'boolean
  :initialize #'custom-initialize-default
  :set #'org-display--set
  :safe #'booleanp)

(defcustom org-presentation-rows t
  "Show each agenda entry in one line that fits its window.
It has when the entry is, a mark for its state (`org-presentation-rows-glyphs'),
its heading, and at the right edge its priority, tags and file.  Only the
look is another: the text stays as Org made it.  The tags are the entry's
own, and inherited ones as well with `org-agenda-show-inherited-tags' set to
`always'.  Entries in a prefix format of your own (`org-agenda-prefix-format')
keep that, and with leaders, a keyword format or category icons of your own
\(as `org-agenda-deadline-leaders') there are no rows.  Without
`org-presentation' this does nothing."
  :group 'org-appearance
  :type 'boolean
  :initialize #'custom-initialize-default
  :set #'org-display--set
  :safe #'booleanp)

(defun org-presentation-default-prefix (view)
  "The prefix format that Org itself has for the entries of the agenda VIEW."
  (alist-get view (eval (car (get 'org-agenda-prefix-format 'standard-value)) t)))

(defun org-presentation-standard-p ()
  "Whether an entry's words are Org's own, which are what a row says."
  (seq-every-p (lambda (option) (or (not (boundp option)) (equal (symbol-value option) (eval (car (get option 'standard-value)) t))))
               '(org-agenda-scheduled-leaders org-agenda-deadline-leaders org-agenda-timerange-leaders org-agenda-inactive-leader
                 org-agenda-todo-keyword-format org-agenda-category-icon-alist)))

(defun org-presentation-rows-p (view)
  "Whether the entries of the agenda VIEW are shown as rows."
  (and org-presentation org-presentation-rows (not noninteractive) (org-presentation-standard-p) (listp org-agenda-prefix-format)
       (equal (alist-get view org-agenda-prefix-format) (org-presentation-default-prefix view))))

(defun org-presentation--local-faces ()
  "Make inherited face entries private before remapping them in place."
  (when-let* ((shared (default-value 'face-remapping-alist)))
    (setq-local face-remapping-alist
                (mapcar (lambda (entry) (if (memq entry shared) (romacs-faces-copy-remapping entry) entry))
                        face-remapping-alist))))

(defun org-display--line-mark ()
  "What the line at point shows before its text, or nil.
That is a heading's marker, an item's bullet and checkbox, or the space a
line is indented by."
  (let ((case-fold-search nil))
    (cond ((looking-at "\\*+ +") (org-display-headings-mark (match-string 0)))
          ((and (not (get-text-property (point) 'src-block))
                (looking-at-p (org-item-re)) (looking-at org-list-item-mark-re))
           ;; A quotation's box moves all its rows in alike, and is no part
           ;; of the mark.
           (org-display--bare-text (buffer-substring (point) (match-end 0))))
          ((looking-at "[ \t]+") (match-string-no-properties 0)))))

(defun org-display--wrap (on)
  "Hang the later rows of a wrapped line under its text when ON.
Leave `visual-wrap-prefix-mode' alone where the user has it on.  A Font Lock
worker shows nothing: how wide a mark is, only the session can tell."
  (setq-local visual-wrap-line-prefix-function (and on #'org-display--line-mark))
  (cond ((not on) (when org-display--wraps (visual-wrap-prefix-mode -1))
         (setq org-display--wraps nil))
        ((and (isolate-main-p) (not (bound-and-true-p visual-wrap-prefix-mode)))
         (visual-wrap-prefix-mode 1)
         (setq org-display--wraps t))))

(defun org-display--setup ()
  "Initialize the display of this Org buffer once."
  (require 'org-presentation-blocks)
  (require 'org-display-items)
  (require 'org-display-headings)
  (require 'org-table-display)
  (setq org-display--active t)
  (add-hook 'change-major-mode-hook #'org-display--teardown nil t)
  (org-presentation--local-faces)
  (unless (or (local-variable-p 'org-hide-emphasis-markers)
              (get 'org-hide-emphasis-markers 'saved-value)
              (get 'org-hide-emphasis-markers 'customized-value))
    (setq-local org-hide-emphasis-markers t)
    (setq org-display--hide-markers t))
  (org-presentation-blocks--reveal)
  (add-hook 'post-command-hook #'org-presentation-blocks--reveal nil t)
  (org-display-items--setup)
  (org-display-headings--setup)
  (org-table-display--setup)
  (org-display--wrap t)
  (add-function :filter-return (local 'filter-buffer-substring-function) #'org-display--as-text)
  (save-restriction (widen) (font-lock-flush)))

(defun org-display--bare-text (text)
  "Remove source line layout from the fresh string TEXT of a line."
  (remove-list-of-text-properties 0 (length text) '(line-prefix wrap-prefix romacs-block visual-wrap--ours) text)
  text)

(defconst org-display--marks '(org-presentation-blocks org-display-items org-display-headings)
  "The properties that tell what a note shows from what others show.
Text we give a `display' has that very value under one of these.")

(defun org-display--unmark (mark beg end &optional string)
  "Take MARK, and the `display' it says is ours, off BEG..END.
It is the current buffer's text, or STRING's."
  (while (setq beg (text-property-not-all beg end mark nil string))
    (let ((next (min (next-single-property-change beg mark string end)
                     (next-single-property-change beg 'display string end))))
      (when (eq (get-text-property beg 'display string) (get-text-property beg mark string))
        (remove-text-properties beg next '(display nil) string))
      (remove-text-properties beg next (list mark nil) string)
      (setq beg next))))

(defun org-display--as-text (string)
  "STRING as its text and not as a note shows that, itself where none did.
Taken off as a note's text is copied, for what inserts that with no yank,
and as any is yanked: a buffer that shares a note's text has it too."
  (let* ((end (length string))
         (marks (cl-loop for mark in org-display--marks
                         when (text-property-not-all 0 end mark nil string) collect mark)))
    (when marks
      (setq string (copy-sequence string))
      (dolist (mark marks) (org-display--unmark mark 0 end string)))
    string))

(add-hook 'yank-transform-functions #'org-display--as-text)

(defun org-display--clear (beg end)
  "Remove only our decorations between BEG and END."
  (org-presentation-blocks--clear beg end)
  (org-display-items--clear beg end)
  (org-display-headings--clear beg end))

(defun org-display--teardown ()
  "Release this buffer's display state, including outside narrowing."
  (remove-hook 'change-major-mode-hook #'org-display--teardown t)
  (remove-hook 'post-command-hook #'org-presentation-blocks--reveal t)
  (remove-function (local 'filter-buffer-substring-function) #'org-display--as-text)
  (setq org-display--active nil)
  (save-restriction
    (widen)
    (org-presentation-blocks--conceal)
    (org-display--wrap nil)
    (org-table-display--teardown)
    (org-display-headings--teardown)
    (org-display-items--teardown)
    (unless (and (buffer-base-buffer)
                 (buffer-local-value 'org-display--active (buffer-base-buffer)))
      (with-silent-modifications (org-display--clear (point-min) (point-max))))
    (when org-display--hide-markers
      (kill-local-variable 'org-hide-emphasis-markers)
      (setq org-display--hide-markers nil))
    (font-lock-flush)))

(defun org-display-refresh ()
  "Apply `org-presentation' in the current document or agenda."
  (interactive)
  (cond
   ((derived-mode-p 'org-agenda-mode)
    (when (or org-presentation org-display-agenda-functions)
      (require 'org-presentation-rows)
      (run-hook-with-args 'org-display-agenda-functions org-presentation)))
   ((derived-mode-p 'org-mode)
    (cond ((and org-presentation (not org-display--active)) (org-display--setup))
          ((and (not org-presentation) org-display--active) (org-display--teardown))))))

(defun org-display--finish (beg end)
  "Apply the common display rules after Org has fontified BEG to END."
  (save-excursion
    (save-match-data
      (with-silent-modifications
        (org-display-items--fontify beg end)
        (org-display-headings--fontify beg end)
        (org-table-display--fontify beg end)))))

(provide 'org-display)
;;; org-display.el ends here
