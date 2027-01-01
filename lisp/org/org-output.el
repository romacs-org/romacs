;;; org-output.el --- Keep what Org did not write  -*- lexical-binding: t; -*-

;;; Commentary:
;; Org remembers each digest at the name it wrote.  When a command replaces
;; a file holding anything else, the earlier version is kept and reported.
;; The empty digest markers are disposable.  The copies in kept/ are not.

;;; Code:

(require 'cl-lib)
(require 'xdg)
(declare-function romacs-layer-notify "romacs-layer" (text &optional kind))

(defvar org-output--notes 'none
  "Replacement notes, `none' outside a command or `stream' in an async child.")

(defun org-output--path (name)
  "Return the path of NAME in Org's output state, making its directory."
  (let ((path (expand-file-name (concat "romacs/org-output/" name) (xdg-state-home))))
    (with-file-modes #o700 (make-directory (file-name-directory path) t))
    path))

(defun org-output--digests (files)
  "Return SHA-256 for each of FILES, nil for missing or special files.
Read large local files together outside the VM where GNU cksum is available."
  (let* ((regular (mapcar (lambda (f) (and f (file-regular-p f) f)) files))
         (large (seq-filter
                 (lambda (f)
                   (and f (not (file-remote-p f))
                        (> (file-attribute-size (file-attributes (file-truename f))) 8000000)))
                 regular))
         (lines (and large (let ((default-directory "/"))
                             (ignore-errors (apply #'process-lines "cksum" "-a" "sha256" "--untagged" large))))))
    (mapcar (lambda (file)
              (when file
                (or (when (eq file (car large))
                      (pop large)
                      (when-let* ((line (pop lines)) ((string-match "\\`[0-9a-f]\\{64\\} " line)))
                        (substring line 0 64)))
                    (with-temp-buffer
                      (set-buffer-multibyte nil)
                      (insert-file-contents-literally file)
                      (secure-hash 'sha256 (current-buffer))))))
            regular)))

(defun org-output--marker (file digest)
  "Identify DIGEST at FILE, resolving directory aliases but not the final link."
  (let ((name (expand-file-name (file-name-nondirectory file)
                                (file-truename (file-name-directory file)))))
    (org-output--path (concat "written/" (secure-hash 'sha256 (concat digest name))))))

(defun org-output--keep (file digest)
  "Keep FILE unless Org wrote its DIGEST."
  (condition-case err
      (when (and digest (not (file-exists-p (org-output--marker file digest))))
        (let* ((dir (make-temp-file (org-output--path (format-time-string "kept/%F-")) t))
               (copy (expand-file-name (file-name-nondirectory file) dir)))
          (copy-file file copy)
          copy))
    (error (user-error "Cannot keep %s. %s" file (error-message-string err)))))

(defun org-output-report (notes &optional failure)
  "Log full paths in NOTES and show one summary with any async FAILURE."
  (let ((inhibit-message (not noninteractive))) (dolist (note notes) (message "%s" note)))
  (when (or failure (and notes (not noninteractive)))
    (let ((text (concat failure
                        (cond ((cdr notes) (format "Replaced %d files. Your earlier versions are kept, see *Messages*"
                                                   (length notes)))
                              (notes (format "Replaced %s. Your earlier version is kept, see *Messages*"
                                             (file-name-nondirectory (car notes))))))))
      (message "%s" text)
      (when (fboundp 'romacs-layer-notify) (romacs-layer-notify text (and failure 'error))))))

(defun org-output-notes-in (buffer)
  "Return the notes an asynchronous export printed in BUFFER."
  (with-current-buffer buffer
    (goto-char (point-min))
    (let (notes)
      (while (re-search-forward "^Org replaced .*, earlier version in .*" nil t)
        (push (match-string 0) notes))
      (nreverse notes))))

(defun org-output--settle (file before copy after)
  "Note COPY if FILE changed, otherwise drop it."
  (if (equal before after)
      (when copy (delete-directory (file-name-directory copy) t))
    (when copy
      (let ((note (format "Org replaced %s, earlier version in %s" file copy)))
        (if (eq org-output--notes 'stream) (message "%s" note) (push note org-output--notes))))
    (when after
      (with-demoted-errors "Cannot remember Org output: %S"
        (write-region "" nil (org-output--marker file after) nil 'silent)))))

(defun org-output-call (files function)
  "Call FUNCTION, keeping what Org did not write in FILES, a name or a list.
The outermost call reports what was replaced, once."
  (if (eq org-output--notes 'none)
      (let ((org-output--notes nil))
        (unwind-protect (org-output-call files function)
          (org-output-report (reverse org-output--notes))))
    (let* ((files (mapcar #'expand-file-name (ensure-list files)))
           (before (org-output--digests files))
           (copies (cl-mapcar #'org-output--keep files before)))
      (cl-mapc (lambda (copy original kept)
                 (when (and copy (not (equal original kept))) (error "Cannot verify %s" copy)))
               copies before (org-output--digests copies))
      (unwind-protect (funcall function)
        (cl-mapc #'org-output--settle files before copies (org-output--digests files))))))

(defmacro org-with-output (files &rest body)
  "Run BODY, which may replace FILES, keeping what Org did not write there.
FILES is a name, a list of them, or nil to report nested writes together."
  (declare (indent 1) (debug t))
  `(org-output-call ,files (lambda () ,@body)))

(provide 'org-output)
;;; org-output.el ends here
