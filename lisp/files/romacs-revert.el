;;; romacs-revert.el --- Reread a visited file -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; What `revert-buffer' reads a visited file with: the plain reader, and
;; the delicate one that keeps markers, properties and overlays.  files.el
;; calls it, so loadup loads it next.

;;; Code:

(defun romacs-revert--check-file (file-name)
  "Signal an error unless FILE-NAME can be read."
  (cond
   ((not (file-exists-p file-name))
    (error (if buffer-file-number "File %s no longer exists!" "Cannot revert nonexistent file %s")
           file-name))
   ((not (file-readable-p file-name))
    (error (if buffer-file-number "File %s no longer readable!" "Cannot revert unreadable file %s")
           file-name))))

(defun romacs-revert--asked-coding ()
  "The coding system the user asked to read this file with, or nil."
  (or coding-system-for-read (car buffer-file-coding-system-explicit)))

(defun romacs-revert-auto-save-coding ()
  "The coding system to read this buffer's auto-save file with.
It holds the buffer's own characters: internal text, or plain bytes."
  (if enable-multibyte-characters 'auto-save-coding 'no-conversion))

(defun romacs-revert--handler-needs-text-p (file-name coding)
  "Non-nil if FILE-NAME's handler must find a text buffer to read CODING into.
Native reads, remote files and compressed files switch the buffer themselves."
  (when-let* ((coding)
              ((not enable-multibyte-characters))
              (handler (find-file-name-handler file-name 'insert-file-contents)))
    (and (not (memq handler '(jka-compr-handler romacs-remote-file-name-handler)))
         (not (memq (coding-system-base coding) '(no-conversion raw-text))))))

(defun romacs-revert--insert (file-name visit)
  "Replace the buffer with FILE-NAME, visiting it if VISIT.  Point is kept."
  (if revert-buffer-preserve-modes
      (let ((buffer-file-format buffer-file-format))
        (insert-file-contents file-name visit nil nil 'if-regular))
    (insert-file-contents file-name visit nil nil 'if-regular)))

(defun revert-buffer-insert-file-contents--default-function (file-name auto-save-p)
  "Default function for `revert-buffer-insert-file-contents-function'.
The function `revert-buffer--default' calls this.
FILE-NAME is the name of the file.  AUTO-SAVE-P is non-nil if this is
an auto-save file."
  (romacs-revert--check-file file-name)
  (widen)
  (if auto-save-p
      ;; The visited file keeps its own coding system.
      (let ((coding-system-for-read (romacs-revert-auto-save-coding))
            (coding buffer-file-coding-system))
        (romacs-revert--insert file-name nil)
        (setq buffer-file-coding-system coding))
    (let ((coding-system-for-read (romacs-revert--asked-coding))
          (coding (and (local-variable-p 'buffer-file-coding-system) (list buffer-file-coding-system)))
          read)
      (when (romacs-revert--handler-needs-text-p file-name coding-system-for-read)
        (set-buffer-multibyte t))
      ;; The read then sets a coding system by the file alone.
      (kill-local-variable 'buffer-file-coding-system)
      (unwind-protect
          (prog1 (romacs-revert--insert file-name t) (setq read t))
        (unless (or read (null coding))
          (setq buffer-file-coding-system (car coding)))))))

(defun romacs-revert-settle-undo (switched old-time)
  "Drop undo entries that the text just reread has made wrong.
SWITCHED is non-nil if the buffer went from text to bytes or back: no
entry fits the new characters.  OLD-TIME is the file's time before, if
the file had changed."
  (cond
   ((not (listp buffer-undo-list)))
   (switched (setq buffer-undo-list nil))
   ;; Undo knows the unmodified text by the file's time alone.  If the new
   ;; version has the old one's, no text before it is the file's: nil is
   ;; the time of no version.
   ((and old-time (time-equal-p old-time (visited-file-modtime)))
    (dolist (entry buffer-undo-list)
      (when (eq (car-safe entry) t) (setcdr entry nil))))))

(defvar revert-buffer-with-fine-grain-max-seconds 2.0
  "Maximum time that `revert-buffer-with-fine-grain' should use.
