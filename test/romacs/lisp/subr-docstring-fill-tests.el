;;; subr-docstring-fill-tests.el --- Docstring line filling rejects non-positive fill-column  -*- lexical-binding: t -*-

(require 'ert)
(require 'easy-mmode)

(ert-deftest subr-docstring-fill-non-positive-fill-column ()
  (dolist (fc '(0 -5))
    (let ((fill-column fc)
          (text "Use the command `subr-docstring-fill-tests--mode' to change this variable."))
      (should (equal (internal--fill-string-single-line text) text))
      (let ((err (should-error
                  (internal--format-docstring-line
                   "Use the command `%s' to change this variable."
                   'subr-docstring-fill-tests--mode)
                  :type 'error)))
        (should (equal (error-message-string err)
                       (format-message "invalid value of `fill-column': %d" fc)))))))

(ert-deftest subr-docstring-fill-define-minor-mode-guards-fill-column ()
  (dolist (fc '(0 -5))
    (let ((fill-column fc)
          (expected (format-message "invalid value of `fill-column': %d" fc)))
      (dolist (form '((define-minor-mode subr-docstring-fill-tests--mode "Doc.")
                      (define-globalized-minor-mode
                        subr-docstring-fill-tests--global-mode
                        subr-docstring-fill-tests--mode
                        ignore)))
        (let ((err (should-error (macroexpand form) :type 'error)))
          (should (equal (error-message-string err) expected)))))))

(ert-deftest subr-docstring-fill-positive-fill-column-and-newline ()
  (let ((fill-column 70))
    (should
     (equal (internal--format-docstring-line
             "Use the command `%s' to change this variable."
             'subr-docstring-fill-tests--mode)
            "Use the command `subr-docstring-fill-tests--mode' to change this\nvariable."))
    (should (consp (macroexpand '(define-minor-mode subr-docstring-fill-tests--mode "Doc."))))
    (should-error (internal--format-docstring-line "foo\nbar") :type 'error)))

;;; subr-docstring-fill-tests.el ends here
