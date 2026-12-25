;;; romacs-live-plan.el --- Decide what a live update does  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The decisions of `romacs-live-update', made before anything loads.
;; `romacs-live-plan' takes the survey and the session as values, which
;; romacs-live-source.el reads, and returns the plan, which romacs-live.el
;; carries out.  Nothing here reads or changes the session.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-live-forms)

;;;; Refusals and warnings

(defun romacs-live--layout-change (was now)
  "How layout NOW differs from WAS (`romacs-live-forms-layout'), in words."
  (let ((before (mapcar #'romacs-live-forms--slot-name (cadr was)))
        (after (mapcar #'romacs-live-forms--slot-name (cadr now))))
    (string-join
     (or (append (mapcar (lambda (slot) (format "+%s" slot)) (cl-set-difference after before))
                 (mapcar (lambda (slot) (format "-%s" slot)) (cl-set-difference before after))
                 (and (not (equal (car was) (car now))) (list "parent"))
                 (and (not (equal (nth 2 was) (nth 2 now))) (list "representation")))
         (list "slot order or allocation"))
     " ")))

(defun romacs-live--layout-refusals (record layouts)
  "Why loading RECORD's `:forms' over its `:old-forms' would break records
already made: a struct or class whose layout changed.  LAYOUTS, an alist,
has the slots of the session's structs, for one the old text lacks."
  (let ((old-defs (car (romacs-live-forms-definitions (plist-get record :old-forms)))))
    (cl-loop for (key . form) in (car (romacs-live-forms-definitions (plist-get record :forms)))
             for now = (and (memq (car key) '(struct class)) (romacs-live-forms-layout form))
             for before = (cdr (assoc key old-defs))
             for slots = (and (eq (car key) 'struct) (cdr (assq (cadr key) layouts)))
             for was = (cond (before (romacs-live-forms-layout before))
                             (slots (list (car now) slots (nth 2 now))))
             when (and now was (not (equal was now)))
             collect (format "%s: %s %s changes its layout (%s); live updates of a layout wait for live-structs, so restart onto a build"
                             (plist-get record :path) (car key) (cadr key) (romacs-live--layout-change was now)))))

(defun romacs-live--refusals (record layouts)
  "Why RECORD's file cannot load into a session with LAYOUTS."
  (let ((action (plist-get record :action)))
    (append (and (memq action '(load revert)) (romacs-live--layout-refusals record layouts))
            (and (memq action '(load stage)) (romacs-live-forms-beside-itself-p (plist-get record :forms))
                 (list (format "%s reads files beside it in the installation: restart onto a build to load it"
                               (plist-get record :path)))))))

(defun romacs-live--relocation-warnings (records)
  "Warnings for RECORDS' files that find files beside themselves: they load
from their store copy, where those files are not."
  (cl-loop for r in records
           when (and (memq (plist-get r :action) '(load stage)) (plist-get r :text)
                     (string-match-p "\\_<load-\\(?:true-\\)?file-name\\_>" (plist-get r :text)))
           collect (format "%s reads load-file-name: it runs from its store copy, so files it finds beside itself are looked up there"
                           (plist-get r :path))))

;;;; The files that load

(defun romacs-live--file-action (file session)
  "What survey FILE needs in SESSION (`romacs-live--session')."
  (let* ((path (plist-get file :path)) (live (member path (plist-get session :live))))
    (cond ((null (plist-get file :new))
           (if (and live (not (gethash path (plist-get session :loaded)))) 'unstage 'deleted))
          ((and (equal (plist-get file :new) (plist-get file :build-blob))
                (or live (member path (plist-get session :retired)))) 'revert)
          ((plist-get file :loaded) 'load)
          (t 'stage))))

(defun romacs-live--record (file session)
  "Survey FILE as a plan's record: with its `:action' in SESSION, `:diff',
`:requires' (its text's, and those its last load made), `:provides' and
`:users' (`romacs-live--users')."
  (let* ((forms (plist-get file :forms))
         (record (append (list :action (romacs-live--file-action file session)
                               :diff (romacs-live-forms-diff (plist-get file :old-forms) forms)
                               :requires (append (romacs-live-forms-requires forms)
                                                 (romacs-live--history 'require (gethash (plist-get file :path) (plist-get session :loaded))))
                               :provides (romacs-live-forms-provides forms))
                         file)))
    (append (list :users (romacs-live--users record session)) record)))

(defun romacs-live--history (kind entry)
  "The features load-history ENTRY has under KIND, `require' or `provide'."
  (cl-loop for item in (cdr entry) when (eq (car-safe item) kind) collect (cdr item)))

(defun romacs-live--changed-macros (record)
  "The features of RECORD's file when loading it changes a macro or struct."
  (and (memq (plist-get record :action) '(load revert))
       (romacs-live-forms-macro-change-p (plist-get record :diff))
       (plist-get record :provides)))

(defun romacs-live--users (record session)
  "The paths of SESSION's files made with a macro or struct that loading
RECORD's file changes: each owes a load after it."
  (when-let* ((features (romacs-live--changed-macros record)))
    (cl-loop for file in (plist-get session :reloadable)
             when (cl-intersection features (plist-get file :requires) :test #'eq)
             collect (plist-get file :path))))

(defun romacs-live--dependents (records owed session)
  "Records for the files of SESSION not among RECORDS that are users of one
or OWED a load since an earlier update."
  (let ((wanted (delete-dups (append (cl-loop for record in records append (plist-get record :users)) owed nil)))
        (paths (mapcar (lambda (record) (plist-get record :path)) records)))
    (cl-loop for file in (plist-get session :reloadable)
             for path = (plist-get file :path)
             when (and (member path wanted) (not (member path paths)))
             collect (append (list :action 'dependent) file))))

(defun romacs-live--order (records)
  "RECORDS in the order their files' `require's give, ties by path."
  (let ((provider (make-hash-table :test #'eq))
        (seen (make-hash-table :test #'eq))
        out)
    (dolist (r records) (dolist (f (plist-get r :provides)) (puthash f r provider)))
    (cl-labels ((visit (r)
                  (unless (gethash r seen)
                    (puthash r t seen)
                    (dolist (f (plist-get r :requires))
                      (when-let* ((dep (gethash f provider))) (visit dep)))
                    (push r out))))
      (mapc #'visit records))
    (nreverse out)))

(defun romacs-live-plan (survey session)
  "The plan of SURVEY, its texts read (`romacs-live--parse'), for SESSION
\(`romacs-live--session'): a plist `:label', `:dropped', `:records' in load
order, `:owed' (what is still owed of the ledger's), `:refusals' and
`:warnings'.  A record is the survey's file with its `:action' (`load',
`stage', `revert', `unstage' or `deleted'), `:diff', `:requires',
`:provides' and `:users', or a `dependent': the file `:exact', loaded
before, which a changed macro makes load again."
  (let ((records (mapcar (lambda (file) (romacs-live--record file session)) (plist-get survey :files)))
        ;; A file unloaded or deleted since can no longer pay.
        (owed (cl-intersection (plist-get session :owed)
                               (mapcar (lambda (file) (plist-get file :path)) (plist-get session :reloadable)) :test #'equal))
        (layouts (plist-get session :layouts)))
    (list :label (plist-get survey :label) :dropped (plist-get survey :dropped)
          ;; The dependents join the changed files in one order, so a
          ;; changed file that requires one loads after it.
          :records (romacs-live--order (append records (romacs-live--dependents records owed session)))
          :owed owed
          :refusals (append (plist-get survey :refusals)
                            (mapcan (lambda (record) (romacs-live--refusals record layouts)) records))
          :warnings (append (plist-get survey :warnings) (romacs-live--relocation-warnings records)))))

(provide 'romacs-live-plan)
;;; romacs-live-plan.el ends here
