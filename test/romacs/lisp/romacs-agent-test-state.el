;;; romacs-agent-test-state.el --- A state directory of a test run's own -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Agents keep their sessions in `romacs-agent--state-root', below
;; XDG_STATE_HOME or the user's home, and most of what a test calls reads or
;; writes there.  A batch Romacs that loads this has a state directory of its
;; own, so that a test file run by hand reaches the user's sessions no more
;; than one run by tools/test-ert.  A session is left as it is: its agents
;; need theirs.  There a test binds one (`romacs-agent-test-with-store').

;;; Code:

(when noninteractive
  (let ((home (make-temp-file "romacs-agent-state-" t)))
    (setenv "XDG_STATE_HOME" home)
    (add-hook 'kill-emacs-hook (lambda () (delete-directory home t)))))

(provide 'romacs-agent-test-state)
;;; romacs-agent-test-state.el ends here
