;;; romacs-agent-board-project.el --- Projects on the agent board  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The board's sections: first the threads that need the user, whatever
;; their project, then each project under its own heading.  A project shows
;; what goes on in it and the newest of what ended, the rest in one row to
;; open.  A heading is a row as any other: it keeps its place, folds its
;; project and stands for it to the board's commands.  All of it is data
;; made from the board's flat rows; romacs-agent-board-row.el draws it.

;;; Code:
(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'romacs-agent-status)
(require 'romacs-agent-index)
(require 'romacs-agent-project)

(defcustom romacs-agent-board-finished-limit 3
  "Finished threads a project on the board shows before it folds the rest.
Nil shows every one."
  :type '(choice (const :tag "All" nil) natnum)
  :group 'romacs-agent)

(defvar-local romacs-agent-board--project nil
  "The only project shown, as (DIRECTORY LABEL . CWDS), or nil for all:
its abbreviated directory, its name and every directory its sessions
recorded, which the abbreviation may not expand back to.")

(defvar-local romacs-agent-board--folds nil
  "Sections the user folded or opened, as (SECTION . `closed' or `open').")

(defconst romacs-agent-board--over-keys '(completed idle ended detached)
  "Displayed states of a turn that is over.")

;;; One project alone

(defun romacs-agent-board--recorded (row)
  "The directory ROW's session recorded, or a heading's first one did."
  (or (plist-get row :recorded)
      (when-let* ((summary (plist-get row :summary))) (romacs-agent-summary-cwd summary))
      (plist-get (plist-get row :item) :cwd)))

(defun romacs-agent-board--directories (recorded)
  "Every directory a session of RECORDED's project recorded, RECORDED first."
  (let ((home (romacs-agent-project-home recorded)))
    (seq-uniq
     (cons recorded
           (ignore-error romacs-agent-store-unread
             (cl-loop for (cwd) in (romacs-agent-index-directories)
                      when (equal (romacs-agent-project-home cwd) home) collect cwd))))))

(defun romacs-agent-board--project-of (row)
  "ROW's project to show alone (`romacs-agent-board--project')."
  (when-let* ((directory (plist-get row :cwd)))
    (cl-list* directory (plist-get row :project)
              (romacs-agent-board--directories (or (romacs-agent-board--recorded row) (expand-file-name directory))))))

;;; Sections

(defun romacs-agent-board--counts (rows)
  "How many of ROWS work, are at their limit and ended, as (WORKING LIMITED DONE)."
  (mapcar (lambda (keys) (cl-count-if (lambda (row) (memq (plist-get row :key) keys)) rows))
          (list romacs-agent-ui--live-keys '(limited) romacs-agent-board--over-keys)))

(defun romacs-agent-board--asks (rows)
  "How many of ROWS wait for the user, failed and ended, as (WAITING FAILED DONE)."
  (let ((keys (mapcar #'romacs-agent-board--row-priority rows)))
    (mapcar (lambda (group) (cl-count-if (lambda (key) (memq key group)) keys))
            '((approval question) (failed unstarted) (completed)))))

(defun romacs-agent-board--folded (section rows fold keep)
  "ROWS of SECTION, those that ended past the limit in one row at the end.
FOLD `open' shows them all; the row KEEP, by its id, never goes."
  (let* ((over-p (lambda (row) (memq (plist-get row :key) romacs-agent-board--over-keys)))
         (over (cl-count-if over-p rows)) (limit (or romacs-agent-board-finished-limit over)) (at 0) (hidden nil))
    ;; A row that says one more is there takes the place of that one.
    (if (<= over (1+ limit)) rows
      (append (cl-loop for row in rows
                       if (and (funcall over-p row) (> (cl-incf at) limit) (not (eq fold 'open))
                               (not (equal (plist-get row :id) keep)))
                       do (push row hidden)
                       else collect row)
              (list (list :kind 'fold :id (cons 'fold section) :section section :count (length hidden)
                          ;; As many as its line can name.
                          :hidden (seq-take (reverse hidden) 4)
                          :recorded (romacs-agent-board--recorded (car rows)) :cwd (plist-get (car rows) :cwd) :project (plist-get (car rows) :project)))))))

(defun romacs-agent-board--section (section rows folds keep)
  "SECTION's heading, then its ROWS as FOLDS and KEEP have them."
  (let* ((fold (cdr (assoc section folds)))
         (project (unless (eq section 'needs) (car rows))))
    (cons (list :kind 'section :id (cons 'section section) :section section :closed (eq fold 'closed)
                :recorded (and project (romacs-agent-board--recorded project))
                :cwd (plist-get project :cwd) :project (plist-get project :project)
                :counts (and project (romacs-agent-board--counts rows))
                :asks (unless project (romacs-agent-board--asks rows)))
          (unless (eq fold 'closed)
            (if project (romacs-agent-board--folded section rows fold keep) rows)))))

(defun romacs-agent-board--arranged (rows sections folds keep)
  "ROWS, each naming its :section, under headings in the order of SECTIONS,
the first of them marked so.
FOLDS are `romacs-agent-board--folds'; KEEP is the id of the row at point."
  (let* ((of (make-hash-table :test #'equal))
         (shown (progn (dolist (row rows) (push row (gethash (plist-get row :section) of)))
                       (cl-loop for section in sections
                                for its = (nreverse (gethash section of))
                                when its append (romacs-agent-board--section section its folds keep)))))
    (when shown (cons (append (car shown) '(:first t)) (cdr shown)))))

(provide 'romacs-agent-board-project)
;;; romacs-agent-board-project.el ends here
