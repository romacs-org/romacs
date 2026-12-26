;;; romacs-live-plan.el --- Decide what a live update does  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
;; Purity: core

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
  (let ((action (plist-get record :action)) (partial (plist-get record :partial)))
    (append (cond ((romacs-live--unknown-p partial)
                   (list (format "%s failed to load in an older version, which did not record the copy that runs: restart to finish"
                                 (plist-get record :path))))
                  ((and (plist-get partial :ended) (not (equal (plist-get record :new) (plist-get partial :new))))
                   (list (format "%s loaded, but not all its options and variables are set: load the same text again, or restart to finish"
                                 (plist-get record :path)))))
            (and (memq action '(load revert)) (romacs-live--layout-refusals record layouts))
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

(defun romacs-live--unknown-p (entry)
  "Whether ledger ENTRY is a partial one of a version that did not record
the copy the session loaded before it: which one runs, nobody knows."
  (and (eq (plist-get entry :state) 'partial) (not (plist-member entry :applied))))

(defun romacs-live--file-action (file session)
  "What survey FILE needs in SESSION (`romacs-live--session')."
  (let* ((path (plist-get file :path)) (live (member path (plist-get session :live))))
    (cond ((null (plist-get file :new))
           (if (and live (not (gethash path (plist-get session :loaded)))) 'unstage 'deleted))
          ((and (equal (plist-get file :new) (plist-get file :build-blob))
                (or live (member path (plist-get session :retired)))) 'revert)
          ((gethash path (plist-get session :loaded)) 'load)
          (t 'stage))))

(defun romacs-live--record (file session)
  "Survey FILE as a plan's record: with its `:action' in SESSION, `:diff',
`:requires' (its text's, and those its last load made), `:provides',
`:macros' (whether loading it changes a macro or struct), `:partial' (its
ledger entry when that is one) and `:users' (`romacs-live--users')."
  (let* ((forms (plist-get file :forms))
         (diff (romacs-live-forms-diff (plist-get file :old-forms) forms))
         (partial (romacs-live--entry-of (plist-get file :path) (plist-get session :partial)))
         (record (append (list :action (romacs-live--file-action file session)
                               :diff diff
                               ;; One a failed load may have changed, too.
                               :macros (or (romacs-live-forms-macro-change-p diff) (plist-get partial :macros))
                               :partial partial
                               :requires (append (romacs-live-forms-requires forms)
                                                 (romacs-live--history 'require (gethash (plist-get file :path) (plist-get session :loaded))))
                               ;; And by the name its users know it by.
                               :provides (append (romacs-live-forms-provides forms)
                                                 (romacs-live--history 'provide (gethash (plist-get file :path) (plist-get session :loaded)))))
                         file)))
    (append (list :users (romacs-live--users record session)) record)))

(defun romacs-live--entry-of (path entries)
  "The one of ledger ENTRIES for PATH, or nil."
  (cl-find path entries :key (lambda (entry) (plist-get entry :path)) :test #'equal))

(defun romacs-live--history (kind entry)
  "The features load-history ENTRY has under KIND, `require' or `provide'."
  (cl-loop for item in (cdr entry) when (eq (car-safe item) kind) collect (cdr item)))

(defun romacs-live--loads-p (record)
  "Whether RECORD's file loads, changed."
  (memq (plist-get record :action) '(load revert)))

(defun romacs-live--users (record session)
  "The paths of SESSION's files made with a macro or struct that loading
RECORD's file changes: each owes a load after it."
  (when-let* ((provides (and (romacs-live--loads-p record) (plist-get record :macros) (plist-get record :provides))))
    (cl-loop for file in (plist-get session :files)
             when (cl-intersection provides (plist-get file :requires) :test #'eq)
             collect (plist-get file :path))))

(defun romacs-live--dependents (records owed session)
  "Records for the files of SESSION not among RECORDS that are users of one
or OWED a load since an earlier update.  One whose file is gone, or that
requires a file which stays partial, is left owed."
  (let* ((wanted (delete-dups (append (cl-loop for record in records append (plist-get record :users)) owed nil)))
         (paths (mapcar (lambda (record) (plist-get record :path)) records))
         (whole (cl-loop for record in records when (romacs-live--loads-p record) collect (plist-get record :path)))
         (broken (cl-loop for file in (plist-get session :files)
                          for path = (plist-get file :path)
                          when (and (romacs-live--entry-of path (plist-get session :partial)) (not (member path whole)))
                          append (plist-get file :provides))))
    (cl-loop for file in (plist-get session :files)
             for path = (plist-get file :path)
             when (and (member path wanted) (not (member path paths)) (plist-get file :exact)
                       (not (cl-intersection broken (plist-get file :requires) :test #'eq)))
             collect (append (list :action 'dependent) file))))

(defun romacs-live--orphan-refusals (records owed session)
  "Refusals for those of RECORDS that delete, or rename, a file which one of
SESSION's OWED a load requires, or whose changed text another would stage:
a `require' of a feature the session has never loads it."
  (cl-loop with wanted = (cl-loop for file in (plist-get session :files)
                                  when (member (plist-get file :path) owed) append (plist-get file :requires))
           for record in records for provides = (plist-get record :provides)
           when (and (eq (plist-get record :action) 'deleted)
                     (or (cl-intersection wanted provides :test #'eq)
                         (cl-loop for other in records
                                  thereis (and (eq (plist-get other :action) 'stage)
                                               (cl-intersection provides (plist-get other :provides) :test #'eq)
                                               (not (equal (plist-get other :forms) (plist-get record :old-forms)))))))
           collect (format "%s is gone, and what the session needs in its place would not load: restart to finish"
                           (plist-get record :path))))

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
`:provides', `:macros' and `:users', or a `dependent': the file `:exact',
loaded before, which a changed macro makes load again."
  (let ((records (mapcar (lambda (file) (romacs-live--record file session)) (plist-get survey :files)))
        ;; A file unloaded or deleted since owes nothing.
        (owed (cl-intersection (plist-get session :owed)
                               (mapcar (lambda (file) (plist-get file :path)) (plist-get session :files)) :test #'equal))
        (layouts (plist-get session :layouts)))
    (list :label (plist-get survey :label) :dropped (plist-get survey :dropped)
          ;; The dependents join the changed files in one order, so a
          ;; changed file that requires one loads after it.  Those not loaded
          ;; go first, as they only set what a load's `require' finds.
          :records (cl-stable-sort (romacs-live--order (append records (romacs-live--dependents records owed session)))
                                   (lambda (a b) (and (not (gethash a (plist-get session :loaded))) (gethash b (plist-get session :loaded))))
                                   :key (lambda (record) (plist-get record :path)))
          :owed owed
          :refusals (append (plist-get survey :refusals)
                            (romacs-live--orphan-refusals records owed session)
                            (mapcan (lambda (record) (romacs-live--refusals record layouts)) records))
          :warnings (append (plist-get survey :warnings) (romacs-live--relocation-warnings records)))))

(provide 'romacs-live-plan)
;;; romacs-live-plan.el ends here
