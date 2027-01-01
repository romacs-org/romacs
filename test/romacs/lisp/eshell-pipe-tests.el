;;; eshell-pipe-tests.el --- Tests for text piped between commands  -*- lexical-binding: t; -*-

(require 'ert)
(require 'ert-x)
(require 'eshell)
(require 'esh-cmd)
(require 'esh-io)
(require 'esh-mode)
(require 'em-banner)
(require 'em-hist)

(ert-deftest eshell-output-outside-narrowing ()
  "Process and mark hidden output without moving the reader's view."
  (with-temp-buffer
    (let ((eshell-banner-message "")
          (eshell-history-file-name nil))
      (eshell-mode)
      (let ((start (point-max)))
        (eshell-interactive-output-filter nil "history\nmore\n")
        (narrow-to-region start (+ start 7))
        (goto-char (+ start 2))
        (eshell-interactive-output-filter nil "old\r\e[31mready\e[0m\n")
        (should (equal (buffer-string) "history"))
        (should (= (point) (+ start 2)))
        (widen)
        (goto-char start)
        (should (looking-at "history\nmore\nready\n"))
        (forward-line 2)
        (should (eq (get-text-property (point) 'field) 'command-output))))))

(ert-deftest eshell-pipe-to-a-slow-reader-loses-nothing ()
  "The first command exits after its last output is read and before it is sent."
  (skip-unless (and (executable-find "cat") (executable-find "sh")))
  (ert-with-temp-directory home :suffix "-eshell"
    (let* ((eshell-directory-name (expand-file-name "eshell/" home))
           (default-directory home)
           (eshell-history-file-name nil)
           (eshell-banner-message "")
           (file (expand-file-name "text" home))
           (count (expand-file-name "count" home)))
      (with-temp-file file (insert (make-string 300000 ?x)))
      (with-temp-file (expand-file-name "fast" home) (insert "cat text; sleep 0.1\n"))
      (with-temp-file (expand-file-name "slow" home)
        (insert "sleep 0.5; wc -c >count.new; mv count.new count\n"))
      (save-window-excursion
        (let ((buffer (eshell t)))
          (unwind-protect
              (with-timeout (30 (ert-fail "The pipe did not end"))
                (goto-char (point-max))
                (insert "sh fast | sh slow")
                (eshell-send-input)
                (while (not (file-exists-p count)) (accept-process-output nil 0.05))
                (should (equal (with-temp-buffer
                                 (insert-file-contents count)
                                 (read (current-buffer)))
                               300000)))
            (let (kill-buffer-query-functions) (kill-buffer buffer))))))))

(ert-deftest eshell-capture-values ()
  "Keep a lone value intact and stringify mixed writes like a symbol."
  (let ((value (list 'x 2))
        (raw (unibyte-string 255 128))
        (text (propertize "λ" 'face 'bold))
        (target (make-symbol "redirect")))
    (should-not (eshell-command-to-value nil))
    (should-not (eshell-command-to-value (eshell-print nil)))
    (should (eq value (eshell-command-to-value
                        (progn (eshell-print nil) (eshell-print value)))))
    (should (eq raw (eshell-command-to-value (eshell-error raw))))
    (let ((objects (list value text 17 nil raw)))
      (eshell-with-handles (target 'overwrite)
        (dolist (object objects) (eshell-print object)))
      (should (equal-including-properties
               (symbol-value target)
               (eshell-command-to-value
                (dolist (object objects) (eshell-error object)))))))
  (let ((text (copy-sequence "ab")))
    (should (equal "ababxb"
                   (eshell-command-to-value
                    (progn (eshell-print text) (eshell-error text)
                           (aset text 0 ?x) (eshell-print text)))))))

(ert-deftest eshell-capture-unwind-and-resume ()
  "Nested failures and deferred evaluations keep their own writes."
  (should (equal "ok"
                 (eshell-command-to-value
                  (progn
                    (eshell-print "o")
                    (condition-case nil
                        (eshell-command-to-value
                         (progn (eshell-print "discard") (signal 'quit nil)))
                      (quit nil))
                    (ignore-errors
                      (eshell-command-to-value
                       (progn (eshell-error "discard") (error "failed"))))
                    (eshell-error "k")))))
  (let ((form (copy-tree '(eshell-command-to-value
                           (progn (eshell-print "before")
                                  (eshell-pipe-tests--pause)
                                  (eshell-error "after")))))
        (pause t))
    (cl-letf (((symbol-function 'eshell-pipe-tests--pause)
               (lambda () (when pause (throw 'eshell-defer 'waiting)))))
      (should (eq 'waiting (catch 'eshell-defer (eshell-do-eval form))))
      (setq pause nil)
      (should (equal (eshell-do-eval form) '(quote "beforeafter"))))))

(defvar eshell-pipe-tests--output nil)

(ert-deftest eshell-capture-command-and-symbol-redirection ()
  "Capture an external subcommand and keep redirected writes observable."
  (ert-with-temp-directory dir :suffix "-eshell"
    (let ((eshell-directory-name dir)
          (eshell-modules-list '(eshell-basic))
          (eshell-pipe-tests--output "old"))
      (should (equal "nested" (eshell-command-result "echo ${*printf nested}")))
      (eshell-command-result "echo one > #'eshell-pipe-tests--output")
      (should (equal eshell-pipe-tests--output "one"))
      (eshell-command-result "echo two >> #'eshell-pipe-tests--output")
      (should (equal eshell-pipe-tests--output "onetwo"))
      (eshell-with-handles ('eshell-pipe-tests--output 'append)
        (eshell-print "a")
        (should (equal eshell-pipe-tests--output "onetwoa"))
        (eshell-error "b")
        (should (equal eshell-pipe-tests--output "onetwoab"))))))

(ert-deftest eshell-capture-linear-assembly ()
  "Concatenation must not repeatedly copy previous output."
  (let* ((chunk (make-string 256 ?x))
         (before (nth 4 (memory-use-counts)))
         (result (eshell-command-to-value
                  (dotimes (_ 128) (eshell-print chunk))))
         (allocated (- (nth 4 (memory-use-counts)) before)))
    (should (equal result (make-string 32768 ?x)))
    (should (<= 32768 allocated (* 3 32768)))))

(provide 'eshell-pipe-tests)
;;; eshell-pipe-tests.el ends here
