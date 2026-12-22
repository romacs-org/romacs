;;; romacs-agent-claude-title-tests.el --- Claude session naming -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'romacs-mcp)
(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent))

(defun romacs-agent-claude-title-tests--fold (session direction object)
  (cl-letf (((symbol-function 'romacs-agent--manifest-later) #'always))
    (dolist (event (romacs-agent--decode-driver-record session direction object))
      (romacs-agent--apply-event session event))))

(defun romacs-agent-claude-title-tests--say (session text)
  (romacs-agent-claude-title-tests--fold
   session 'in (romacs-mcp--object "type" "user" "message" (romacs-mcp--object "role" "user" "content" text))))

(defun romacs-agent-claude-title-tests--answer (session request subtype response)
  (romacs-agent-claude-title-tests--fold
   session 'out (romacs-mcp--object
                 "type" "control_response"
                 "response" (romacs-mcp--object "subtype" subtype "request_id" (gethash "request_id" request)
                                                (if (equal subtype "error") "error" "response") response))))

(defun romacs-agent-claude-title-tests--session (&optional auto)
  (romacs-agent--make :id "test" :harness 'claude :title "proj" :title-auto auto
                      :driver-state (list :initialized t)))

(defun romacs-agent-claude-title-tests--asked (session)
  "SESSION's naming request, once its first prompt is journaled."
  (romacs-agent-claude-title-tests--say session "please fix the parser\nit drops commas")
  (let ((request (romacs-agent--claude-next session)))
    (should (equal "generate_session_title" (gethash "subtype" (gethash "request" request))))
    request))

(ert-deftest romacs-agent-claude-title-roundtrip ()
  (let ((session (romacs-agent-claude-title-tests--session t)))
    (should (eq :ready (romacs-agent--claude-next session)))
    (let ((request (romacs-agent-claude-title-tests--asked session)))
      (should (equal "please fix the parser" (romacs-agent-title session)))
      (should (equal "please fix the parser\nit drops commas"
                     (gethash "description" (gethash "request" request))))
      (romacs-agent-claude-title-tests--fold session 'in request)
      ;; Asked once, and nothing waits for the answer.
      (should (eq :ready (romacs-agent--claude-next session)))
      (romacs-agent-claude-title-tests--say session "and add a test")
      (should (eq :ready (romacs-agent--claude-next session)))
      (romacs-agent-claude-title-tests--answer
       session request "success" (romacs-mcp--object "title" "Fix parser commas"))
      (should (equal "Fix parser commas" (romacs-agent-title session)))
      (should (eq 'harness (romacs-agent-title-auto session))))))

(ert-deftest romacs-agent-claude-title-only-for-unnamed-sessions ()
  (dolist (auto '(nil prompt harness))
    (let ((session (romacs-agent-claude-title-tests--session auto)))
      (romacs-agent-claude-title-tests--say session "go on")
      (should (eq :ready (romacs-agent--claude-next session)))))
  (let ((session (romacs-agent-claude-title-tests--session t)) (romacs-agent-claude-auto-title nil))
    (romacs-agent-claude-title-tests--say session "please fix the parser")
    (should (eq :ready (romacs-agent--claude-next session)))))

(ert-deftest romacs-agent-claude-title-preserves-rename ()
  (let* ((session (romacs-agent-claude-title-tests--session t))
         (request (romacs-agent-claude-title-tests--asked session)))
    (setf (romacs-agent-title-auto session) nil (romacs-agent-title session) "Mine")
    (should (eq :ready (romacs-agent--claude-next session)))
    (romacs-agent-claude-title-tests--fold session 'in request)
    (romacs-agent-claude-title-tests--answer session request "success" (romacs-mcp--object "title" "Late"))
    (should (equal "Mine" (romacs-agent-title session)))))

(ert-deftest romacs-agent-claude-title-failure-keeps-the-prompt ()
  (dolist (answer (list (list "error" "Unsupported control request subtype")
                        (list "success" (romacs-mcp--object "title" :null))
                        (list "success" (romacs-mcp--object "title" " "))
                        (list "success" :null)))
    (let* ((session (romacs-agent-claude-title-tests--session t))
           (request (romacs-agent-claude-title-tests--asked session)))
      (romacs-agent-claude-title-tests--fold session 'in request)
      (apply #'romacs-agent-claude-title-tests--answer session request answer)
      (should (eq :ready (romacs-agent--claude-next session)))
      (should (equal "please fix the parser" (romacs-agent-title session)))
      (should (eq 'prompt (romacs-agent-title-auto session)))
      (should-not (romacs-agent-failed session)))))

(ert-deftest romacs-agent-claude-title-waits-for-words ()
  (let ((session (romacs-agent-claude-title-tests--session t)))
    (romacs-agent-claude-title-tests--say session "")
    (should (eq :ready (romacs-agent--claude-next session)))
    (romacs-agent-claude-title-tests--asked session)))

(ert-deftest romacs-agent-claude-title-is-not-romacs-own-prompt ()
  ;; A session opened with a screenshot alone, then resumed by Romacs.
  (let ((session (romacs-agent-claude-title-tests--session t)))
    (romacs-agent-claude-title-tests--say session "")
    (cl-letf (((symbol-function 'romacs-agent--manifest-later) #'always))
      (dolist (event (romacs-agent--record-input-events
                      session (romacs-mcp--object
                               "type" "user" "romacsRequest" 2 "romacsOwn" romacs-agent--limit-continue
                               "message" (romacs-mcp--object "role" "user" "content" "Your usage limit has reset; go on"))))
        (romacs-agent--apply-event session event)))
    (should (eq t (romacs-agent-title-auto session)))
    (should (eq :ready (romacs-agent--claude-next session)))
    (romacs-agent-claude-title-tests--asked session)))

(ert-deftest romacs-agent-claude-title-bounds-a-long-prompt ()
  (let ((session (romacs-agent-claude-title-tests--session t)))
    (romacs-agent-claude-title-tests--say session (make-string 9000 ?x))
    (should (= romacs-agent--claude-title-source
               (length (gethash "description" (gethash "request" (romacs-agent--claude-next session))))))))

(ert-deftest romacs-agent-claude-title-lost-echo-does-not-hold-messages ()
  (let* ((session (romacs-agent-claude-title-tests--session t))
         (request (romacs-agent-claude-title-tests--asked session)))
    (setf (romacs-agent-startup-pending session) (romacs-agent--step-id request))
    (romacs-agent--claude-title-caught-up session)
    (should-not (romacs-agent-startup-pending session))
    (setf (romacs-agent-startup-pending session) "romacs-mode-3")
    (romacs-agent--claude-title-caught-up session)
    (should (equal "romacs-mode-3" (romacs-agent-startup-pending session)))))

;;; romacs-agent-claude-title-tests.el ends here
