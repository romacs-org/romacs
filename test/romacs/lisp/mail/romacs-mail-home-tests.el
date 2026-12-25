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

(provide 'romacs-mail-home-tests)
;;; romacs-mail-home-tests.el ends here
