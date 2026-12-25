;;; jit-lock-antiblink-tests.el --- Strings opened on the line of point -*- lexical-binding: t; -*-
;;; Commentary:
;; While a string is being typed the lines after it keep their colours for a
;; while.  Every command asks for that, so it must ask the parser little.
;;; Code:
(require 'ert)
(require 'jit-lock)

(defmacro jit-lock-antiblink-tests--in (text &rest body)
  "Run BODY in a buffer of Lisp TEXT, at its beginning."
  (declare (indent 1))
  `(with-temp-buffer
     (emacs-lisp-mode)
     (insert ,text)
     (goto-char (point-min))
     (let ((jit-lock--antiblink-grace-timer nil)
           (jit-lock--antiblink-line-beginning-position (make-marker))
           (jit-lock--antiblink-string-or-comment nil)
           (jit-lock--antiblink-tick nil))
       (unwind-protect (progn ,@body)
         (when jit-lock--antiblink-grace-timer
           (cancel-timer jit-lock--antiblink-grace-timer))))))

(defun jit-lock-antiblink-tests--after (command &rest args)
  "Run COMMAND on ARGS and the hook; return whether the lines below wait."
  (apply command args)
  (jit-lock--antiblink-post-command)
  (and jit-lock--antiblink-grace-timer t))

(ert-deftest jit-lock-antiblink-tells-what-the-command-did ()
  (jit-lock-antiblink-tests--in "(a)\n(b)\n(c)\n"
    (should-not (jit-lock-antiblink-tests--after #'ignore))
    (should (jit-lock-antiblink-tests--after #'insert "\""))
    (should (jit-lock-antiblink-tests--after #'insert "x"))
    (should-not (jit-lock-antiblink-tests--after #'insert "\""))
    ;; Leaving the line ends the wait.
    (should-not (jit-lock-antiblink-tests--after #'forward-line))
    (should-not (jit-lock-antiblink-tests--after #'forward-char))
    (should (jit-lock-antiblink-tests--after #'insert "\""))
    (should-not (jit-lock-antiblink-tests--after #'forward-line -1))))

(ert-deftest jit-lock-antiblink-parses-only-after-a-change ()
  (jit-lock-antiblink-tests--in "(a b c d e f)\n(a b c d e f)\n"
    (let* ((asked 0) (note (lambda (&rest _) (setq asked (1+ asked)))))
      (advice-add 'syntax-ppss :before note)
      (unwind-protect
          (progn
            (dotimes (_ 9) (jit-lock-antiblink-tests--after #'forward-char))
            (should (= asked 0))
            (jit-lock-antiblink-tests--after #'insert "x")
            (should (= asked 1)))
        (advice-remove 'syntax-ppss note)))))

(provide 'jit-lock-antiblink-tests)
;;; jit-lock-antiblink-tests.el ends here
