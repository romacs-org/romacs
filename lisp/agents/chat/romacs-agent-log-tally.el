;;; romacs-agent-log-tally.el --- What came of an agent's turn  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The files a turn's calls edited and the commits they made, taken from
;; what the calls that ended well were given and answered.
;; `romacs-agent-log-tally-rows' says them as VC does, a row each.
;; Nothing here knows a buffer.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'romacs-agent-rows)
(require 'vc-file-row)

(cl-defstruct (romacs-agent-log-tally (:constructor romacs-agent-log-tally-make) (:copier nil))
  "What came of a turn."
  (files nil :documentation "Each file edited, an entry of `vc-file-row' with its whole path, the last first.")
  (commits nil :documentation "Each commit, (ID . SUBJECT), the last first."))

(defun romacs-agent-log-tally--diff-lines (diff mark)
  "How many lines of DIFF, unified, MARK says were added or removed."
  (let ((file (make-string 3 mark)))
    (cl-count-if (lambda (line) (and (string-prefix-p (string mark) line) (not (string-prefix-p file line))))
                 (and (stringp diff) (split-string diff "\n")))))

(defun romacs-agent-log-tally--change (change)
  "CHANGE, a file of a Codex edit, as (PATH ADDED REMOVED CREATED)."
  (let ((diff (romacs-agent-rows--field change "diff")))
    (list (or (romacs-agent-rows--field change "path") "")
          (romacs-agent-log-tally--diff-lines diff ?+) (romacs-agent-log-tally--diff-lines diff ?-)
          (equal (romacs-agent-rows--field (romacs-agent-rows--get change "kind") "type") "add"))))

(defun romacs-agent-log-tally--write (path input output content)
  "A write to PATH with INPUT, OUTPUT and CONTENT, as
`romacs-agent-log-tally--change' has it.  Only a known create or append
knows its line counts; an overwrite has none."
  (let* ((overwrite (eq (romacs-agent-rows--get input "overwrite") t))
         (append (eq (romacs-agent-rows--get input "append") t))
         (created (and (not overwrite) (not append)
                       (or (eq (romacs-agent-rows--get input "created") t)
                           (and (stringp output)
                                (string-match-p "\\`\\(?:File created\\|Created file\\)" output))))))
    (if (or created append)
        (list path (romacs-agent-rows--lines content) 0 created)
      (list path nil nil nil))))

(defun romacs-agent-log-tally--edits (input output)
  "The files a call with INPUT that answered OUTPUT edited, as
`romacs-agent-log-tally--change' has them."
  (let ((path (romacs-agent-rows--field input "file_path")) (changes (romacs-agent-rows--get input "changes"))
        (edits (romacs-agent-rows--get input "edits")) (content (romacs-agent-rows--field input "content")))
    (cl-flet ((lines (part pairs) (apply #'+ (mapcar (lambda (pair) (romacs-agent-rows--lines (funcall part pair))) pairs))))
      (cond ((vectorp changes) (mapcar #'romacs-agent-log-tally--change changes))
            ((null path) nil)
            (content (list (romacs-agent-log-tally--write path input output content)))
            ((or (vectorp edits) (romacs-agent-rows--field input "old_string"))
             (let ((pairs (mapcar #'romacs-agent-rows--pair (if (vectorp edits) edits (list input)))))
               (list (list path (lines #'cdr pairs) (lines #'car pairs) nil))))))))

(defun romacs-agent-log-tally--edited (files edit)
  "FILES with EDIT, (PATH ADDED REMOVED CREATED), counted in."
  (pcase-let* ((`(,path ,added ,removed ,created) edit)
               (file (seq-find (lambda (file) (equal (plist-get file :file) path)) files)))
    (if (not file)
        (cons (list :file path :status (if created 'added 'modified) :added added :deleted removed) files)
      (if (and (numberp (plist-get file :added)) (numberp added))
          (progn (cl-incf (plist-get file :added) added)
                 (cl-incf (plist-get file :deleted) removed))
        (setf (plist-get file :added) nil
              (plist-get file :deleted) nil))
      files)))

