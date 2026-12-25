;;; syntax-propertize-cut-tests.el --- A propertizing pass cut short -*- lexical-binding: t; -*-

;;; Commentary:

;; A quit or a throw out of `syntax-propertize' leaves the frontier where
;; its slice began, so that the slices before it are kept and the next exact
;; caller propertizes what it did not; an error leaves it past the text.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'elisp-mode)
(require 'jit-lock)
(require 'eldoc)
(require 'python)
(require 'perl-mode)
(require 'tex-mode)

(defconst syntax-propertize-cut-tests--texts
  `((emacs-lisp-mode . ,(mapconcat (lambda (i) (format "(defun f%d (a)\n  \"Doc %d.\"\n  `(,a ,@b ?\\N{DASH} #s(r 1) (g x 'c)))\n\n" i i))
                                   (number-sequence 1 3000) ""))
    (python-mode . ,(mapconcat (lambda (i) (format "def f%d(a):\n    \"\"\"Doc's %d.\n    more\"\"\"\n    return 'x' + a\n\n" i i))
                               (number-sequence 1 400) ""))))

(defmacro syntax-propertize-cut-tests--each (&rest body)
  "BODY in a buffer of each text in its mode, MODE, the text ready to 400."
  (declare (indent 0) (debug t))
  `(pcase-dolist (`(,mode . ,text) syntax-propertize-cut-tests--texts)
     (ert-info ((symbol-name mode))
       (with-temp-buffer
         (insert text)
         (funcall mode)
         (syntax-propertize 400)
         ,@body))))

