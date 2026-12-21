;;; romacs-debug-argument-tests.el --- Explain argument order from real frames -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Capture the failing frame and its caller from a real signal, then explain
;; them as the debugger header does.  Provenance beyond those frames stays
;; unclaimed.

;;; Code:

(require 'ert)
(require 'romacs-debug-explain)

(defun romacs-debug-argument-tests--explain (form callee)
  "Signal FORM and explain it from the frame of CALLEE and its caller."
  (let (err frames)
    (condition-case caught
        (handler-bind ((error (lambda (_) (setq frames (backtrace-frames)))))
          (eval form t))
      (error (setq err caught)))
    (let* ((tail (member-if (lambda (frame) (eq (cadr frame) callee)) frames))
           (frame (car tail))
           (caller (cadr tail)))
      (should (eq (car err) 'wrong-type-argument))
      (should frame)
      (romacs-debug-explain-context err callee (nth 2 frame) (cadr caller) (nth 2 caller)))))

(ert-deftest romacs-debug-argument-partial-order ()
  (let* ((hint (romacs-debug-argument-tests--explain
                '(mapcar (apply-partially #'substring 1) (list "PRIVATE")) 'substring))
         (next (plist-get hint :next)))
    (should (string-search "matches argument 1" (plist-get hint :cause)))
    (should (string-search "Argument 1 to substring came from element 1 of apply's final list." next))
    (should (string-search "If apply-partially built that list" next))
    (should-not (string-search "order" next))
    (should-not (string-search "PRIVATE" (prin1-to-string hint)))))

(ert-deftest romacs-debug-argument-ambiguous-list ()
  "A direct single-list apply leaves the same frames, so the text matches."
  (let ((partial (romacs-debug-argument-tests--explain
                  '(mapcar (apply-partially #'substring 1) (list "apple")) 'substring)))
    (dolist (form '((apply #'substring (list 1 "apple"))
                    (mapcar (lambda (s) (apply #'substring (list 1 s))) (list "apple"))))
      (should (equal (romacs-debug-argument-tests--explain form 'substring) partial)))))

(ert-deftest romacs-debug-argument-fixed-operand ()
  (let ((next (plist-get (romacs-debug-argument-tests--explain
                          '(apply #'substring 1 (list "apple")) 'substring)
                         :next)))
    (should (string-search "Argument 1 to substring was fixed argument 1 to apply." next))
    (should-not (string-search "apply-partially" next))))

(ert-deftest romacs-debug-argument-no-order-guess ()
  "Another argument passing the failed test is no evidence of order."
  (dolist (case '(((apply #'string= (list 1 "a")) . string=)
                  ((apply #'string= (list "a" 1)) . string=)
                  ((apply #'% (list 1 "a")) . %)
                  ((apply #'+ (list 1 "a")) . +)))
    (let ((next (plist-get (romacs-debug-argument-tests--explain (car case) (cdr case)) :next)))
      (should (string-search "of apply's final list." next))
      (should-not (string-search "order" next))))
  (let ((next (plist-get (romacs-debug-argument-tests--explain
                          '(funcall #'substring 1 "apple") 'substring)
                         :next)))
    (should (string-search "Check which value in substring" next))))

(ert-deftest romacs-debug-argument-runs-no-predicate ()
  "Diagnosis never calls the failed predicate, even a redefined one."
  (let ((called nil)
        (args (list 1 "apple")))
    (cl-letf (((symbol-function 'arrayp) (lambda (_) (setq called t))))
      (should (romacs-debug-explain-context '(wrong-type-argument arrayp 1) 'substring args
                                            'apply (list 'substring args))))
    (should-not called)))

(ert-deftest romacs-debug-argument-declines-mismatch ()
  (let ((err '(wrong-type-argument arrayp 1)))
    (should-not (romacs-debug-explain--apply-source err 'substring '(1 "apple") '(substring (2 "apple"))))
    (should-not (romacs-debug-explain--apply-source err 'substring '(1 "apple") '(other (1 "apple"))))
    (should-not (romacs-debug-explain--apply-source '(wrong-type-argument arrayp nil)
                                                    'substring '(nil "apple") '(substring (nil "apple"))))
    (should-not (romacs-debug-explain--apply-source err 'substring '(1 1) '(substring (1 1))))))

;;; romacs-debug-argument-tests.el ends here
