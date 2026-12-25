;;; romacs-agent-complete-tests.el --- Agent draft completion  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'romacs-agent-claude)
(require 'romacs-agent-codex)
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
        (setq-local romacs-agent-composer--chat chat)
        (insert "fix #12")
        (cl-letf (((symbol-function 'romacs-agent-complete-discover)
                   (lambda (&rest _) '(("#123" "Other") ("#12" "Exact")))))
          (should (equal (car (romacs-agent-complete-candidates)) '("#12" "Exact")))
          (delete-char -1)
          (should (equal (caar (romacs-agent-complete-candidates)) "#1")))))))

(ert-deftest romacs-agent-complete-reference-by-its-title ()
  "A title is found without its accents, whatever the case, after those as typed."
  (should (equal (mapcar #'car (romacs-agent-complete--filter
                                '(("#7" "PR · Δοκιμή") ("#8" "PR · Other") ("#9" "PR · δοκιμη")) ?# "ΔΟΚΙΜΗ"))
                 '("#9" "#7"))))

(ert-deftest romacs-agent-complete-pending-path-guards-return ()
  (with-temp-buffer
    (setq-local romacs-agent-log--session (romacs-agent--make))
    (let ((chat (current-buffer)))
      (with-temp-buffer
        (setq-local romacs-agent-composer--chat chat)
        (insert "@foo")
        (cl-letf (((symbol-function 'romacs-agent-complete-discover) #'ignore)
                  ((symbol-function 'romacs-agent-complete-pending-p)
                   (lambda (_state trigger) (eq trigger ?@))))
          (let ((row (car (romacs-agent-complete-candidates))))
            (should (eq (nth 2 row) #'ignore))
            (romacs-agent-complete-accept row)
            (should (equal (buffer-string) "@foo"))))))))

(ert-deftest romacs-agent-complete-accept-validates-displayed-reference ()
  (with-temp-buffer
    (setq-local romacs-agent-log--session (romacs-agent--make))
    (let ((chat (current-buffer))
          (resolve (lambda () (user-error "Selection changed"))))
      (with-temp-buffer
        (setq-local romacs-agent-composer--chat chat)
        (insert "@region")
        (cl-letf (((symbol-function 'romacs-agent-complete-discover)
                   (lambda (&rest _) (list (list "@region" "Selection" resolve)))))
          (let ((row (car (romacs-agent-complete-candidates))))
            (setq resolve (lambda () "New selection"))
            (should-error (romacs-agent-complete-accept row) :type 'user-error)
            (should (equal (buffer-string) "@region"))
            (romacs-agent-complete-accept (car (romacs-agent-complete-candidates)))
            (should (equal (buffer-string) "New selection "))))))))

(ert-deftest romacs-agent-complete-fetch-keeps-trigger ()
  (require 'romacs-agent-complete-issues)
  (with-temp-buffer
    (setq-local romacs-agent-log--session (romacs-agent--make :cwd "/tmp/"))
    (let ((chat (current-buffer)) fetched)
      (with-temp-buffer
        (setq-local romacs-agent-composer--chat chat)
        (insert "fix #fetch")
        (cl-letf (((symbol-function 'romacs-agent-complete-fetch)
                   (lambda (_session state) (setq fetched state))))
          (let ((row (car (romacs-agent-complete-candidates))))
            (should-not fetched)
            (romacs-agent-complete-accept row)
            (should (eq fetched (romacs-agent-complete--state)))
            (should (equal (buffer-string) "fix #"))))))))

(ert-deftest romacs-agent-complete-native-attachments ()
  (with-temp-buffer
    (setq-local romacs-agent-log--session (romacs-agent--make :harness 'claude))
    (let ((chat (current-buffer)))
      (with-temp-buffer
        (setq-local romacs-agent-composer--chat chat)
        (insert "/")
        (should (assoc "/clear" (romacs-agent-complete-candidates)))
        (setq-local romacs-attach-items '((:id "a" :mime "image/png")))
        (let ((rows (romacs-agent-complete-candidates)))
          (should-not (assoc "/clear" rows))
          (should (assoc "/settle" rows)))
        (setq romacs-attach-items '((:id "b" :mime "text/plain")))
        (let ((rows (romacs-agent-complete-candidates)))
          (should-not (assoc "/clear" rows))
          (should-not (assoc "/contact" rows))
          (should-not (assoc "/settle" rows))
          (should (assoc "/attach" rows)))
        (erase-buffer)
        (insert "[file](/tmp/file)\n/")
        (setq-local romacs-agent-log-attach--shown '(("b")))
        (should (assoc "/settle" (romacs-agent-complete-candidates)))))))

(ert-deftest romacs-agent-complete-fetch-startup-error ()
  (require 'romacs-agent-complete-issues)
  (with-temp-buffer
    (setq-local romacs-agent-log--session (romacs-agent--make :cwd "/tmp/"))
    (let ((chat (current-buffer)) messages)
      (with-temp-buffer
        (setq-local romacs-agent-composer--chat chat)
        (insert "#fetch")
        (cl-letf (((symbol-function 'make-process) (lambda (&rest _) (error "Missing gh")))
                  ((symbol-function 'message)
                   (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
          (let ((err (should-error (romacs-agent-complete-accept (car (romacs-agent-complete-candidates)))
                                   :type 'user-error)))
            (should (string-match-p "Missing gh" (error-message-string err))))
          (should (equal (buffer-string) "#fetch"))
          (should-not (seq-some (lambda (msg) (string-prefix-p "Fetching" msg)) messages)))))))

(ert-deftest romacs-agent-complete-async-error-in-origin ()
  (with-temp-buffer
    (setq-local romacs-agent-log--session (romacs-agent--make :harness 'codex :provider "codex" :cwd "/tmp/"))
    (let ((chat (current-buffer)) finish notices)
      (with-temp-buffer
        (setq-local romacs-agent-composer--chat chat)
        (insert "$")
        (cl-letf (((symbol-function 'romacs-agent--probe-process)
                   (lambda (_instance _request callback) (setq finish callback) nil))
                  ((symbol-function 'message)
                   (lambda (fmt &rest args)
                     (push (list (current-buffer) (apply #'format fmt args)) notices))))
          (romacs-agent-complete-candidates)
          (insert " other text")
          (with-current-buffer chat (funcall finish '(:error "Probe failed")))
          (romacs-agent-complete-refresh)
          (should (equal notices (list (list (current-buffer) "Agent skill discovery failed: Probe failed")))))))))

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
