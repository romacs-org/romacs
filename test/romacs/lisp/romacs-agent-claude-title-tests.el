;;; romacs-agent-claude-title-tests.el --- Claude session naming -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'romacs-mcp)
(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent))

(defvar romacs-agent-claude-title-tests--sent nil "The lines written, newest first.")

(defmacro romacs-agent-claude-title-tests--with (auto &rest body)
  "Run BODY with SESSION, a live Claude session of `title-auto' AUTO."
  (declare (indent 1))
  `(let* ((romacs-agent--sessions (make-hash-table :test #'equal))
          (romacs-agent-event-functions (list #'romacs-agent--claude-title-on-event))
          (romacs-agent-claude-title-tests--sent nil)
          (session (romacs-agent--make :id "test" :harness 'claude :title "proj" :title-auto ,auto :caught-up t
                                       :driver-state (list :initialized t :ready t))))
     (puthash "test" session romacs-agent--sessions)
     (cl-letf (((symbol-function 'romacs-agent--manifest-later) #'always)
               ((symbol-function 'romacs-agent--line)
                (lambda (_ line &rest _) (push line romacs-agent-claude-title-tests--sent))))
       ,@body)))

(defun romacs-agent-claude-title-tests--say (session text &rest fields)
  "Journal TEXT to SESSION as a message with FIELDS beside it."
  (dolist (event (romacs-agent--record-input-events
                  session (apply #'romacs-mcp--object "type" "user" "romacsRequest" 1
                                 "message" (romacs-mcp--object "role" "user" "content" text) fields)))
    (romacs-agent--raise session event)))

(defun romacs-agent-claude-title-tests--answer (session subtype response)
  "Answer SESSION's one naming request."
  (dolist (event (romacs-agent--decode-driver-record
                  session 'out (romacs-mcp--object
                                "type" "control_response"
                                "response" (romacs-mcp--object
                                            "subtype" subtype
                                            "request_id" (gethash "request_id" (car romacs-agent-claude-title-tests--sent))
                                            (if (equal subtype "error") "error" "response") response))))
    (romacs-agent--raise session event)))

(defun romacs-agent-claude-title-tests--asked ()
  "The prompts sent to be named, oldest first."
  (mapcar (lambda (line)
            (let ((request (gethash "request" line)))
              (should (equal "generate_session_title" (gethash "subtype" request)))
              (gethash "description" request)))
          (reverse romacs-agent-claude-title-tests--sent)))

(ert-deftest romacs-agent-claude-title-roundtrip ()
  (romacs-agent-claude-title-tests--with t
    (romacs-agent-claude-title-tests--say session "please fix the parser\nit drops commas")
    (should (equal "please fix the parser" (romacs-agent-title session)))
    (romacs-agent-claude-title-tests--say session "and add a test")
    (should (equal '("please fix the parser\nit drops commas") (romacs-agent-claude-title-tests--asked)))
    (romacs-agent-claude-title-tests--answer session "success" (romacs-mcp--object "title" "Fix parser commas"))
    (should (equal "Fix parser commas" (romacs-agent-title session)))
    (should (eq 'harness (romacs-agent-title-auto session)))))

(ert-deftest romacs-agent-claude-title-holds-no-message ()
  (romacs-agent-claude-title-tests--with t
    (romacs-agent-claude-title-tests--say session "please fix the parser")
    (should (romacs-agent-claude-title-tests--asked))
    (should-not (romacs-agent-startup-pending session))
    (should (eq :ready (romacs-agent--claude-next session)))))

(ert-deftest romacs-agent-claude-title-write-failure-keeps-the-prompt ()
  (romacs-agent-claude-title-tests--with t
    (cl-letf (((symbol-function 'romacs-agent--line) (lambda (&rest _) (error "Gone"))))
      (let ((debug-on-error nil) (inhibit-message t))
        (romacs-agent-claude-title-tests--say session "please fix the parser")))
    (should (eq 'running (romacs-agent-state session)))
    (should (equal "please fix the parser" (romacs-agent-title session)))))

(ert-deftest romacs-agent-claude-title-only-for-unnamed-live-sessions ()
  (dolist (auto '(nil prompt harness))
    (romacs-agent-claude-title-tests--with auto
      (romacs-agent-claude-title-tests--say session "go on")
      (should-not (romacs-agent-claude-title-tests--asked))))
  (romacs-agent-claude-title-tests--with t
    (let ((romacs-agent-claude-auto-title nil))
      (romacs-agent-claude-title-tests--say session "please fix the parser"))
    (should-not (romacs-agent-claude-title-tests--asked)))
  ;; A replay asks nothing again.
  (romacs-agent-claude-title-tests--with t
    (setf (romacs-agent-caught-up session) nil)
    (romacs-agent-claude-title-tests--say session "please fix the parser")
    (should-not (romacs-agent-claude-title-tests--asked))))

(ert-deftest romacs-agent-claude-title-preserves-rename ()
  (romacs-agent-claude-title-tests--with t
    (romacs-agent-claude-title-tests--say session "please fix the parser")
    (setf (romacs-agent-title-auto session) nil (romacs-agent-title session) "Mine")
    (romacs-agent-claude-title-tests--answer session "success" (romacs-mcp--object "title" "Late"))
    (should (equal "Mine" (romacs-agent-title session)))))

(ert-deftest romacs-agent-claude-title-failure-keeps-the-prompt ()
  (dolist (answer (list (list "error" "Unsupported control request subtype")
                        (list "success" (romacs-mcp--object "title" :null))
                        (list "success" (romacs-mcp--object "title" " "))
                        (list "success" :null)))
    (romacs-agent-claude-title-tests--with t
      (romacs-agent-claude-title-tests--say session "please fix the parser")
      (apply #'romacs-agent-claude-title-tests--answer session answer)
      (should (equal "please fix the parser" (romacs-agent-title session)))
      (should (eq 'prompt (romacs-agent-title-auto session)))
      (should-not (romacs-agent-failed session)))))

(ert-deftest romacs-agent-claude-title-waits-for-the-user-words ()
  ;; A session opened with a screenshot alone, then resumed by Romacs.
  (romacs-agent-claude-title-tests--with t
    (romacs-agent-claude-title-tests--say session "")
    (romacs-agent-claude-title-tests--say session "Your usage limit has reset; go on"
                                          "romacsOwn" romacs-agent--limit-continue)
    (should-not (romacs-agent-claude-title-tests--asked))
    (romacs-agent-claude-title-tests--say session "please fix the parser")
    (should (equal '("please fix the parser") (romacs-agent-claude-title-tests--asked)))))

(ert-deftest romacs-agent-claude-title-leaves-codex-naming-alone ()
  (romacs-agent-claude-title-tests--with t
    (setf (romacs-agent-harness session) 'codex)
    (dolist (phase '(new (sample "one") (set "Fix parser")))
      (romacs-agent--raise session (list :type 'handshake :state (list :naming phase)))
      (should (equal phase (plist-get (romacs-agent-driver-state session) :naming))))
    (should-not romacs-agent-claude-title-tests--sent)))

(ert-deftest romacs-agent-claude-title-bounds-a-long-prompt ()
  (romacs-agent-claude-title-tests--with t
    (romacs-agent-claude-title-tests--say session (make-string 9000 ?x))
    (should (= romacs-agent--claude-title-source (length (car (romacs-agent-claude-title-tests--asked)))))))

;;; romacs-agent-claude-title-tests.el ends here
