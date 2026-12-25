;;; romacs-mail-home-tests.el --- The home view follows the daemon -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; What the home view asks and shows as mail changes and the daemon comes
;; and goes, with the fake daemon of romacs-mail-tests.el.

;;; Code:

(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-tests))

(defun romacs-mail-home-tests--status (state)
  "A daemon's status with one account, in STATE."
  (romacs-agent-rpc-object
   "accounts" (vector (romacs-agent-rpc-object "name" "Work" "state" state "error" :null "last" 1764900300))
   "index" (romacs-agent-rpc-object "messages" 6 "threads" 3 "indexing" :null)))

(ert-deftest romacs-mail-home-shows-no-sync-of-a-daemon-that-left ()
  (romacs-mail-tests--with-daemon
      (lambda (method params id)
        (if (equal method "status") (romacs-agent-rpc-result id (romacs-mail-home-tests--status "syncing"))
          (romacs-mail-tests--default-handler method params id)))
    (save-window-excursion
      (romacs-mail)
      (should (romacs-mail-tests--wait (lambda () (string-search "syncing" (buffer-string)))))
      (let ((work (list 'romacs-mail-home (current-buffer) "Work")))
        (should (romacs-working--element work))
        (romacs-agent-rpc-close fake-peer)
        (should (romacs-mail-tests--wait (lambda () romacs-mail--reconnect-timer)))
        (should-not (romacs-mail-syncing-p))
        (should-not (string-search "syncing" (buffer-string)))
        (should-not (romacs-working--element work))
        (should (string-search "connecting" (buffer-string)))))))

(ert-deftest romacs-mail-home-status-step ()
  (let ((idle '(("Work" . "idle"))) (syncing '(("Work" . "syncing"))) (two '(("Work" . "idle") ("Home" . "idle"))))
    (pcase-dolist (`(,was ,is ,step)
                   `(((built . ,idle) (built . ,idle) nil)
                     ((built . ,idle) (built . ,syncing) rebuild)
                     ((built . ,idle) (built . ,two) rebuild)
                     ((nil . ,idle) (built . ,idle) nil)
                     ((built . ,idle) (0 . ,idle) rebuild)
                     ((50 . ,idle) (50 . ,idle) nil)
                     ((50 . ,idle) (60 . ,idle) advance)
                     ((50 . ,idle) (60 . ,syncing) rebuild)
                     ((60 . ,idle) (built . ,idle) recount)
                     ;; The daemon left: to count would start another at once.
                     ((60 . ,idle) (nil . ,idle) rebuild)))
      (ert-info ((format "%S to %S" was is))
        (should (eq step (romacs-mail-home--status-step was is)))))))

(provide 'romacs-mail-home-tests)
;;; romacs-mail-home-tests.el ends here
