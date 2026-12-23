;;; warm-restart-text.el --- Preserve edits across session restore  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A mode can rewrite a buffer as it starts.  Keep the edits and undo
;; carried by the image across that setup.  An indirect view shares its
;; base buffer's current text, which may have changed since the restore.

;;; Code:

(require 'cl-lib)

(defvar warm-restart-buffer-id)
(declare-function warm-restart--handler-data "warm-restart-capture" ())
(declare-function warm-restart--unsaved-data "warm-restart-capture" ())
(declare-function warm-restart--has-id-p "warm-restart-image" (id buffer))

(defun warm-restart--put-text (text unibyte)
  "Replace the current buffer's text with TEXT, recording no change."
  (let ((inhibit-read-only t) (inhibit-modification-hooks t) (buffer-undo-list t))
    (widen)
    (erase-buffer)
    (set-buffer-multibyte (not unibyte))
    (insert text)))

(defun warm-restart--put-properties (runs)
  "Put the property RUNS back, as changes neither undo nor hooks see."
  (let ((inhibit-read-only t) (inhibit-modification-hooks t) (buffer-undo-list t)
        (modified (buffer-modified-p)))
    (pcase-dolist (`(,prop ,beg ,end ,value) runs)
      (when (<= end (1+ (buffer-size))) (put-text-property beg end prop value)))
    (set-buffer-modified-p modified)))

(defun warm-restart--put-undo (record)
  "Install RECORD's undo when the text is the captured text; non-nil when
it was dropped instead."
  (if (equal (buffer-hash) (plist-get record :hash))
      (progn (setq buffer-undo-list (plist-get record :undo)) nil)
    (setq buffer-undo-list nil)
    t))

(defun warm-restart--carried-text (record blobs)
  "RECORD's carried text from BLOBS, or nil when the file holds it."
  (and (plist-get record :blob) (aref blobs (plist-get record :blob))))

(defun warm-restart--verify (records buffers &optional text)
  "Problems where a buffer restored from RECORDS is gone again, or, with
TEXT, no longer has the text it came back with."
  (cl-loop for record in records
           for buffer = (gethash (plist-get record :id) buffers)
           if (and buffer (not (buffer-live-p buffer)))
           collect (list :buffer (plist-get record :name) :reason "buffer was killed during restore" :text t)
           else if (and text buffer (plist-get record :blob)
                        (not (equal (buffer-hash buffer) (plist-get record :hash))))
           collect (list :buffer (buffer-name buffer) :reason "text differs from the image" :text t)))

;;;; Which buffer holds a carried text

(defvar-local warm-restart--held nil
  "The texts (`warm-restart--text-of') this buffer was proved to hold as
they came back.  It holds them still once its user went on with them, and
no more once it is killed.")
(put 'warm-restart--held 'permanent-local t)

(defun warm-restart--unproven-p (record)
  "Whether RECORD is a view's of an older image, which does not say what of
its package's data is unsaved."
  (and (eq (plist-get record :strategy) 'handler) (not (plist-member record :unsaved))))

(defun warm-restart--text-of (record)
  "The text RECORD carries, nil when none, as (ID . TEXT): TEXT its hash and
byte mode, or what a view's package gave."
  (when-let* ((text (cond ((warm-restart--unproven-p record) (plist-get record :misc))
                          ((eq (plist-get record :strategy) 'handler) (plist-get record :unsaved))
                          ((and (plist-get record :blob) (plist-get record :hash))
                           (concat (plist-get record :hash) (and (plist-get record :unibyte) "-bytes"))))))
    (cons (plist-get record :id) text)))

(defun warm-restart--hold (record)
  "Note that the current buffer holds the text RECORD carries."
  (when-let* ((text (warm-restart--text-of record))) (cl-pushnew text warm-restart--held :test #'equal)))

(defun warm-restart--holds-p (record)
  "Whether the current buffer has exactly the text RECORD carries."
  ;; No proof alone that it is RECORD's: another buffer may have the same.
  (cond ((warm-restart--unproven-p record)
         (equal (ignore-errors (warm-restart--handler-data)) (plist-get record :misc)))
        ((eq (plist-get record :strategy) 'handler)
         (member (plist-get record :unsaved)
                 (list (ignore-errors (warm-restart--unsaved-data)) (save-restriction (widen) (buffer-string)))))
        (t (and (equal (buffer-hash) (plist-get record :hash))
                (eq (not enable-multibyte-characters) (plist-get record :unibyte))))))

(defun warm-restart--holders ()
  "Each id's live buffers: those that have it, or were proved to hold a text
of it (`warm-restart--held'), in a table for `warm-restart--holder'."
  (let ((holders (make-hash-table :test #'equal)))
    (dolist (buffer (buffer-list) holders)
      (dolist (id (delete-dups (cons (car (buffer-local-value 'warm-restart-buffer-id buffer))
                                     (mapcar #'car (buffer-local-value 'warm-restart--held buffer)))))
        (when id (push buffer (gethash id holders)))))))

(defun warm-restart--holder (record holders)
  "The one of HOLDERS (`warm-restart--holders') with the text RECORD carries:
it was proved to hold it when it came back, or has RECORD's id and it now."
  (when-let* ((text (warm-restart--text-of record)))
    (cl-find-if (lambda (buffer)
                  (with-current-buffer buffer
                    (or (member text warm-restart--held)
                        (and (warm-restart--has-id-p (car text) buffer) (warm-restart--holds-p record)))))
                (gethash (car text) holders))))

(defun warm-restart--preserve-edits (text properties function)
  "Protect TEXT during FUNCTION, or the live base text of an indirect view.
An indirect record has no text of its own.  At wake its base may already
hold newer edits, undo and PROPERTIES than the image."
  (if-let* ((base (buffer-base-buffer)))
      (let ((view (current-buffer)) (modified (buffer-modified-p))
            (start (point-min)) (end (point-max)) (position (point)))
        (unwind-protect
            (with-current-buffer base
              (warm-restart--preserve-text
               (save-restriction (widen) (buffer-string)) nil
               (lambda () (with-current-buffer view (funcall function)))))
          (when (buffer-live-p base)
            (with-current-buffer base (set-buffer-modified-p modified)))
          (when (buffer-live-p view)
            (with-current-buffer view
              (widen)
              (narrow-to-region start end)
              (goto-char position)))))
    (warm-restart--preserve-text text properties function)))

(defun warm-restart--preserve-text (text properties function)
  "Run FUNCTION on carried TEXT and preserve it with PROPERTIES and undo.
Leave mode overlays intact when setup did not change the characters."
  (let ((buffer (current-buffer)) (tick (buffer-chars-modified-tick))
        (unibyte (not enable-multibyte-characters)) (undo buffer-undo-list)
        (start (point-min)) (end (point-max)) (position (point)))
    (unwind-protect
        (save-current-buffer (funcall function))
      (when (and text (buffer-live-p buffer))
        (with-current-buffer buffer
          (unless (and (= tick (buffer-chars-modified-tick))
                       (eq unibyte (not enable-multibyte-characters)))
            (warm-restart--put-text text unibyte)
            (warm-restart--put-properties properties)
            (narrow-to-region start end)
            (goto-char position))
          (setq buffer-undo-list undo))))))

(provide 'warm-restart-text)
;;; warm-restart-text.el ends here
