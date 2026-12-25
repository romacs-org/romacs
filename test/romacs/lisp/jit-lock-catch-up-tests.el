;;; jit-lock-catch-up-tests.el --- Redisplay waits for no far syntax -*- lexical-binding: t; -*-
;;; Commentary:
;; Redisplay gives the text before the one shown a budget a frame.  The clock
;; here is moved by the propertizer alone, 1 ms for 500 characters, so what is
;; late does not hang on how fast or busy the machine is.
;;; Code:
(require 'ert)
(require 'cl-lib)
(require 'font-lock)
(require 'jit-lock)
(require 'paren)

(defvar jit-lock-catch-up-tests--clock 0.0)

(defmacro jit-lock-catch-up-tests--in (size &rest body)
  "Run BODY in a shown buffer of SIZE characters of strings, by the test's clock."
  (declare (indent 1))
  `(let ((jit-lock-catch-up-tests--clock 1000.0))
     (with-temp-buffer
       (rename-buffer "jit-lock-catch-up" t) ; Font Lock leaves " *temp*" plain.
       (insert (apply #'concat (make-list (/ ,size 10) "a \"b c\" d\n")))
       (let ((noninteractive nil) (slow (lambda (beg end) (cl-incf jit-lock-catch-up-tests--clock (/ (- end beg) 500000.0)))))
         (emacs-lisp-mode)
         (setq-local syntax-propertize-function slow font-lock-keywords-only nil)
         (font-lock-mode 1)
         (setq-local fontification-functions nil) ; The test asks, no redisplay.
         (switch-to-buffer (current-buffer))
         (cl-letf (((symbol-function 'float-time) (lambda (&rest _) jit-lock-catch-up-tests--clock)))
           (unwind-protect (progn ,@body)
             (when jit-lock--catch-up-timer (cancel-timer jit-lock--catch-up-timer))))))))

(defun jit-lock-catch-up-tests--took (function &rest args)
  "Milliseconds of the test's clock that FUNCTION takes on ARGS."
  (let ((start jit-lock-catch-up-tests--clock))
    (apply function args)
    (round (* 1000 (- jit-lock-catch-up-tests--clock start)))))

(ert-deftest jit-lock-catch-up-far-text-waits-for-its-syntax ()
  (jit-lock-catch-up-tests--in 100000
    (let ((rounds 0) (old 90003))
      (put-text-property old (1+ old) 'face 'bold)
      (should (<= (jit-lock-catch-up-tests--took #'jit-lock-function 90001) 5))
      (should (eq (get-text-property 90001 'fontified) 'defer))
      (should (eq (get-text-property old 'face) 'bold))
      ;; The next chunk of the frame has no time left, nor a key's question.
      (should (= (jit-lock-catch-up-tests--took #'jit-lock-function 91501) 0))
      (goto-char 90005)
      (jit-lock--antiblink-post-command)
      (insert "x")
      (should (= (jit-lock-catch-up-tests--took #'jit-lock--antiblink-post-command) 0))
      (cl-letf (((symbol-function 'jit-lock--deferred-end) (lambda () 93000)))
        (while jit-lock--catch-up-timer
          (cl-incf rounds)
          (cancel-timer jit-lock--catch-up-timer)
          (should (<= (jit-lock-catch-up-tests--took #'jit-lock--catch-up (current-buffer)) 5))))
      (should (< 20 rounds 80))
      (should-not (text-property-any 1 (point-max) 'fontified 'defer))
      (jit-lock-function 90001)
      (should (eq (get-text-property 90001 'fontified) t))
      (should (eq (get-text-property 90014 'face) 'font-lock-string-face)))))

(ert-deftest jit-lock-catch-up-near-text-is-never-plain ()
  (jit-lock-catch-up-tests--in 40000
    (dolist (start '(1 1501 15001 30001))
      (jit-lock-function start)
      (should (eq (get-text-property start 'fontified) t)))
    (should-not jit-lock--catch-up-timer)))

(ert-deftest jit-lock-catch-up-ends-when-no-window-shows-the-text ()
  (jit-lock-catch-up-tests--in 100000
    (jit-lock-function 90001)
    (cancel-timer jit-lock--catch-up-timer)
    (set-window-buffer nil "*scratch*")
    (jit-lock--catch-up (current-buffer))
    (should-not jit-lock--catch-up-timer)
    (should-not (get-text-property 90001 'fontified))))

(ert-deftest jit-lock-catch-up-whoever-asks-for-all-gets-it ()
  (jit-lock-catch-up-tests--in 100000
    (jit-lock-function 90001)
    (font-lock-ensure 1 (point-max))
    (should-not (text-property-not-all 1 (point-max) 'fontified t))
    (should (eq (get-text-property 90004 'face) 'font-lock-string-face))))

(ert-deftest jit-lock-catch-up-show-paren-asks-again ()
  "In far cold text it holds nothing up, and shows the match in the end."
  (jit-lock-catch-up-tests--in 100000
    (let ((show-paren-mode t) (rounds 0))
      (goto-char 90001)
      (insert "(a)")
      (unwind-protect
          (progn
            (should (<= (jit-lock-catch-up-tests--took #'show-paren-function) 5))
            (should-not (overlay-buffer show-paren--overlay))
            (while (memq show-paren--again-timer timer-list)
              (cl-incf rounds)
              (cancel-timer show-paren--again-timer)
              ;; The last slice is near, so read whole.
              (should (<= (jit-lock-catch-up-tests--took #'show-paren-function) 33)))
            (should (< 5 rounds 80))
            (should (equal (overlay-start show-paren--overlay) 90001)))
        (when show-paren--again-timer (cancel-timer show-paren--again-timer))
        (delete-overlay show-paren--overlay)
        (delete-overlay show-paren--overlay-1)))))

(provide 'jit-lock-catch-up-tests)
;;; jit-lock-catch-up-tests.el ends here
