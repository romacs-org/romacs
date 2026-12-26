;;; jit-lock-catch-up-tests.el --- Redisplay waits for no far syntax -*- lexical-binding: t; -*-
;;; Commentary:
;; Redisplay gives the text before the one shown a budget, then a timer reads on.
;; The clock here is moved by the propertizer alone, 1 ms for 500 characters, so
;; what is late does not hang on how fast or busy the machine is.
;;; Code:
(require 'ert)
(require 'cl-lib)
(require 'font-lock)
(require 'jit-lock)
(require 'paren)

(defvar jit-lock-catch-up-tests--clock 0.0)
(defvar jit-lock-catch-up-tests--trap nil "If non-nil, (POSITION . FUNCTION): called when that is read.")

(defun jit-lock-catch-up-tests--read (beg end)
  (pcase jit-lock-catch-up-tests--trap
    ((and `(,position . ,function) (guard (<= beg position end))) (funcall function)))
  (cl-incf jit-lock-catch-up-tests--clock (/ (- end beg) 500000.0)))

(defun jit-lock-catch-up-tests--mode ()
  (emacs-lisp-mode)
  (setq-local syntax-propertize-function #'jit-lock-catch-up-tests--read font-lock-keywords-only nil)
  (font-lock-mode 1)
  (setq-local fontification-functions nil)) ; The test asks, no redisplay.

(defmacro jit-lock-catch-up-tests--in (size &rest body)
  "Run BODY in a shown buffer of SIZE characters of strings, by the test's clock."
  (declare (indent 1))
  `(let ((jit-lock-catch-up-tests--clock 1000.0) (jit-lock-catch-up-tests--trap nil)
         (jit-lock--waiting nil) (jit-lock--catch-up-timer nil) (jit-lock--frame-deadline nil))
     (with-temp-buffer
       (rename-buffer "jit-lock-catch-up" t) ; Font Lock leaves " *temp*" plain.
       (insert (apply #'concat (make-list (/ ,size 10) "a \"b c\" d\n")))
       (let ((noninteractive nil))
         (jit-lock-catch-up-tests--mode)
         (switch-to-buffer (current-buffer))
         (cl-letf (((symbol-function 'float-time) (lambda (&rest _) jit-lock-catch-up-tests--clock))
                   ;; Batch draws nothing: the window shows what point is in.
                   ((symbol-function 'window-start) (lambda (&rest _) (max (point-min) (- (point) 500))))
                   ((symbol-function 'window-end) (lambda (&rest _) (min (point-max) (+ (point) 1500)))))
           (unwind-protect (progn ,@body)
             (when jit-lock--catch-up-timer (cancel-timer jit-lock--catch-up-timer))))))))

(defun jit-lock-catch-up-tests--took (function &rest args)
  "Milliseconds of the test's clock that FUNCTION takes on ARGS."
  (let ((start jit-lock-catch-up-tests--clock))
    (apply function args)
    (round (* 1000 (- jit-lock-catch-up-tests--clock start)))))

(defun jit-lock-catch-up-tests--round ()
  "Do the round the timer waits for; return the milliseconds it took."
  (should (memq jit-lock--catch-up-timer timer-list))
  (cancel-timer jit-lock--catch-up-timer)
  (jit-lock-catch-up-tests--took #'jit-lock--catch-up))

(defun jit-lock-catch-up-tests--rounds ()
  "Do rounds until none waits; return how many."
  (let ((rounds 0))
    (while jit-lock--catch-up-timer
      (cl-incf rounds)
      (should (< rounds 200))
      (should (<= (jit-lock-catch-up-tests--round) 6)))
    rounds))

(defun jit-lock-catch-up-tests--jump (pos)
  "Go to POS and have its text drawn; return the milliseconds that took."
  (goto-char pos)
  (jit-lock-catch-up-tests--took #'jit-lock-function pos))

(defun jit-lock-catch-up-tests--none-left ()
  "Check that nothing waits, nor is marked so."
  (should-not (or jit-lock--waiting jit-lock--catch-up-timer))
  (save-restriction (widen) (should-not (text-property-any 1 (point-max) 'fontified 'defer))))

(ert-deftest jit-lock-catch-up-far-text-waits-for-its-syntax ()
  (jit-lock-catch-up-tests--in 100000
    (let ((old 90003))
      (put-text-property old (1+ old) 'face 'bold)
      (should (<= 25 (jit-lock-catch-up-tests--jump 90001) 31))
      (should (eq (get-text-property 90001 'fontified) 'defer))
      (should (eq (get-text-property old 'face) 'bold))
      ;; The next chunk of the frame has no time left, nor a key's question.
      (should (= (jit-lock-catch-up-tests--took #'jit-lock-function 91501) 0))
      (goto-char 90005)
      (jit-lock--antiblink-post-command)
      (insert "x")
      (should (= (jit-lock-catch-up-tests--took #'jit-lock--antiblink-post-command) 0))
      ;; Nor has the next frame.
      (should (<= (jit-lock-catch-up-tests--round) 5))
      (should (= (jit-lock-catch-up-tests--took #'jit-lock-function 88501) 0))
      (should (< 15 (jit-lock-catch-up-tests--rounds) 60))
      (jit-lock-catch-up-tests--none-left)
      (jit-lock-function 90001)
      (should (eq (get-text-property 90001 'fontified) t))
      (should (eq (get-text-property 90014 'face) 'font-lock-string-face))
      ;; The next jump has its own budget.
      (syntax-ppss-flush-cache 1)
      (jit-lock-refontify)
      (should (<= 25 (jit-lock-catch-up-tests--jump 90001) 31)))))

(ert-deftest jit-lock-catch-up-near-text-is-never-plain ()
  (jit-lock-catch-up-tests--in 40000
    (dolist (start '(1 1501 15001 30001))
      (jit-lock-function start)
      (should (eq (get-text-property start 'fontified) t)))
    (should-not jit-lock--catch-up-timer)))

(ert-deftest jit-lock-catch-up-hidden-code-is-read-whole ()
  "A mode that colours code in a hidden buffer, as Org does, is never cut short there."
  (jit-lock-catch-up-tests--in 40000
    (let ((code (generate-new-buffer "code")) (text (buffer-string)))
      (unwind-protect
          (progn
            (setq-local font-lock-fontify-region-function
                        (lambda (beg end &rest _)
                          (with-current-buffer code
                            (erase-buffer)
                            (insert text)
                            (jit-lock-catch-up-tests--mode)
                            (syntax-propertize (point-max)))
                          (put-text-property beg end 'face 'bold)))
            (should (= (jit-lock-catch-up-tests--jump 30001) 80))
            (should (eq (get-text-property 30001 'fontified) t))
            (should (eq (get-text-property 30001 'face) 'bold)))
        (kill-buffer code)))))

(ert-deftest jit-lock-catch-up-nothing-deferred-nothing-waits ()
  "Not after a jump read in time, nor in a mode that reads no syntax ahead.
The round behind each redisplay then has nothing to look for."
  (dolist (mode (list (lambda () (setq-local jit-lock-jump-budget 0.05))
                      (lambda () (setq-local syntax-propertize-function nil font-lock-keywords-only t))
                      ;; A function that fontification never calls.
                      (lambda () (setq-local font-lock-fontify-region-function #'ignore))))
    (jit-lock-catch-up-tests--in 20000
      (funcall mode)
      (jit-lock-catch-up-tests--jump 18001)
      (should (eq (get-text-property 18001 'fontified) t))
      (should-not (jit-lock--waiting-p))
      (cl-letf (((symbol-function 'jit-lock--undefer) (lambda (&rest _) (ert-fail "Looks for marks"))))
        (jit-lock-catch-up-tests--rounds))
      (jit-lock-catch-up-tests--none-left))))

(ert-deftest jit-lock-catch-up-two-windows-share-a-frame ()
  "Each buffer has its text, but one frame has one budget and one timer."
  (jit-lock-catch-up-tests--in 100000
    (should (<= 25 (jit-lock-catch-up-tests--jump 90001) 31))
    (let ((first (current-buffer)) (second (generate-new-buffer "jit-lock-catch-up-2")))
      (unwind-protect
          (save-window-excursion
            (set-window-buffer (split-window) second)
            (with-current-buffer second
              (insert (with-current-buffer first (buffer-substring-no-properties 1 (point-max))))
              (jit-lock-catch-up-tests--mode)
              (should (= (jit-lock-catch-up-tests--jump 90001) 0)))
            (should (< 30 (jit-lock-catch-up-tests--rounds) 100))
            (dolist (buffer (list first second))
              (with-current-buffer buffer
                (jit-lock-catch-up-tests--none-left)
                (jit-lock-function 90001)
                (should (eq (get-text-property 90001 'fontified) t)))))
        (kill-buffer second)))))

(ert-deftest jit-lock-catch-up-ends-when-no-window-shows-the-text ()
  (jit-lock-catch-up-tests--in 100000
    (jit-lock-catch-up-tests--jump 90001)
    (set-window-buffer nil "*scratch*")
    (jit-lock-catch-up-tests--round)
    (jit-lock-catch-up-tests--none-left)))

(ert-deftest jit-lock-catch-up-ends-with-its-mode ()
  "Font Lock off, another mode: one round ends the wait, and none is doubled."
  (dolist (change (list (lambda () (font-lock-mode -1)) #'fundamental-mode))
    (jit-lock-catch-up-tests--in 100000
      (jit-lock-catch-up-tests--jump 90001)
      (funcall change)
      (put-text-property 90100 90110 'fontified 'defer)
      (should (= (jit-lock-catch-up-tests--round) 0))
      (jit-lock-catch-up-tests--none-left)))
  (jit-lock-catch-up-tests--in 100000
    (jit-lock-catch-up-tests--jump 90001)
    (jit-lock-catch-up-tests--mode)
    (jit-lock-catch-up-tests--jump 90001)
    (should (= 1 (seq-count (lambda (timer) (eq (timer--function timer) #'jit-lock--catch-up)) timer-list)))))

(ert-deftest jit-lock-catch-up-error-shows-the-text-once ()
  "An error in the mode ends the wait: the text is shown as before, no loop."
  (jit-lock-catch-up-tests--in 100000
    (let ((errors 0))
      (jit-lock-catch-up-tests--jump 90001)
      (setq jit-lock-catch-up-tests--trap (cons 40000 (lambda () (cl-incf errors) (error "Broken mode"))))
      (should-error (jit-lock-catch-up-tests--rounds))
      (jit-lock-catch-up-tests--none-left)
      (jit-lock-function 90001)
      (should (eq (get-text-property 90001 'fontified) t))
      (should (= errors 1))
      (jit-lock-catch-up-tests--none-left))))

(ert-deftest jit-lock-catch-up-quit-reads-on ()
  (jit-lock-catch-up-tests--in 100000
    (jit-lock-catch-up-tests--jump 90001)
    (setq jit-lock-catch-up-tests--trap
          (cons 40000 (lambda () (setq jit-lock-catch-up-tests--trap nil) (signal 'quit nil))))
    (should (eq 'quit (condition-case nil (jit-lock-catch-up-tests--rounds) (quit 'quit))))
    (should (eq (get-text-property 90001 'fontified) 'defer))
    (jit-lock-catch-up-tests--rounds)
    (jit-lock-catch-up-tests--none-left)
    (should (>= syntax-propertize--done 90001))))

(ert-deftest jit-lock-catch-up-narrowed ()
  "A narrowing hides neither the text to read nor that to show."
  (jit-lock-catch-up-tests--in 100000
    (let (read)
      ;; Text shown before the narrowing, which leaves it out.
      (jit-lock-catch-up-tests--jump 90001)
      (narrow-to-region 1 1000)
      (jit-lock-catch-up-tests--rounds)
      (jit-lock-catch-up-tests--none-left)
      ;; Far text narrowed to: all before it is read, by whoever asks.
      (dolist (ask (list #'jit-lock-catch-up-tests--rounds (lambda () (syntax-ppss (point)))))
        (widen)
        (syntax-ppss-flush-cache 1)
        (jit-lock-refontify)
        (setq syntax-propertize--done -1 read 1)
        (setq-local syntax-propertize-function
                    (lambda (beg end)
                      (should (<= beg read))
                      (setq read (max read end))
                      (jit-lock-catch-up-tests--read beg end)))
        (narrow-to-region 90001 95000)
        (jit-lock-catch-up-tests--jump 90001)
        (jit-lock--carry-state)
        (funcall ask)
        (should (>= read (point)))
        (jit-lock-catch-up-tests--rounds)
        (jit-lock-catch-up-tests--none-left)))))

(ert-deftest jit-lock-catch-up-each-round-reads-something ()
  "However slow the mode or short the budget."
  (jit-lock-catch-up-tests--in 100000
    (jit-lock-catch-up-tests--jump 90001)
    (let ((jit-lock-budget 0))
      (while jit-lock--catch-up-timer
        (let ((done syntax-propertize--done))
          (jit-lock-catch-up-tests--round)
          (when jit-lock--catch-up-timer (should (> syntax-propertize--done done))))))
    (jit-lock-catch-up-tests--none-left)))

(ert-deftest jit-lock-catch-up-whoever-asks-for-all-gets-it ()
  (jit-lock-catch-up-tests--in 100000
    (jit-lock-catch-up-tests--jump 90001)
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

(defun jit-lock-catch-up-tests--again ()
  "Run `show-paren-function'; return the seconds until it asks again, if it does."
  (let ((again nil))
    (cl-letf (((symbol-function 'run-with-timer) (lambda (secs &rest _) (setq again secs) nil)))
      (show-paren-function))
    again))

(defmacro jit-lock-catch-up-tests--asking (&rest body)
  "Run BODY as in a session with Show Paren and the antiblink, neither having run."
  `(let ((show-paren-mode t) (show-paren--again-timer nil) (jit-lock--antiblink-grace-timer nil)
         (jit-lock--antiblink-string-or-comment nil) (jit-lock--antiblink-line-beginning-position (make-marker)))
     (unwind-protect (progn ,@body)
       (when jit-lock--antiblink-grace-timer (cancel-timer jit-lock--antiblink-grace-timer))
       (delete-overlay show-paren--overlay)
       (delete-overlay show-paren--overlay-1))))

;; A mode's syntax may ask the tree, and so wait for a parse of all the text.
(ert-deftest jit-lock-catch-up-first-parse-is-not-waited-for ()
  "Near and far, the antiblink and Show Paren read nothing while it runs.
Both answer once it is over."
  (dolist (pos '(101 90001))
    (jit-lock-catch-up-tests--in 100000
      (jit-lock-catch-up-tests--asking
       (let ((parsing t))
         (cl-letf (((symbol-function 'romacs--treesit-first-parse-p) (lambda () parsing)))
           (goto-char pos)
           (insert "(a)")
           (jit-lock--antiblink-note)
           (insert "\"")
           (jit-lock--antiblink-note)
           (should-not jit-lock--antiblink-grace-timer)
           (backward-char)
           (dolist (show-paren-delay '(0 0.3))
             (should (<= (max show-paren-delay 0.01) (jit-lock-catch-up-tests--again) 0.3)))
           (should (<= syntax-propertize--done 0))
           (setq parsing nil)
           ;; Far text takes its own time to be read.
           (when (> pos syntax-propertize-slice-size) (syntax-propertize (point-max)))
           (jit-lock--antiblink-note)
           (should jit-lock--antiblink-grace-timer)
           (should-not (jit-lock-catch-up-tests--again))
           (should (equal (overlay-start show-paren--overlay) pos))))))))

(ert-deftest jit-lock-catch-up-first-parse-is-not-waited-for-past-point ()
  "The text up to the bracket at point may be read already, its match far on.
A mode whose syntax takes no reading has its answer, and nobody asks again."
  (jit-lock-catch-up-tests--in 50000
    (jit-lock-catch-up-tests--asking
     (cl-letf (((symbol-function 'romacs--treesit-first-parse-p) #'always))
       (goto-char (point-max))
       (insert ")")
       (goto-char (point-min))
       (insert "(")
       (syntax-propertize (point))
       (backward-char)
       (let ((done syntax-propertize--done))
         (should (< (point) done (point-max)))
         (should (jit-lock-catch-up-tests--again))
         (should (= syntax-propertize--done done)))
       (setq-local syntax-propertize-function nil)
       (should-not (jit-lock-catch-up-tests--again))
       (should (equal (overlay-end show-paren--overlay) (point-max)))))))

(ert-deftest jit-lock-catch-up-show-paren-asks-seldom-while-the-timer-reads ()
  "Even with no `show-paren-delay': the timer needs the time."
  (jit-lock-catch-up-tests--in 100000
    (jit-lock-catch-up-tests--asking
     (goto-char 90001)
     (insert "(a)")
     (let ((show-paren-delay 0))
       (should (eql (jit-lock-catch-up-tests--again) 0))
       (jit-lock-catch-up-tests--jump (point))
       (should (jit-lock--waiting-p))
       (should (>= (jit-lock-catch-up-tests--again) 0.01))))))

(provide 'jit-lock-catch-up-tests)
;;; jit-lock-catch-up-tests.el ends here
