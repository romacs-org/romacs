;;; romacs-agent-test-ring.el --- A session's ring host, for tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What a live host answers a ring request with, no host running, and the
;; reply a service's history read comes to over it.

;;; Code:

(require 'romacs-agent-service)

(defun romacs-agent-test-ring (answer)
  "A `romacs-agent--request-ring' whose host sends ANSWER's snapshot of a
query, `(:meta HASH :records LIST)', nil when it sends none."
  (lambda (_session query then)
    (let* ((snap (funcall answer query)) (left (plist-get snap :records)))
      (funcall then (and snap (list :meta (plist-get snap :meta) :next (lambda () (pop left)))))
      t)))

(defun romacs-agent-test-history-read (&rest args)
  "The reply `romacs-agent-service-history-read' of ARGS gives, at once or
once its replay is done."
  (let ((reply (apply #'romacs-agent-service-history-read args)) (deadline (+ (float-time) 10)))
    (if (not (functionp reply)) reply
      (let ((answer nil))
        (funcall reply (lambda (given) (setq answer given)))
        (while (and (not answer) (< (float-time) deadline)) (accept-process-output nil 0.01))
        answer))))

(provide 'romacs-agent-test-ring)
;;; romacs-agent-test-ring.el ends here
