;;; romacs-lint-live-tests.el --- Elisp checked as it is written -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:
(require 'ert)
(require 'cl-lib)
(require 'isolate)
(require 'romacs-lint-live)
(require 'romacs-lint-snippet)

;;;; A worker that answers when told

(defvar romacs-lint-live-tests--job nil
  "The job the check spawned, (FUNCTION . ARGS), or its callback once known.")

(defun romacs-lint-live-tests--answer ()
  "Answer the check's jobs until it asks for no more."
  (while-let ((job romacs-lint-live-tests--job))
    (setq romacs-lint-live-tests--job nil)
    (funcall (cdr job) (car job))))

(defmacro romacs-lint-live-tests--here (&rest body)
  "Run BODY with lint jobs run in this VM, when `--answer' is called."
  (declare (indent 0))
  `(let ((flymake-start-on-flymake-mode nil) (flymake-no-changes-timeout nil)
         (inhibit-message t) (romacs-lint-live-tests--job nil))
     (cl-letf (((symbol-function 'isolate-spawn)
                (lambda (function path text &rest _)
                  (let ((text (copy-sequence text))) (lambda () (funcall function path text)))))
               ((symbol-function 'isolate-on-done)
                (lambda (job callback) (setq romacs-lint-live-tests--job (cons job callback))))
               ((symbol-function 'isolate-await) #'funcall))
       (with-temp-buffer ,@body))))

(defun romacs-lint-live-tests--start (text)
  "Fill this buffer with Elisp TEXT and ask for its check."
  (insert text)
  (emacs-lisp-mode)
  (flymake-mode 1)
  (flymake-start))

(defun romacs-lint-live-tests--marks ()
  "The problems marked in this buffer, each (TYPE LINE TEXT), in order."
  (mapcar (lambda (d) (list (flymake-diagnostic-type d)
                            (line-number-at-pos (flymake-diagnostic-beg d))
                            (buffer-substring-no-properties (flymake-diagnostic-beg d) (flymake-diagnostic-end d))))
          (sort (flymake-diagnostics) :key #'flymake-diagnostic-beg)))

;; A worker of a batch host loads all its Lisp from source first.  Of 92 on a
;; loaded host half said hello within 3 s and the slowest after 37, so a start
;; has a limit of its own, three times that, and the check's counts from a
;; worker that takes jobs.
(defun romacs-lint-live-tests--await-worker ()
  "Wait until a worker takes the next check at once, starting one if none does."
  (let* ((isolate-boot (if (eq isolate-boot 'bare) 'source isolate-boot))
         (features '(romacs-lint-snippet))
         (started (isolate-warm features)))
    (with-timeout (120 (ert-fail "The worker did not finish starting"))
      (while (not (isolate-idle-worker features))
        (when (and started (not (isolate-live-p started))) (ert-fail "The worker died as it started"))
        (isolate-poll) (sleep-for 0.01)))))

(ert-deftest romacs-lint-live-asks-a-worker ()
  "A worker VM marks a wrong call where it is, in text none trusts."
  (romacs-lint-live-tests--await-worker)
  (with-temp-buffer
    (let ((flymake-start-on-flymake-mode nil) (flymake-no-changes-timeout nil)
          (trusted-content nil) (inhibit-message t))
      (romacs-lint-live-tests--start "(defun live-a (x)\n  \"Doc.\"\n  (car x x))\n")
      (should-not (trusted-content-p))
      (with-timeout (30 (ert-fail "The check did not end"))
        (while (romacs-lint-live--check-text romacs-lint-live--check) (isolate-poll) (sleep-for 0.01)))
      (should (equal '((:error 3 "car")) (romacs-lint-live-tests--marks))))))

(ert-deftest romacs-lint-live-unmarks-what-is-mended ()
  (romacs-lint-live-tests--here
    (romacs-lint-live-tests--start "(car x x)\n(cdr)\n")
    (romacs-lint-live-tests--answer)
    (should (equal '((:error 1 "car") (:error 2 "cdr")) (romacs-lint-live-tests--marks)))
    (goto-char (point-min)) (search-forward "x x)") (replace-match "x)")
    (flymake-start)
    (romacs-lint-live-tests--answer)
    (should (equal '((:error 2 "cdr")) (romacs-lint-live-tests--marks)))))

(ert-deftest romacs-lint-live-names-the-function ()
  (romacs-lint-live-tests--here
    (romacs-lint-live-tests--start "(cons 1)\n(defvar live-own (list 1))\n(defun live-own (one &optional two) (list one two))\n(live-own)\n(defun live-bare () 1)\n(live-bare 1)\n(car")
    (romacs-lint-live-tests--answer)
    (should (equal '("car is not closed." "cons got 1 argument, takes (CAR CDR)."
                     "live-bare got 1 argument, takes none."
                     "live-own got 0 arguments, takes (ONE &optional TWO).")
                   (sort (mapcar #'flymake-diagnostic-message (flymake-diagnostics)))))))

(ert-deftest romacs-lint-live-says-where-a-form-should-end ()
  (pcase-dolist (`(,next . ,said)
                 '(("(defun live-next () 1)\n(defun live-last () 1)\n" . " before live-next")
                   ("(cl-defstruct (live-next (:copier nil)) x)\n(defun live-last () 1)\n" . "")
                   ("(cl-defmethod (setf live-next) (v x) (list v x))\n(defun live-last () 1)\n" . "")
                   ("" . "")))
    (romacs-lint-live-tests--here
      (romacs-lint-live-tests--start (concat "(defun live-open ()\n  (list 1)\n\n" next))
      (romacs-lint-live-tests--answer)
      (should (equal (list (format "live-open is not closed%s." said))
                     (mapcar #'flymake-diagnostic-message (flymake-diagnostics)))))))

(ert-deftest romacs-lint-live-says-nothing-once-off ()
  "An answer that comes after the mode went off marks nothing."
  (romacs-lint-live-tests--here
    (romacs-lint-live-tests--start "(car)\n")
    (let (reported)
      (setf (romacs-lint-live--check-report romacs-lint-live--check) (lambda (&rest _) (setq reported t)))
      (flymake-mode -1)
      (romacs-lint-live-tests--answer)
      (should-not reported))))

(ert-deftest romacs-lint-live-answers-one-run-twice ()
  "A run's second report replaces its first."
  (romacs-lint-live-tests--here
    (romacs-lint-live-tests--start "(defun live-own (one) one)\n(live-own)\n")
    (goto-char (point-min)) (search-forward "(one) one") (replace-match "() 1")
    (romacs-lint-live-flymake (romacs-lint-live--check-report romacs-lint-live--check))
    (funcall (cdr romacs-lint-live-tests--job) (car romacs-lint-live-tests--job))
    (should (equal '((:error 2 "live-own")) (romacs-lint-live-tests--marks)))
    (romacs-lint-live-tests--answer)
    (should-not (romacs-lint-live-tests--marks))))

(ert-deftest romacs-lint-live-problem-comes-before-signature ()
  "With point on a marked call, its problem shows and not its arguments."
  (romacs-lint-live-tests--here
    (romacs-lint-live-tests--start "(cons 1)\n")
    (romacs-lint-live-tests--answer)
    (goto-char 3)
    (let (said)
      (run-hook-with-args-until-success
       'eldoc-documentation-functions (lambda (text &rest _) (setq said text)))
      (should (string-search "cons got 1 argument, takes (CAR CDR)" said)))))

(ert-deftest romacs-lint-live-runs-nothing ()
  (romacs-lint-live-tests--here
    (romacs-lint-live-tests--start
     "(eval-when-compile (error \"Ran\"))\n(defmacro live-m () (error \"Ran\"))\n(live-m)\n(car)\n")
    (romacs-lint-live-tests--answer)
    (should (equal '((:error 4 "car")) (romacs-lint-live-tests--marks)))))

(ert-deftest romacs-lint-live-follows-text-typed-meanwhile ()
  "A result for an earlier text marks what has not changed since."
  (romacs-lint-live-tests--here
    (romacs-lint-live-tests--start "(car 1 2)\n(cdr 1 2)\n(cdr 3 4)\n")
    ;; Typed while the worker reads: a call mended, and a line above it.
    (goto-char (point-min)) (search-forward "(cdr 1 2)") (replace-match ";; é\n(cdr 1)")
    (romacs-lint-live-tests--answer)
    (should (equal '((:error 1 "car") (:error 4 "cdr")) (romacs-lint-live-tests--marks)))))

(ert-deftest romacs-lint-live-reads-an-unchanged-buffer-once ()
  "A result for the text the buffer still has is placed without comparing."
  (romacs-lint-live-tests--here
    (romacs-lint-live-tests--start "(car 1 2)\n")
    (cl-letf (((symbol-function 'romacs-lint-live--mover)
               (lambda (&rest _) (ert-fail "The whole text was compared"))))
      (romacs-lint-live-tests--answer))
    (should (equal '((:error 1 "car")) (romacs-lint-live-tests--marks)))))

(ert-deftest romacs-lint-live-checks-again-after-a-late-request ()
  "A request made while a worker reads is answered from the newest text."
  (romacs-lint-live-tests--here
    (romacs-lint-live-tests--start "(car 1 2)\n")
    (goto-char (point-max)) (insert "(cdr 1 2)\n")
    (flymake-start)
    (should (romacs-lint-live--check-again romacs-lint-live--check))
    (romacs-lint-live-tests--answer)
    (should (equal '((:error 1 "car") (:error 2 "cdr")) (romacs-lint-live-tests--marks)))))

(ert-deftest romacs-lint-live-sees-past-narrowing ()
  (romacs-lint-live-tests--here
    (romacs-lint-live-tests--start "(car 1 2)\n(cdr 1 2)\n")
    (narrow-to-region 11 20)
    (flymake-start)
    (romacs-lint-live-tests--answer)
    (widen)
    (should (equal '((:error 1 "car") (:error 2 "cdr")) (romacs-lint-live-tests--marks)))))

(ert-deftest romacs-lint-live-ends-with-the-mode ()
  "A result that arrives after the buffer changed mode or died marks nothing."
  (romacs-lint-live-tests--here
    (romacs-lint-live-tests--start "(car 1 2)\n")
    (text-mode)
    (flymake-mode 1)
    (romacs-lint-live-tests--answer)
    (should-not (cl-some (lambda (o) (overlay-get o 'flymake-diagnostic)) (overlays-in 1 (point-max))))
    (romacs-lint-live-tests--start "")
    (kill-buffer)
    (romacs-lint-live-tests--answer)))

(ert-deftest romacs-lint-live-goes-on-after-a-failure ()
  "A worker that fails is reported once, the marks stay, and the next one is asked."
  (romacs-lint-live-tests--here
    (romacs-lint-live-tests--start "(car 1 2)\n")
    (romacs-lint-live-tests--answer)
    (let (said)
      (cl-letf (((symbol-function 'message) (lambda (&rest args) (push (apply #'format-message args) said))))
        (cl-letf (((symbol-function 'isolate-await) (lambda (&rest _) (error "Worker lost"))))
          (flymake-start) (romacs-lint-live-tests--answer)
          (should (equal '((:error 1 "car")) (romacs-lint-live-tests--marks)))
          (flymake-start) (romacs-lint-live-tests--answer))
        ;; One that cannot even start, asked for while another reads.
        (flymake-start) (flymake-start)
        (cl-letf (((symbol-function 'isolate-spawn) (lambda (&rest _) (error "No worker"))))
          (romacs-lint-live-tests--answer)))
      (should (= 1 (cl-count-if (lambda (text) (string-match-p "Could not check .*Worker lost" text)) said)))
      (should (= 1 (cl-count-if (lambda (text) (string-match-p "No worker" text)) said))))
    (should-not (flymake-disabled-backends))
    (should (equal '((:error 1 "car")) (romacs-lint-live-tests--marks)))
    (goto-char (point-max)) (insert "(cdr 1 2)\n")
    (flymake-start)
    (romacs-lint-live-tests--answer)
    (should (equal '((:error 1 "car") (:error 2 "cdr")) (romacs-lint-live-tests--marks)))))

(ert-deftest romacs-lint-live-checks-past-an-unfinished-definition ()
  (dolist (unfinished '("(defun)" "(defun live-u)" "(defun live-u bar)" "(defun live-u (a 1) 2)"
                        "(eval-and-compile (defun live-u))"))
    (romacs-lint-live-tests--here
      (romacs-lint-live-tests--start (concat "(car 1 2)\n" unfinished "\n(live-u 1)\n"))
      (romacs-lint-live-tests--answer)
      (should (equal '((:error 1 "car") (:error 2 "defun")) (romacs-lint-live-tests--marks))))))

(ert-deftest romacs-lint-live-marks-end-with-the-mode ()
  "A revert or another mode leaves no mark behind."
  (romacs-lint-live-tests--here
    (romacs-lint-live-tests--start "(car 1 2)\n")
    (romacs-lint-live-tests--answer)
    (erase-buffer) (insert "(car 1)\n(car 1 2)\n")
    (emacs-lisp-mode) (flymake-mode 1) (flymake-start)
    (romacs-lint-live-tests--answer)
    (should (equal '((:error 2 "car")) (romacs-lint-live-tests--marks)))
    (text-mode)
    (should-not (overlays-in 1 (point-max)))))

(ert-deftest romacs-lint-live-clone-has-its-own-marks ()
  (romacs-lint-live-tests--here
    (romacs-lint-live-tests--start "(car 1 2)\n")
    (romacs-lint-live-tests--answer)
    (let ((clone (make-indirect-buffer (current-buffer) (generate-new-buffer-name "live-clone") t)))
      (with-current-buffer clone
        (flymake-start)
        (romacs-lint-live-tests--answer)
        (should (equal '((:error 1 "car")) (romacs-lint-live-tests--marks)))
        (should (= 1 (length (overlays-in 1 (point-max))))))
      (should (equal '((:error 1 "car")) (romacs-lint-live-tests--marks)))
      (kill-buffer clone)
      (should (= 1 (length (overlays-in 1 (point-max))))))))

(ert-deftest romacs-lint-live-marks-the-head-outside-narrowing ()
  (romacs-lint-live-tests--here
    (romacs-lint-live-tests--start "(let ((x 1))\n(defun live-n () 1)\n")
    (narrow-to-region 14 30)
    (romacs-lint-live-tests--answer)
    (widen)
    (should (equal '((:error 1 "(let")) (romacs-lint-live-tests--marks)))))

(ert-deftest romacs-lint-live-takes-no-prose-for-code ()
  (romacs-lint-live-tests--here
    (romacs-lint-live-tests--start
     "(car 1 2)\n(defun live-p (x)\n  \"Doc:\n(car x y) is not (cdr).\n(default is (car a b))\"\n  (list x)\n\n(defun live-q () (cdr))\n")
    (romacs-lint-live-tests--answer)
    (should (equal '((:error 1 "car") (:error 2 "(defun live-p") (:error 8 "cdr")) (romacs-lint-live-tests--marks)))))

(ert-deftest romacs-lint-live-undefined-only-where-sure ()
  "A call is to no function only if nothing here or in a library may define it."
  (let ((romacs-help-index (make-hash-table :test #'equal)) (loaded t))
    (puthash "live-in-library" t romacs-help-index)
    (cl-letf (((symbol-function 'romacs-lint-live--loaded-p) (lambda () loaded)))
      (dolist (case '(("(live-none 1)" "live-none") ("(mapcar #'live-none nil)" "live-none")
                      ("(live-in-library 1)") ("(live-maker live-made)\n(live-made 1)" "live-maker")
                      ("(live-new 1)\n(defun live-new (") ("(live-none 1)\n(defun live-z" "live-none")
                      ("(live-none 1)\n(defun live-l () (require 'live-unloaded) (live-l2))")))
        (romacs-lint-live-tests--here
          (romacs-lint-live-tests--start (car case))
          (romacs-lint-live-tests--answer)
          (should (equal (cdr case)
                         (cl-loop for (type _ text) in (romacs-lint-live-tests--marks)
                                  when (eq type :warning) collect text)))
          (setq loaded nil)
          (flymake-start) (romacs-lint-live-tests--answer)
          (should-not (cl-find :warning (romacs-lint-live-tests--marks) :key #'car))
          (setq loaded t)))
      ;; Unknown until the index is made, then marked.
      (let ((index romacs-help-index) ready)
        (cl-letf (((symbol-function 'romacs-help-index-then)
                   (lambda (function) (or romacs-help-index (progn (setq ready function) 'pending)))))
          (setq romacs-help-index nil)
          (romacs-lint-live-tests--here
            (romacs-lint-live-tests--start "(live-none 1)")
            (romacs-lint-live-tests--answer)
            (should-not (romacs-lint-live-tests--marks))
            (setq romacs-help-index index)
            (funcall ready)
            (romacs-lint-live-tests--answer)
            (should (equal '((:warning 1 "live-none")) (romacs-lint-live-tests--marks))))))
      (romacs-lint-live-tests--here
        (romacs-lint-live-tests--start "(s-none 1)\n")
        (setq-local read-symbol-shorthands '(("s-" . "live-")))
        (romacs-lint-live-tests--answer)
        (should-not (romacs-lint-live-tests--marks))))))

(ert-deftest romacs-lint-live-turns-on-for-files ()
  "Local variables have their say, and a program's own buffer is left alone."
  (cl-flet ((on-p (name &optional text)
              (let ((noninteractive nil) (flymake-start-on-flymake-mode nil) (enable-local-variables :all))
                (with-current-buffer (generate-new-buffer name)
                  (unwind-protect
                      (let ((buffer-file-name "/nowhere/live.el"))
                        (insert (or text "(car 1)\n"))
                        (normal-mode)
                        (prog1 flymake-mode (flymake-mode -1) (set-buffer-modified-p nil)))
                    (kill-buffer))))))
    (should (on-p "live.el"))
    (should-not (on-p " *live*"))
    (should-not (on-p "live.el" (concat "(car 1)\n;; Local " "Variables:\n;; romacs-lint-live: nil\n;; End:\n")))
    (let ((emacs-lisp-mode-hook (list (lambda () (flymake-mode -1))))) (should-not (on-p "live.el")))
    (let ((romacs-lint-live nil))
      (should-not (on-p "live.el"))
      (let ((emacs-lisp-mode-hook (list (lambda () (flymake-mode 1))))) (should (on-p "live.el")))
      (should (on-p "live.el" (concat "(car 1)\n;; Local " "Variables:\n;; romacs-lint-live: t\n;; End:\n"))))))

(ert-deftest romacs-lint-live-sends-no-remote-name ()
  "A worker is not to look beside a remote file, nor to boot without Lisp."
  (romacs-lint-live-tests--here
    (let (sent)
      (cl-letf (((symbol-function 'isolate-spawn)
                 (lambda (_ path &rest _) (setq sent (list path isolate-boot)) (lambda () nil))))
        (let ((buffer-file-name "/ssh:nowhere:/live.el") (isolate-boot 'bare))
          (romacs-lint-live-tests--start "(car 1)\n")
          (should (equal (list (buffer-name) 'source) sent)))))))

(ert-deftest romacs-lint-live-judges-by-this-session ()
  "What depends on what is loaded is marked only if it is so here."
  (cl-letf (((symbol-function 'live-two) (lambda (_a _b)))
            ((symbol-function 'live-macro) (cons 'macro #'ignore)))
    (cl-flet ((true-p (loaded rule symbol &rest more)
                (intern symbol)
                (and (romacs-lint-live--true-p (append (list :rule rule :level "error" :symbol symbol) more)
                                                  (and loaded (lambda (name) (not (fboundp (intern-soft name))))))
                     t)))
      (should-not (true-p nil "undefined" "live-no-such"))
      (should (true-p t "undefined" "live-no-such"))
      (should-not (true-p t "undefined" "live-two"))
      ;; The worker had another definition of it.
      (should-not (true-p t "arity" "live-two" :argc 2))
      (should (true-p t "arity" "live-two" :argc 1))
      ;; The draft's own definition is what counts.
      (should (true-p t "arity" "live-two" :argc 2 :own t))
      (should-not (true-p t "arity" "car" :argc 2 :unknown '(live-macro)))
      (should-not (true-p t "arity" "car" :argc 2 :unknown '(live-no-such)))
      (should (true-p t "arity" "car" :argc 2 :unknown '(live-two)))
      (should-not (romacs-lint-live--true-p '(:rule "arity" :level "hint" :symbol "car") #'always)))))

(ert-deftest romacs-lint-live-moves-ranges ()
  (dolist (case '(("abc def" "abc def" (5 8) (5 8))
                  ;; A name something was typed right before may be another now.
                  ("abc def" "abc  def" (5 8) nil)
                  ("a (b)" "a  (b)" (4 5) (5 6))
                  ("abc def" "abc  def" (1 4) (1 4))
                  ("abc def" "abcd def" (1 4) nil)
                  ("abc def" "abc xdef" (5 8) nil)
                  ("abc def" "abc" (5 8) nil)
                  ("abc def" "" (1 4) nil)
                  ("a b c d (e)" "x b c yy (e)" (9 12) (10 13))
                  ("a b c d (e)" "x b c y (e)" (9 12) (9 12))
                  ("aa aa aa" "aa aa" (7 9) nil)
                  ("(a)\n(b)\n(c)" "(b)\n(c)" (10 11) (6 7))))
    (pcase-let ((`(,old ,new ,range ,moved) case))
      (should (equal moved (apply (romacs-lint-live--mover old new) range))))))

(provide 'romacs-lint-live-tests)
;;; romacs-lint-live-tests.el ends here
