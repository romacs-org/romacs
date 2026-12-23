;;; savehist-secrets-tests.el --- What savehist writes  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'savehist)

(defvar savehist-secrets-tests--a)
(defvar savehist-secrets-tests--b)

(defun savehist-secrets-tests--secret (text)
  "TEXT marked as a secret, as the password store hands it out."
  (propertize text 'romacs-secret t))

(defun savehist-secrets-tests--saved (minibuffer additional &optional only)
  "Save the histories MINIBUFFER and the variables ADDITIONAL; the file's text.
ONLY the additional ones when non-nil."
  (let ((savehist-file (make-temp-file "savehist-secrets-")) (savehist-save-hook nil) (savehist-loaded t)
        (savehist-minibuffer-history-variables minibuffer) (savehist-additional-variables additional)
        (savehist-save-minibuffer-history (not only)) (savehist-ignored-variables nil))
    (unwind-protect
        (progn (savehist-save)
               (with-temp-buffer (insert-file-contents savehist-file) (buffer-string)))
      (delete-file savehist-file))))

(defun savehist-secrets-tests--answer (read edit)
  "What READ returns, its minibuffer edited by the function EDIT."
  (cl-letf (((symbol-function 'romacs--recursive-edit-1) edit))
    (let ((executing-kbd-macro t)) (funcall read))))

(defun savehist-secrets-tests--value (text symbol)
  "What the saved file TEXT sets SYMBOL to, or `unsaved'."
  (with-temp-buffer
    (insert text)
    (goto-char (point-min))
    (let ((value 'unsaved) form)
      (while (setq form (ignore-error end-of-file (read (current-buffer))))
        (when (eq (nth 1 form) symbol) (setq value (cadr (nth 2 form)))))
      value)))

(ert-deftest savehist-secrets-no-entry-holding-one-is-written ()
  ;; Wherever in the entry it is; the entries around it are, and the live
  ;; values stay, entry for entry.
  (let* ((secret (savehist-secrets-tests--secret "hunter2"))
         (cycle (list "round" secret))
         (table (make-hash-table)) (itself (propertize "itself" 'note secret)) (chars (make-char-table 'savehist))
         (entries (list "first" secret (concat "pass " secret) (vector "v" secret) (cons "user" secret)
                        (list 'login (list 'quote (cons secret "x"))) (vector (list (cons 1 secret)))
                        (propertize "shown" 'display secret) table chars cycle itself "last")))
    (puthash 'password secret table)
    (aset chars ?a secret)
    (nconc cycle cycle)
    (put-text-property 0 1 'whole itself itself)
    (dolist (additional '(nil t))
      (let* ((savehist-secrets-tests--a entries) (cells (copy-sequence entries))
             (text (savehist-secrets-tests--saved (unless additional '(savehist-secrets-tests--a))
                                                  (and additional '(savehist-secrets-tests--a)))))
        (should-not (string-search "hunter2" text))
        (should (equal (savehist-secrets-tests--value text 'savehist-secrets-tests--a) '("first" "last")))
        (should (eq savehist-secrets-tests--a entries))
        (should (= (length entries) (length cells)))
        (should (cl-every #'eq entries cells))))))

(ert-deftest savehist-secrets-a-second-save-writes-the-same ()
  (let* ((secret (savehist-secrets-tests--secret "hunter2")) (print-continuous-numbering t) (print-number-table nil)
         (shared (list "shared" "twice"))
         (savehist-secrets-tests--a (list "first" secret (list shared shared) secret "last")))
    (dotimes (_ 2)
      (should (equal (savehist-secrets-tests--value (savehist-secrets-tests--saved nil '(savehist-secrets-tests--a)) 'savehist-secrets-tests--a)
                     (list "first" (list shared shared) "last"))))))

(ert-deftest savehist-secrets-an-answer-restored-by-history-commands-is-left-out ()
  (let ((secret (savehist-secrets-tests--secret "hunter2")))
    (dolist (away (list (lambda () (previous-history-element 1))
                        (lambda () (previous-matching-history-element "safe" 1))))
      (let ((savehist-secrets-tests--a '("safe")))
        (should (equal (savehist-secrets-tests--answer
                        (lambda () (read-string "Run: " nil 'savehist-secrets-tests--a))
                        (lambda () (insert "mysql -p" secret) (funcall away) (next-history-element 1)))
                       "mysql -phunter2"))
        (let ((text (savehist-secrets-tests--saved '(savehist-secrets-tests--a) nil)))
          (should-not (string-search "hunter2" text))
          (should (equal (savehist-secrets-tests--value text 'savehist-secrets-tests--a) '("safe"))))))))

(ert-deftest savehist-secrets-a-call-whose-arguments-held-one-is-left-out ()
  ;; The reader makes a new string of the answer, without its mark.
  (let* ((typed (lambda (&rest texts) (lambda () (delete-minibuffer-contents) (apply #'insert texts))))
         (secret (savehist-secrets-tests--secret "hunter2"))
         (calls (list (lambda () (call-interactively #'eval-expression t))
                      (lambda () (call-interactively (lambda (form n) (interactive (list (read--expression "Form: ") (read-number "Number: "))) (list form n)) t))
                      (lambda () (call-interactively (lambda (text n) (interactive "sText: \nsNumber: ") (list text n)) t))
                      (lambda () (edit-and-eval-command "Edit: " '(length "a")))
                      (lambda () (repeat-complex-command 1)))))
    (dolist (call calls)
      (let ((command-history (list '(ignore 1))) (read-expression-history nil) (minibuffer-history nil)
            (numbers 0) (eval-expression-debug-on-error nil))
        ;; The first answer is the form, any later one a number.
        (cl-flet ((form (&rest texts)
                    (setq numbers 0)
                    (lambda () (funcall (if (= (cl-incf numbers) 1) (apply typed texts) (funcall typed "7"))))))
          (savehist-secrets-tests--answer call (form "(length \"" secret "\")"))
          (should (equal command-history '((ignore 1))))
          (should-not (string-search "hunter2" (savehist-secrets-tests--saved '(command-history) nil)))
          (savehist-secrets-tests--answer call (form "(length \"plain\")"))
          (should (string-search "plain" (savehist-secrets-tests--saved '(command-history) nil))))))))

(ert-deftest savehist-secrets-a-call-is-recorded-after-one-that-was-left-out ()
  ;; However the call that read the secret ended, the next one is its own.
  (let* ((secret (savehist-secrets-tests--secret "hunter2")) (command-history nil) (minibuffer-history nil)
         (run (lambda (form edit)
                (savehist-secrets-tests--answer
                 (lambda () (call-interactively (eval `(lambda (a) (interactive (list ,form)) a) t) t)) edit)))
         (read '(read-string "A: ")) (insert-secret (lambda () (insert secret)))
         (recorded (lambda ()
                     (setq command-history nil)
                     (funcall run read (lambda () (insert "plain")))
                     (should (= (length command-history) 1)))))
    (funcall run read insert-secret)
    (should-not command-history)
    (funcall recorded)
    ;; An error in the interactive form, after the read.
    (should-error (funcall run `(progn ,read (error "No")) insert-secret))
    (funcall recorded)
    ;; A quit during the read, once a first answer held one.
    (let ((reads 0))
      (should (eq (condition-case nil
                      (funcall run `(progn ,read ,read)
                               (lambda () (if (= (cl-incf reads) 1) (insert secret) (signal 'quit nil))))
                    (quit 'quit))
                  'quit)))
    (funcall recorded)
    ;; A command run while the outer one reads: the inner call leaves both
    ;; out, though the outer answer has no secret.
    (let ((enable-recursive-minibuffers t))
      (setq command-history nil)
      (should (equal (funcall run read (lambda ()
                                         (funcall run read insert-secret)
                                         (goto-char (point-max))
                                         (insert "plain")))
                     "plain"))
      (should-not command-history))
    (funcall recorded)))

(ert-deftest savehist-secrets-only-a-refused-value-is-taken-apart ()
  (let ((looked 0) (refused (symbol-function 'savehist--refused-p)))
    (cl-letf (((symbol-function 'savehist--refused-p) (lambda (entry) (cl-incf looked) (funcall refused entry))))
      (dolist (case (list (list (list "one" "two" (propertize "three" 'face 'bold)) 0)
                          (list (list "one" (current-buffer)) 0)
                          (list (list "one" (savehist-secrets-tests--secret "hunter2")) 2)))
        (setq looked 0)
        (let ((savehist-secrets-tests--a (car case)))
          (savehist-secrets-tests--saved nil '(savehist-secrets-tests--a)))
        (should (= looked (cadr case)))))))

(ert-deftest savehist-secrets-a-bounded-variable-keeps-its-newest-others ()
  (let* ((secret (savehist-secrets-tests--secret "hunter2"))
         (savehist-secrets-tests--a (list secret "one" secret "two" "three" "four" "five"))
         (text (savehist-secrets-tests--saved nil '((savehist-secrets-tests--a . 2))))
         (value (savehist-secrets-tests--value text 'savehist-secrets-tests--a)))
    (should-not (string-search "hunter2" text))
    ;; GNU keeps one more than the bound.
    (should (equal (seq-take value 2) '("one" "two")))
    (should-not (member "four" value))))

(ert-deftest savehist-secrets-a-value-that-is-no-list-of-entries-is-left-out-whole ()
  (let ((secret (savehist-secrets-tests--secret "hunter2")))
    (dolist (value (list secret (vector "a" secret) (cons "a" secret) (list :user "a" :password secret)))
      (let* ((savehist-secrets-tests--a value) (savehist-secrets-tests--b [1 "kept"])
             (text (savehist-secrets-tests--saved nil '(savehist-secrets-tests--a savehist-secrets-tests--b))))
        (should-not (string-search "hunter2" text))
        (should (eq (savehist-secrets-tests--value text 'savehist-secrets-tests--a) 'unsaved))
        (should (equal (savehist-secrets-tests--value text 'savehist-secrets-tests--b) [1 "kept"]))))))

(ert-deftest savehist-secrets-a-print-that-is-refused-costs-its-variable-alone ()
  ;; Whatever `savehist-printable' said of it without printing it.
  (let ((savehist-secrets-tests--a (list (savehist-secrets-tests--secret "hunter2"))) (savehist-secrets-tests--b [1 "kept"]))
    (cl-letf (((symbol-function 'savehist-printable) #'always))
      (dolist (variables '((savehist-secrets-tests--a savehist-secrets-tests--b) (savehist-secrets-tests--b savehist-secrets-tests--a)))
        (let ((text (savehist-secrets-tests--saved nil variables)))
          (should-not (string-search "hunter2" text))
          (should (eq (savehist-secrets-tests--value text 'savehist-secrets-tests--a) 'unsaved))
          (should (equal (savehist-secrets-tests--value text 'savehist-secrets-tests--b) [1 "kept"])))))))

(ert-deftest savehist-secrets-a-variable-asked-for-is-saved-without-the-histories ()
  ;; Listed as a history too, as Romacs's defaults list `command-history'.
  (let* ((savehist-secrets-tests--a '((forward-char 3))) (savehist-secrets-tests--b '("typed"))
         (text (savehist-secrets-tests--saved '(savehist-secrets-tests--a savehist-secrets-tests--b)
                                              '(savehist-secrets-tests--a) t)))
    (should (equal (savehist-secrets-tests--value text 'savehist-secrets-tests--a) '((forward-char 3))))
    (should (eq (savehist-secrets-tests--value text 'savehist-secrets-tests--b) 'unsaved))))

(defun savehist-secrets-tests-log-in (password)
  "A command given a PASSWORD, as `documents-password' is."
  (interactive (list (read-passwd "Password: ")))
  (ignore password))

(ert-deftest savehist-secrets-typed-password-is-no-command ()
  ;; Typed, it carries no mark: the command it was given to is not recorded,
  ;; and an agent looking at the prompt meanwhile sees stars.
  (require 'romacs-mcp-session)
  (let* ((command-history nil) (executing-kbd-macro t) (seen nil)
         (unread-command-events (append (string-to-list "hunter2") (list 'f5 ?\r))))
    (minibuffer-with-setup-hook
        (:append (lambda ()
                   (use-local-map (copy-keymap (current-local-map)))
                   (local-set-key [f5] (lambda () (interactive)
                                         (setq seen (json-serialize (romacs-mcp-session--minibuffer nil 5)))))))
      (call-interactively #'savehist-secrets-tests-log-in t))
    (should (string-search "\"contents\":\"*******\"" seen))
    (should-not (string-search "hunter2" seen))
    (should-not (string-search "hunter2" (prin1-to-string command-history)))))

(provide 'savehist-secrets-tests)
;;; savehist-secrets-tests.el ends here
