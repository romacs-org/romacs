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
         (table (make-hash-table)) (itself (propertize "itself" 'note secret))
         (entries (list "first" secret (concat "pass " secret) (vector "v" secret) (cons "user" secret)
                        (list 'login (list 'quote (cons secret "x"))) (vector (list (cons 1 secret)))
                        (propertize "shown" 'display secret) table cycle itself "last")))
    (puthash 'password secret table)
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

(ert-deftest savehist-secrets-a-variable-asked-for-is-saved-without-the-histories ()
  ;; Listed as a history too, as Romacs's defaults list `command-history'.
  (let* ((savehist-secrets-tests--a '((forward-char 3))) (savehist-secrets-tests--b '("typed"))
         (text (savehist-secrets-tests--saved '(savehist-secrets-tests--a savehist-secrets-tests--b)
                                              '(savehist-secrets-tests--a) t)))
    (should (equal (savehist-secrets-tests--value text 'savehist-secrets-tests--a) '((forward-char 3))))
    (should (eq (savehist-secrets-tests--value text 'savehist-secrets-tests--b) 'unsaved))))

(provide 'savehist-secrets-tests)
;;; savehist-secrets-tests.el ends here
