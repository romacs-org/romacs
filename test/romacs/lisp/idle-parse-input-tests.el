;;; idle-parse-input-tests.el --- Idle jobs that parse give way to input  -*- lexical-binding: t -*-

;; Show Paren and Which Function run from idle timers, which hold quits
;; back.  In cold text either can first propertize all before point, for
;; many seconds in a large buffer.

(require 'ert)
(require 'cl-lib)
(require 'paren)
(require 'which-func)

(defvar idle-parse-input-tests--key-at nil
  "The slice at which a key arrives, counted down, or nil for none.")

(defun idle-parse-input-tests--propertize (_start _end)
  "A `syntax-propertize-function' during which a key may arrive.
Input arriving under `while-no-input' sets `quit-flag' to `throw-on-input',
which the next safepoint throws to."
  (when (and idle-parse-input-tests--key-at
             (zerop (cl-decf idle-parse-input-tests--key-at)))
    (setq quit-flag throw-on-input))
  (dotimes (_ 20000) (ignore)))

(defmacro idle-parse-input-tests--with-cold-buffer (&rest body)
  "Run BODY in a selected window on a cold Elisp buffer, point at a paren."
  (declare (indent 0) (debug t))
  `(save-window-excursion
     (with-temp-buffer
       (switch-to-buffer (current-buffer))
       (emacs-lisp-mode)
       (font-lock-mode -1)
       (setq-local syntax-propertize-function #'idle-parse-input-tests--propertize)
       (dotimes (_ 5000) (insert "(defun f () 1)\n"))
       (goto-char (- (point-max) 15))
       ,@body)))

(defun idle-parse-input-tests--idle (timer key-at)
  "Run idle TIMER as the command loop does, a key arriving in slice KEY-AT.
Return the frontier it leaves, in slices of the first one's size, or
`done' at point."
  (setq idle-parse-input-tests--key-at key-at)
  (timer-event-handler timer)
  (if (>= syntax-propertize--done (point)) 'done
    (/ syntax-propertize--done syntax-propertize-slice-size)))

(ert-deftest idle-parse-input-show-paren ()
  (let ((shown show-paren-mode))
    (unwind-protect
        (idle-parse-input-tests--with-cold-buffer
          (show-paren-mode 1)
          (delete-overlay show-paren--overlay)
          (should (eql (idle-parse-input-tests--idle show-paren--idle-timer 3) 3))
          (should-not (overlay-buffer show-paren--overlay))
          (should (eq (idle-parse-input-tests--idle show-paren--idle-timer nil) 'done))
          (should (equal (list (overlay-start show-paren--overlay) (overlay-end show-paren--overlay))
                         (list (- (point-max) 2) (1- (point-max))))))
      (show-paren-mode (if shown 1 -1)))))

(ert-deftest idle-parse-input-which-function ()
  (let ((shown which-function-mode))
    (unwind-protect
        (idle-parse-input-tests--with-cold-buffer
          (setq-local which-func-functions
                      (list (lambda () (syntax-propertize (point)) "f")))
          ;; Turning the mode on indexes the buffer: make it cold again.
          (setq which-func-mode t)
          (which-function-mode 1)
          (syntax-ppss-flush-cache (point-min))
          (remhash (selected-window) which-func-table)
          (should (eql (idle-parse-input-tests--idle which-func-update-timer 3) 3))
          (should-not (gethash (selected-window) which-func-table))
          (should (eq (idle-parse-input-tests--idle which-func-update-timer nil) 'done))
          (should (equal (gethash (selected-window) which-func-table) "f")))
      (which-function-mode (if shown 1 -1)))))

;;; idle-parse-input-tests.el ends here
