;;; romacs-agent-board-project.el --- Projects on the agent board  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Tell the board's projects apart: each shown project keeps one hue while
;; the board lives, its rows carry that face, the header counts its
;; sessions in it, and the board can show one project alone.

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

(defun romacs-agent-board--with-hues (rows)
  "Return ROWS, those of a project carrying its face as :hue.
A project keeps its hue while the board lives, wherever its rows move."
  (setq romacs-agent-board--project-hues
        (romacs-ui-hue-assign (delete-dups (delq nil (mapcar (lambda (row) (plist-get row :cwd)) rows)))
                              romacs-agent-board--project-hues romacs-agent-board-project-hues))
  (mapcar (lambda (row)
            (if-let* ((hue (gethash (plist-get row :cwd) romacs-agent-board--project-hues)))
                (append row (list :hue hue))
              row))
          rows))

(defun romacs-agent-board--project-counts (rows)
  "The projects of ROWS as (LABEL HUE COUNT), the busiest first."
  (let ((counts (make-hash-table :test #'equal)) (order nil))
    (dolist (row rows)
      (when-let* ((cwd (plist-get row :cwd)))
        (let ((entry (or (gethash cwd counts)
                         (car (push (puthash cwd (list (plist-get row :project) (plist-get row :hue) 0) counts)
                                    order)))))
          (cl-incf (nth 2 entry)))))
    (sort (nreverse order) (lambda (a b) (> (nth 2 a) (nth 2 b))))))

(defun romacs-agent-board--project-chips (rows room)
  "Each project of ROWS in its hue with its count, as many as fit ROOM columns.
Empty when ROWS are all one project's, which the total counts already."
  (let* ((projects (romacs-agent-board--project-counts rows))
         (used 0)
         (chips (and (cdr projects)
                     (cl-loop for (label hue count) in projects
                              for chip = (concat (propertize label 'face hue) " "
                                                 (propertize (number-to-string count) 'face 'romacs-popup-also))
                              do (cl-incf used (+ 2 (string-width chip)))
                              while (<= used room) collect chip))))
    (concat (string-join chips "  ")
            (if (and chips (nthcdr (length chips) projects)) (propertize " …" 'face 'romacs-popup-also) ""))))

(defun romacs-agent-board--project-heading (rows)
  "The narrowed project of ROWS, in its hue, or the empty string."
  (if-let* ((cwd romacs-agent-board--project))
      (propertize (or (plist-get (cl-find cwd rows :key (lambda (row) (plist-get row :cwd)) :test #'equal) :project)
                      (file-name-nondirectory cwd))
                  'face (gethash cwd romacs-agent-board--project-hues) 'help-echo cwd)
    ""))

(provide 'romacs-agent-board-project)
;;; romacs-agent-board-project.el ends here
