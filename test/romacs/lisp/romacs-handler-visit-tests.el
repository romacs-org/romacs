;;; romacs-handler-visit-tests.el --- What a file name handler's read must keep -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)

(defun romacs-handler-visit--sealed-handler (operation &rest args)
  "Insert a file's bytes and decode them in place, as `epa-file-handler' does."
  (let ((inhibit-file-name-handlers (list #'romacs-handler-visit--sealed-handler))
        (inhibit-file-name-operation operation))
    (if (not (eq operation 'insert-file-contents))
        (apply operation args)
      (pcase-let* ((`(,file ,visit ,beg ,end ,replace) args)
                   (bytes (with-temp-buffer
                            (set-buffer-multibyte nil)
                            (insert-file-contents-literally file)
                            (buffer-string)))
                   (buffer-file-name nil))
        (when replace (erase-buffer))
        (save-excursion
          (save-restriction
            (narrow-to-region (point) (point))
            (insert bytes)
            (decode-coding-inserted-region (point-min) (point-max) file visit beg end replace)
            (list file (buffer-size))))))))

(ert-deftest romacs-handler-visit-revert-reads-text-after-bytes ()
  "A handler that decodes what it inserted needs a text buffer to do it in."
  (let* ((dir (file-name-as-directory (make-temp-file "handler-visit-" t)))
         (file (concat dir "f.sealed"))
         (file-name-handler-alist
          (cons '("\\.sealed\\'" . romacs-handler-visit--sealed-handler) file-name-handler-alist))
         (coding-system-for-write 'no-conversion)
         (make-backup-files nil) (create-lockfiles nil))
    (unwind-protect
        (pcase-dolist (`(,bytes ,coding ,text) '(("\316\261\n" utf-8 "α\n") ("caf\351\n" iso-latin-1 "café\n")))
          (write-region bytes nil file nil 'silent)
          (with-temp-buffer
            (insert "bytes")
            (set-buffer-multibyte nil)
            (setq buffer-file-name file)
            (set-visited-file-modtime)
            (let ((coding-system-for-read coding)) (revert-buffer t t))
            (should (equal (list enable-multibyte-characters (buffer-string)
                                 (coding-system-base buffer-file-coding-system))
                           (list t text coding)))
            (set-buffer-modified-p nil)))
      (delete-directory dir t))))

(ert-deftest romacs-handler-visit-missing-compressed-file ()
  "An empty new buffer visits it.  One that visits it already keeps its state."
  (let* ((dir (file-name-as-directory (make-temp-file "handler-visit-" t)))
         (file (concat dir "f.txt.gz"))
         (make-backup-files nil) (create-lockfiles t)
         (state (lambda ()
                  (list buffer-file-name (visited-file-modtime) (buffer-modified-p)
                        (copy-tree buffer-undo-list) (file-locked-p file) (buffer-string))))
         buffer)
    (unwind-protect
        (progn
          (with-temp-buffer
            (should-error (insert-file-contents file t) :type 'file-missing)
            (should (equal buffer-file-name file)))
          (write-region "text\n" nil file nil 'silent)
          (setq buffer (find-file-noselect file))
          (with-current-buffer buffer
            (buffer-enable-undo)
            (erase-buffer)
            (delete-file file)
            (let ((before (funcall state)))
              (should (equal (list (nth 2 before) (nth 4 before)) '(t t)))
              (should-error (insert-file-contents file t nil nil t) :type 'file-missing)
              (should (equal (funcall state) before)))))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer))
      (delete-directory dir t))))

;;; romacs-handler-visit-tests.el ends here
