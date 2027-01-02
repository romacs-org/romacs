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

(defvar org-output--edited nil
  "Files changed on disk with unsaved edits in a visiting buffer.")

(defvar org-output--temporary nil
  "Directory standing in for an unusable state directory in this session.")

(defun org-output--path (name)
  "Return the path of NAME in Org's output state, making its directory."
  (with-file-modes #o700
    (or (ignore-errors
          (let* ((path (expand-file-name (concat "romacs/org-output/" name) (xdg-state-home)))
                 (dir (file-name-directory path)))
            (make-directory dir t)
            (and (file-writable-p dir) path)))
        (progn
          (unless org-output--temporary
            (setq org-output--temporary (make-temp-file "org-output-" t)))
          (let ((path (expand-file-name name org-output--temporary)))
            (make-directory (file-name-directory path) t)
            path)))))

(defun org-output--host-digests (files)
  "Ask the common host of FILES for their SHA-256 digests in order."
  (let ((default-directory (file-name-directory (car files)))
        (args (mapcar #'file-local-name files)))
    (with-temp-buffer
      (catch 'digests
        (dolist (command '(("sha256sum") ("shasum" "-a" "256")))
          (erase-buffer)
          (when (ignore-errors
                  (zerop (apply #'process-file (car command) nil t nil (append (cdr command) args))))
            (let ((lines (split-string (buffer-string) "\n" t)))
              (when (and (= (length lines) (length files))
                         (seq-every-p (lambda (s) (string-match-p "\\`[0-9a-f]\\{64\\} " s)) lines))
                (throw 'digests (mapcar (lambda (s) (substring s 0 64)) lines))))))))))

(defun org-output--digests (files)
  "Return SHA-256 for each nonempty regular file in FILES, nil otherwise."
  (let ((hashes (make-hash-table :test #'equal)) external)
    (dolist (file files)
      (when (and file (file-regular-p file))
        (let ((size (file-attribute-size (file-attributes (file-truename file)))))
          (when (> size 0)
            (if (or (file-remote-p file) (> size 8000000)) (push file external)
              (puthash file (org-output--read-digest file) hashes))))))
    (let ((hosts (seq-group-by #'file-remote-p external)))
      (while-let ((batch (cdr (pop hosts))))
        (let ((sums (org-output--host-digests batch)))
          (dolist (file batch) (puthash file (or (pop sums) (org-output--read-digest file)) hashes)))))
    (mapcar (lambda (file) (gethash file hashes)) files)))

(defun org-output--read-digest (file)
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (secure-hash 'sha256 (current-buffer))))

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
  (when (or failure org-output--edited (and notes (not noninteractive)))
    (let ((text
           (concat failure
                   (cond
                    (org-output--edited
                     (format "%s changed on disk. Unsaved edits kept.%s"
                             (mapconcat #'file-name-nondirectory org-output--edited ", ")
                             (if notes " See *Messages* for kept copies." "")))
                    ((cdr notes)
                     (format "Replaced %d files. Your earlier versions are kept, see *Messages*"
                             (length notes)))
                    (notes
                     (format "Replaced %s. Your earlier version is kept, see *Messages*"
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
    (when-let* (((listp org-output--notes))
                (buffer (find-buffer-visiting file))
                ((buffer-modified-p buffer)))
      (cl-pushnew file org-output--edited :test #'equal))
    (org-output--record file after)))

(defun org-output--record (file digest)
  (when digest
    (with-demoted-errors "Cannot remember Org output: %S"
      (let ((marker (org-output--marker file digest)))
        (unless (file-exists-p marker)
          (write-region "" nil marker nil 'silent))))))

(defun org-output-remember (files)
  "Remember the contents of FILES after a publisher finishes processing them."
  (cl-mapc #'org-output--record files (org-output--digests files)))

(defun org-output-call (files function)
  "Call FUNCTION, keeping what Org did not write in FILES, a name or a list.
The outermost call reports what was replaced, once."
  (if (eq org-output--notes 'none)
      (let ((org-output--notes nil) (org-output--edited nil))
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

(put 'org-output-call 'romacs-lint-cost '(write . "hashes outputs and copies earlier versions"))

(defmacro org-with-output (files &rest body)
  "Run BODY, which may replace FILES, keeping what Org did not write there.
FILES is a name, a list of them, or nil to report nested writes together."
  (declare (indent 1) (debug t))
  `(org-output-call ,files (lambda () ,@body)))

(defun org-output-refresh-visitor (file)
  "Return the buffer visiting FILE, refreshing it from disk only if clean."
  (when-let* ((buffer (find-buffer-visiting file)))
    (with-current-buffer buffer
      (unless (buffer-modified-p) (revert-buffer t t t)))
    buffer))

(defun org-output-write-buffer (file &optional visit)
  "Write the prepared buffer to FILE, keeping earlier content.
VISIT is passed to `write-region'."
  (org-with-output file (write-region nil nil file nil visit)))

(provide 'org-output)
;;; org-output.el ends here
