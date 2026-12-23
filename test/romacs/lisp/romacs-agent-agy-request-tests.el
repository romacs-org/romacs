;;; romacs-agent-agy-request-tests.el --- Antigravity request lifetimes -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(let ((load-path (cons (file-name-directory load-file-name) load-path)))
  (require 'romacs-agent-agy-tests))
(require 'romacs-agent-log)
(require 'romacs-agent-ask)
(require 'romacs-agent-service-commands)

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

(defun romacs-agent-agy-request-tests--check-answer (reply)
  (let ((content (gethash "content" (gethash "result" reply))))
    (should (equal (gethash "q1" content) ["Lint, format" "Tests"]))
    (should (equal (gethash "q1_other" content) "Also, docs"))))

(ert-deftest romacs-agent-agy-local-choice-boundaries ()
  (romacs-agent-agy-request-tests--with
    (with-temp-buffer
      (setq-local romacs-agent-ask--session session
                  romacs-agent-ask--id (ask "question")
                  romacs-agent-ask--questions (romacs-agent--agy-elicitation-questions
                                               (romacs-agent-agy-request-tests--form))
                  romacs-agent-ask--picks '((0 "Lint, format" "Tests" "Also, docs")))
      (romacs-agent-ask--send))
    (romacs-agent-agy-request-tests--check-answer (last-written))
    (echo)
    (should (eq (romacs-agent-state session) 'idle))))

(ert-deftest romacs-agent-agy-service-choice-boundaries ()
  (romacs-agent-agy-request-tests--with
    (let* ((id (ask "question"))
           (questions (romacs-agent--agy-elicitation-questions (romacs-agent-agy-request-tests--form)))
           (given (romacs-mcp--object "options" ["o1" "o2"] "text" "Also, docs"))
           (params (romacs-mcp--object "decision" "allow" "handle" (romacs-mcp--object)
                                       "answers" (romacs-mcp--object "q1" given))))
      (cl-letf (((symbol-function 'romacs-agent-service--command)
                 (lambda (_rpc _method _params run) (funcall run)))
                ((symbol-function 'romacs-agent-service--live-session) (lambda (_) session))
                ((symbol-function 'romacs-agent-service--asked-by) (lambda (_s _h) (list id :questions questions)))
                ((symbol-function 'romacs-agent-service--actor) (lambda (_) nil)))
        (romacs-agent-service--answer-request nil params))
      (romacs-agent-agy-request-tests--check-answer (last-written)))))

(defun romacs-agent-agy-request-tests--model-reply (out request effort)
  (if (eq effort 'refused)
      (funcall out "id" (gethash "id" request) "error" (romacs-mcp--object "message" "refused"))
    (funcall out "id" (gethash "id" request) "result"
             (romacs-agent-agy-tests--session-result "s" "gemini-3.8-flash" effort))))

(defun romacs-agent-agy-request-tests--effort (request)
  (let ((params (gethash "params" request)))
    (should (equal "thought_level" (gethash "configId" params)))
    (should (equal "high" (gethash "value" params)))))

(ert-deftest romacs-agent-agy-startup-checks-new-family-effort ()
  (dolist (reply '("high" refused "medium"))
    (romacs-agent-agy-tests--with (:options '(:model "gemini-3.8-flash" :effort "high"))
      (let ((start (romacs-agent-agy-tests--handshake session #'last-written #'echo #'out)))
        (echo)
        (out "id" (gethash "id" start) "result" (romacs-agent-agy-tests--session-result "s"))
        (let ((model (last-written)))
          (echo)
          (romacs-agent-agy-request-tests--model-reply #'out model reply)
          (if (equal reply "medium")
              (progn
                (romacs-agent-agy-request-tests--effort (last-written))
                (echo)
                (romacs-agent-agy-request-tests--model-reply #'out (last-written) "high"))
            (should (eq model (last-written))))
          (should (romacs-agent--ready-p session)))))))

(ert-deftest romacs-agent-agy-switch-checks-new-family-effort ()
  (dolist (reply '("high" refused "medium"))
    (romacs-agent-agy-request-tests--with
      (setf (romacs-agent-options session) '(:model "gemini-4-neon" :effort "high"))
      (let* ((requests (romacs-agent--agy-select session "gemini-3.8-flash" "high"))
             (model (cdar requests))
             (acks nil)
             (romacs-agent--selection-ack-function (lambda (_ id ok) (push (cons id ok) acks))))
        (should (= (length requests) 1))
        (unwind-protect
            (progn
              (romacs-agent--write-switch session '(:model "gemini-3.8-flash" :effort "high") requests)
              (echo)
              (romacs-agent-agy-request-tests--model-reply #'out model reply)
              (if (equal reply "medium")
                  (progn
                    (romacs-agent-agy-request-tests--effort (last-written))
                    (should-not acks)
                    (echo)
                    (romacs-agent-agy-request-tests--model-reply #'out (last-written) "high"))
                (should (eq model (last-written))))
              (should (equal acks (list (cons (caar requests) (not (eq reply 'refused)))))))
          (romacs-agent--cancel-select session))))))

(ert-deftest romacs-agent-agy-edit-pairs-reach-approval-and-row ()
  (let ((pair (romacs-mcp--object "Target" "before" "Replacement" "after")))
    (dolist (multi '(nil t))
      (let* ((args (if multi (romacs-mcp--object "Edits" (vector pair (romacs-mcp--object "Target" "old" "Replacement" "new")))
                     (copy-hash-table pair)))
             (tool (romacs-mcp--object "name" "edit_file" "rawInput" args)))
        (puthash "Path" "/a" args)
        (let* ((event (romacs-agent--agy-request-event
                       "1" (list "1" "session/request_permission" (romacs-mcp--object "toolCall" tool))))
               (body (romacs-agent-log--ask-body event))
               (input (cadr (romacs-agent--agy-tool tool))))
          (should (string-match-p "before" body))
          (should (string-match-p "after" body))
          (when multi
            (should (string-match-p "old" body))
            (should (equal (gethash "new_string" (aref (gethash "edits" input) 1)) "new")))
          (should (string-match-p (regexp-quote (if multi "+2 −2" "+1 −1")) (romacs-agent-rows--edit input))))))))

(provide 'romacs-agent-agy-request-tests)
;;; romacs-agent-agy-request-tests.el ends here
