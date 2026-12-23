;;; romacs-agent-board-project.el --- Projects on the agent board  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Tell the board's projects apart: each shown project keeps one hue while
;; the board lives, its rows carry that face, the header counts its
;; active sessions in it, and the board can show one project alone.

;;; Code:
(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'romacs-ui)

(defconst romacs-agent-board-project-hues (substring romacs-ui-hue-faces 2)
  "The hues projects take: all but the first two, a red near an error's
and an amber near what waits for the user.")

(defvar-local romacs-agent-board--project-hues nil
  "Each project directory this board has shown and its hue's face.")

(defvar-local romacs-agent-board--project nil
  "The abbreviated directory of the only project shown, or nil for all.")

(defvar-local romacs-agent-board--project-row nil
  "The row the only project shown was chosen on, among those of the others.")

(defun romacs-agent-board--with-hues (rows)
  "Return ROWS, those of a project carrying its face as :hue.
A project keeps its hue while the board lives, wherever its rows move.
Rows of the only project shown carry :alone too: the header names it."
  (setq romacs-agent-board--project-hues
        (romacs-ui-hue-assign (delete-dups (delq nil (mapcar (lambda (row) (plist-get row :cwd)) rows)))
                              romacs-agent-board--project-hues romacs-agent-board-project-hues))
  (mapcar (lambda (row)
            (if-let* ((hue (gethash (plist-get row :cwd) romacs-agent-board--project-hues)))
                (append row (list :hue hue) (and romacs-agent-board--project '(:alone t)))
              row))
          rows))

(defun romacs-agent-board--at-rest-p (row)
  "Whether nothing goes on in ROW and nothing in it waits for the user."
  (memq (plist-get row :key) '(nil idle ended detached settled)))

(defun romacs-agent-board--project-counts (rows)
  "The projects of ROWS not at rest as (LABEL HUE COUNT), in ROWS' order.
The board puts what waits for the user first, so its projects lead."
  (let ((counts (make-hash-table :test #'equal)) (order nil))
    (dolist (row (seq-remove #'romacs-agent-board--at-rest-p rows) (nreverse order))
      (when-let* ((cwd (plist-get row :cwd)))
        (let ((entry (or (gethash cwd counts)
                         (car (push (puthash cwd (list (plist-get row :project) (plist-get row :hue) 0) counts)
                                    order)))))
          (cl-incf (nth 2 entry)))))))

(defun romacs-agent-board--project-chip (project)
  "PROJECT, one of `romacs-agent-board--project-counts', in its hue."
  (pcase-let ((`(,label ,hue ,count) project))
    (concat (propertize label 'face hue) " " (propertize (number-to-string count) 'face 'romacs-popup-also))))

(defun romacs-agent-board--project-chips (rows room)
  "The active projects of ROWS with their counts, in ROOM columns.
Those that do not fit are a `+N'.  Empty when no project fits, or when
ROWS are all one project's, which the total counts already."
  (let* ((several (cdr (delete-dups (delq nil (mapcar (lambda (row) (plist-get row :cwd)) rows)))))
         (chips (and several (mapcar #'romacs-agent-board--project-chip (romacs-agent-board--project-counts rows))))
         (left (length chips)) (used -2) (n 0) (fit 0) (more ""))
    (dolist (chip chips)
      (setq used (+ used 2 (string-width chip)) n (1+ n) left (1- left))
      (let ((rest (if (zerop left) "" (format " +%d" left))))
        (when (<= (+ used (string-width rest)) room) (setq fit n more rest))))
    (concat (string-join (take fit chips) "  ") (propertize more 'face 'romacs-popup-also))))

(defun romacs-agent-board--project-heading ()
  "The only project shown, in its hue, or the empty string.  Its label is
the one it had beside the others: alone, nothing tells it from a namesake."
  (if-let* ((cwd romacs-agent-board--project))
      (propertize (or (plist-get romacs-agent-board--project-row :project) (file-name-nondirectory cwd))
                  'face (gethash cwd romacs-agent-board--project-hues) 'help-echo cwd)
    ""))

(provide 'romacs-agent-board-project)
;;; romacs-agent-board-project.el ends here
