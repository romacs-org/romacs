;;; layout-keys.el --- What layout_keys_live.py types into -*- lexical-binding: t; -*-

;; The init file of the session: buffers and questions to type into, a log
;; of the commands run, and a timer that evaluates the harness's requests,
;; which works while a question or a prefix waits for its next key.

;;; Code:

(require 'dired)
(require 'evil)
(require 'keymap-popup)
(require 'romacs-popup)
(require 'rmc)
(declare-function romacs-gui-quit "romacs-startup" ())
(declare-function romacs-gui-application-quit "romacs-startup" ())
(declare-function romacs-term "romacs-term" (&optional shell arg))

(setq inhibit-startup-screen t)

(defvar lk-log nil "The commands run and the answers got, newest first.")
(defvar lk-ask #'ignore "What F6 asks: a function of no arguments.")

(defun lk-note (thing) (push thing lk-log))

(add-hook 'pre-command-hook (lambda () (lk-note (if (symbolp this-command) this-command 'anonymous))))

(defun lk-text (text)
  "An empty log, and TEXT alone in a buffer of the only window, point at its start."
  (delete-other-windows)
  (switch-to-buffer (generate-new-buffer "keys"))
  (text-mode)
  (insert text)
  (goto-char (point-min))
  (setq lk-log nil))

(defun lk-commands (&rest wanted)
  "Those of WANTED run, oldest first."
  (seq-filter (lambda (command) (memq command wanted)) (reverse lk-log)))

(defun lk-spin ()
  "Loop until \\`C-g'."
  (interactive)
  (condition-case nil (while t) (quit (lk-note 'stopped))))
(global-set-key [f5] #'lk-spin)

(defun lk-answer ()
  "Note the answer to `lk-ask'."
  (interactive)
  (lk-note (list 'answer (funcall lk-ask))))
(global-set-key [f6] #'lk-answer)

(defun lk-answers () (reverse (seq-filter #'consp lk-log)))

(defun lk-own () "A user's binding of a Greek key." (interactive))
(global-set-key [?\C-ω] #'lk-own)

(defun lk-next () "The popup's and the menu's command." (interactive) (lk-note 'next))
(keymap-popup-define lk-popup-map "A popup." :group "Move" "n" ("Next" lk-next))
(global-set-key [f7] (lambda () (interactive) (keymap-popup lk-popup-map)))

(defvar-keymap lk-menu-map "n" #'lk-next "g a" #'lk-next)
(defun lk-menu ()
  "Show a menu that takes the keys its map binds."
  (interactive)
  (let ((buffer (get-buffer-create "*menu*")))
    (with-current-buffer buffer (erase-buffer) (insert "n next") (use-local-map lk-menu-map))
    (romacs-popup-display-buffer buffer nil)))
(global-set-key [f8] #'lk-menu)

(global-set-key [f9] #'romacs-gui-quit)
(global-set-key [f10] (lambda () (interactive) (romacs-gui-application-quit)))
;; The answer is noted; the session lives.
(advice-add 'romacs-gui-quit-confirmed :override (lambda () (lk-note 'quit)))

(defun lk-unsaved (text)
  "TEXT in an unsaved buffer that visits a file, the only one."
  (dolist (buffer (buffer-list)) (when (buffer-file-name buffer) (with-current-buffer buffer (set-buffer-modified-p nil))))
  (lk-text text)
  (setq buffer-file-name (make-temp-name (expand-file-name "lk" temporary-file-directory)))
  (set-buffer-modified-p t))

(defun lk-close-soon ()
  "Ask in a second what a closed window asks, which is no command."
  (run-with-timer 1 nil (lambda () (with-current-buffer (window-buffer) (romacs-gui-quit)))))

(defun lk-dired ()
  "A directory of three files, point on the first."
  (let ((directory (file-name-as-directory (make-temp-file "lk" t))))
    (dolist (name '("a" "b" "c")) (write-region "" nil (concat directory name) nil 'silent))
    (delete-other-windows)
    (dired directory)
    (dired-goto-file (concat directory "a"))
    (setq lk-log nil)))

(defun lk-evil (text)
  "TEXT in a buffer in evil's normal state."
  (lk-text text)
  (evil-local-mode 1)
  (evil-normal-state))

(defun lk-echo ()
  "A terminal's program that prints what it is sent."
  (let ((file (make-temp-file "lk" nil nil "#!/bin/sh\nexec cat\n")))
    (set-file-modes file #o700)
    file))

(defun lk-terminal ()
  "A terminal of its own, alone in the frame, that prints what it is sent."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (derived-mode-p 'romacs-term-mode)
        ;; Its own functions ask about the program running.
        (setq-local kill-buffer-query-functions nil)
        (kill-buffer buffer))))
  (delete-other-windows)
  (romacs-term (lk-echo))
  (sit-for 1))

(defun lk-object-walk (list)
  "Ask about each of LIST as `map-y-or-n-p' does: those taken."
  (let (taken)
    (map-y-or-n-p "Take %s? " (lambda (thing) (push thing taken)) list)
    (nreverse taken)))

(defun lk-idle-p ()
  "Whether no question and no menu waits."
  (and (zerop (minibuffer-depth)) (null overriding-terminal-local-map)
       (eq (current-local-map) (with-current-buffer (window-buffer) (current-local-map)))))

(defun lk-serve ()
  "Evaluate the harness's request, (REPLY . FORM), in the selected window's
buffer, and write its value to the file REPLY."
  (let ((request (expand-file-name "~/request")))
    (when (file-exists-p request)
      (pcase-let* ((`(,reply . ,form) (with-temp-buffer (insert-file-contents request) (read (current-buffer))))
                   (value (condition-case problem
                              (with-current-buffer (window-buffer) (eval form t))
                            (error (list 'problem problem)))))
        (delete-file request)
        (write-region (prin1-to-string value) nil (concat reply ".new") nil 'silent)
        (rename-file (concat reply ".new") reply t)))))
(add-hook 'emacs-startup-hook (lambda () (run-with-timer 0 0.05 #'lk-serve)))

(provide 'layout-keys)
;;; layout-keys.el ends here
