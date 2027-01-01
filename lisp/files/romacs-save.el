;;; romacs-save.el --- Save a buffer by replacement -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; A temporary output needs the visited name to select file handlers.
;; Only the rename installs those bytes.  A callback in either operation
;; can wait, edit the buffer, or even save it again.

;;; Code:

(defvar romacs--pending-visit nil
  "Temporary output and source buffer for a save by replacement.
When bound to (TEMP BUFFER), `write-region' records its visit and the
buffer modification tick as the tail of this list.  A nested save that
installed the same buffer records (installed VISIT FILE CODING) there.")

(defun romacs-save--modes (file)
  "Return the attributes to keep when FILE is replaced."
  (list (or (file-modes file) (logand ?\666 (default-file-modes)))
        (with-demoted-errors "Error getting extended attributes: %s"
          (file-extended-attributes file))
        file))

(defun romacs-save--stage (temp file)
  "Write this buffer to TEMP for FILE and return its visit, tick and coding."
  (let ((romacs--pending-visit (list temp (current-buffer)))
        (old-time (visited-file-modtime))
        (identity (file-attribute-file-identifier (file-attributes temp)))
        written)
    (unwind-protect
        (progn
          (clear-visited-file-modtime)
          (let ((coding-system-for-write (if files--contents-buffer 'no-conversion coding-system-for-write)))
            (write-region (files--contents-bytes) nil temp nil file buffer-file-truename))
          (setq written (cons (cddr romacs--pending-visit) last-coding-system-used)))
      (unless written
        ;; A failed encoder left our staging file.  A handler may instead
        ;; have installed the save or reused its name.
        (with-demoted-errors "Cannot remove temporary file: %s"
          (when (and identity (null (cddr romacs--pending-visit))
                     (equal identity (file-attribute-file-identifier (file-attributes temp))))
            (delete-file temp))))
      (when (and (equal buffer-file-name file)
                 (or (null (cddr romacs--pending-visit))
                     (eql (caddr romacs--pending-visit) (romacs--file-visit-id))))
        (set-visited-file-modtime old-time)))))

(defun romacs-save--replacement-attributes (target temp)
  "Return TEMP's attributes, refusing a change of ownership for a file view."
  (let ((new (file-attributes temp 'integer)))
    (when-let* ((files--contents-buffer) (old (file-attributes target 'integer)))
      (unless (equal (file-attribute-user-id old) (file-attribute-user-id new))
        (error "Replacing %s would change its owner" target))
      (let ((group (file-attribute-group-id old)))
        (unless (equal group (file-attribute-group-id new))
          (let ((default-directory (file-name-directory temp)))
            (unless (and (integerp group)
                         (eq 0 (process-file "chgrp" nil nil nil
                                             (number-to-string group) (file-local-name temp)))
                         (setq new (file-attributes temp 'integer))
                         (equal group (file-attribute-group-id new)))
              (error "Cannot preserve group %s of %s" group target))))))
    new))

(defun romacs-save--target (file)
  "Return the file to replace for a visit to FILE."
  (if (and file-preserve-symlinks-on-save (file-symlink-p file))
      (file-chase-links file)
    file))

(defun romacs-save--rename (temp target attributes stamp)
  "Replace TARGET, cleaning up a refused rename while the staged text is safe."
  (condition-case err
      (rename-file temp target t)
    (file-error
     ;; A handler may have changed the visit or reused the temporary name.
     (with-demoted-errors "Cannot remove temporary file: %s"
       (when (and (equal attributes (file-attributes temp 'integer))
                  (eql (car stamp) (romacs--file-visit-id))
                  (= (cdr stamp) (buffer-modified-tick)))
         (delete-file temp)))
     (signal (car err) (cdr err)))))

(defun romacs-save--install (pending temp file target)
  "Install TEMP at TARGET if the PENDING write still owns FILE's visit."
  (let* ((stamp (car pending))
         (attributes (romacs-save--replacement-attributes target temp))
         (time (file-attribute-modification-time attributes)))
    (unless (and stamp time (equal buffer-file-name file)
                 (equal target (romacs-save--target file)))
      (error "File changed during save of %s" file))
    (cond
     ((eql (car stamp) (romacs--file-visit-id))
      (romacs-save--rename temp target attributes stamp)
      (unless (equal buffer-file-name file)
        (error "Buffer changed files during save of %s" file))
      (set-visited-file-modtime time)
      ;; A handler may still have the destination locked.  Recheck
      ;; after unlocking since the unlock can run arbitrary Lisp.
      (when (= (cdr stamp) (buffer-modified-tick)) (unlock-buffer))
      (unless (and (equal buffer-file-name file) (= (car stamp) (romacs--file-visit-id)))
        ;; A nested save can have marked newer text clean just before
        ;; the older rename replaced its output.
        (restore-buffer-modified-p t)
        (error "Buffer changed visits during save of %s" file))
      (when (= (cdr stamp) (buffer-modified-tick))
        (let ((inhibit-modification-hooks t))
          (set-buffer-modified-p nil)))
      (unless (or save-silently noninteractive) (message "Wrote %s" file))
      (setq last-coding-system-used (cdr pending)))
     ((and (eq (car stamp) 'installed)
           (equal (nth 2 stamp) file)
           (eql (cadr stamp) (romacs--file-visit-id))
           (not (buffer-modified-p))
           (verify-visited-file-modtime))
      (delete-file temp)
      (setq last-coding-system-used (nth 3 stamp)))
     (t
      ;; An indirect buffer can mark the shared text clean by visiting
      ;; a different file.  Its visit says nothing about FILE.
      (restore-buffer-modified-p t)
      (error "Buffer changed visits during save of %s" file)))
    (when (eq (cadr romacs--pending-visit) (current-buffer))
      (setcdr (cdr romacs--pending-visit)
              (if (eq (car stamp) 'installed)
                  stamp
                (list 'installed (car stamp) file (cdr pending)))))))

(defun romacs-save-by-rename (modes)
  "Replace the visited file and return MODES or the attributes to restore."
  (let* ((file (copy-sequence buffer-file-name))
         (lock-name (copy-sequence (or buffer-file-truename file)))
         (target (romacs-save--target file))
         (was-locked (eq (ignore-errors (file-locked-p lock-name)) t))
         (temp (let ((coding-system-for-write 'no-conversion)
                     (coding-system-require-warning nil))
                 (make-temp-file (concat target ".tmp"))))
         pending)
    (unwind-protect
        (progn
          (setq pending (romacs-save--stage temp file))
          (let ((attributes (or modes (romacs-save--modes file))))
            (romacs-save--install pending temp file target)
            attributes))
      (when (and (or pending was-locked)
                 (buffer-modified-p)
                 (equal buffer-file-name file)
                 (not (eq (ignore-errors (file-locked-p lock-name)) t)))
        (with-demoted-errors "Cannot restore file lock: %s" (lock-buffer))))))

(provide 'romacs-save)
;;; romacs-save.el ends here
