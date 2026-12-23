;;; warm-restart-image.el --- Session image format and package protocol  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
;; Derived from warm-restart.el (a GNU Emacs package for the same hand-off
;; between two Emacs processes) by Thanos Apollo, version 0.4.1.

;;; Commentary:
;; The writer and reader share the record format here.  Packages can
;; describe a buffer in terms the next session can reconstruct.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(require 'warm-restart-kept-out)

(defvar desktop-locals-to-save)
(declare-function romacs--session-image-read "session_image.rs" (file))

;;;; The protocol packages use

(defvar warm-restart-passive nil
  "Non-nil while a session image is being applied.
Handlers that would attach live resources then add a function to
`warm-restart-activate-functions' instead.")

(defvar warm-restart-activate-functions nil
  "Functions called with no arguments once a restored session's buffers exist.")

(defvar warm-restart-before-handover-functions nil
  "Functions called with no arguments as a restart begins, before its
image is written and its successor started: what must be on disk for the
successor (a queue of writes) is put there, however long it takes.")

(defvar warm-restart-image-part-functions nil
  "Functions called with no arguments as an image is written, each giving
a part of it, (READER . DATA) with DATA printable, or nil.  The successor
calls READER, a function its own build defines, with DATA and DONE once it
has read the image; READER calls DONE, a function of no arguments, when
it is through, at once or later from a timer or a worker's answer, and no
buffer comes back before every reader is: what a package carries of the
session that is no buffer (romacs-live.el's ledger of live files).")

(defvar warm-restart-fresh nil
  "Non-nil while a reset writes its image (`romacs-session-reset'):
`buffers' carries the file buffers and their windows, `unsaved' only
the buffers holding unsaved text; neither carries the kill ring,
registers or any image part.  A buffer a package restores (an agent's
chat) is carried either way: what it shows lives outside the session.")

(defvar warm-restart-blocker-functions nil
  "Abnormal hook naming why the current buffer cannot be handed over now.
Each function runs in a buffer, returns nil or a string and never waits (a
restart's last look calls it).  May be set buffer-locally.")

(defvar-local warm-restart-regenerable nil
  "Non-nil when this buffer is a view its package rebuilds.
A string is the reason listed.  A writable buffer with unsaved edits is
carried anyway.")

(defvar-local warm-restart-unsaved-data-function nil
  "A function returning the text typed in this buffer and saved nowhere else.
It returns nil or a blank string when there is none, never waits (a
restart's last look calls it), and stars its secrets before it strips
their properties (`warm-restart-redacted').  For a buffer its package
carries as data (`desktop-save-buffer'), which no `buffer-modified-p'
speaks for: a crash of the session restoring it gives this text back.")

(defvar-local warm-restart-buffer-id nil
  "This buffer's identity in session images, made at its first image:
\(ID . BUFFER).  A clone copies the local with the other buffer in it,
so the clone makes an id of its own.")
(put 'warm-restart-buffer-id 'permanent-local t)

;;;; Options

(defgroup warm-restart nil
  "Carrying a session into a new Romacs process."
  :group 'environment)

(defcustom warm-restart-directory nil
  "Directory of session images; nil means romacs/warm-restart/ under the
XDG state directory."
  :type '(choice (const nil) directory))

(defconst warm-restart--schema 1 "The image form's schema.")

(defvar warm-restart--operation nil
  "The session handover in progress, `restore' or `restart', across turns.")

(defvar warm-restart--problems nil
  "What went wrong in the record being restored, as `lost'-style entries.")

(defvar warm-restart-last-report nil
  "What the last restore did, as a plist: the image, the buffers restored,
what the image did not carry (:lost), problems, and timings.")

(define-error 'warm-restart-blocked "Session cannot be handed over now")

;;;; Records and their names

(defvar warm-restart--id-owners (make-hash-table :test #'equal :weakness 'value)
  "The buffer each id was last given to (`warm-restart--take-id').")

(defun warm-restart--has-id-p (id buffer)
  "Whether BUFFER is live and ID its own, no clone's copy."
  (and (buffer-live-p buffer) (equal (buffer-local-value 'warm-restart-buffer-id buffer) (cons id buffer))))

(defun warm-restart--buffer-id ()
  "The current buffer's id, made on first use."
  (unless (eq (cdr-safe warm-restart-buffer-id) (current-buffer))
    (warm-restart--take-id (format "%d-%s-%d" (emacs-pid) (format-time-string "%s%N") (random 1000000))))
  (car warm-restart-buffer-id))

(defun warm-restart--take-id (id)
  "Give the current buffer, which holds the text of image record ID, that
ID, unless a live buffer has it: a later image then names it the same."
  (unless (warm-restart--has-id-p id (gethash id warm-restart--id-owners))
    (puthash id (current-buffer) warm-restart--id-owners)
    (setq warm-restart-buffer-id (cons id (current-buffer)))))

(defconst warm-restart--shell-modes
  '(eshell-mode comint-mode term-mode inferior-emacs-lisp-mode)
  "Modes of a shell, and the modes they derive.  A shell's buffer revived
in its mode would read its whole transcript as input at the next RET.")

(defun warm-restart--shell-mode-p (mode)
  "Whether MODE, defined, is a shell's: one of `warm-restart--shell-modes'
or derived from one."
  (and mode (symbolp mode) (fboundp mode)
       (apply #'provided-mode-derived-p mode warm-restart--shell-modes)
       t))

(defun warm-restart--transcript-header (mode)
  "The header line of a restored transcript of a MODE shell."
  (format "Transcript of %s; its shell ended with the restart" mode))

(defun warm-restart--free-name (name taken)
  "NAME, or NAME<2>, NAME<3>..., the first TAKEN, a function of a name,
says is free."
  (let ((candidate name) (n 1))
    (while (funcall taken candidate)
      (setq candidate (format "%s<%d>" name (cl-incf n))))
    candidate))

(defun warm-restart--transcript-name (name taken)
  "The name of NAME's transcript, \"NAME (transcript)\", one TAKEN, a
function of a name, says is free (`warm-restart--free-name').  Not the
shell's own name: a shell opened later makes a buffer of its own, never
one over the transcript."
  (warm-restart--free-name (format "%s (transcript)" name) taken))

(defun warm-restart--transcript-name-p (name)
  "Whether NAME is a transcript's (`warm-restart--transcript-name')."
  (string-match-p " (transcript)\\(<[0-9]+>\\)?\\'" name))

;;;; What of a buffer is data

(defun warm-restart--package-locals (locals)
  "The entries of LOCALS, (VAR . VALUE), that are a buffer's data: a
companion's or a transcript's header, and, where its package made
`desktop-locals-to-save' local, that and what the package added to it.
The rest are settings, which only an older image carries."
  (let ((added (seq-difference (alist-get 'desktop-locals-to-save locals)
                               (default-value 'desktop-locals-to-save))))
    (seq-filter (lambda (cell)
                  (memq (car cell) (append '(header-line-format buffer-offer-save desktop-locals-to-save) added)))
                locals)))

;;;; Portable data

(defun warm-restart--portable-p (object)
  "Non-nil when OBJECT prints as data that reads back equal.
Markers, buffers, windows, frames, processes, records, compiled code and
the like are not; nor is a hash table of a test other than the built-in
three.  Shared and circular structure is walked once."
  (let ((seen (make-hash-table :test #'eq)))
    (cl-labels
        ((ok (x)
           (cond ((or (numberp x) (symbolp x) (bool-vector-p x)) t)
                 ((gethash x seen) t)
                 (t (puthash x t seen)
                    (cond ((stringp x) (cl-every #'ok (object-intervals x)))
                          ((consp x) (chain x))
                          ((and (vectorp x) (not (recordp x))) (cl-every #'ok x))
                          ((hash-table-p x)
                           (and (memq (hash-table-test x) '(eq eql equal))
                                (catch 'bad
                                  (maphash (lambda (k v) (unless (and (ok k) (ok v)) (throw 'bad nil))) x)
                                  t)))))))
         (chain (x)
           (let ((tail x) (good t))
             (while (and good (consp tail))
               (setq good (ok (car tail)) tail (cdr tail))
               (when (consp tail)
                 (if (gethash tail seen) (setq tail nil) (puthash tail t seen))))
             (and good (ok tail)))))
      (ok object))))

(defun warm-restart--holds-secret-p (object)
  "Whether OBJECT is a secret (`warm-restart--secret-p') or holds one in any
container `warm-restart--portable-p' admits: a list, a vector, a hash
table's keys and values, a string's properties.  Each is walked once."
  (let ((todo (list object)) (seen nil) (found nil))
    (while (and todo (not found))
      (let ((x (pop todo)))
        (unless (or (symbolp x) (numberp x) (and seen (gethash x seen)))
          (puthash x t (or seen (setq seen (make-hash-table :test #'eq))))
          (cond ((stringp x) (setq found (warm-restart--secret-p x)) (push (object-intervals x) todo))
                ((consp x) (push (cdr x) todo) (push (car x) todo))
                ((and (vectorp x) (not (recordp x))) (mapc (lambda (o) (push o todo)) x))
                ((hash-table-p x) (maphash (lambda (k v) (push k todo) (push v todo)) x))))))
    found))

(defun warm-restart--strip (object &optional keep)
  "OBJECT with each string in it starred where it holds a secret
\(`warm-restart-redacted'), wherever `warm-restart--holds-secret-p' looks,
and, unless KEEP, without text properties.  OBJECT itself stays as it is:
what needs a change is copied, shared and circular structure as such."
  (if (and keep (not (warm-restart--holds-secret-p object)))
      object
    (let ((copies (make-hash-table :test #'eq)))
      (cl-labels
          ((copy (x)
             (cond ((or (symbolp x) (numberp x)) x)
                   ((gethash x copies))
                   ((stringp x) (puthash x (if (and keep (not (warm-restart--holds-secret-p x))) x (warm-restart-redacted x)) copies))
                   ((consp x) (chain x))
                   ((and (vectorp x) (not (recordp x)))
                    (let ((new (puthash x (make-vector (length x) nil) copies)))
                      (dotimes (i (length x)) (aset new i (copy (aref x i))))
                      new))
                   ((hash-table-p x)
                    (let ((new (puthash x (copy-hash-table x) copies)))
                      (clrhash new)
                      (maphash (lambda (k v) (puthash (copy k) (copy v) new)) x)
                      new))
                   (t x)))
           ;; Along the list, not into it: a long one is no deep one.
           (chain (x)
             (let* ((head (puthash x (list nil) copies)) (new head))
               (setcar new (copy (car x)))
               (while (and (consp (cdr x)) (not (gethash (cdr x) copies)))
                 (setq x (cdr x))
                 (setcdr new (puthash x (list nil) copies))
                 (setq new (cdr new))
                 (setcar new (copy (car x))))
               (setcdr new (copy (cdr x)))
               head)))
        (copy object)))))

(defun warm-restart--secret-p (value)
  "Whether VALUE is a string holding a secret, which no image holds: text
with the `romacs-secret' property anywhere, as the password manager
marks its secrets."
  (and (stringp value) (text-property-not-all 0 (length value) 'romacs-secret nil value) t))

(defun warm-restart--parts ()
  "The parts `warm-restart-image-part-functions' give, as printable data:
a part that is not data is left out, and its secrets are starred."
  (let ((parts nil))
    (run-hook-wrapped 'warm-restart-image-part-functions
                      (lambda (function)
                        (when-let* ((part (condition-case nil (funcall function) (error nil))))
                          (when (and (symbolp (car-safe part)) (warm-restart--portable-p (cdr part)))
                            (push (cons (car part) (warm-restart--strip (cdr part) t)) parts)))
                        nil))
    (nreverse parts)))

;;;; Reading and writing

(defun warm-restart--print (form)
  "FORM printed under fixed bindings, so ambient printer settings never
reach an image, each secret in it starred.  `print-secrets' stars what
nothing looked into before, a buffer's name; it keeps what else marked
text carries, a checksum of it too, so data goes through
`warm-restart--strip' first."
  (let ((print-length nil) (print-level nil) (print-circle t) (print-gensym t)
        (print-escape-newlines nil) (print-escape-nonascii nil)
        (print-escape-multibyte nil) (print-escape-control-characters nil)
        (print-continuous-numbering nil) (print-number-table nil)
        (float-output-format nil) (print-integers-as-characters nil)
        (print-charset-text-property nil) (print-quoted t) (print-secrets 'star))
    (prin1-to-string form)))

(defun warm-restart--invalid (form blobs)
  "Why FORM, with BLOBS, is not an image this build can apply, or nil."
  (let ((ids (make-hash-table :test #'equal))
        (records (plist-get form :buffers)))
    (cond
     ((not (eql (plist-get form :schema) warm-restart--schema))
      (format "image schema %S; this build reads %d" (plist-get form :schema) warm-restart--schema))
     ((not (proper-list-p records)) "its buffers are not a list")
     (t (cl-loop for record in records
                 for id = (plist-get record :id)
                 for blob = (plist-get record :blob)
                 for strategy = (plist-get record :strategy)
                 unless (and (stringp id) (stringp (plist-get record :name)) (not (gethash id ids)))
                 return (format "record %S has no name or a repeated id" id)
                 do (puthash id t ids)
                 unless (memq strategy '(file text indirect handler))
                 return (format "record %S has strategy %S" id strategy)
                 unless (or (null blob) (and (natnump blob) (< blob (length blobs))))
                 return (format "record %S names blob %S of %d" id blob (length blobs))
                 when (and (eq strategy 'text) (null blob)) return (format "text record %S has no blob" id)
                 when (and (eq strategy 'file) (not (stringp (plist-get record :file))))
                 return (format "file record %S has no file" id)
                 finally return
                 (cl-loop for record in records
                          when (and (eq (plist-get record :strategy) 'indirect)
                                    (not (gethash (plist-get record :base) ids)))
                          return (format "indirect record %S has no base" (plist-get record :id))))))))

(defun warm-restart--fold-starred (form)
  "FORM, an image's, with the copies a build before this one set apart
\(`:starred': a file's text, its secrets starred) among its buffers, each
an inert text record headed as a companion is, offered to be saved at
exit, and the lost entries that named them for older readers gone.
Delete this once no installed image has a `:starred' list: one install
after the build that stopped writing them."
  (let ((starred (plist-get form :starred)))
    (if (not (and (consp starred) (proper-list-p starred) (proper-list-p (plist-get form :buffers))))
        form
      (thread-first form
                    (plist-put :buffers
                               (append (plist-get form :buffers)
                                       (mapcar (lambda (r)
                                                 (if (not (eq (plist-get r :strategy) 'starred))
                                                     r
                                                   (thread-first (copy-sequence r)
                                                                 (plist-put :strategy 'text) (plist-put :companion (plist-get r :copy-of))
                                                                 (plist-put :mode 'fundamental-mode) (plist-put :minor-modes nil)
                                                                 (plist-put :modified t)
                                                                 (plist-put :locals (append (plist-get r :locals)
                                                                                            (list (cons 'header-line-format
                                                                                                        (format "Text of %s, its secrets starred"
                                                                                                                (plist-get r :copy-of)))
                                                                                                  (cons 'buffer-offer-save t)))))))
                                               starred)))
                    (plist-put :starred nil)
                    (plist-put :lost (cl-remove-if (lambda (e) (plist-get e :starred)) (plist-get form :lost)))))))

(defun warm-restart--read (file)
  "The form and the blob vector of image FILE, checked whole before any of
it is applied."
  (pcase-let* ((`(,text . ,blobs) (romacs--session-image-read file))
               (`(,form . ,end) (read-from-string text))
               (form (warm-restart--fold-starred form)))
    (when-let* ((why (or (and (/= end (length text)) "text after the image's form")
                         (warm-restart--invalid form blobs))))
      (error "Not a usable session image: %s" why))
    (cons form blobs)))

(defun warm-restart--ordered (records)
  "RECORDS in the order they are restored: each indirect buffer after the
buffers it may be based on."
  (append (cl-remove 'indirect records :key (lambda (r) (plist-get r :strategy)))
          (cl-remove-if-not (lambda (r) (eq (plist-get r :strategy) 'indirect)) records)))

(provide 'warm-restart-image)
;;; warm-restart-image.el ends here
