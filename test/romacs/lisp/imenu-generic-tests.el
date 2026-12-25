;;; imenu-generic-tests.el --- Imenu by regexps  -*- lexical-binding: t -*-

(require 'ert)
(require 'imenu)

(ert-deftest imenu-generic-skips-strings-and-comments ()
  "Only definitions in code are listed, by every pattern that finds them."
  (with-temp-buffer
    (insert "(defun a ())\n\"\n(defun in-string ())\n\"\n(defun b ())\n"
            "; (defun in-comment ())\n(defun c ())\n")
    (emacs-lisp-mode)
    (let* ((imenu-use-markers nil)
           (regexp "(defun \\([^ ]+\\)")
           (index (imenu--generic-function `((nil ,regexp 1) ("Again" ,regexp 1)))))
      (should (equal (assoc "Again" index)
                     '("Again" ("a" . 1) ("b" . 39) ("c" . 76))))
      (should (equal (seq-difference index (list (assoc "Again" index)))
                     '(("a" . 1) ("b" . 39) ("c" . 76)))))))

;;; imenu-generic-tests.el ends here