(defun syntax-propertize-cut-tests--exact-p ()
  "Whether exact answers are those of a fresh buffer of this text and mode."
  (let* ((text (save-restriction (widen) (buffer-substring-no-properties 1 (point-max))))
         (mode major-mode)
         (ask (lambda ()
                (save-restriction
                  (widen)
                  (let (found (pos 1))
                    (dolist (place (list (/ (point-max) 5) (/ (point-max) 2) (- (point-max) 9) (point-max)))
                      (let ((state (save-excursion (syntax-ppss place))))
                        (push (list (nth 0 state) (nth 1 state) (nth 3 state) (nth 4 state) (nth 8 state) (nth 9 state)) found)))
                    (while (setq pos (next-single-property-change pos 'syntax-table))
                      (push (cons pos (get-text-property pos 'syntax-table)) found))
                    found)))))
    (equal (funcall ask)
           (with-temp-buffer (insert text) (funcall mode) (funcall ask)))))

(defun syntax-propertize-cut-tests--cutting (exit)
  "A propertizer that does half its text and then calls EXIT, once."
  (let ((real syntax-propertize-function) (left 1))
    (lambda (start end)
      (if (= left 0)
          (funcall real start end)
        (setq left 0)
        (funcall real start (/ (+ start end) 2))
        (funcall exit)))))

(defun syntax-propertize-cut-tests--spin ()
  "Evaluate until a pending quit or input ends it."
  (let ((i 0)) (while (< i 100000) (setq i (1+ i))))
  (error "Nothing cut it"))

(defconst syntax-propertize-cut-tests--exits
  `((quit . ,(lambda () (signal 'quit nil)))
    (c-g . ,(lambda () (setq quit-flag t) (syntax-propertize-cut-tests--spin)))
    (throw . ,(lambda () (throw 'cut 'cut)))
    (input . ,(lambda () (setq quit-flag throw-on-input) (syntax-propertize-cut-tests--spin))))
  "What ends a pass, each by name.")

(defun syntax-propertize-cut-tests--end (exit function)
  "Call FUNCTION, which the pass's end by EXIT must leave: t if it did."
  (pcase exit
    ('input (eq t (while-no-input (funcall function) 'whole)))
    (_ (eq 'cut (catch 'cut (condition-case nil (progn (funcall function) 'whole) (quit 'cut)))))))

(ert-deftest syntax-propertize-cut-leaves-the-frontier-where-it-was ()
  (pcase-dolist (`(,name . ,exit) syntax-propertize-cut-tests--exits)
    (ert-info ((symbol-name name))
      (syntax-propertize-cut-tests--each
        (let ((before syntax-propertize--done))
          (setq syntax-propertize-function (syntax-propertize-cut-tests--cutting exit))
          (should (syntax-propertize-cut-tests--end name (lambda () (syntax-propertize (point-max)))))
          (should (<= syntax-propertize--done before))
          (should (syntax-propertize-cut-tests--exact-p)))))))

(defun syntax-propertize-cut-tests--from (place exit)
  "The mode's propertizer, but one that calls EXIT once it reaches PLACE."
  (let ((real syntax-propertize-function) (left 1))
    (lambda (start end)
      (when (and (= left 1) (> end place))
        (setq left 0)
        (funcall exit))
      (funcall real start end))))

(ert-deftest syntax-propertize-cut-keeps-the-slices-before-it ()
  (pcase-dolist (`(,name . ,exit) syntax-propertize-cut-tests--exits)
    (ert-info ((symbol-name name))
      (syntax-propertize-cut-tests--each
        (let ((place (/ (point-max) 2)) (syntax-propertize-slice-size 2000))
          (setq syntax-propertize-function (syntax-propertize-cut-tests--from place exit))
          (should (syntax-propertize-cut-tests--end name (lambda () (syntax-propertize (point-max)))))
          ;; Slices double, so one cut short is at most half the way.
          (should (< (- (/ place 2) 2000) syntax-propertize--done (1+ place)))
          (should (syntax-propertize-cut-tests--exact-p)))))))

;; Each call starts at the first slice's size again: short rounds, as an
;; idle job has while the user types, must still arrive.
(ert-deftest syntax-propertize-cut-again-and-again-arrives ()
  (syntax-propertize-cut-tests--each
    (let ((real syntax-propertize-function) (syntax-propertize-slice-size 200) (slices 0) (cuts 0))
      (setq syntax-propertize-function
            (lambda (start end)
              (when (= (cl-incf slices) 3) (signal 'quit nil))
              (funcall real start end)))
      (while (let ((before syntax-propertize--done))
               (setq slices 0)
               (when (syntax-propertize-cut-tests--end 'quit (lambda () (syntax-propertize (point-max))))
                 (cl-incf cuts)
                 (should (< before syntax-propertize--done)))))
      (should (< 3 cuts))
      (should (syntax-propertize-cut-tests--exact-p)))))

(ert-deftest syntax-propertize-cut-error-in-an-early-slice-ends-no-scan ()
  ;; The scan mutes the error and needs the frontier past where it stopped;
  ;; no property of an earlier pass stays in the text given up.
  (with-temp-buffer
    (insert "(" (make-string 30000 ?a) ")")
    (put-text-property 20000 20001 'syntax-table '(5))
    (setq-local syntax-propertize-function
                (syntax-propertize-cut-tests--from 5000 (lambda () (error "Rule"))))
    (setq-local parse-sexp-lookup-properties t)
    (should-error (syntax-propertize 25000))
    (should (>= syntax-propertize--done 25000))
    (should-not (get-text-property 20000 'syntax-table))
    (should (= (scan-lists 1 1 0) (point-max)))))

(ert-deftest syntax-propertize-cut-error-before-a-marker-is-the-mode-s ()
  ;; Font-lock asks up to markers; as the frontier one would move with edits.
  (with-temp-buffer
    (insert (make-string 30000 ?a))
    (setq-local syntax-propertize-function (lambda (_start _end) (error "Rule")))
    (should (equal (should-error (syntax-ppss (copy-marker 25000))) '(error "Rule")))
    (should (eql syntax-propertize--done 25000))))

(ert-deftest syntax-propertize-cut-error-leaves-no-state-from-before-it ()
  ;; The states asked for from where the slice was extended to go, too.
  (with-temp-buffer
    (insert (make-string 30000 ?a))
    (setq-local syntax-propertize-function (lambda (_start _end)))
    (syntax-propertize 20000)
    (setq-local syntax-propertize-extend-region-functions
                (list (lambda (start end) (and (> start 100) (cons 100 end))))
                syntax-propertize-function
                (lambda (_start _end)
                  (syntax-ppss 15000)
                  (put-text-property 200 201 'syntax-table '(4 . ?a))
                  (error "Rule")))
    (should-error (syntax-propertize 29000))
    (setq-local syntax-propertize-function (lambda (_start _end)))
    (should (= 1 (car (syntax-ppss 15100))))))

(ert-deftest syntax-propertize-cut-a-long-string-costs-its-length ()
  ;; Perl looks for the end of `q{' from its opener in each slice.
  (with-temp-buffer
    (insert "$x = q{\n" (make-string 600000 ?a) "\n};\n")
    (goto-char 1000)
    (while (progn (insert "\n") (forward-char 60) (< (point) 590000)))
    (perl-mode)
    (let ((read 0) (real syntax-propertize-function))
      (setq syntax-propertize-function
            (lambda (start end)
              (setq read (+ read (- end (or (nth 8 (syntax-ppss start)) start))))
              (funcall real start end)))
      (syntax-propertize (point-max))
      (should (< read (* 5 (point-max))))
      (should-not (nth 3 (syntax-ppss (point-max)))))))

;; A position past the text, and an extension that moves the end back,
;; must not leave a slice that never reaches what was asked.
(ert-deftest syntax-propertize-cut-past-the-end-comes-to-an-end ()
  (dolist (extend (list #'syntax-propertize-wholelines (lambda (start _end) (cons (1- start) start))))
    (with-temp-buffer
      (insert (make-string 50 ?a) "\n" (make-string 50 ?a))
      (let ((calls 0) (syntax-propertize-slice-size 10))
        (setq-local syntax-propertize-extend-region-functions (list extend)
                    syntax-propertize-function
                    (lambda (_start _end) (when (> (cl-incf calls) 50) (throw 'endless nil)))
                    syntax-propertize--done 2)
        (should (catch 'endless (syntax-propertize 300) t))
        (narrow-to-region 1 20)
        (setq calls 0 syntax-propertize--done 2)
        (should (catch 'endless (syntax-propertize 60) t))
        (should (< 0 calls))))))

(ert-deftest syntax-propertize-cut-anywhere-as-one-run ()
  ;; Its rules ask for states, and its regions are found once a call.
  (let ((text (mapconcat (lambda (i) (format "\\ExplSyntaxOn a_b%d \\ExplSyntaxOff\n\\begin{verbatim}\n $x \\ %% \n\\end{verbatim}\n\\verb|a%d$|\n" i i))
                         (number-sequence 1 60) "")))
    (cl-flet ((properties (size)
                (with-temp-buffer
                  (insert text)
                  (latex-mode)
                  (let ((syntax-propertize-slice-size size) (pos 1) found)
                    (syntax-propertize (point-max))
                    (while (setq pos (next-single-property-change pos 'syntax-table))
                      (push (cons pos (get-text-property pos 'syntax-table)) found))
                    found))))
      (let ((whole (properties 100000)))
        (dotimes (i 90)
          (should (equal (cons i (properties (+ 500 (* 2 i)))) (cons i whole))))))))

(ert-deftest syntax-propertize-cut-by-an-error-is-done ()
  (syntax-propertize-cut-tests--each
    (setq syntax-propertize-function (syntax-propertize-cut-tests--cutting (lambda () (error "Rule"))))
    (should-error (syntax-propertize (point-max)))
    (should (= syntax-propertize--done (point-max)))))

(ert-deftest syntax-propertize-cut-error-the-propertizer-handles ()
  ;; An error it handles itself says nothing of how the pass ends.
  (syntax-propertize-cut-tests--each
    (let ((before syntax-propertize--done))
      (setq syntax-propertize-function
            (syntax-propertize-cut-tests--cutting (lambda () (ignore-errors (error "Rule")) (signal 'quit nil))))
      (should (syntax-propertize-cut-tests--end 'quit (lambda () (syntax-propertize (point-max)))))
      (should (<= syntax-propertize--done before))
      (should (syntax-propertize-cut-tests--exact-p)))))

(ert-deftest syntax-propertize-cut-goes-back-to-where-the-pass-was-extended ()
  (syntax-propertize-cut-tests--each
    (add-hook 'syntax-propertize-extend-region-functions
              (lambda (start end) (and (> start 150) (cons 100 end))) nil t)
    (setq syntax-propertize-function (syntax-propertize-cut-tests--cutting (lambda () (signal 'quit nil))))
    (should (syntax-propertize-cut-tests--end 'quit (lambda () (syntax-propertize (point-max)))))
    (should (<= syntax-propertize--done 100))))

(ert-deftest syntax-propertize-cut-in-a-nested-call ()
  (syntax-propertize-cut-tests--each
    (let ((before syntax-propertize--done))
      (setq syntax-propertize-function
            (syntax-propertize-cut-tests--cutting
             (lambda () (syntax-propertize (point-max)) (syntax-ppss (/ (point-max) 2)) (signal 'quit nil))))
      (should (syntax-propertize-cut-tests--end 'quit (lambda () (syntax-ppss (point-max)))))
      (should (<= syntax-propertize--done before))
      (should (syntax-propertize-cut-tests--exact-p)))))

(ert-deftest syntax-propertize-cut-narrowed ()
  ;; To a start the frontier has passed, and to one it has not reached.
  (dolist (from '(-50 900))
    (syntax-propertize-cut-tests--each
      (let ((before syntax-propertize--done))
        (narrow-to-region (+ before from) (- (point-max) 100))
        (setq syntax-propertize-function (syntax-propertize-cut-tests--cutting (lambda () (signal 'quit nil))))
        (should (syntax-propertize-cut-tests--end 'quit (lambda () (syntax-propertize (point-max)))))
        (should (<= syntax-propertize--done before))
        (widen)
        (should (syntax-propertize-cut-tests--exact-p))))))

(ert-deftest syntax-propertize-cut-in-the-extension ()
  (syntax-propertize-cut-tests--each
    (let ((before syntax-propertize--done) (left 1))
      (add-hook 'syntax-propertize-extend-region-functions
                (lambda (&rest _) (when (= left 1) (setq left 0) (signal 'quit nil))) nil t)
      (should (syntax-propertize-cut-tests--end 'quit (lambda () (syntax-propertize (point-max)))))
      (should (<= syntax-propertize--done before))
      (should (syntax-propertize-cut-tests--exact-p)))))

(ert-deftest syntax-propertize-cut-each-idle-reader-then-exact ()
  (pcase-dolist (`(,reader . ,function)
                 `((eldoc . ,(lambda () (goto-char (- (point-max) 12)) (elisp--fnsym-in-current-sexp)))
                   (exact . ,(lambda () (font-lock-ensure (- (point-max) 100) (point-max))))
                   (display . ,(lambda () (jit-lock-function (- (point-max) 900))))))
    (pcase-dolist (`(,name . ,exit) syntax-propertize-cut-tests--exits)
      (ert-info ((format "%s %s" reader name))
        (with-temp-buffer
          ;; Font Lock leaves a hidden buffer alone.
          (rename-buffer "syntax-propertize-cut" t)
          (insert (cdr (assq 'emacs-lisp-mode syntax-propertize-cut-tests--texts)))
          (emacs-lisp-mode)
          (let ((noninteractive nil)) (font-lock-mode 1))
          (should jit-lock-mode)
          (syntax-propertize 400)
          (let ((before syntax-propertize--done))
            (setq syntax-propertize-function (syntax-propertize-cut-tests--cutting exit))
            (should (syntax-propertize-cut-tests--end name function))
            (should (<= syntax-propertize--done before))
            (should (syntax-propertize-cut-tests--exact-p))))))))

(provide 'syntax-propertize-cut-tests)
;;; syntax-propertize-cut-tests.el ends here
