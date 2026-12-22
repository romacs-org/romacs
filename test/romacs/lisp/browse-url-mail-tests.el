;;; browse-url-mail-tests.el --- What a mailto: URL puts in a draft  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Drafts are made with Message's own agent, in buffers killed unsent.

;;; Code:

(require 'ert)
(require 'browse-url)
(require 'message)

(defun browse-url-mail-tests--draft (url)
  "The text of the draft URL composes, which is killed."
  (let ((mail-user-agent 'message-user-agent)
        (message-auto-save-directory nil)
        (message-signature nil)
        (message-default-headers "")
        (user-mail-address "me@example.org")
        (before (buffer-list)))
    (save-window-excursion
      (unwind-protect
          (progn (browse-url-mail url)
                 (with-current-buffer (seq-find (lambda (buffer) (eq (buffer-local-value 'major-mode buffer) 'message-mode))
                                                (seq-difference (buffer-list) before))
                   (buffer-substring-no-properties (point-min) (point-max))))
        (dolist (buffer (seq-difference (buffer-list) before))
          (when (eq (buffer-local-value 'major-mode buffer) 'message-mode)
            (with-current-buffer buffer (set-buffer-modified-p nil))
            (kill-buffer buffer)))))))

(ert-deftest browse-url-mail-decodes-recipients-subject-and-body ()
  "Escapes are decoded once; a literal plus stays one."
  (let ((draft (browse-url-mail-tests--draft
                "mailto:a%2Bb@example.org,c+d@example.org?subject=x%20%26%20%C3%A9%3D1+2&cc=e@example.org&body=one%0D%0Atwo%20%2525")))
    (should (string-match-p "^To: a\\+b@example\\.org,\\s-*c\\+d@example\\.org$" draft))
    (should (string-match-p "^Subject: x & é=1\\+2$" draft))
    (should (string-match-p "^Cc: e@example\\.org$" draft))
    (should (string-search (concat "\n" mail-header-separator "\none\ntwo %25\n") draft))))

(ert-deftest browse-url-mail-takes-no-unsafe-header ()
  "A URL names no file to write or sender, on a line of its own or in
another header's value."
  (let ((draft (browse-url-mail-tests--draft
                "mailto:a@example.org?fcc=/tmp/x&from=evil@example.org&subject=s%0D%0AFcc:%20/tmp/y&cc=b@example.org%0AGcc:%20z")))
    (should-not (string-match-p "^[FG]cc:" draft))
    (should-not (string-search "evil@example.org" draft))
    (should (string-match-p "^Subject: s Fcc: /tmp/y$" draft))))

(ert-deftest browse-url-mail-attaches-nothing ()
  "An MML tag in the body is text."
  (let ((draft (browse-url-mail-tests--draft
                "mailto:a@example.org?body=%3C%23part%20filename%3D%22/etc/passwd%22%3E%3C%23/part%3E")))
    (should-not (string-search "<#part" draft))
    (should (string-search "<#!part filename=\"/etc/passwd\">" draft))))

(ert-deftest browse-url-mail-takes-one-body ()
  "A second body is no header, whose lines would be headers and a body."
  (let ((draft (browse-url-mail-tests--draft
                (concat "mailto:a@example.org?body=one&body=y%0AFcc:%20/tmp/x%0A"
                        (url-hexify-string (concat mail-header-separator "\n<#part filename=\"/etc/passwd\"><#/part>"))))))
    (should-not (string-match-p "^Fcc:\\|<#part\\|^Body:" draft))
    (should (string-suffix-p (concat "\n" mail-header-separator "\none\n") draft))))

(provide 'browse-url-mail-tests)
;;; browse-url-mail-tests.el ends here
