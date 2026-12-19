;;; romacs-agent-complete-tests.el --- Agent draft completion  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'romacs-agent-composer)
(require 'romacs-agent-complete)
(require 'romacs-agent-log-source)

(ert-deftest romacs-agent-complete-boundaries ()
  (dolist (text '("/tmp/a" "a/b" "a@b" "$(" "C#" "x /clear" "@old "))
    (with-temp-buffer
      (insert text)
      (should-not (romacs-agent-complete--token))))
  (dolist (text '("/" "try\n/settle" "use $pages:write-page" "$3d-art" "@a/b:2-4" "fix #2"))
    (with-temp-buffer
      (insert text)
      (should (romacs-agent-complete--token))
      (backward-char)
      (should-not (romacs-agent-complete--token)))))

(ert-deftest romacs-agent-complete-text-and-actions ()
  (with-temp-buffer
    (let ((chat (current-buffer))
          (session (romacs-agent--make :driver '(:compact-input prompt))))
      (setq-local romacs-agent-log--session session)
      (with-temp-buffer
        (romacs-agent-composer-mode)
        (setq romacs-agent-composer--chat chat)
        (insert "/clr")
        (let ((rows (romacs-agent-complete-candidates)))
          (should (equal (caar rows) "/clear"))
          (should (member "/clear" (nth 2 (romacs-agent-complete-at-point))))
          (romacs-agent-complete-accept (car rows))
          (should (equal (buffer-string) "/clear "))
          (erase-buffer)
          (insert "/model")
          (should-not (romacs-agent-complete-at-point))
          (romacs-agent-complete-accept (car rows))
          (should (equal (buffer-string) "/model"))
          (with-current-buffer chat (setq-local romacs-agent-log-queue--editing t))
          (should-not (romacs-agent-complete-candidates)))))))

(ert-deftest romacs-agent-complete-preserves-following-text ()
  (with-temp-buffer
    (let ((chat (current-buffer))
          (session (romacs-agent--make))
          (romacs-agent-complete-sources
           '((?$ . (lambda (_session _query) '(("$review" "Review code")))))))
      (setq-local romacs-agent-log--session session)
      (with-temp-buffer
        (setq-local romacs-agent-composer--chat chat)
        (insert "try $rv now")
        (backward-char 4)
        (romacs-agent-complete-accept (car (romacs-agent-complete-candidates)))
        (should (equal (buffer-string) "try $review now"))
        (should (looking-at "now"))))))

(ert-deftest romacs-agent-complete-hidden-draft ()
  (with-temp-buffer
    (insert "/cl\nkeep this")
    (narrow-to-region 1 4)
    (should-not (romacs-agent-complete--token))))

(ert-deftest romacs-agent-complete-numeric-reference ()
  (with-temp-buffer
    (setq-local romacs-agent-log--session (romacs-agent--make :cwd "/tmp/"))
    (let ((chat (current-buffer)))
      (with-temp-buffer
        (require 'romacs-agent-complete-issues)
        (setq-local romacs-agent-composer--chat chat
                    romacs-agent-complete-issues--cache '("/tmp/" ("#123" "Other") ("#12" "Exact")))
        (insert "fix #12")
        (should (equal (car (romacs-agent-complete-candidates)) '("#12" "Exact")))
        (delete-char -1)
        (should (equal (caar (romacs-agent-complete-candidates)) "#1"))))))

(ert-deftest romacs-agent-complete-digit-leading-skill ()
  (with-temp-buffer
    (setq-local romacs-agent-log--session (romacs-agent--make))
    (let ((chat (current-buffer))
          (romacs-agent-complete-sources
           '((?$ . (lambda (_session _query) '(("$3d-art" "demo")))))))
      (with-temp-buffer
        (setq-local romacs-agent-composer--chat chat)
        (insert "$1")
        (should-not (romacs-agent-complete-at-point))
        (insert " $3")
        (let ((row (car (romacs-agent-complete-candidates))))
          (should (equal (car row) "$3d-art"))
          (romacs-agent-complete-accept row))
        (should (equal (buffer-string) "$1 $3d-art "))))))
