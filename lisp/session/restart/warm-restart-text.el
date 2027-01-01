;;; warm-restart-text.el --- Preserve edits across session restore  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A mode can rewrite a buffer as it starts.  Keep the edits and undo
;; carried by the image across that setup.  An indirect view shares its
;; base buffer's current text, which may have changed since the restore.

;;; Code:

(require 'cl-lib)
(require 'warm-restart-image)

(declare-function warm-restart--handler-data "warm-restart-capture" ())
(declare-function warm-restart--unsaved-data "warm-restart-capture" ())

(defvar-local warm-restart--member nil
  "Non-nil for a recovered draft no longer attached to an archive.")

(defun warm-restart--member-visited ()
  "Drop the draft notice once the member has a file of its own."
  (when buffer-file-name
    (kill-local-variable 'warm-restart--member)
    (kill-local-variable 'buffer-offer-save)
    (kill-local-variable 'header-line-format)
    (remove-hook 'after-set-visited-file-name-hook #'warm-restart--member-visited t)))

(defun warm-restart--offer-member ()
  "Offer the independent draft on exit and with `save-some-buffers'."
  (setq warm-restart--member t)
  (setq-local buffer-offer-save 'always)
  (setq-local header-line-format
              (substitute-command-keys "Separate archive member draft. Use \\[write-file] to save it to a file."))
  (add-hook 'after-set-visited-file-name-hook #'warm-restart--member-visited nil t))

(defun warm-restart--put-text (text unibyte)
  "Replace the current buffer's text with TEXT, recording no change."
  ;; Discard a clean visitor's generated view before replacing its bytes.
  (when files--contents-buffer (fundamental-mode))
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
it was dropped instead.  Bytes are never the text of the same ASCII."
  ;; The listing has no undo of its own, even before a deferred mode runs.
  (unless (or files--contents-buffer (plist-get record :file-view))
    (if (and (eq (not enable-multibyte-characters) (and (plist-get record :unibyte) t))
             (equal (buffer-hash) (plist-get record :hash)))
        (progn (setq buffer-undo-list (plist-get record :undo)) nil)
      (setq buffer-undo-list nil)
      t)))

(defun warm-restart--carried-text (record blobs)
  "RECORD's carried text from BLOBS, or nil when the file holds it."
  (and (plist-get record :blob) (aref blobs (plist-get record :blob))))

(defun warm-restart--archive-warning (record blobs)
  "Why RECORD carries a listing in BLOBS that must never visit its archive.
Older tar buffers lost the hidden data.  Archive mode prepends its listing
to the data.  An earlier failed restore may have lost the mode itself."
  (when (and (eq (plist-get record :strategy) 'file) (plist-get record :blob)
             (not (plist-get record :file-view)))
    (let ((mode (plist-get record :mode)) (file (plist-get record :file))
          (text (warm-restart--carried-text record blobs)))
      (cond
       ;; A rollback can leave the actual tar bytes in tar-mode.  Toggling
       ;; multibyte characters can also make either listing unibyte.  A tar
       ;; listing lacks the NUL padding of the archive itself.
       ((and (or (eq mode 'tar-mode)
                 (and (eq mode 'fundamental-mode)
                      (string-match-p (rx "." (or "tgz" "tbz" "tbz2" "txz" "tzst"
                                                  (seq "tar" (? "." (+ alnum)))) eos) file)
                      (or (string-empty-p text)
                          (string-match-p (rx bos (any " *D") nonl (= 9 (any "-rwxstST")) " ") text))))
             (or (not (plist-get record :unibyte)) (not (string-search "\0" text))))
        "Only the listing of the edited archive was recovered. The archive on disk is untouched")
       ((or (eq mode 'archive-mode)
            (and (eq mode 'fundamental-mode) (string-match-p "\\`M .*Filename\n- --" text)))
        "Recovered the listing and archive data together. The archive on disk is untouched")))))

(defun warm-restart--verify (records buffers &optional text)
  "Problems where a buffer restored from RECORDS is gone again, or, with
TEXT, no longer has the text it came back with."
  (cl-loop for record in records
           for buffer = (gethash (plist-get record :id) buffers)
           if (and buffer (not (buffer-live-p buffer)))
           collect (list :buffer (plist-get record :name) :reason "buffer was killed during restore" :text t)
           else if (and text buffer (plist-get record :blob)
                        (not (with-current-buffer buffer (warm-restart--holds-p record))))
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
        (t (with-current-buffer (warm-restart--contents)
             (and (equal (buffer-hash) (plist-get record :hash))
                  (eq (not enable-multibyte-characters) (plist-get record :unibyte)))))))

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
          ;; A file view built its index over the bytes.  Verify them at
          ;; the normal proof step, without invalidating its markers here.
          (unless (or files--contents-buffer
                      (and (= tick (buffer-chars-modified-tick))
                           (eq unibyte (not enable-multibyte-characters))))
            (warm-restart--put-text text unibyte)
            (warm-restart--put-properties properties)
            (narrow-to-region start end)
            (goto-char position))
          (unless files--contents-buffer (setq buffer-undo-list undo)))))))

(provide 'warm-restart-text)
;;; warm-restart-text.el ends here
