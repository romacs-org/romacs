;;; set-auto-mode-dir-local-tests.el --- Dir-local auto-mode-alist validation -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'cl-lib)
(require 'ert)

(defvar set-auto-mode-dir-local-tests--log nil
  "Log of harmless test functions called during mode selection.")

(defun set-auto-mode-dir-local-tests-helper ()
  "Record a call to a non-mode interactive helper."
  (interactive)
  (push 'helper set-auto-mode-dir-local-tests--log))

(define-derived-mode set-auto-mode-dir-local-tests-first-mode prog-mode "First"
  "Harmless major mode used as a chained dir-local entry."
  (push 'first set-auto-mode-dir-local-tests--log))

(define-derived-mode set-auto-mode-dir-local-tests-second-mode text-mode "Second"
  "Harmless major mode used as a final dir-local entry."
  (push 'second set-auto-mode-dir-local-tests--log))

(define-derived-mode set-auto-mode-dir-local-tests-special-mode special-mode "Spec"
  "Harmless `special-mode' derivative disallowed in dir-locals."
  (push 'special set-auto-mode-dir-local-tests--log))

(defun set-auto-mode-dir-local-tests--run (dir-locals filename)
  "Apply `set-auto-mode' to FILENAME under DIR-LOCALS.
Return a plist of `:mode' and `:log'."
  (let ((dir (file-name-as-directory (make-temp-file "samdl" t)))
        (enable-local-variables :all)
        (set-auto-mode-dir-local-tests--log nil))
    (unwind-protect
        (progn
          (when dir-locals
            (with-temp-file (expand-file-name ".dir-locals.el" dir)
              (prin1 dir-locals (current-buffer))))
          (let ((file (expand-file-name filename dir)))
            (with-temp-file file
              (insert "sample\n"))
            (with-temp-buffer
              (setq buffer-file-name file)
              (set-auto-mode)
              (list :mode major-mode
                    :log (nreverse set-auto-mode-dir-local-tests--log)))))
      (delete-directory dir t))))

(ert-deftest set-auto-mode-dir-local-tests-rejects-chained-non-mode ()
  "Chained dir-local non-mode entry is ignored before valid inner mode."
  (let ((res (set-auto-mode-dir-local-tests--run
              '((auto-mode-alist
                 . (("\\.s1\\'" set-auto-mode-dir-local-tests-helper t)
                    ("\\.s2\\'" . set-auto-mode-dir-local-tests-second-mode))))
              "sample.s2.s1")))
    (should (equal res '(:mode set-auto-mode-dir-local-tests-second-mode
                         :log (second))))))

(ert-deftest set-auto-mode-dir-local-tests-rejects-chained-special-mode ()
  "Chained dir-local `special-mode' derivative is ignored."
  (let ((res (set-auto-mode-dir-local-tests--run
              '((auto-mode-alist
                 . (("\\.s1\\'" set-auto-mode-dir-local-tests-special-mode t)
                    ("\\.s2\\'" . set-auto-mode-dir-local-tests-second-mode))))
              "sample.s2.s1")))
    (should (equal res '(:mode set-auto-mode-dir-local-tests-second-mode
                         :log (second))))))

(ert-deftest set-auto-mode-dir-local-tests-rejects-chained-lambda ()
  "Chained dir-local lambda entry is ignored."
  (let ((res (set-auto-mode-dir-local-tests--run
              '((auto-mode-alist
                 . (("\\.s1\\'" (lambda ()
                                  (push 'lambda set-auto-mode-dir-local-tests--log))
                     t)
                    ("\\.s2\\'" . set-auto-mode-dir-local-tests-second-mode))))
              "sample.s2.s1")))
    (should (equal res '(:mode set-auto-mode-dir-local-tests-second-mode
                         :log (second))))))

(ert-deftest set-auto-mode-dir-local-tests-all-invalid-falls-back ()
  "All-invalid dir-local chain falls back to regular `auto-mode-alist'."
  (let ((res (set-auto-mode-dir-local-tests--run
              '((auto-mode-alist
                 . (("\\.s1\\'" set-auto-mode-dir-local-tests-helper t)
                    ("\\.el\\'" . set-auto-mode-dir-local-tests-special-mode))))
              "sample.el.s1")))
    (should (equal res '(:mode fundamental-mode :log nil))))
  (let ((res (set-auto-mode-dir-local-tests--run
              '((auto-mode-alist
                 . (("\\.el\\'" . set-auto-mode-dir-local-tests-helper))))
              "sample.el")))
    (should (equal res '(:mode emacs-lisp-mode :log nil)))))

(ert-deftest set-auto-mode-dir-local-tests-runs-valid-chained-modes ()
  "Valid chained dir-local modes run in order."
  (let ((res (set-auto-mode-dir-local-tests--run
              '((auto-mode-alist
                 . (("\\.s1\\'" set-auto-mode-dir-local-tests-first-mode t)
                    ("\\.s2\\'" . set-auto-mode-dir-local-tests-second-mode))))
              "sample.s2.s1")))
    (should (equal res '(:mode set-auto-mode-dir-local-tests-second-mode
                         :log (first second))))))

(ert-deftest set-auto-mode-dir-local-tests-handles-nil-mode-suffix-strip ()
  "Suffix-stripping `(REGEXP nil NON-NIL)' entries skip nil mode and continue."
  (let ((res (set-auto-mode-dir-local-tests--run
              '((auto-mode-alist
                 . (("\\.orig\\'" nil t)
                    ("\\.s2\\'" . set-auto-mode-dir-local-tests-second-mode))))
              "sample.s2.orig")))
    (should (equal res '(:mode set-auto-mode-dir-local-tests-second-mode
                         :log (second)))))
  (let ((res (set-auto-mode-dir-local-tests--run nil "foo.el.orig")))
    (should (equal res '(:mode emacs-lisp-mode :log nil))))
  (let ((res (set-auto-mode-dir-local-tests--run nil "foo.orig")))
    (should (equal res '(:mode fundamental-mode :log nil)))))

(ert-deftest set-auto-mode-dir-local-tests-preserves-regular-auto-mode-alist ()
  "Regular `auto-mode-alist' still runs chained entries and preserves lookup helper."
  (let ((auto-mode-alist
         (append '(("\\.s1\\'" set-auto-mode-dir-local-tests-first-mode t)
                   ("\\.s2\\'" . set-auto-mode-dir-local-tests-second-mode))
                 auto-mode-alist))
        (set-auto-mode-dir-local-tests--log nil))
    (with-temp-buffer
      (setq buffer-file-name "/tmp/sample.s2.s1")
      (set-auto-mode)
      (should (eq major-mode 'set-auto-mode-dir-local-tests-second-mode))
      (should (equal (nreverse set-auto-mode-dir-local-tests--log)
                     '(first second))))
    (should (eq (set-auto-mode--find-matching-alist-entry
                 auto-mode-alist "/home/jrhacker/foo.el.orig" nil)
                'emacs-lisp-mode))))

(ert-deftest set-auto-mode-dir-local-tests-optional-suffix-terminates-once ()
  "Optional suffix `(REGEXP MODE t)' terminates without double-applying."
  (let* ((orig (symbol-function 'assoc-default))
         (mode-alist '(("\\(?:\\.foo\\)?\\'" set-auto-mode-dir-local-tests-first-mode t)))
         (nil-alist '(("\\(?:\\.foo\\)?\\'" nil t)))
         (chain-alist '(("\\.s1\\'" set-auto-mode-dir-local-tests-first-mode t)
                        ("\\(?:\\.foo\\)?\\'" set-auto-mode-dir-local-tests-second-mode t)))
         (invalid-chain-alist '(("\\.s1\\'" set-auto-mode-dir-local-tests-helper t)
                                ("\\(?:\\.foo\\)?\\'" set-auto-mode-dir-local-tests-second-mode t)))
         (cases `((,mode-alist "sample.foo" set-auto-mode-dir-local-tests-first-mode (first) (first))
                  (,mode-alist "sample" set-auto-mode-dir-local-tests-first-mode (first) (first))
                  (,nil-alist "sample.foo" fundamental-mode nil nil)
                  (,nil-alist "sample" fundamental-mode nil nil)
                  (,chain-alist "sample.s1" set-auto-mode-dir-local-tests-second-mode (first second) (first second))
                  (,invalid-chain-alist "sample.s1" set-auto-mode-dir-local-tests-second-mode (helper second) (second)))))
    (dolist (case cases)
      (pcase-let ((`(,alist ,file ,expected-mode ,expected-log ,dir-local-log) case)
                  (calls 0)
                  (limit 8))
        (cl-letf (((symbol-function 'assoc-default)
                   (lambda (&rest args)
                     (when (> (setq calls (1+ calls)) limit)
                       (error "Unbounded auto-mode-alist matching"))
                     (apply orig args))))
          (should (eq (set-auto-mode--find-matching-alist-entry
                       alist (concat "/tmp/" file) nil)
                      (and expected-log expected-mode)))
          (should (<= calls 4))
          (setq calls 0 limit 20)
          (let ((auto-mode-alist alist)
                (set-auto-mode-dir-local-tests--log nil))
            (with-temp-buffer
              (setq buffer-file-name (concat "/tmp/" file))
              (set-auto-mode)
              (should (eq major-mode expected-mode))
              (should (equal (nreverse set-auto-mode-dir-local-tests--log)
                             expected-log))))
          (setq calls 0)
          (should (equal (set-auto-mode-dir-local-tests--run
                          `((auto-mode-alist . ,(reverse alist))) file)
                         (list :mode expected-mode :log dir-local-log))))))))

;;; set-auto-mode-dir-local-tests.el ends here
