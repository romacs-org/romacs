;;; romacs-agent-log-test-page.el --- A chat's page, for its tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The line each turn's work is under (`romacs-agent-log-work') is no part of
;; what most tests of a chat look at: they read the page without it, and look
;; at the work itself with nothing folded.

;;; Code:

(require 'romacs-agent-log-work)

(defun romacs-agent-log-test-page ()
  "The current chat's transcript, plain, without the lines of its turns' work."
  (let ((parts nil) (at (point-min)) (end (marker-position romacs-agent-log--end)))
    (while-let ((line (text-property-any at end 'romacs-agent-log-entry 'work)))
      (push (buffer-substring-no-properties at line) parts)
      ;; It and the blank line under it.
      (setq at (save-excursion (goto-char line) (pos-bol 3))))
    (apply #'concat (nreverse (cons (buffer-substring-no-properties at end) parts)))))

(defun romacs-agent-log-test-unfold ()
  "Show the work of every turn of the current chat, and go to the first entry
that is no line of one."
  (dolist (work (cons romacs-agent-log-work--now romacs-agent-log-work--over))
    (when work (romacs-agent-log-work--open work t)))
  (goto-char (point-min))
  (when (get-text-property (point) 'romacs-agent-log-work) (goto-char (pos-bol 3))))

(provide 'romacs-agent-log-test-page)
;;; romacs-agent-log-test-page.el ends here
