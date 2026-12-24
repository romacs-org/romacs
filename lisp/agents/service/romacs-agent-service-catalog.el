;;; romacs-agent-service-catalog.el --- Project and provider catalogs  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Catalog builders for the agents
;; service (`agents/projects.list' and `agents/providers.list').

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-agent)
(require 'romacs-agent-project)
(require 'romacs-agent-rpc)

(defvar romacs-agent-service--project-of (make-hash-table :test #'equal)
  "Each working directory's project (`romacs-agent-project-of'),
or `gone', kept by `romacs-agent-service--project-kept':
`agents/projects.list' asks of every directory sessions ran in.")

(defun romacs-agent-service--project-kept (cwd)
  "CWD's project (`romacs-agent-project-of'), found once; for one
gone, just whether it is back is asked again."
  (let ((kept (gethash cwd romacs-agent-service--project-of)))
    (when (or (null kept) (and (eq kept 'gone) (file-directory-p cwd)))
      (setq kept (or (condition-case nil (romacs-agent-project-of cwd) (error cwd)) 'gone))
      (puthash cwd kept romacs-agent-service--project-of))
    (unless (eq kept 'gone) kept)))

(defun romacs-agent-service-catalog-projects (worked)
  "Build the `agents/projects.list' payload from WORKED, (CWD . LAST-TIME)
of the sessions, a directory's latest or each one's."
  (let ((cwds (make-hash-table :test #'equal)) (latest (make-hash-table :test #'equal)))
    (pcase-dolist (`(,cwd . ,time) worked)
      (when (stringp cwd)
        (puthash cwd (max (or (gethash cwd cwds) 0) (if (numberp time) time 0)) cwds)))
    (maphash (lambda (cwd time)
               (when-let* ((project (romacs-agent-service--project-kept cwd)))
                 (puthash project (max (or (gethash project latest) 0) time) latest)))
             cwds)
    (romacs-agent-rpc-object
     "projects" (vconcat (mapcar (lambda (pair) (romacs-agent-rpc-object "cwd" (car pair) "last_time" (cdr pair)))
                                 (sort (let ((pairs nil)) (maphash (lambda (cwd time) (push (cons cwd time) pairs)) latest) pairs)
                                       (lambda (a b) (> (cdr a) (cdr b)))))))))

(defun romacs-agent-service-catalog-providers ()
  "Build the `agents/providers.list' payload for enabled instances."
  (romacs-agent--want-models)
  (romacs-agent-rpc-object
   "providers"
   (vconcat (cl-loop for instance in (romacs-agent-instances)
                     when (plist-get instance :enabled)
                     collect (romacs-agent-rpc-object
                              "name" (plist-get instance :name)
                              "harness" (symbol-name (plist-get instance :harness))
                              "models" (vconcat (mapcar (lambda (row)
                                                          (romacs-agent-rpc-object
                                                           "id" (car row)
                                                           "label" (or (plist-get (cdr row) :label) (car row))
                                                           "efforts" (vconcat (plist-get (cdr row) :efforts))))
                                                        (romacs-agent--models instance))))))))

(provide 'romacs-agent-service-catalog)
;;; romacs-agent-service-catalog.el ends here
