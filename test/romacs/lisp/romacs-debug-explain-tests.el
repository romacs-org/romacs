;;; romacs-debug-explain-tests.el --- Check evidence from the signaling image -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'romacs-debug-explain)

(defun romacs-debug-explain-tests--call (name &optional count)
  (list name count))

(defun romacs-debug-explain-tests--error (function)
  (condition-case err (funcall function)
    (wrong-number-of-arguments err)))

(ert-deftest romacs-debug-explain-real-arity ()
  (let* ((name 'romacs-debug-explain-tests--call)
         (err (romacs-debug-explain-tests--error name))
         (cause (plist-get (romacs-debug-explain err name) :cause)))
    (should (equal err '(wrong-number-of-arguments (1 . 2) 0)))
    (should (string-search "current definition" cause))
    (should (string-search "(romacs-debug-explain-tests--call name &optional count)" cause))
    (should (string-search "expected at least 1" (plist-get (romacs-debug-explain err) :cause)))
    (should-not (string-search "cons" (plist-get (romacs-debug-explain err 'cons) :cause))))
  (let ((err (romacs-debug-explain-tests--error (lambda (x &rest rest) (cons x rest)))))
    (should-not (string-search "car" (plist-get (romacs-debug-explain err 'car) :cause))))
  (let ((err (romacs-debug-explain-tests--error #'car)))
    (should (string-search "expected 1 for `car'" (plist-get (romacs-debug-explain err) :cause)))))

(defun romacs-debug-explain-tests--rest (x &optional y &rest more)
  (list x y more))

(ert-deftest romacs-debug-explain-rest ()
  (let* ((name 'romacs-debug-explain-tests--rest)
         (err (romacs-debug-explain-tests--error name))
         (cause (plist-get (romacs-debug-explain err name) :cause)))
    (should (equal err '(wrong-number-of-arguments (1 . 2) 0)))
    (should (string-search "expected at least 1" cause))
    (should (string-search "x &optional y &rest more" cause))
    (should-not (string-search "current definition"
                               (plist-get (romacs-debug-explain '(wrong-number-of-arguments (1 . 1) 0) name)
                                          :cause)))))

(ert-deftest romacs-debug-explain-symbol-and-closure ()
  (let ((secret "PRIVATE"))
    (dolist (target (list 'romacs-debug-explain-tests--call
                          (lambda (name &optional count) (list secret name count))))
      (let ((cause (plist-get (romacs-debug-explain (list 'wrong-number-of-arguments target 3)) :cause)))
        (should (string-search "expected 1 to 2" cause))
        (should (string-search "name &optional count" cause))
        (should-not (string-search "PRIVATE" cause))))))

(ert-deftest romacs-debug-explain-exact-hints ()
  (let* ((symbol (make-symbol "car"))
         (err (list 'void-function symbol)))
    (should-not (romacs-debug-explain err))
    (set symbol "PRIVATE")
    (should (string-search "variable" (plist-get (romacs-debug-explain err) :cause)))
    (should-not (string-search "PRIVATE" (prin1-to-string (romacs-debug-explain err))))
    (makunbound symbol)
    (put symbol 'romacs-lint-hint "Use the public accessor.")
    (should (equal (plist-get (romacs-debug-explain err) :next) "Owner hint (unverified): Use the public accessor."))))

(ert-deftest romacs-debug-explain-void-bindings ()
  (with-temp-buffer
    (let ((symbol (make-symbol "sample")))
      (set-default symbol "PRIVATE")
      (make-local-variable symbol)
      (makunbound symbol)
      (let ((answer (romacs-debug-explain (list 'void-variable symbol))))
        (should (string-search "buffer-local" (plist-get answer :cause)))
        (should (string-search "default is bound" (plist-get answer :cause)))
        (should-not (string-search "PRIVATE" (prin1-to-string answer)))
        (should-not (boundp symbol)))))
  (let ((answer (romacs-debug-explain '(void-variable car))))
    (should (string-search "unbound here" (plist-get answer :cause)))
    (should (string-search "#'car" (plist-get answer :next)))))

(ert-deftest romacs-debug-explain-hook-context ()
  (with-temp-buffer
    (let* ((hook (make-symbol "trial-hook"))
           (bad (make-symbol "trial-notfiy"))
           (err (list 'void-function bad)))
      (set-default hook (list bad))
      (set (make-local-variable hook) '(ignore t))
      (let ((answer (romacs-debug-explain err 'run-hook-with-args (list hook 'private))))
        (should (string-search "trial-hook lists trial-notfiy" (plist-get answer :cause)))
        (should-not (string-search "private" (prin1-to-string answer))))
      (set hook '(ignore))
      (should-not (romacs-debug-explain err 'run-hooks (list hook)))
      (set hook (list bad))
      (should-not (romacs-debug-explain err 'unrelated (list hook)))
      (should (romacs-debug-explain err 'run-hooks (list 'ignore hook)))
      (set hook (let ((cycle (list 'ignore))) (setcdr cycle cycle) cycle))
      (should-not (romacs-debug-explain err 'run-hooks (list hook))))))

(ert-deftest romacs-debug-explain-no-autoload-or-guess ()
  (let ((symbol (make-symbol "unused")))
    (autoload symbol "missing-library")
    (let ((definition (symbol-function symbol)))
      (should-not (romacs-debug-explain (list 'wrong-number-of-arguments symbol 1)))
      (should (eq definition (symbol-function symbol)))))
  (dolist (err '(nil (error "PRIVATE") (void-variable t) (void-function 3)
                 (wrong-number-of-arguments (2 . 1) 3)
                 (wrong-number-of-arguments car 1)
                 (wrong-number-of-arguments car -1)))
    (should-not (romacs-debug-explain err))))

;;; romacs-debug-explain-tests.el ends here
