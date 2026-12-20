;;; romacs-saveplace-tests.el --- Saving and restoring places -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'cl-lib)
(require 'dired)
(require 'ert)
(require 'ert-x)
(require 'saveplace)

(ert-deftest romacs-saveplace-remote-places-load-without-tramp ()
  ;; A places file naming files on remote hosts reads without loading
  ;; TRAMP: the first buffer whose mode reads the places (a restored
  ;; dired, a visit) waited a second for TRAMP to load, there and then.
  ;; The remote names stay as written; the local ones are expanded.
  (skip-unless (not (featurep 'tramp)))
  (let* ((file (make-temp-file "romacs-saveplace-" nil ".eld"
                               (prin1-to-string '(("/ssh:user@host:/srv/notes.org" . 10)
                                                  ("~/notes.org" . 20)
                                                  ("/ssh:user@host:/srv/" (dired-filename . "/ssh:user@host:/srv/a"))))))
         (save-place-file file)
         (save-place-loaded nil)
         (save-place-alist nil)
         (save-place-abbreviate-file-names nil))
    (unwind-protect
        (progn
          (save-place-load-alist-from-file)
          (should-not (featurep 'tramp))
          (should (equal save-place-alist
                         `(("/ssh:user@host:/srv/notes.org" . 10)
                           (,(expand-file-name "~/notes.org") . 20)
                           ("/ssh:user@host:/srv/" (dired-filename . "/ssh:user@host:/srv/a"))))))
      (delete-file file))))

(defun romacs-saveplace-tests--buffer (name pos enabled literal)
  "Make a place at POS for NAME with ENABLED and LITERAL buffer settings."
  (with-current-buffer (generate-new-buffer " place")
    (insert "abcdef")
    (goto-char pos)
    (set-buffer-modified-p nil)
    (setq-local buffer-file-name name
                save-place-mode enabled
                find-file-literally literal)
    (current-buffer)))

(ert-deftest romacs-saveplace-exit-merges-latest-places-and-removals ()
  (ert-with-temp-file places :suffix ".eld"
    (let* ((save-place-file places)
           (save-place-loaded t)
           (save-place-forget-unreadable-files nil)
           (save-place-abbreviate-file-names nil)
           (save-place-alist
            (copy-sequence '(("/a" . 4) ("/b" . 2) ("/c" . 3)
                             ("/d" . 5) ("/e" . 6) ("/old" . 7))))
           (expected '(("/a" . 2) ("/e" . 3) ("/d" . 5) ("/old" . 7)))
           buffers)
      (unwind-protect
          (progn
            (pcase-dolist (`(,name ,pos ,enabled ,literal)
                           '(("/a" 5 t nil) ("/b" 1 t nil) ("/c" 4 nil nil)
                             ("/d" 1 t t) ("/e" 3 t nil) ("/a" 2 t nil)))
              (push (romacs-saveplace-tests--buffer name pos enabled literal) buffers))
            (setq buffers (nreverse buffers))
            (cl-letf (((symbol-function 'buffer-list) (lambda () buffers)))
              (save-place-kill-emacs-hook))
            (should (equal save-place-alist expected))
            (setq save-place-alist nil save-place-loaded nil)
            (save-place-load-alist-from-file)
            (should (equal save-place-alist expected)))
        (mapc #'kill-buffer buffers)))))

(ert-deftest romacs-saveplace-batch-abbreviates-dired-directory-and-file ()
  (ert-with-temp-directory dir :suffix "-places"
    (let ((file (expand-file-name "entry" dir))
          (save-place-loaded t)
          (save-place-abbreviate-file-names t)
          (save-place-alist (list (cons "/short/" 42))))
      (write-region "x" nil file nil 'silent)
      (let ((listing (dired-noselect dir))
            (directory-abbrev-alist (list (cons (regexp-quote dir) "/short/"))))
        (unwind-protect
            (with-current-buffer listing
              (setq-local save-place-mode t)
              (should (dired-goto-file file))
              (cl-letf (((symbol-function 'buffer-list) (lambda () (list listing))))
                (save-places-to-alist))
              (should (equal save-place-alist
                             '(("/short/" (dired-filename . "/short/entry"))))))
          (kill-buffer listing))))))

(ert-deftest romacs-saveplace-batch-keeps-completed-updates-after-error ()
  (let ((save-place-loaded t)
        (save-place-abbreviate-file-names nil)
        (save-place-alist (copy-sequence '(("/a" . 4) ("/b" . 6) ("/later" . 7))))
        (save-one (symbol-function 'save-place-to-alist))
        buffers)
    (unwind-protect
        (progn
          (pcase-dolist (`(,name ,pos)
                         '(("/a" 5) ("/b" 1) ("/a" 3) ("/error" 2) ("/later" 2)))
            (push (romacs-saveplace-tests--buffer name pos t nil) buffers))
          (setq buffers (nreverse buffers))
          (cl-letf (((symbol-function 'buffer-list) (lambda () buffers))
                    ((symbol-function 'save-place-to-alist)
                     (lambda ()
                       (if (equal buffer-file-name "/error")
                           (signal 'file-error '("Midway failure"))
                         (funcall save-one)))))
            (should-error (save-places-to-alist) :type 'file-error))
          (should (equal save-place-alist '(("/a" . 3) ("/later" . 7)))))
      (mapc #'kill-buffer buffers))))

;;; romacs-saveplace-tests.el ends here
