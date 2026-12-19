;;; romacs-agent-complete-skills.el --- Complete enabled harness skills -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Present the skills known to the current session as draft references.

;;; Code:

(require 'romacs-agent-skills)

(declare-function romacs-agent-complete-refresh "romacs-agent-complete" ())

(defun romacs-agent-complete-skills (session _query)
  "Return enabled skills for SESSION.  The composer filters by QUERY."
  (mapcar (lambda (skill) (list (concat "$" (car skill)) (cdr skill)))
          (romacs-agent-skills-discover session #'romacs-agent-complete-refresh)))

(provide 'romacs-agent-complete-skills)
;;; romacs-agent-complete-skills.el ends here
