;;; romacs-manual-tests.el --- The Romacs manual  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-manual)
(require 'org)

(defconst romacs-manual-tests--text
  "#+title: T\nIntro.\n* Mail\nRead ~forward-char~.\n** Sending mail\nSet ~fill-column~.\n* Browser\nOpen a page.\n")

(defun romacs-manual-tests--titles (query)
  "The titles of the shipped manual's sections that answer QUERY."
  (mapcar #'car (romacs-manual--matches
                 query (romacs-manual--sections (romacs-manual--text)))))

(ert-deftest romacs-manual-sections ()
  (should (equal (romacs-manual--sections romacs-manual-tests--text)
                 '(("Mail" . "Read ~forward-char~.")
                   ("Sending mail" . "Set ~fill-column~.")
                   ("Browser" . "Open a page.")))))

(ert-deftest romacs-manual-answers-questions ()
  "A question finds its section, however it is asked."
  (pcase-dolist (`(,query . ,title)
                 '(("restart" . "Restarting") ("How do I restart Romacs?" . "Restarting")
                   ("mail accounts" . "Mail") ("vim" . "Vim keys")
                   ("report a bug" . "Reporting a bug") ("undo" . "Editing")
                   ("agents" . "Agents") ("init" . "Settings")
                   ("init.el" . "Settings") ("themes" . "Settings")
                   ("configuration" . "Settings") ("-Q" . "Settings")))
    (ert-info ((format "%s: %S" query (romacs-manual-tests--titles query)))
      (should (member title (romacs-manual-tests--titles query))))))

(ert-deftest romacs-manual-answer-without-a-match ()
  (let ((answer (romacs-manual-answer "zzyzx")))
    (should (string-prefix-p "Nothing on" answer))
    (should (string-search "Restarting" answer))))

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

(ert-deftest romacs-manual-facts-withhold-lists ()
  "An atom's value is given, a list's is not: it may name accounts."
  (let ((fill-column 61) (safe-local-variable-values '((secret . 1))))
    (should (equal (romacs-manual--fact "fill-column") "fill-column = 61"))
    (should (equal (romacs-manual--fact "safe-local-variable-values")
                   "safe-local-variable-values = (a list)")))
  (should (equal (romacs-manual--fact "no-such-name-at-all") "no-such-name-at-all: not loaded yet")))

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
    (should (> (length names) 50))
    (should-not (seq-remove (lambda (name)
                              (let ((symbol (intern-soft name)))
                                (or (commandp symbol) (boundp symbol))))
                            names))))

(ert-deftest romacs-manual-opens-at-a-section ()
  "The manual opens read-only, at the section asked for.
It is read-only when its mode's hooks run, so none treats it as writing."
  (save-window-excursion
    (unwind-protect
        (let (writable)
          (let ((org-mode-hook (list (lambda () (setq writable (not buffer-read-only))))))
            (romacs-manual "First steps"))
          (should-not writable)
          (should (equal (buffer-name) "*Romacs manual*"))
          (should buffer-read-only)
          (should-not (buffer-modified-p))
          (should (looking-at-p "\\* First steps$")))
      (kill-buffer "*Romacs manual*"))))

(ert-deftest romacs-manual-help-keys ()
  (should (eq (keymap-lookup help-map "i") #'romacs-manual))
  (should (eq (keymap-lookup help-map "r") #'romacs-manual))
  (should (eq (keymap-lookup help-map "t") #'romacs-tutorial))
  (should-not (keymap-lookup help-map "F"))
  (should-not (keymap-lookup help-map "K")))

;;; romacs-manual-tests.el ends here
