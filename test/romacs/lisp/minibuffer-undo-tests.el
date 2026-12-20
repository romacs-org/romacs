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

(defun minibuffer-undo-tests--partial (end)
  "Undo the insertion after a deletion, then leave the minibuffer with END."
  (let* ((executing-kbd-macro t)
         (unread-command-events (list ?\177 ?x ?\C-_ end))
         initial tail mini
         (minibuffer-setup-hook
          (list (lambda () (setq initial (list pending-undo-list undo-in-region)))))
         (minibuffer-exit-hook
          (list (lambda () (setq tail pending-undo-list mini (current-buffer))))))
    (should (equal (condition-case err (read-string "Text: " "א" t)
                     (quit (car err)))
                   (if (eq end ?\r) "" 'minibuffer-quit)))
    (should (assoc "א" tail))
    (should (equal initial '(nil nil)))
    (should-not (eq (buffer-local-value 'pending-undo-list mini) tail))))

(ert-deftest minibuffer-undo-restores-caller-after-partial-undo ()
  "RET and C-g preserve both shared and buffer-local undo sequences."
  (dolist (end '(?\r ?\C-g))
    (let* ((shared (list '(1 . 2)))
           (pending-undo-list shared)
           (undo-in-region 'shared))
      (dolist (local '(nil t))
        (with-temp-buffer
          (let ((caller (list '(2 . 3))))
            (when local
              (setq-local pending-undo-list caller undo-in-region t))
            (minibuffer-undo-tests--partial end)
            (should (eq pending-undo-list (if local caller shared)))
            (should (eq undo-in-region (if local t 'shared)))
            (should (eq (default-value 'pending-undo-list) shared))
            (should (eq (default-value 'undo-in-region) 'shared))))))))

;;; minibuffer-undo-tests.el ends here
