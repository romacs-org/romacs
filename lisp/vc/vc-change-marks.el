;;; vc-change-marks.el --- Reviewed marks kept per repository  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A change view's reviewed marks outlive it: each repository keeps them
;; in a file its backend names (`change-state-file'), a readable Lisp
;; plist.  :reviewed lists the marks, each (FILE . CONTENT), CONTENT the
;; file's object name, or for a file on disk its fingerprint: a file
;; changed since it was reviewed has another key, and shows unreviewed.
;; :changes lists the changes a review list's rows were opened as, each
;; (NAME ID KEY...), NAME the row's revision name, ID the commit the
;; change ended at and the KEYs its files': a row whose head is still ID
;; counts its reviewed files from them, without asking the backend.
;;
;; Views reuse a read until the file changes.  Updates read it afresh
;; and write it whole to a file beside it, renamed over it.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'vc)

(defvar vc-change-marks-changed-functions nil
  "Functions called with a marks file once it was written: views counting
from it draw again.")

(defvar vc-change-marks--cache (make-hash-table :test #'equal)
  "Marks files to (TIME . DATA): when each was read last and what it held.")

(defun vc-change-marks-file (backend root)
  "The file BACKEND keeps the marks of ROOT's repository in, from its
`change-state-file', or nil when it names none."
  (when-let* ((function (ignore-errors (vc-find-backend-function backend 'change-state-file))))
    (funcall function root)))

(defun vc-change-marks-empty ()
  "Marks with nothing marked and no change recorded."
  (list :reviewed (make-hash-table :test #'equal) :changes nil))

(defun vc-change-marks--keys-p (keys)
  (and (proper-list-p keys) (seq-every-p #'consp keys)))

(defun vc-change-marks--change-p (change)
  (and (consp change) (consp (cdr change))
       (vc-change-marks--keys-p (cddr change))))

(defun vc-change-marks--decode (text)
  "Read one complete marks record from TEXT or signal an error."
  (pcase-let ((`(,data . ,end) (read-from-string text))
              (marks (vc-change-marks-empty)))
    (unless (string-match-p "\\`\\(?:[ \t\r\n\f]\\|;[^\n]*\\)*\\'" (substring text end))
      (error "Unexpected text after reviewed marks"))
    (unless (and (equal (proper-list-p data) 4)
                 (plist-member data :reviewed) (plist-member data :changes)
                 (vc-change-marks--keys-p (plist-get data :reviewed))
                 (proper-list-p (plist-get data :changes))
                 (seq-every-p #'vc-change-marks--change-p (plist-get data :changes)))
      (error "Expected a :reviewed list of keys and a :changes list of records"))
    (dolist (key (plist-get data :reviewed))
      (puthash key t (plist-get marks :reviewed)))
    (plist-put marks :changes (plist-get data :changes))
    marks))

(defun vc-change-marks-parse (text)
  "Return the marks in TEXT for display, or empty marks if unreadable."
  (condition-case nil
      (vc-change-marks--decode text)
    (error (vc-change-marks-empty))))

(defun vc-change-marks-print (marks)
  "MARKS as a marks file's text."
  (let ((print-length nil) (print-level nil) (print-escape-newlines t))
    (concat ";; Reviewed marks of a repository's change views  -*- mode: lisp-data -*-\n"
            (prin1-to-string (list :reviewed (hash-table-keys (plist-get marks :reviewed))
                                   :changes (plist-get marks :changes)))
            "\n")))

(defun vc-change-marks--time (file)
  "When FILE was last written, or nil when there is none."
  (file-attribute-modification-time (file-attributes file)))

(defun vc-change-marks--text (file)
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8-unix))
      (insert-file-contents file))
    (buffer-string)))

(defun vc-change-marks--share (file marks)
  "Give MARKS the reviewed table FILE's open views hold, filled with theirs."
  (let ((shared (plist-get (cdr (gethash file vc-change-marks--cache)) :reviewed))
        (fresh (plist-get marks :reviewed)))
    (when (and shared (not (eq shared fresh)))
      (clrhash shared)
      (maphash (lambda (key value) (puthash key value shared)) fresh)
      (plist-put marks :reviewed shared))
    marks))

(defun vc-change-marks-read (file)
  "The marks FILE holds, read anew only when it changed since it was last
read here; empty marks when it is missing or unreadable."
  (condition-case nil
      (let ((time (vc-change-marks--time file))
            (cached (gethash file vc-change-marks--cache)))
        (if (and cached (equal (car cached) time))
            (cdr cached)
          ;; Read whatever TIME says: another turn may have made FILE since.
          (let ((marks (vc-change-marks--share
                        file (condition-case nil (vc-change-marks-parse (vc-change-marks--text file))
                               (file-missing (vc-change-marks-empty))))))
            (puthash file (cons time marks) vc-change-marks--cache)
            marks)))
    (file-error (vc-change-marks-empty))))

(defun vc-change-marks--publish (file marks)
  "Publish saved MARKS to views holding FILE's reviewed table."
  ;; Asking the time can let another turn publish newer marks: they stay.
  (let ((entry (cons nil (vc-change-marks--share file marks))))
    (puthash file entry vc-change-marks--cache)
    (setcar entry (vc-change-marks--time file)))
  (run-hook-with-args 'vc-change-marks-changed-functions file)
  marks)

(defun vc-change-marks--replace (file function)
  "Write the marks FUNCTION returns to FILE whole, publish and return them:
to a file beside it first, then renamed over it, so a reader never sees
half of it.  Making that file can let another turn run, so it comes before
FUNCTION reads FILE: no other write falls between the two."
  (make-directory (file-name-directory file) t)
  (let ((temp (make-temp-file (expand-file-name ".reviewed-" (file-name-directory file))))
        (coding-system-for-write 'utf-8-unix)
        marks)
    (unwind-protect
        (progn (setq marks (funcall function))
               (write-region (vc-change-marks-print marks) nil temp nil 'silent)
               (rename-file temp file t))
      (when (file-exists-p temp) (delete-file temp)))
    (vc-change-marks--publish file marks)))

(defun vc-change-marks-write (file marks)
  "Write MARKS to FILE whole, publish and return them."
  (vc-change-marks--replace file (lambda () marks)))

(defun vc-change-marks--for-update (file)
  "Read FILE independently of any view.  Only a missing file starts empty."
  (condition-case err
      (vc-change-marks--decode (vc-change-marks--text file))
    (file-missing
     (if (or (file-exists-p file) (file-symlink-p file))
         (signal (car err) (cdr err))
       (vc-change-marks-empty)))
    (file-error (signal (car err) (cdr err)))
    (error (user-error "Cannot update reviewed marks in %s: %s"
                       file (error-message-string err)))))

(defun vc-change-marks-update (file function)
  "Call FUNCTION with FILE's marks as they are on disk now, to change them,
then write and return them.  Signal before calling FUNCTION if an
existing file cannot be read in full."
  (vc-change-marks--replace
   file (lambda ()
          (let ((marks (vc-change-marks--for-update file)))
            (funcall function marks)
            marks))))

(defun vc-change-marks-set (marks key reviewed)
  "Mark KEY reviewed in MARKS, or with REVIEWED nil take the mark away."
  (if reviewed (puthash key t (plist-get marks :reviewed)) (remhash key (plist-get marks :reviewed))))

(defun vc-change-marks-record (marks name id keys)
  "Record in MARKS that the change of the row NAME, ending at commit ID,
has files KEYS, in place of what was recorded of NAME before."
  (plist-put marks :changes (cons (cons name (cons id keys))
                                  (seq-remove (lambda (c) (equal (car c) name)) (plist-get marks :changes)))))

(defun vc-change-marks-progress (marks name id)
  "(REVIEWED . TOTAL) of the change recorded for row NAME ending at ID, or
nil when none was, or it ended elsewhere."
  (when-let* ((change (assoc name (plist-get marks :changes)))
              ((equal (cadr change) id)))
    (let ((reviewed (plist-get marks :reviewed)))
      (cons (seq-count (lambda (key) (gethash key reviewed)) (cddr change))
            (length (cddr change))))))

(provide 'vc-change-marks)
;;; vc-change-marks.el ends here
