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
(declare-function warm-restart-unsaved-p "warm-restart-capture" ())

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
TEXT, no longer has the text it came back with: a restore no key can come
between."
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
  "What tells the text RECORD carries from any other's, or nil when it
carries none: (ID . TEXT), TEXT the text's hash, or what an older image's
view's package gave."
  (when-let* ((text (cond ((warm-restart--unproven-p record) (plist-get record :misc))
                          ((eq (plist-get record :strategy) 'handler)
                           (and (plist-get record :unsaved) (with-temp-buffer (insert (plist-get record :unsaved)) (buffer-hash))))
                          ((plist-get record :blob) (plist-get record :hash)))))
    (cons (plist-get record :id) text)))

(defun warm-restart--hold (record)
  "Note that the current buffer holds the text RECORD carries."
  (when-let* ((text (warm-restart--text-of record))) (cl-pushnew text warm-restart--held :test #'equal)))

(defun warm-restart--holds-p (record)
  "Whether the current buffer has exactly the text RECORD carries."
  (cond ((warm-restart--unproven-p record)
         (equal (ignore-errors (warm-restart--handler-data)) (plist-get record :misc)))
        ((eq (plist-get record :strategy) 'handler)
         (member (plist-get record :unsaved)
                 (list (ignore-errors (warm-restart--unsaved-data)) (save-restriction (widen) (buffer-string)))))
        (t (equal (buffer-hash) (plist-get record :hash)))))

(defun warm-restart--holders ()
  "Each id's live buffers, those that have it, and each text's and its id's,
those proved to hold it (`warm-restart--held'), for `warm-restart--holder'."
  (let ((holders (make-hash-table :test #'equal)))
    (dolist (buffer (buffer-list) holders)
      (dolist (key (delete-dups (cons (car (buffer-local-value 'warm-restart-buffer-id buffer))
                                      (cl-loop for (id . text) in (buffer-local-value 'warm-restart--held buffer)
                                               collect id collect text))))
        (when key (push buffer (gethash key holders)))))))

(defun warm-restart--holder (record holders)
  "The one of HOLDERS (`warm-restart--holders') with the text RECORD carries:
it was proved to hold it when it came back, or has that text now, and
RECORD's id, or the text of another image unsaved and for no other file."
  (when-let* ((text (warm-restart--text-of record)))
    (cl-find-if (lambda (buffer)
                  (with-current-buffer buffer
                    (or (member text warm-restart--held)
                        (and (or (equal warm-restart-buffer-id (cons (car text) buffer))
                                 (and (warm-restart-unsaved-p) (member buffer-file-name (list nil (plist-get record :file)))))
                             (warm-restart--holds-p record)))))
                (append (gethash (car text) holders) (gethash (cdr text) holders)))))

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
