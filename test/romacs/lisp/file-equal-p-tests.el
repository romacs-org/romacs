;;; file-equal-p-tests.el --- Focused tests for `file-equal-p' -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)

(defun file-equal-p-tests--call-mutating-stat (mutate fn)
  "Run FN while counting `file-attributes' calls.
Call MUTATE right after the first stat returns."
  (let ((orig (symbol-function 'file-attributes))
        (calls 0))
    (cl-letf (((symbol-function 'file-attributes)
               (lambda (filename &optional id-format)
                 (setq calls (1+ calls))
                 (prog1 (funcall orig filename id-format)
                   (when (= calls 1)
                     (funcall mutate))))))
      (cons (funcall fn) calls))))

(ert-deftest file-equal-p-tests-changing-file-stays-equal-with-one-stat ()
  (let* ((dir (make-temp-file "feq-change-" t))
         (file (expand-file-name "active.log" dir))
         (link (expand-file-name "active.link" dir)))
    (unwind-protect
        (progn
          (write-region "a" nil file nil 'silent)
          (make-symbolic-link file link)
          (let ((same (file-equal-p-tests--call-mutating-stat
                       (lambda () (write-region "more" nil file t 'silent))
                       (lambda () (file-equal-p file file))))
                (via-link (file-equal-p-tests--call-mutating-stat
                           (lambda () (write-region "more" nil file t 'silent))
                           (lambda () (file-equal-p link file)))))
            (should (eq (car same) t))
            (should (= (cdr same) 1))
            (should (eq (car via-link) t))
            (should (= (cdr via-link) 1))))
      (delete-directory dir t))))

(ert-deftest file-equal-p-tests-shipped-callers-survive-concurrent-change ()
  (let* ((dir (make-temp-file "feq-callers-" t))
         (file (expand-file-name "trusted.el" dir))
         (child (expand-file-name "child.txt" dir)))
    (unwind-protect
        (progn
          (write-region "a" nil file nil 'silent)
          (let ((in-dir (file-equal-p-tests--call-mutating-stat
                         (lambda ()
                           (write-region "x" nil child nil 'silent)
                           (set-file-times dir (time-add (current-time) 5)))
                         (lambda () (file-in-directory-p child dir)))))
            (should (eq (car in-dir) t))
            (should (= (cdr in-dir) 1)))
          (let ((trusted-content (list file))
                (untrusted-content nil)
                (user-init-file nil))
            (with-temp-buffer
              (setq buffer-file-truename (file-truename file))
              (let ((trusted (file-equal-p-tests--call-mutating-stat
                              (lambda () (write-region "b" nil file t 'silent))
                              #'trusted-content-p)))
                (should (eq (car trusted) t))
                (should (= (cdr trusted) 1))))))
      (delete-directory dir t))))

(ert-deftest file-equal-p-tests-missing-slashes-and-links ()
  (let* ((dir (make-temp-file "feq-paths-" t))
         (file (expand-file-name "reg" dir))
         (other (expand-file-name "other" dir))
         (hard (expand-file-name "hard" dir))
         (missing (expand-file-name "missing" dir))
         (dangling (expand-file-name "dangling" dir))
         (dir-slash (file-name-as-directory dir))
         (dir-noslash (directory-file-name dir))
         (file-slash (concat file "/")))
    (unwind-protect
        (progn
          (write-region "abc" nil file nil 'silent)
          (write-region "def" nil other nil 'silent)
          (add-name-to-file file hard)
          (make-symbolic-link missing dangling)
          (should-not (file-equal-p missing missing))
          (should-not (file-equal-p missing (concat missing "/")))
          (should-not (file-equal-p (concat missing "/") missing))
          (should-not (file-equal-p dangling dangling))
          (should-not (file-equal-p file file-slash))
          (should-not (file-equal-p file-slash file))
          (should-not (file-equal-p file-slash file-slash))
          (should (file-equal-p dir-slash dir-noslash))
          (should (file-equal-p dir-noslash dir-slash))
          (should (file-equal-p file hard))
          (should-not (file-equal-p file other)))
      (delete-directory dir t))))

(ert-deftest file-equal-p-tests-preserves-file-name-handlers ()
  (let ((calls nil))
    (let* ((direct-handler
            (lambda (op &rest args)
              (push (cons op args) calls)
              (and (eq op 'file-equal-p)
                   (string-suffix-p "same" (car args))
                   (string-suffix-p "same" (cadr args)))))
           (file-name-handler-alist
            (cons (cons "\\`/direct-feq/" direct-handler)
                  file-name-handler-alist)))
      (should (file-equal-p "/direct-feq/same" "/direct-feq/same"))
      (should-not (file-equal-p "/direct-feq/same" "/direct-feq/other"))
      (should (= (length calls) 2))
      (should (eq (caar calls) 'file-equal-p))))
  (let ((attr-calls 0))
    (cl-labels ((attr-handler (op &rest args)
                  (pcase op
                    ('file-truename (car args))
                    ('file-attributes
                     (setq attr-calls (1+ attr-calls))
                     (when (string-suffix-p "exists" (car args))
                       (list nil 1 0 0 nil nil nil attr-calls "-rw-r--r--" nil 1 1)))
                    (_
                     (let ((inhibit-file-name-handlers (list 'file-equal-p-tests--attr-handler))
                           (inhibit-file-name-operation op))
                       (apply op args))))))
      (put 'file-equal-p-tests--attr-handler 'operations '(file-truename file-attributes))
      (unwind-protect
          (cl-letf (((symbol-function 'file-equal-p-tests--attr-handler) #'attr-handler))
            (let ((file-name-handler-alist
                   (cons (cons "\\`/attr-feq/" 'file-equal-p-tests--attr-handler)
                         file-name-handler-alist)))
              (should (eq (file-equal-p "/attr-feq/exists" "/attr-feq/exists") t))
              (should (= attr-calls 1))
              (should-not (file-equal-p "/attr-feq/missing" "/attr-feq/missing"))
              (should (= attr-calls 2))))
        (put 'file-equal-p-tests--attr-handler 'operations nil))))
  (let* ((dir (make-temp-file "feq-quoted-" t))
         (missing (expand-file-name "ghost" dir))
         (quoted (file-name-quote missing)))
    (unwind-protect
        (progn
          (should-not (file-equal-p quoted quoted))
          (write-region "ok" nil quoted nil 'silent)
          (should (file-equal-p quoted quoted))
          (should (file-equal-p quoted missing)))
      (delete-directory dir t))))

(provide 'file-equal-p-tests)
;;; file-equal-p-tests.el ends here
