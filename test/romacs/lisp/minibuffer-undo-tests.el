;;; minibuffer-undo-tests.el --- Undo during minibuffer reads  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)

(ert-deftest minibuffer-undo-starts-after-setup ()
  "C-_ removes typed input while keeping the prompt, initial and setup text."
  (let* ((executing-kbd-macro t)
         (command-error-function nil)
         (unread-command-events (append "wrong\C-_arabic\r" nil))
         result
         (initial-undo 'unseen)
         (pre-command-hook
          (list (lambda ()
                  (when (eq initial-undo 'unseen)
                    (setq initial-undo buffer-undo-list)))))
         (minibuffer-setup-hook (list (lambda () (insert "set "))))
         (minibuffer-exit-hook (list (lambda () (setq result (buffer-string)))))
         (minibuffer-history nil))
    (should (equal (read-from-minibuffer "Method: " "input ") "input set arabic"))
    (should-not initial-undo)
    (should (equal result "Method: input set arabic"))
    (should-not unread-command-events)))

(ert-deftest minibuffer-undo-private-nested-read ()
  "A private inner read disables undo without losing the outer edits."
  (let* ((executing-kbd-macro t)
         (command-error-function nil)
         (enable-recursive-minibuffers t)
         (unread-command-events (list ?x 'f5 ?y ?\r ?\C-_ ?\r))
         (map (copy-keymap minibuffer-local-map))
         inner answer recording)
    (define-key map [f5]
      (lambda ()
        (interactive)
        (let ((minibuffer-exit-hook
               (list (lambda ()
                       (setq inner (current-buffer) recording buffer-undo-list)))))
          (setq answer (read-passwd "Private: ")))))
    (should (equal (read-from-minibuffer "Outer: " nil map nil t) ""))
    (should (equal answer "y"))
    (should (eq recording t))
    (should-not (consp (buffer-local-value 'buffer-undo-list inner)))))

(ert-deftest minibuffer-undo-discard-on-exit ()
  "Returning and quitting both leave the idle minibuffer without undo data."
  (let* ((executing-kbd-macro t)
         (unread-command-events (list ?a ?\r ?b ?\C-g))
         mini
         (minibuffer-setup-hook (list (lambda () (setq mini (current-buffer))))))
    (should (equal (read-string "Return: " nil t) "a"))
    (should-not (consp (buffer-local-value 'buffer-undo-list mini)))
    (should (eq (condition-case err (read-string "Quit: " nil t)
                  (quit (car err)))
                'minibuffer-quit))
    (should-not (consp (buffer-local-value 'buffer-undo-list mini)))))

;;; minibuffer-undo-tests.el ends here
