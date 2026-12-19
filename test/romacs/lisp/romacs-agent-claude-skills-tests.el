;;; romacs-agent-claude-skills-tests.el --- Claude skill dispatch -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent-claude)
(require 'romacs-agent-claude-skills)
(require 'ert-x)

(ert-deftest romacs-agent-claude-skills-roots ()
  (let* ((probe (plist-get (romacs-agent--driver-of 'claude) :skills-probe))
         (result (funcall probe '(:config-dir "/account") "~/work/sub"))
         (roots (plist-get result :roots)))
    (should (equal (car roots) (expand-file-name "~/work/sub/.claude/skills")))
    (should (equal (cadr roots) (expand-file-name "~/work/.claude/skills")))
    (should-not (member (expand-file-name "~/.claude/skills") roots))
    (should (equal (car (last roots)) "/account/skills"))
    (should (equal (car (last (plist-get (funcall probe nil "/") :roots)))
                   (expand-file-name "~/.claude/skills")))))

(defun romacs-agent-claude-skills-tests--input (text start &optional image)
  (let* ((romacs-agent--message-skill-spans
          (and start (romacs-agent--skill-spans text start '("review" "implement"))))
         (romacs-agent--message-images (and image (list image)))
         (romacs-agent--message-uuid "turn-id")
         (msg (funcall (plist-get (romacs-agent--driver-of 'claude) :input) nil text 42)))
    (should (equal (gethash "uuid" msg) "turn-id"))
    (gethash "content" (gethash "message" msg))))

(ert-deftest romacs-agent-claude-skills-literal ()
  (dolist (text '("plain" "echo $HOME $unknown $review-more  "))
    (should (equal (romacs-agent-claude-skills-tests--input text 0) text)))
  (should (equal (romacs-agent-claude-skills-tests--input "$review" nil) "$review")))

(ert-deftest romacs-agent-claude-skills-command ()
  (let ((blocks (romacs-agent-claude-skills-tests--input "$review\nfocus on auth" 0)))
    (should (= (length blocks) 1))
    (should (equal (gethash "type" (aref blocks 0)) "text"))
    (should (equal (gethash "text" (aref blocks 0)) "/review\nfocus on auth"))))

(ert-deftest romacs-agent-claude-skills-inline ()
  (let* ((prefix "History $review\n")
         (text (concat prefix "$review then $implement, keep $HOME"))
         (blocks (romacs-agent-claude-skills-tests--input text (length prefix))))
    (should (equal text (concat prefix "$review then $implement, keep $HOME")))
    (should (equal (mapcar (lambda (block) (gethash "text" block)) blocks)
                   (list (concat prefix "/review then /implement, keep $HOME")
                         "/implement , keep $HOME")))))

(ert-deftest romacs-agent-claude-skills-image ()
  (let ((image (make-temp-file "claude-skills" nil ".png" "PNG")))
    (unwind-protect
        (let ((blocks (romacs-agent-claude-skills-tests--input "now $review" 0 image)))
          (should (= (length blocks) 4))
          (should (equal (gethash "text" (aref blocks 0)) "now /review"))
          (should (equal (gethash "text" (aref blocks 1)) (romacs-agent--image-caption image)))
          (should (equal (gethash "type" (aref blocks 2)) "image"))
          (should (equal (gethash "text" (aref blocks 3)) "/review")))
      (delete-file image))))

(ert-deftest romacs-agent-claude-skill-overrides ()
  (ert-with-temp-directory root
    (let* ((folder (expand-file-name ".claude/skills/review" root))
           (request (romacs-agent--claude-skills-probe (list :config-dir root) root)))
      (make-directory folder t)
      (with-temp-file (expand-file-name "SKILL.md" folder)
        (insert "---\nname: audit\ndescription: Check\n---\n"))
      (with-temp-file (expand-file-name "settings.json" root)
        (insert "{\"skillOverrides\":{\"review\":\"off\"}}"))
      (should-not (assoc "review" (cadr (romacs-agent-claude-skills request))))
      (with-temp-file (expand-file-name ".claude/settings.local.json" root)
        (insert "{\"skillOverrides\":{\"review\":\"on\"}}"))
      (let ((rows (cadr (romacs-agent-claude-skills request))))
        (should (equal (assoc "review" rows) '("review" . "Check")))
        (should-not (assoc "audit" rows))))))

(provide 'romacs-agent-claude-skills-tests)
;;; romacs-agent-claude-skills-tests.el ends here
