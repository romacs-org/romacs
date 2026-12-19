;;; romacs-agent-skill-dispatch-tests.el --- Skills from draft to wire -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'romacs-mcp)

(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent)
  (require 'romacs-agent-composer)
  (require 'romacs-agent-complete)
  (require 'romacs-agent-complete-skills))

(defun romacs-agent-skill-test--fixtures (root)
  (dolist (folder '(".claude/skills/3d-art" ".agents/skills/3d-art"))
    (let ((dir (expand-file-name folder root)))
      (make-directory dir t)
      (with-temp-file (expand-file-name "SKILL.md" dir)
        (insert "---\nname: " (if (string-prefix-p ".claude" folder) "audit" "3d-art")
                "\ndescription: Draw\n---\n"))))
  (let ((program (expand-file-name "codex" root)))
    (with-temp-file program
      (insert "#!/bin/sh\nread a; read b; read c\n"
              "echo '{\"id\":\"skills/list:2\",\"result\":{\"data\":[{\"skills\":["
              "{\"name\":\"3d-art\",\"enabled\":true,\"shortDescription\":\" \","
              "\"description\":\"Draw\"}]}]}}'\nexec sleep 30\n"))
    (set-file-modes program #o755)
    program))

(defun romacs-agent-skill-test--draft (session)
  (with-temp-buffer
    (setq-local romacs-agent-log--session session)
    (let ((chat (current-buffer)))
      (with-temp-buffer
        (romacs-agent-composer-mode)
        (setq romacs-agent-composer--chat chat)
        (insert "$3")
        (romacs-agent-complete-candidates)
        (with-timeout (45 (ert-fail "No skill discovery response"))
          (while (not (romacs-agent-session-skills session))
            (accept-process-output nil 0.05)
            (romacs--isolate-pump 0.05)))
        (let ((row (assoc "$3d-art" (romacs-agent-complete-candidates))))
          (should (equal row '("$3d-art" "Draw")))
          (romacs-agent-complete-accept row))
        (insert "a tree")
        (buffer-string)))))

(defun romacs-agent-skill-test--payload (harness request)
  (let ((params (gethash "params" request)))
    (pcase harness
      ('claude (let ((content (gethash "content" (gethash "message" request))))
                 (if (stringp content) content (gethash "text" (aref content 0)))))
      ('agy (gethash "text" (aref (gethash "prompt" params) 0)))
      ('codex (gethash "text" (aref (gethash "input" params) 0))))))

(defun romacs-agent-skill-test--roundtrip (harness root)
  (let* ((session (romacs-agent--make :id "11111111-2222-4333-8444-666666666666"
                                      :harness harness :provider (symbol-name harness)
                                      :state 'idle :config-dir root :cwd root :dir root))
         (draft (romacs-agent-skill-test--draft session))
         wire journal)
    (should (equal draft "$3d-art a tree"))
    (let ((item (romacs-agent-item draft :id "queued" :user t :position 1)))
      (cl-letf (((symbol-function 'romacs-agent--opened) #'ignore)
                ((symbol-function 'romacs-agent--keep-item) #'ignore))
        (romacs-agent--admit session item))
      (unless (eq harness 'codex)
        (should (equal (romacs-agent--matching-skills session (romacs-agent-item-skills item))
                       '("3d-art")))
        (romacs-agent-skills-invalidate session))
      (let ((file (expand-file-name "queued.json" root)))
        (romacs-agent-store--queued-write-file file (list item))
        (cl-letf (((symbol-function 'romacs-agent--line)
                   (lambda (_ w j) (setq wire w journal j))))
          (romacs-agent--write session (car (romacs-agent-store--queued-read-file
                                             (romacs-agent-id session) file))))))
    (should (equal (romacs-agent-skill-test--payload harness journal) draft))
    (should (equal (romacs-agent-skill-test--payload harness wire)
                   (if (eq harness 'codex) draft "/3d-art a tree")))
    (when (eq harness 'codex)
      (romacs-agent--apply-record-events
       session (romacs-agent--decode-driver-record
                session 'out (romacs-mcp--object "method" "skills/changed" "params" (romacs-mcp--object))))
      (should-not (romacs-agent-session-skills session)))))

(ert-deftest romacs-agent-skill-dispatch-from-composer ()
  (let* ((isolate-boot 'source)
         (root (make-temp-file "romacs-skills" t))
         (program (romacs-agent-skill-test--fixtures root))
         (romacs-agent-providers `(("codex" :program ,program) ("claude") ("agy"))))
    (unwind-protect
        (dolist (harness '(codex claude agy))
          (ert-info ((symbol-name harness))
            (romacs-agent-skill-test--roundtrip harness root)))
      (delete-directory root t))))

(ert-deftest romacs-agent-skill-dispatch-mention-boundaries ()
  (let ((skills '("review")))
    (should (equal (romacs-agent--skill-spans "$review say $review, $review-more x$review" 8 skills)
                   '((12 . 19))))
    (should-not (romacs-agent--skill-spans "$review/file $HOME $$review" 0 skills))))

(ert-deftest romacs-agent-skill-dispatch-switch ()
  (let* ((session (romacs-agent--make :harness 'claude :provider "work" :cwd "/a/"))
         (saved (cons (romacs-agent-skill-context session) '("review")))
         (draft "$review text")
         (item (romacs-agent-item draft :id "q" :position 1 :user t :skills saved))
         (restored (romacs-agent-store--item-from-object
                    "q" 1 (romacs-agent-store--item-object item)))
         wire)
    (should (equal (romacs-agent--draft-skills session draft saved) saved))
    (should-not (romacs-agent--draft-skills session "plain" saved))
    (setf (romacs-agent-cwd session) "/b/")
    (should-not (romacs-agent--draft-skills session draft saved))
    (setf (romacs-agent-cwd session) "/a/" (romacs-agent-harness session) 'agy
          (romacs-agent-driver session) nil)
    (should-not (romacs-agent--draft-skills session draft saved))
    (cl-letf (((symbol-function 'romacs-agent--line)
               (lambda (_ w _j) (setq wire w))))
      (romacs-agent--write session restored))
    (should (equal (romacs-agent-skill-test--payload 'agy wire) draft))))

(provide 'romacs-agent-skill-dispatch-tests)
;;; romacs-agent-skill-dispatch-tests.el ends here
