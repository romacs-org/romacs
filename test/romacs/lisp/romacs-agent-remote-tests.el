;;; romacs-agent-remote-tests.el --- Remote session mirrors  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'romacs-agent-remote)

(defun romacs-agent-remote-tests--failed-dial (state)
  "Check for a retry and return the message with the relay buffer in STATE."
  (with-temp-buffer
    (insert "  connection refused\n")
    (let* ((relay (make-pipe-process :name "test-relay" :buffer (current-buffer)
                                     :noquery t :sentinel #'ignore))
           (dial (list 'dial))
           (source (romacs-agent-remote--make :name "far" :relay relay :dial dial))
           report)
      (unwind-protect
          (progn
            (pcase state
              ('detached (set-process-buffer relay nil))
              ('killed (kill-buffer (current-buffer))))
            (cl-letf (((symbol-function 'romacs-agent-client-connect) #'ignore)
                      ((symbol-function 'message)
                       (lambda (&rest args) (setq report (apply #'format args)))))
              (romacs-agent-remote--dial source dial 0))
            (should (memq (romacs-agent-remote-retry source) timer-list))
            report)
        (romacs-agent-remote--cancel-retry source)
        (when (process-live-p relay) (delete-process relay))))))

(ert-deftest romacs-agent-remote-retries-with-detached-relay-buffer ()
  (should (equal (romacs-agent-remote-tests--failed-dial 'detached) "No relay to far")))

(ert-deftest romacs-agent-remote-retries-with-killed-relay-buffer ()
  (should (equal (romacs-agent-remote-tests--failed-dial 'killed) "No relay to far")))

(ert-deftest romacs-agent-remote-reports-relay-output-on-retry ()
  (should (equal (romacs-agent-remote-tests--failed-dial 'live) "No relay to far: connection refused")))

(defun romacs-agent-remote-tests--compact-after-switch (from to)
  "Return the chat's progress for /compact after switching FROM to TO."
  (let* ((client (romacs-agent-client--make))
         (source (romacs-agent-remote--make :client client))
         (romacs-agent-remote--source source))
    (cl-flet ((row (harness)
                (romacs-agent-rpc-object "id" "far" "harness" harness "state" "running" "title" "Far"))
              (input (seq text)
                (let* ((events (romacs-agent-wire-unit (list (list :type 'input :text text :seq seq))))
                       (unit (romacs-agent-rpc-object "seq" seq "events" events)))
                  (romacs-agent-remote--followed client "far" (list 'more (list unit))))))
      (with-temp-buffer
        (romacs-agent-log-mode)
        (setq romacs-agent-log--source source
              romacs-agent-log--session (romacs-agent-remote--mirror source (row from))
              romacs-agent-log--end (copy-marker (point-min) t)
              romacs-agent-log--input (point-min-marker))
        (puthash "far" (current-buffer) (romacs-agent-remote-chats source))
        (romacs-agent-log--separator t)
        (input 1 "Hello")
        (romacs-agent-remote--followed client "far" (list 'row (row to)))
        (input 2 "/compact")
        (romacs-agent-composer-slash-doing (current-buffer))))))

(ert-deftest romacs-agent-remote-compact-after-switch-to-claude ()
  (should (equal (romacs-agent-remote-tests--compact-after-switch "codex" "claude")
                 '(working . "compacting context..."))))

(ert-deftest romacs-agent-remote-compact-after-switch-to-codex ()
  (should-not (romacs-agent-remote-tests--compact-after-switch "claude" "codex")))

(ert-deftest romacs-agent-remote-keeps-driver-for-same-harness ()
  (let* ((source (romacs-agent-remote--make))
         (row (romacs-agent-rpc-object "id" "far" "harness" "codex"))
         (session (romacs-agent-remote--mirror source row))
         (driver (romacs-agent--driver session))
         (renamed (romacs-agent-rpc-object "id" "far" "harness" "codex" "title" "Renamed")))
    (should (eq (romacs-agent-remote--mirror source renamed) session))
    (should (eq (romacs-agent-driver session) driver))))

(ert-deftest romacs-agents-remote-switches-open-drawer-back-home ()
  (require 'romacs-agent-board)
  (let ((romacs-agent-board-source romacs-agent-log-local)
        (romacs-agent-remote--source nil)
        (romacs-agent-remote-hosts '(("far" . "/socket")))
        (remote (romacs-agent-remote--make :name "far"))
        (choice "far") shown)
    (cl-letf (((symbol-function 'romacs-agent-machine-here) (lambda () '("here")))
              ((symbol-function 'romacs-agent-remote--hosts) (lambda () romacs-agent-remote-hosts))
              ((symbol-function 'romacs-agent--read-ordered)
               (lambda (_ names &rest _)
                 (should (member "here" names)) (should (member "far" names)) choice))
              ((symbol-function 'romacs-agent-remote-source) (lambda (name) (should (equal name "far")) remote))
              ((symbol-function 'romacs-popup-drawer-p) #'always)
              ((symbol-function 'romacs-popup-dismiss) (lambda (_) (ert-fail "Closed the drawer")))
              ((symbol-function 'romacs-agent-board--show) (lambda () (push romacs-agent-board-source shown))))
      (call-interactively #'romacs-agents-remote)
      (should (eq romacs-agent-remote--source remote))
      (setq choice "here")
      (call-interactively #'romacs-agents-remote)
      (should-not romacs-agent-remote--source)
      (romacs-agents-remote "far")
      (should (equal shown (list remote romacs-agent-log-local remote))))))

(ert-deftest romacs-agent-board-chooses-between-remote-workers-without-approval ()
  (let* ((client (romacs-agent-client--make))
         (source (romacs-agent-remote--make :client client :name "far"))
         (romacs-agent-board-source source)
         (romacs-agent-glyphs nil)
         opened)
    (pcase-dolist (`(,id ,driver ,key ,parent)
                     '(("root" "agy" "working" nil) ("one" "claude" "question" "root")
                       ("two" "codex" "approval" "root")))
      (puthash id (romacs-agent-rpc-object "id" id "harness" driver "key" key "title" id
                                           "cwd" "/work/" "parent" parent "state" "running")
               (romacs-agent-client-rows client)))
    (with-temp-buffer
      (romacs-agent-board-mode)
      (romacs-agent-board--redraw t)
      (should (string-search "1 needs approval" (downcase header-line-format)))
      (should (string-search "Worker needs you" (buffer-string)))
      (should-error (romacs-agent-board-approve) :type 'user-error)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_ choices &rest _)
                   (should (= (length choices) 2))
                   (car (rassoc "one" choices))))
                ((symbol-function 'romacs-agent-show)
                 (lambda (session _action from) (setq opened (cons (romacs-agent-id session) from)))))
        (call-interactively (key-binding "w"))
        (should (equal (car opened) "one"))
        (should (eq (cdr opened) source))))))

;;; romacs-agent-remote-tests.el ends here
