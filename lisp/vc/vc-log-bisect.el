;;; vc-log-bisect.el --- A bisect's marks on a log's commits  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The chips a log graph adds the commits a bisect in progress has marked.

;;; Code:

(require 'cl-lib)

(defun vc-log-graph-bisect-refs (state)
  "STATE, a bisect's (the backend's `ops-bisect-state'), as a table of
commit ids to the chips a log adds them: a list of (KIND . NAME) each."
  (let ((table (make-hash-table :test #'equal)))
    (cl-flet ((add (id kind name) (when id (push (cons kind name) (gethash id table)))))
      (add (car (plist-get state :first-bad)) 'bisect-first "first bad")
      (add (plist-get state :expected) 'bisect-current "to test")
      (add (car (plist-get state :bad)) 'bisect-bad "bad")
      (dolist (good (plist-get state :good)) (add (car good) 'bisect-good "good"))
      (dolist (skip (plist-get state :skip)) (add (car skip) 'bisect-skip "skip")))
    table))

(defun vc-log-graph--bisect-parse (parse refs)
  "PARSE, a backend's line parser, its commits given their chips of REFS
\(`vc-log-graph-bisect-refs') too; PARSE itself when REFS has none."
  (if (zerop (hash-table-count refs)) parse
    (lambda (line)
      (let ((record (funcall parse line)))
        (if-let* ((more (gethash (plist-get record :id) refs)))
            (plist-put record :refs (append more (plist-get record :refs)))
          record)))))

(provide 'vc-log-bisect)
;;; vc-log-bisect.el ends here
