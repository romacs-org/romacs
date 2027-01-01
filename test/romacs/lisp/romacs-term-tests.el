;;; romacs-term-tests.el --- What a terminal's keys and pointer do  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; The decisions of `romacs-term' over plain `romacs--term-state' plists.
;; The keys and pointer themselves are tested over a live terminal in
;; crates/romacs-vm-gui/src/tests/terminal_mode.rs.

;;; Code:

(require 'ert)
(require 'romacs-buffer-switch)
(require 'romacs-term)

(ert-deftest romacs-term-route-follows-the-state ()
  (pcase-dolist (`(,route . ,state)
                 '((nil :following t)
                   (nil :running t :following t :screen-pending t)
                   (away :running t :alternate t :mouse-mode 1)
                   (passthrough :running t :following t :mouse-mode 8)
                   (passthrough-mouse :running t :following t :mouse-mode 2)
                   (alternate :running t :following t :alternate t)
                   (alternate-mouse :running t :following t :alternate t :mouse-mode 4)))
    (should (eq (romacs-term--route-of state) route))))

(ert-deftest romacs-term-release-goes-where-its-press-went ()
  "The press's cell stands in outside its window; another screen, or a
program that stopped asking, hears nothing."
  (let ((press '(:button 0 :screen-gen 5 :cell (2 . 3))))
    (pcase-dolist (`(,cell ,state ,released)
                   '(((7 . 8) (:mouse-mode 1 :screen-gen 5) (7 . 8))
                     ((2 . 3) (:mouse-mode 1 :screen-gen 5) nil)
                     (nil (:mouse-mode 1 :screen-gen 6) (7 . 8))
                     (nil (:screen-gen 5) (7 . 8))))
      (should (equal (romacs-term--release-cell press state released) cell)))))

;;;; Starting afresh over an exited terminal

(defun romacs-term-tests--unused-arg ()
  "Return the first numeric prefix that names no buffer."
  (let ((arg 1))
    (while (get-buffer (romacs-term--buffer-name arg)) (setq arg (1+ arg)))
    arg))

(defun romacs-term-tests--numbered-terminal (arg)
  "Return a new exited terminal numbered ARG, with text, a title and a kill hook."
  (with-current-buffer (get-buffer-create (romacs-term--buffer-name arg))
    (insert "last words")
    (setq-local kill-buffer-query-functions '(romacs-term--kill-query t)
                kill-buffer-hook '(ignore t)
                romacs-term-title "old title")
    (romacs-term-mode)
    (current-buffer)))

(defun romacs-term-tests--state (buffer)
  "Return BUFFER's text, title and local kill hook, or nil when it is dead."
  (and (buffer-live-p buffer)
       (with-current-buffer buffer
         (list (buffer-string) romacs-term-title kill-buffer-hook))))

(defun romacs-term-tests--start-over (veto)
  "Run `romacs-term' over an exited terminal, which refuses its kill when VETO.
Return a plist: `:starts', how many sessions were asked for, `:error', the
error's symbol or nil, `:kept', the state of the old terminal, and `:other',
that of another numbered one.  Kill no buffer but those made here."
  (let* ((other (romacs-term-tests--numbered-terminal (romacs-term-tests--unused-arg)))
         (arg (romacs-term-tests--unused-arg))
         (old (romacs-term-tests--numbered-terminal arg))
         (default-directory temporary-file-directory)
         (refuse veto) (started nil) (failure nil)
         (kill-buffer-query-functions
          (list (lambda () (not (and refuse (eq (current-buffer) old))))))
         (romacs-term-open-function (lambda (&rest _) (push (current-buffer) started) nil)))
    (unwind-protect
        (save-window-excursion
          (condition-case err (romacs-term nil arg)
            (error (setq failure (car err))))
          (list :starts (length started) :error failure
                :kept (romacs-term-tests--state old) :other (romacs-term-tests--state other)))
      (setq refuse nil)
      (dolist (buffer (append (list other old) started))
        (when (buffer-live-p buffer) (kill-buffer buffer))))))

(ert-deftest romacs-term-a-terminal-that-refuses-its-kill-is-kept ()
  "No new terminal starts in the buffer of one that would not be killed."
  (should (equal (romacs-term-tests--start-over t)
                 '(:starts 0 :error user-error :kept ("last words" "old title" (ignore t))
                           :other ("last words" "old title" (ignore t))))))

(ert-deftest romacs-term-an-exited-terminal-makes-way-for-a-new-one ()
  "Only the terminal asked for is replaced."
  (should (equal (romacs-term-tests--start-over nil)
                 '(:starts 1 :error nil :kept nil
                           :other ("last words" "old title" (ignore t))))))

(provide 'romacs-term-tests)
;;; romacs-term-tests.el ends here
