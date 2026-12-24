;;; romacs-agent-objective-tests.el --- Finding a session by what it works on now -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)
(let ((load-path (cons (file-name-directory load-file-name) load-path)))
  (require 'romacs-agent-test-stored))
(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent)
  (require 'romacs-agent-tools))

(defun romacs-agent-objective-tests--call (caller name &rest arguments)
  "CALLER's call of MCP tool NAME with ARGUMENTS.
Its answer, or the text of a refusal."
  (cl-letf (((symbol-function 'romacs-agent-tools--caller) (lambda () caller)))
    (let* ((envelope (romacs-mcp--call
                      (romacs-mcp--object "name" name "arguments" (apply #'romacs-mcp--object arguments)) nil))
           (text (gethash "text" (aref (gethash "content" envelope) 0))))
      (if (eq (gethash "isError" envelope) t) text
        (json-parse-string text :null-object nil :false-object nil)))))

(defun romacs-agent-objective-tests--found (part)
  "The independent active sessions PART finds for a colleague.
Each as (TITLE OBJECTIVE)."
  (mapcar (lambda (task) (list (gethash "title" task) (gethash "objective" task)))
          (gethash "tasks" (romacs-agent-objective-tests--call
                            "c0113a90-0000-4000-8000-000000000001" "romacs_task_list"
                            "independent" t "status" "active" "titleContains" part))))

(defun romacs-agent-objective-tests--load (id harness)
  "Session ID on HARNESS, loaded from the manifest it has or is given, at work."
  (let* ((dir (expand-file-name id (romacs-agent--state-root))) (file (expand-file-name "manifest.json" dir)))
    (unless (file-exists-p file)
      (make-directory dir t)
      ;; As written before sessions had objectives.
      (romacs-agent--write-json
       file (romacs-mcp--object "id" id "harness" harness "provider" harness "cwd" "/var/tmp/" "title" "Elisp Tree Review"
                                "titleAuto" :false "argv" [] "options" (romacs-mcp--object "effort" "high"))))
    (let ((session (romacs-agent--of-manifest dir (romacs-agent--read-json file))))
      (setf (romacs-agent-state session) 'running)
      (puthash id session romacs-agent--sessions)
      (romacs-agent--summary-stale id)
      session)))

(ert-deftest romacs-agent-objective-finds-a-session-whose-work-moved-on ()
  (dolist (harness '("claude" "codex" "agy"))
    (romacs-agent-test-with-store
      (let ((romacs-agent--sessions (make-hash-table :test #'equal))
            (romacs-agent--children (make-hash-table :test #'equal))
            (romacs-agent--summaries (make-hash-table :test #'equal))
            (romacs-agent-event-functions nil) (romacs-mcp--active nil) (romacs-mcp-full-access t)
            (id "e115b000-0000-4000-8000-000000000002"))
        (cl-flet ((say (text) (romacs-agent-objective-tests--call id "romacs_task_objective" "objective" text)))
          (romacs-agent-objective-tests--load id harness)
          (should (equal (romacs-agent-objective-tests--found "tree review") '(("Elisp Tree Review" nil))))
          (should-not (romacs-agent-objective-tests--found "regexp"))
          (should (equal (gethash "objective" (say " Rewrite the\n Regexp engine ")) "Rewrite the Regexp engine"))
          (should (equal (romacs-agent-objective-tests--found "regexp")
                         '(("Elisp Tree Review" "Rewrite the Regexp engine"))))
          ;; Its next one replaces it, and the title still finds it.
          (say "Bound the undo log")
          (should-not (romacs-agent-objective-tests--found "regexp"))
          (should (equal (romacs-agent-objective-tests--found "UNDO") (romacs-agent-objective-tests--found "tree")))
          ;; A refused one changes nothing.
          (should (string-match-p "at most 200" (say (make-string 201 ?x))))
          ;; A new editor reads it back with the options it had.
          (clrhash romacs-agent--sessions)
          (let ((session (romacs-agent-objective-tests--load id harness)))
            (should (equal (romacs-agent-objective-tests--found "undo") '(("Elisp Tree Review" "Bound the undo log"))))
            (should (equal (plist-get (romacs-agent-options session) :effort) "high")))
          (say " ")
          (should-not (romacs-agent-objective-tests--found "undo"))
          (should (equal (romacs-agent-objective-tests--found "tree") '(("Elisp Tree Review" nil)))))))))

;; Making a manifest's temporary file lets another turn run: the user's
;; rename there and the objective are both kept, in either order.
(ert-deftest romacs-agent-objective-keeps-a-rename-made-during-its-write ()
  (dolist (renames '(t nil))
    (romacs-agent-test-with-store
      (let* ((romacs-agent--sessions (make-hash-table :test #'equal))
             (romacs-agent--children (make-hash-table :test #'equal))
             (romacs-agent--summaries (make-hash-table :test #'equal))
             (romacs-agent-event-functions nil)
             (id "e115b000-0000-4000-8000-000000000003")
             (session (romacs-agent-objective-tests--load id "claude"))
             (say (lambda () (romacs-agent-set-objective session "Regexp engine")))
             (rename (lambda () (romacs-agent-rename id "Regexps")))
             (make (symbol-function 'romacs-mcp-private-temporary)) (other (if renames rename say)))
        (cl-letf (((symbol-function 'romacs-mcp-private-temporary)
                   (lambda (&rest arguments)
                     (when other (funcall (prog1 other (setq other nil))))
                     (apply make arguments))))
          (funcall (if renames say rename)))
        (should-not other)
        (let ((kept (romacs-agent-objective-tests--load id "claude")))
          (should (equal (list (romacs-agent-title kept) (plist-get (romacs-agent-options kept) :objective))
                         '("Regexps" "Regexp engine"))))
        (should-not (directory-files (romacs-agent-dir session) nil "\\.tmp\\'"))))))

(provide 'romacs-agent-objective-tests)
;;; romacs-agent-objective-tests.el ends here
