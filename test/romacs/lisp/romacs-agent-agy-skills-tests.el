;;; romacs-agent-agy-skills-tests.el --- Agy skill discovery and ACP prompts -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent-transport)
(require 'romacs-agent-agy)

(ert-deftest romacs-agent-agy-skills-roots ()
  (let ((probe (plist-get (romacs-agent--driver-of 'agy) :skills-probe)))
    (dolist (config '(nil "/accounts/work/"))
      (let ((home (expand-file-name (or config "~/.gemini"))))
        (should (equal (funcall probe (list :harness 'agy :config-dir config) "/project")
                       (list :roots (list (expand-file-name "config/skills" home)
                                          "/project/.gemini/skills"
                                          (expand-file-name "antigravity-cli/skills" home)
                                          "/project/.agents/skills"
                                          "/project/.agent/skills"))))))))

(ert-deftest romacs-agent-agy-skills-private-home ()
  (let ((request (romacs-agent--agy-skills-probe '(:config-dir "/work") "~/")))
    (should-not (member (expand-file-name "~/.gemini/skills") (plist-get request :roots)))))

(ert-deftest romacs-agent-agy-skills-wire ()
  (let* ((session (romacs-agent--make :id "test" :harness 'agy :harness-session "sid"))
         (input (romacs-agent--harness-get session :input))
         (romacs-agent--message-images nil))
    (pcase-dolist (`(,start ,text ,expected)
                   '((0 "$review this" "/review this")
                     (0 "  $review x" "/review x")
                     (0 "$review" "/review")
                     (0 "$review, please" "/review $review, please")
                     (0 "Try $review then $edit" "/review Try $review then $edit")
                     (6 "$edit\nUse $review." "/review $edit\nUse $review.")
                     (6 "$edit\nHello" "$edit\nHello")
                     (0 "$unknown $reviewing" "$unknown $reviewing")
                     (nil "$review" "$review")))
      (let* ((romacs-agent--message-skill-spans
              (and start (romacs-agent--skill-spans text start '("review" "edit"))))
             (request (json-parse-string (json-serialize (funcall input session text 1))))
             (params (gethash "params" request))
             (prompt (gethash "prompt" params)))
        (should (equal (gethash "method" request) "session/prompt"))
        (should (equal (gethash "sessionId" params) "sid"))
        (should (= (length prompt) 1))
        (should (equal (gethash "type" (aref prompt 0)) "text"))
        (should (equal (gethash "text" (aref prompt 0)) expected))))))

(provide 'romacs-agent-agy-skills-tests)
;;; romacs-agent-agy-skills-tests.el ends here
