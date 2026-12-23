;;; romacs-manual-tests.el --- The Romacs manual  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-manual)
(require 'org)

(ert-deftest romacs-manual-names-the-current-key ()
  "A bound command shows its key, whatever the current buffer binds."
  (let ((map (make-sparse-keymap)) (global (current-global-map)))
    (unwind-protect
        (progn
          (keymap-set map "C-c z" #'forward-char)
          (keymap-set map "C-c x" #'execute-extended-command)
          (use-global-map map)
          (with-temp-buffer
            (use-local-map (define-keymap "C-c y" #'forward-char))
            (should (equal (romacs-manual--with-keys "~forward-char~ ~backward-char~ ~fill-column~")
                           "=C-c z= (~forward-char~) =C-c x backward-char= ~fill-column~"))))
      (use-global-map global))))

(ert-deftest romacs-manual-shows-the-editing-styles-keys ()
  "With Evil on, a key its Normal state takes is not offered: C-y scrolls."
  (require 'evil)
  (unwind-protect
      (progn
        (evil-mode 1)
        (should (equal (romacs-manual--with-keys "~yank~") "=S-<insert>= (~yank~)"))
        (should (string-prefix-p "=C-x C-f=" (romacs-manual--with-keys "~find-file~"))))
    (evil-mode -1)))

(ert-deftest romacs-manual-names-real-commands-and-options ()
  "Every name in ~tildes~ is a command or an option Romacs has."
  (load "romacs-bundled-autoloads" nil t)
  (mapc #'require '(romacs-agent-menu romacs-agent-reap romacs-agent-room romacs-agent-task
                    romacs-browser-desktop romacs-mail romacs-term warm-restart))
  (let ((text (romacs-manual--text)) (start 0) names)
    (while (string-match romacs-manual--symbol text start)
      (push (match-string 1 text) names)
      (setq start (match-end 0)))
    (should (> (length names) 15))
    (should-not (seq-remove (lambda (name)
                              (let ((symbol (intern-soft name)))
                                (or (commandp symbol) (boundp symbol))))
                            names))))

;;; romacs-manual-tests.el ends here