The command tries to preserve markers, properties and overlays.
If the operation takes more than this time, a single
delete+insert is performed.  Actually, this value is passed as
the MAX-SECS argument to the function `replace-region-contents',
so it is not ensured that the whole execution won't take longer.
See `replace-region-contents' for more details.")

(defvar romacs-revert--delicately nil
  "Whether the revert in progress kept markers, properties and overlays.")

(defun romacs-revert--same-coding-p (used)
  "Whether USED, which read the file now, is this buffer's coding system.
Plain ASCII leaves it open.  That is no difference to UTF-8, but it is to
one the file had named, by a cookie or a byte order mark now gone."
  (let ((coding buffer-file-coding-system) (eol (coding-system-eol-type used)))
    (and (if (or (null used) (eq (coding-system-type used) 'undecided))
             (or (null coding) (memq (coding-system-base coding) '(utf-8 prefer-utf-8 undecided)))
           (eq (coding-system-base used) (coding-system-base coding)))
         (or (vectorp eol) (eql eol (coding-system-eol-type coding))))))

(defun romacs-revert--unicode-p ()
  "Whether this buffer holds Unicode characters only.
A plain read also decodes UTF-8 past U+10FFFF, which a visit takes for
bytes.  Surrogates and raw bytes are no Unicode characters either."
  (save-excursion
    (goto-char (point-min))
    (skip-chars-forward "\0-\xd7ff\xe000-\x10ffff")
    (eobp)))

(defun romacs-revert--visit-agrees-p (file-name used)
  "Whether a visit would read FILE-NAME, whose text is here, with USED too.
A plain read guesses at what is not UTF-8.  A visit does not: it wants the
coding system asked for, or named by the file.  What a byte order mark
names is left to the visit, which checks the whole file against it."
  (or coding-system-for-read (null used)
      (eq (coding-system-type used) 'undecided)
      (eq (coding-system-base used) 'utf-8)
      (when-let* (((not (coding-system-get used :bom)))
                  (set-auto-coding-function)
                  (named (save-excursion
                           (goto-char (point-min))
                           (let ((romacs--visit-decides-coding t))
                             (funcall set-auto-coding-function file-name (buffer-size))))))
        (eq (coding-system-base named) (coding-system-base used)))))

(defun romacs-revert--replace-delicately (file-name)
  "Replace this text buffer with the text of FILE-NAME, keeping what is equal.
Return (KEPT), where KEPT is nil if that took too long and all of it was
replaced, or nil, changing nothing, if only a whole read can show the file."
  (let ((buffer (current-buffer))
        (coding-system-for-read (romacs-revert--asked-coding)))
    (with-temp-buffer
      (when (if coding-system-for-read
                (insert-file-contents file-name)
              (ignore-errors (insert-file-contents file-name)))
        (let* ((source (current-buffer)) (used last-coding-system-used)
               (text (and (romacs-revert--unicode-p)
                          (romacs-revert--visit-agrees-p file-name used))))
          (with-current-buffer buffer
            (when (and text (romacs-revert--same-coding-p used))
              (save-excursion
                (save-restriction
                  (widen)
                  (let ((buffer-file-name nil))
                    (list (replace-region-contents
                           (point-min) (point-max) source
                           revert-buffer-with-fine-grain-max-seconds))))))))))))

(defun revert-buffer-insert-file-contents-delicately (file-name auto-save-p)
  "Optional function for `revert-buffer-insert-file-contents-function'.
The function `revert-buffer-with-fine-grain' uses this function by binding
`revert-buffer-insert-file-contents-function' to it.

As with `revert-buffer-insert-file-contents--default-function', FILE-NAME is
the name of the file and AUTO-SAVE-P is non-nil if this is an auto-save file.
Since calling `replace-region-contents' can take a long time, depending of
the number of changes made to the buffer, it uses the value of the variable
`revert-buffer-with-fine-grain-max-seconds' as a maximum time to try delicately
reverting the buffer.  If it fails, it does a delete+insert.  For more details,
see `replace-region-contents'.

An auto-save file, a buffer of bytes, and a file that is now bytes or in
another coding system are reread whole by the default function."
  (romacs-revert--check-file file-name)
  (let ((replaced (and (not auto-save-p) enable-multibyte-characters
                       (romacs-revert--replace-delicately file-name))))
    (setq romacs-revert--delicately (car replaced))
    (if (not replaced)
        (revert-buffer-insert-file-contents--default-function file-name auto-save-p)
      (set-buffer-modified-p nil)
      (set-visited-file-modtime))))

(defun revert-buffer-with-fine-grain (&optional ignore-auto noconfirm)
  "Revert buffer preserving markers, overlays, etc.
This command is an alternative to `revert-buffer' because it tries to be as
non-destructive as possible, preserving markers, properties and overlays.
Binds `revert-buffer-insert-file-contents-function' to the function
`revert-buffer-insert-file-contents-delicately'.  Return non-nil if they
were preserved.

With a prefix argument, offer to revert from latest auto-save file.  For more
details on the arguments, see `revert-buffer'."
  ;; See revert-buffer for an explanation of this.
  (interactive (list (not current-prefix-arg)))
  (let ((revert-buffer-insert-file-contents-function
         #'revert-buffer-insert-file-contents-delicately)
        (romacs-revert--delicately nil))
    (revert-buffer ignore-auto noconfirm t)
    romacs-revert--delicately))

;;;; Reverting unasked

(defvar-local romacs-revert--refused nil
  "The time and size of the file that an automatic revert could not reread.")

(defun romacs-revert--file-version ()
  "The time and size of the visited file, or nil if there is none."
  (when-let* ((buffer-file-name) (attributes (ignore-errors (file-attributes buffer-file-name))))
    (list (file-attribute-modification-time attributes) (file-attribute-size attributes))))

(defun romacs-revert--shared-p ()
  "Whether an indirect buffer shares this buffer's text."
  (let ((buffer (current-buffer)))
    (seq-some (lambda (other) (eq (buffer-base-buffer other) buffer)) (buffer-list))))

(defun romacs-revert-refused-p ()
  "Whether reverting again is no use yet: this version of the file could
not be reread, and another buffer still shares the text."
  (and romacs-revert--refused (romacs-revert--shared-p)
       (equal romacs-revert--refused (romacs-revert--file-version))))

(defun romacs-revert-automatically ()
  "Revert the current buffer, keeping its modes, without asking.
Return nil if its file is there but cannot be reread, and say why, once
for each version of it.  A deleted file leaves the buffer unchanged
\(bug#23276)."
  (condition-case err
      (progn
        (revert-buffer 'ignore-auto 'dont-ask 'preserve-modes)
        (setq romacs-revert--refused nil)
        t)
    (error
     (let ((version (romacs-revert--file-version)))
       (unless (or (null version) (equal version romacs-revert--refused))
         (setq romacs-revert--refused version)
         (message "Cannot revert `%s': %s" (buffer-name) (error-message-string err)))
       (null version)))))

;;;; Reading again in another session

(defun romacs-revert-recorded-coding (coding)
  "CODING, recorded with a file, if a new visit must be told it, or nil.
A visit finds Unicode and bytes by itself, and sees when the file has
become the other.  Told UTF-8, it would read bytes as broken text."
  (and coding (coding-system-p coding)
       (not (eq (coding-system-type coding) 'undecided))
       (not (memq (coding-system-base coding) '(utf-8 no-conversion)))
       (not (coding-system-get coding :bom))
       coding))

(provide 'romacs-revert)
;;; romacs-revert.el ends here
