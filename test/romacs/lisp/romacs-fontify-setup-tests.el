;;; romacs-fontify-setup-tests.el --- Fontification setup & fingerprint tests  -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'org)
(require 'romacs-markdown-mode)
(require 'romacs-fontify)

(defun romacs-fontify-setup-tests--stop-workers ()
  (isolate-kill-all)
  (let ((deadline (+ (float-time) 10)))
    (while (and (isolate-list) (< (float-time) deadline))
      (romacs--isolate-pump 0.1))
    (should-not (isolate-list))))

(defun romacs-fontify-setup-tests--state ()
  "Minimal worker state vector holding current buffer's fingerprint and setup."
  (let ((state (make-vector 11 nil)))
    (aset state 3 (romacs-fontify-fingerprint))
    (aset state 6 (romacs-fontify--setup))
    state))

(ert-deftest romacs-fontify-setup-syntactic-fontifier-and-ppss-table ()
  (let ((buf (generate-new-buffer "rf-setup-syn")))
    (unwind-protect
        (with-current-buffer buf
          (insert "(defun f () \"s\")\n")
          (emacs-lisp-mode)
          (let ((noninteractive nil)) (font-lock-mode 1))
          (font-lock-set-defaults)
          (let ((state (romacs-fontify-setup-tests--state))
                (orig-fn font-lock-fontify-syntactically-function))
            (should (romacs-fontify--setup-current-p state))
            (setq-local font-lock-fontify-syntactically-function (lambda (_b _e &optional _l) nil))
            (should-not (romacs-fontify--setup-current-p state))
            (setq-local font-lock-fontify-syntactically-function orig-fn)
            (should (romacs-fontify--setup-current-p state))
            (setq-local font-lock-syntactic-keywords '(("foo" 0 ".")))
            (should-not (romacs-fontify--setup-current-p state))
            (setq-local font-lock-syntactic-keywords nil)
            (should (romacs-fontify--setup-current-p state))
            (let ((tbl (copy-syntax-table (syntax-table))))
              (setq-local syntax-ppss-table tbl)
              (should-not (romacs-fontify--setup-current-p state))
              (setq state (romacs-fontify-setup-tests--state))
              (should (romacs-fontify--setup-current-p state))
              (modify-syntax-entry ?- "w" tbl)
              (should-not (romacs-fontify--setup-current-p state)))))
      (kill-buffer buf))))

(ert-deftest romacs-fontify-setup-org-todo-and-markdown-faces ()
  (let ((org-buf (generate-new-buffer "rf-setup.org"))
        (md-buf (generate-new-buffer "rf-setup.md"))
        (el-buf (generate-new-buffer "rf-setup.el")))
    (unwind-protect
        (progn
          (with-current-buffer org-buf
            (insert "* TODO Task\n* DONE Done\n")
            (org-mode)
            (let ((noninteractive nil)) (font-lock-mode 1))
            (setq-local org-todo-keyword-faces (list (cons "TODO" 'font-lock-warning-face)))
            (let ((state (romacs-fontify-setup-tests--state)))
              (should (romacs-fontify--setup-current-p state))
              (setq-local org-hide-leading-stars (not org-hide-leading-stars))
              (should-not (romacs-fontify--setup-current-p state))
              (setq-local org-hide-leading-stars (not org-hide-leading-stars))
              ;; In-place mutation of Org TODO face alist rejects.
              (setcdr (car org-todo-keyword-faces) 'font-lock-keyword-face)
              (should-not (romacs-fontify--setup-current-p state))
              (setcdr (car org-todo-keyword-faces) 'font-lock-warning-face)
              (should (romacs-fontify--setup-current-p state))))
          (with-current-buffer md-buf
            (insert "# Heading\n\n**strong**\n")
            (romacs-markdown-mode)
            (let ((noninteractive nil)) (font-lock-mode 1))
            (setq-local romacs-markdown-faces (copy-tree romacs-markdown-faces))
            (let ((state (romacs-fontify-setup-tests--state))
                  (orig (cdr (assq 'heading-1 romacs-markdown-faces))))
              (should (romacs-fontify--setup-current-p state))
              ;; In-place mutation of Markdown face map rejects.
              (setcdr (assq 'heading-1 romacs-markdown-faces) 'font-lock-warning-face)
              (should-not (romacs-fontify--setup-current-p state))
              (setcdr (assq 'heading-1 romacs-markdown-faces) orig)
              (should (romacs-fontify--setup-current-p state))))
          ;; Unrelated mode ignores Org and Markdown globals.
          (with-current-buffer el-buf
            (insert "(defun f () 1)\n")
            (emacs-lisp-mode)
            (let ((noninteractive nil)) (font-lock-mode 1))
            (let ((state (romacs-fontify-setup-tests--state)))
              (let ((org-todo-keyword-faces '(("TODO" . error)))
                    (romacs-markdown-faces '((heading-1 . error))))
                (should (romacs-fontify--setup-current-p state))
                (should (equal (romacs-fontify-fingerprint) (aref state 3)))))))
      (kill-buffer org-buf)
      (kill-buffer md-buf)
      (kill-buffer el-buf))))

(ert-deftest romacs-fontify-setup-hot-path-avoids-fingerprint-and-text-scan ()
  (with-temp-buffer
    (emacs-lisp-mode)
    (let ((noninteractive nil)) (font-lock-mode 1))
    (font-lock-set-defaults)
    (let ((state (romacs-fontify-setup-tests--state))
          (fp-calls 0))
      (cl-letf (((symbol-function 'romacs-fontify-fingerprint)
                 (lambda () (cl-incf fp-calls) (aref state 3))))
        (dotimes (_ 10)
          (should (romacs-fontify--setup-current-p state)))
        (should (zerop fp-calls))))))

(ert-deftest romacs-fontify-setup-blocks-of-another-setup-are-refused ()
  (let ((isolate-boot 'source)
        (isolate-zygotes nil))
    (with-temp-buffer
      (insert "(defun f () \"Doc.\" 1)\n")
      (emacs-lisp-mode)
      (let ((noninteractive nil)) (font-lock-mode 1))
      (font-lock-set-defaults)
      (unwind-protect
          (let* ((token (setq romacs-fontify--tokens (1+ romacs-fontify--tokens)))
                 (snapshot (buffer-snapshot))
                 (future (isolate-spawn romacs-fontify--job snapshot token romacs-fontify--block 1
                                        :bindings `((jit-lock-chunk-size . ,(1+ jit-lock-chunk-size))))))
            (setq romacs-fontify--state (romacs-fontify--new-state token snapshot nil))
            (puthash token (current-buffer) romacs-fontify--jobs)
            (isolate-await future 60)
            (romacs--isolate-pump 0.2)
            (should romacs-fontify--refused)
            (should-not (romacs-fontify--covering (point-min) (point-max))))
        (romacs-fontify--drop)
        (romacs-fontify-setup-tests--stop-workers)))))

(ert-deftest romacs-fontify-setup-pooled-worker-rejects-edits-before-sending-blocks ()
  (let* ((isolate-boot 'source)
         (isolate-zygotes nil)
         (sent nil)
         (isolate-message-functions
          (list (lambda (_sender message)
                  (when (eq (car-safe message) 'romacs-fontify)
                    (setq sent t))))))
    (unwind-protect
        (with-temp-buffer
          (emacs-lisp-mode)
          (insert "(defun f () 1)\n")
          (let ((future (isolate-spawn romacs-fontify--job (buffer-snapshot)
                                       1 romacs-fontify--block 1
                                       :bindings '((emacs-lisp-mode-hook
                                                    (lambda () (goto-char 1) (insert " ")))))))
            (should (string-match-p "Snapshot text changed"
                                    (error-message-string (should-error (isolate-await future 60)))))
            (romacs--isolate-pump 0.2)
            (should-not sent)))
      (romacs-fontify-setup-tests--stop-workers))))

(provide 'romacs-fontify-setup-tests)
;;; romacs-fontify-setup-tests.el ends here