(defun romacs-agent-log-tally-call (tally input output)
  "Count in TALLY a call that ended well, with INPUT and OUTPUT.  Return
whether anything came of it."
  (let ((edits (romacs-agent-log-tally--edits input output)))
    (dolist (edit edits)
      (setf (romacs-agent-log-tally-files tally) (romacs-agent-log-tally--edited (romacs-agent-log-tally-files tally) edit)))
    (or (romacs-agent-log-tally--commit tally input output) edits)))

(defun romacs-agent-log-tally--commit (tally input output)
  "Count in TALLY the commit a call with INPUT made, as its OUTPUT says."
  (when-let* (((stringp output)) (command (romacs-agent-rows--field input "command"))
              ((string-match-p "\\bgit\\b.*\\bcommit\\b" command))
              ;; As Git says it: [branch 5ef2a1f] The subject.
              ((string-match "^\\[[^]\n]* \\([0-9a-f]\\{7,40\\}\\)\\] \\(.*\\)" output)))
    (push (cons (match-string 1 output) (match-string 2 output)) (romacs-agent-log-tally-commits tally))))

(defun romacs-agent-log-tally-join (before tally)
  "Count in TALLY what came of BEFORE, the same turn's earlier.  Return
whether anything did."
  (when (or (romacs-agent-log-tally-files before) (romacs-agent-log-tally-commits before))
    (let ((files (romacs-agent-log-tally-files before)))
      (dolist (file (reverse (romacs-agent-log-tally-files tally)))
        (setq files (romacs-agent-log-tally--edited
                     files (list (plist-get file :file) (plist-get file :added) (plist-get file :deleted) (eq (plist-get file :status) 'added)))))
      (setf (romacs-agent-log-tally-files tally) files
            (romacs-agent-log-tally-commits tally) (append (romacs-agent-log-tally-commits tally) (romacs-agent-log-tally-commits before))))
      t))

(defun romacs-agent-log-tally-counts (tally)
  "The lines TALLY's files had added and removed, or nil when none or any
is unknown."
  (when-let* ((files (romacs-agent-log-tally-files tally))
              ((cl-every (lambda (file) (numberp (plist-get file :added))) files)))
    (vc-file-row-counts (apply #'+ (mapcar (lambda (file) (plist-get file :added)) files))
                        (apply #'+ (mapcar (lambda (file) (plist-get file :deleted)) files)))))

(defun romacs-agent-log-tally--short (path directory)
  "PATH from DIRECTORY when it is in it, else as short as it goes."
  (if (string-prefix-p directory path) (substring path (length directory)) (abbreviate-file-name path)))

(defun romacs-agent-log-tally-rows (tally directory)
  "TALLY's files, their paths from DIRECTORY, and its commits, a row each
in the order they came: each says what it is as `romacs-agent-log-outcome',
\(file . PATH) or (commit . ID)."
  (let* ((files (reverse (romacs-agent-log-tally-files tally)))
         (shown (mapcar (lambda (file)
                          (plist-put (copy-sequence file) :file (romacs-agent-log-tally--short (plist-get file :file) directory)))
                        files))
         (rows (vc-file-rows shown)))
    (append
     (cl-loop for file in files for entry in shown
              collect (propertize (vc-file-row entry rows) 'romacs-agent-log-file (cons entry rows)
                                  'romacs-agent-log-outcome (cons 'file (plist-get file :file))))
     (cl-loop for (id . subject) in (reverse (romacs-agent-log-tally-commits tally))
              collect (propertize (concat (propertize (substring id 0 7) 'face 'romacs-ui-muted) "  " subject)
                                  'romacs-agent-log-outcome (cons 'commit id))))))

(provide 'romacs-agent-log-tally)
;;; romacs-agent-log-tally.el ends here
