;;; romacs-revert.el --- Reread a visited file -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; What `revert-buffer' reads a visited file with: the plain reader, and
;; the delicate one that keeps markers, properties and overlays.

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

;;;###autoload
(defun romacs-revert-auto-save-coding ()
  "The coding system to read this buffer's auto-save file with.
It holds the buffer's own characters: internal text, or plain bytes."
  (if enable-multibyte-characters 'auto-save-coding 'no-conversion))

(defun romacs-revert--handler-needs-text-p (file-name coding)
  "Non-nil if FILE-NAME's handler must find a text buffer to read CODING into.
A native read switches the buffer itself.  A handler's cannot yet."
  (and coding (not enable-multibyte-characters)
       (find-file-name-handler file-name 'insert-file-contents)
       (not (memq (coding-system-base coding) '(no-conversion raw-text)))))

(defun romacs-revert--insert (file-name visit)
  "Replace the buffer with FILE-NAME, visiting it if VISIT.  Point is kept."
  (if revert-buffer-preserve-modes
      (let ((buffer-file-format buffer-file-format))
        (insert-file-contents file-name visit nil nil 'if-regular))
    (insert-file-contents file-name visit nil nil 'if-regular)))

;;;###autoload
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

;;;###autoload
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
What the file leaves open, as plain ASCII does, is no difference."
  (let ((eol (coding-system-eol-type used)))
    (and (or (null used) (eq (coding-system-type used) 'undecided)
             (eq (coding-system-base used) (coding-system-base buffer-file-coding-system)))
         (or (vectorp eol) (eql eol (coding-system-eol-type buffer-file-coding-system))))))

(defun romacs-revert--replace-delicately (file-name)
  "Replace this text buffer with the text of FILE-NAME, keeping what is equal.
Return (KEPT), where KEPT is nil if that took too long and all of it was
replaced, or nil, changing nothing, if only a whole read can show the file."
  (let ((buffer (current-buffer))
        (coding-system-for-read (romacs-revert--asked-coding)))
    (with-temp-buffer
      (insert-file-contents file-name)
      (let ((source (current-buffer)) (used last-coding-system-used)
            (raw (memq 'eight-bit (find-charset-region (point-min) (point-max)))))
        (with-current-buffer buffer
          (unless (or raw (not (romacs-revert--same-coding-p used)))
            (save-excursion
              (save-restriction
                (widen)
                (let ((buffer-file-name nil))
                  (list (replace-region-contents
                         (point-min) (point-max) source
                         revert-buffer-with-fine-grain-max-seconds)))))))))))

;;;###autoload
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

A buffer of bytes, and a file that is now bytes or in another coding
system, is reread whole by the default function."
  (romacs-revert--check-file file-name)
  (let ((replaced (and enable-multibyte-characters
                       (romacs-revert--replace-delicately file-name))))
    (setq romacs-revert--delicately (car replaced))
    (if (not replaced)
        (revert-buffer-insert-file-contents--default-function file-name auto-save-p)
      (set-buffer-modified-p nil)
      (set-visited-file-modtime))))

;;;###autoload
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

;;;###autoload
(defun romacs-revert-refused-p ()
  "Whether `romacs-revert-automatically' failed on the file as it is now."
  (and romacs-revert--refused (equal romacs-revert--refused (romacs-revert--file-version))))

;;;###autoload
(defun romacs-revert-automatically ()
  "Revert the current buffer, keeping its modes, without asking.
A deleted file leaves the buffer unchanged (bug#23276).  If the file
cannot be reread, say why, once for each version of it."
  (condition-case err
      (progn
        (revert-buffer 'ignore-auto 'dont-ask 'preserve-modes)
        (setq romacs-revert--refused nil))
    (error
     (when-let* ((version (romacs-revert--file-version)))
       (setq romacs-revert--refused version)
       (message "Cannot revert `%s': %s" (buffer-name) (error-message-string err))))))

;;;; Reading again in another session

;;;###autoload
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
