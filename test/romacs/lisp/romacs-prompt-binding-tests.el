;;; romacs-prompt-binding-tests.el --- Prompt state across load orders -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; romacs-editing.el defines the prompt state its M-p and M-n read;
;; romacs-workspace-completion.el binds it around its readers.  The
;; binding must be dynamic whichever file loads first, so each order runs
;; in a fresh batch process that types into `romacs-read-buffer'.

;;; Code:

(require 'ert)

(declare-function romacs-read-buffer "romacs-workspace-completion"
                  (prompt &optional default require-match predicate))

(defconst romacs-prompt-binding-tests--file (or load-file-name buffer-file-name)
  "This file, which each child process loads.")

(defvar buffer-name-history)

(defun romacs-prompt-binding-tests--press (map key start)
  "Run KEY's command in MAP, then return the input after START."
  (call-interactively (lookup-key map key))
  (buffer-substring-no-properties start (point-max)))

(defun romacs-prompt-binding-tests--type (prompt map)
  "Stand in for `read-from-minibuffer' with PROMPT and MAP.
Type a partial name, then TAB, M-p and M-n; return each input."
  (with-temp-buffer
    (insert prompt "pbt-al")
    (let* ((start (1+ (length prompt)))
           (tab (romacs-prompt-binding-tests--press map [9] start))
           (previous (romacs-prompt-binding-tests--press map [27 112] start))
           (next (romacs-prompt-binding-tests--press map [27 110] start)))
      (string-join (list tab previous next) "|"))))

(defun romacs-prompt-binding-tests--child ()
  "Load the libraries the next argument names, in order, then read a buffer."
  (let ((order (split-string (pop command-line-args-left) ","))
        (lisp (expand-file-name "../../../lisp/"
                                (file-name-directory romacs-prompt-binding-tests--file))))
    (dolist (dir '("completion" "editing" "files"))
      (push (expand-file-name dir lisp) load-path))
    (dolist (library order) (load library nil t))
    (get-buffer-create "pbt-alpha")
    (get-buffer-create "pbt-alphabet")
    (setq buffer-name-history '("older"))
    (advice-add 'read-from-minibuffer :override
                (lambda (prompt _initial map &rest _)
                  (romacs-prompt-binding-tests--type prompt map)))
    (princ (romacs-read-buffer "Buffer: "))))

(defun romacs-prompt-binding-tests--run (order)
  "Status and last line of a batch process loading ORDER, comma-separated."
  (with-temp-buffer
    (let ((status (call-process (expand-file-name invocation-name invocation-directory)
                                nil t nil "-Q" "--batch" "-l" romacs-prompt-binding-tests--file
                                "-f" "romacs-prompt-binding-tests--child" order)))
      (list status (car (last (split-string (buffer-string) "\n" t)))))))

(ert-deftest romacs-prompt-binding-tests-completion-first ()
  "TAB, M-p and M-n see the reader's prompt state, completion loaded first."
  (should (equal (romacs-prompt-binding-tests--run "romacs-workspace-completion,romacs-editing")
                 '(0 "pbt-alpha|older|pbt-alpha"))))

(ert-deftest romacs-prompt-binding-tests-editing-first ()
  "TAB, M-p and M-n see the reader's prompt state, editing loaded first."
  (should (equal (romacs-prompt-binding-tests--run "romacs-editing,romacs-workspace-completion")
                 '(0 "pbt-alpha|older|pbt-alpha"))))

(provide 'romacs-prompt-binding-tests)

;;; romacs-prompt-binding-tests.el ends here
