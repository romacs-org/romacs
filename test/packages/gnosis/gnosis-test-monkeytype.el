;;; gnosis-test-monkeytype.el --- Typing exercise tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Completion must not supply characters during a copying exercise.

;;; Code:

(require 'ert)
(require 'gnosis-monkeytype)

(defvar gnosis-script-input-method-alist)
(defvar completion-preview-mode)
(defvar global-completion-preview-mode)
(declare-function global-completion-preview-mode "completion-preview" (&optional arg))

(defmacro gnosis-test-monkeytype--with-capf (&rest body)
  "Run BODY where Text mode completes \"alpha\" to \"alphabet\"."
  (declare (indent 0) (debug t))
  `(let ((text-mode-hook
          (list (lambda ()
                  (setq-local completion-at-point-functions
                              (list (lambda () (list (point-min) (point) '("alphabet")))))))))
     ,@body))

(ert-deftest gnosis-monkeytype-completion-supplies-nothing ()
  "No completion command or key types for the learner.
Leaving the mode, and every other buffer, keeps completion."
  (let ((global-map (copy-keymap global-map)))
    (gnosis-test-monkeytype--with-capf
      (with-temp-buffer
        (gnosis-monkeytype-mode)
        (should-not completion-at-point-functions)
        (insert "alpha")
        (completion-at-point)
        (should (equal (buffer-string) "alpha"))
        ;; Another word to expand from, and a user's own binding.
        (goto-char (point-min))
        (insert "alphabet ")
        (goto-char (point-max))
        (dolist (command '(dabbrev-expand dabbrev-completion hippie-expand
                           completion-at-point complete-symbol))
          (ert-info ((symbol-name command))
            (keymap-set global-map "C-c /" command)
            (dolist (key '("C-c /" "M-/" "C-M-i"))
              (should (eq (key-binding (kbd key)) #'ignore))
              (call-interactively (key-binding (kbd key)))
              (should (equal (buffer-string) "alphabet alpha"))
              (should (eobp)))))
        (erase-buffer)
        (insert "alpha")
        (text-mode)
        (completion-at-point)
        (should (equal (buffer-string) "alphabet")))
      (with-temp-buffer
        (text-mode)
        (should (eq (key-binding (kbd "M-/")) #'dabbrev-expand))
        (should (eq (key-binding (kbd "C-M-i")) #'complete-symbol))))))

(ert-deftest gnosis-monkeytype-disables-global-completion-preview ()
  "The global preview, which starts after mode hooks, stays off here only."
  (skip-unless (require 'completion-preview nil t))
  (let ((previewed global-completion-preview-mode))
    (unwind-protect
        (gnosis-test-monkeytype--with-capf
          (global-completion-preview-mode 1)
          (with-temp-buffer
            (gnosis-monkeytype-mode)
            (should-not completion-preview-mode)
            (should global-completion-preview-mode)
            (text-mode)
            (should completion-preview-mode)))
      (global-completion-preview-mode (if previewed 1 -1)))))

(defun gnosis-test-monkeytype--type (character)
  "Type CHARACTER through the exercise's self-insert binding."
  (let ((this-command 'self-insert-command)
        (last-command-event character))
    (call-interactively (key-binding (vector character)))))

(defun gnosis-test-monkeytype--exercise (text typing)
  "Run the exercise for TEXT with TYPING as its recursive edit.
Return the scored text, or `left' after leaving early.  Require that the
exercise's buffer is gone and TEXT itself unchanged."
  (let ((gnosis-monkeytype-buffer-name " *gnosis-test-monkeytype*")
        (original (copy-sequence text)) scored left)
    (save-window-excursion
      (unwind-protect
          (cl-letf (((symbol-function 'recursive-edit)
                     (lambda ()
                       (should (equal text (buffer-string)))
                       (catch 'finished (funcall typing) (ert-fail "The exercise never ended"))))
                    ((symbol-function 'exit-recursive-edit)
                     (lambda () (throw 'finished t)))
                    ((symbol-function 'gnosis-monkeytype--calculate-wpm)
                     (lambda (target _start)
                       (should (equal text (buffer-string)))
                       (should (eq (get-text-property (1- (point)) 'face)
                                   'gnosis-monkeytype-face-correct))
                       (setq scored target))))
            (setq left (catch 'monkeytype-loop (gnosis-monkeytype text) nil))
            (should-not (get-buffer gnosis-monkeytype-buffer-name))
            (should (equal text original))
            (if left 'left scored))
        (when-let* ((buffer (get-buffer gnosis-monkeytype-buffer-name)))
          (kill-buffer buffer))))))

(ert-deftest gnosis-monkeytype-scores-at-the-last-character ()
  "Trailing newlines need no typing; any other character must be correct."
  (let ((gnosis-script-input-method-alist nil) refused)
    (dolist (text '("abc" "abc\n" "abc\n\n" "αβ\n\n"))
      (ert-info ((format "%S" text))
        (should (equal text (gnosis-test-monkeytype--exercise
                             text (lambda ()
                                    (mapc #'gnosis-test-monkeytype--type
                                          (string-trim-right text "\n+"))))))))
    (should (equal "ab\n\ncd\n\n"
                   (gnosis-test-monkeytype--exercise
                    "ab\n\ncd\n\n"
                    (lambda ()
                      (mapc #'gnosis-test-monkeytype--type "ab")
                      ;; One line on, not over the blank line.
                      (should (= (point) 4))
                      (call-interactively (key-binding (kbd "RET")))
                      (should (= (point) 5))
                      (mapc #'gnosis-test-monkeytype--type "cx")
                      (should (= (point) 6))
                      (should (equal (buffer-string) "ab\n\ncd\n\n"))
                      (setq refused t)
                      (gnosis-test-monkeytype--type ?d)))))
    ;; The wrong character did not end the exercise.
    (should refused)))

(ert-deftest gnosis-monkeytype-leaves-unscored ()
  "The exercise uses the script's input method and can be left at any time."
  (let ((gnosis-script-input-method-alist '((greek . "greek"))))
    (dolist (text '("αβ" "" "\n" "\n\n"))
      (ert-info ((format "%S" text))
        (should (eq 'left
                    (gnosis-test-monkeytype--exercise
                     text (lambda ()
                            (when (equal text "αβ")
                              (should (equal current-input-method "greek"))
                              (gnosis-test-monkeytype--type ?α)
                              (should (= (point) 2)))
                            (should (eq (key-binding (kbd "C-g")) #'keyboard-quit))
                            (call-interactively (key-binding (kbd "RET")))
                            (call-interactively (key-binding (kbd "C-c C-k")))))))))))

(provide 'gnosis-test-monkeytype)
;;; gnosis-test-monkeytype.el ends here
