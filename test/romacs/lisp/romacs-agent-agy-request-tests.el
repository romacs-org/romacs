;;; romacs-agent-agy-request-tests.el --- Antigravity request lifetimes -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(let ((load-path (cons (file-name-directory load-file-name) load-path)))
  (require 'romacs-agent-agy-tests))
(require 'romacs-agent-log)

(defun romacs-agent-agy-request-tests--form ()
  (romacs-mcp--object
   "mode" "form" "message" "Pick"
   "requestedSchema"
   (romacs-mcp--object
    "type" "object" "properties"
    (romacs-mcp--object "q1" (romacs-mcp--object "type" "array" "title" "Which?"
                                                "items" (romacs-mcp--object "enum" ["Lint, format" "Tests"]))
                        "q1_other" (romacs-mcp--object "type" "string" "title" "Other")))))

(defmacro romacs-agent-agy-request-tests--with (&rest body)
  (declare (indent 0))
  `(romacs-agent-agy-tests--with (:harness-session "s" :state 'idle :driver-state (list :ready t :session "s"))
     (cl-flet ((prompt (n)
                 (let ((p (romacs-agent--agy-input session "work" n)))
                   (feed "in" p)
                   (gethash "id" p)))
               (ask (id)
                 (out "id" id "method" "elicitation/create" "params" (romacs-agent-agy-request-tests--form))
                 (car (romacs-agent-asks session)))
               (cancel (id)
                 (out "id" id "result" (romacs-mcp--object "stopReason" "cancelled"))))
       (ignore #'prompt #'ask #'cancel)
       ,@body)))

(ert-deftest romacs-agent-agy-cancel-retires-question-in-chat ()
  (romacs-agent-agy-request-tests--with
    (with-temp-buffer
      (romacs-agent-log-mode)
      (setq romacs-agent-log--session session romacs-agent-log--end (point-min-marker)
            romacs-agent-log--input (point-min-marker))
      (set-marker-insertion-type romacs-agent-log--end t)
      (romacs-agent-log--separator t)
      (let* ((romacs-agent-event-functions (list (lambda (s e) (romacs-agent-log-draw s e)
                                                   (romacs-agent-log--separator))))
             (p (prompt 10))
             (id (ask "question")))
        (should (romacs-agent-log--pending))
        (romacs-agent-interrupt session)
        (should (equal (gethash "method" (last-written)) "session/cancel"))
        (echo)
        (cancel p)
        (should-not (romacs-agent-log--pending))
        (should-error (romacs-agent-respond session id t) :type 'user-error)
        (prompt 11)
        (should (romacs-agent--agy-steerable-p session))))))

(ert-deftest romacs-agent-agy-cancel-keeps-detached-and-later-requests ()
  (romacs-agent-agy-request-tests--with
    (let* ((detached (ask "detached"))
           (old (prompt 10))
           (active (prompt 11))
           (first (ask "first"))
           (pending (romacs-agent-approvals session)))
      (cancel old)
      (should (gethash first pending))
      (cancel active)
      (should (gethash detached pending))
      (should (member detached (romacs-agent-questions session)))
      (let ((romacs-agent-approval-policy 'allow))
        (should (romacs-agent--user-answers-p session detached)))
      (should-not (gethash first pending))
      (should-not (member first (romacs-agent-asks session)))
      (let* ((next (prompt 12)) (later (ask "later")))
        (cancel active)
        (should (gethash later pending))
        (should (equal next (plist-get (romacs-agent-driver-state session) :prompt)))
        (cancel next)
        (let ((turns (romacs-agent-turns session)))
          (cancel next)
          (should (= (romacs-agent-turns session) turns)))
        (should (equal (hash-table-keys pending) (list detached)))))))

(provide 'romacs-agent-agy-request-tests)
;;; romacs-agent-agy-request-tests.el ends here
