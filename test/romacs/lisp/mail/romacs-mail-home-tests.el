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
      (should (romacs-mail-home--find-span 'romacs-mail-home-work "Work"))
      (romacs-agent-rpc-close fake-peer)
      (should (romacs-mail-tests--wait (lambda () romacs-mail--reconnect-timer)))
      (should-not (romacs-mail-syncing-p))
      (should-not (string-search "syncing" (buffer-string)))
      (should-not (romacs-mail-home--find-span 'romacs-mail-home-work "Work"))
      (should (string-search "connecting" (buffer-string))))))

(ert-deftest romacs-mail-home-progress-brightens-its-mark-alone ()
  "What is heard of the index or a sync shows on that mark for a moment, and
leaves the rest of its line, the other marks and what follows as they are."
  (let* ((romacs-working--heard nil)
         (status (lambda (done)
                   (romacs-agent-rpc-object
                    "accounts" (vconcat (mapcar (lambda (name) (romacs-agent-rpc-object "name" name "state" "syncing" "error" :null "last" 1764900300))
                                                '("Work" "Home")))
                    "index" (romacs-agent-rpc-object "indexing" (romacs-agent-rpc-object "done" done "total" 200)))))
         (romacs-mail--conn (romacs-mail--conn-make :status (funcall status 50))))
    (cl-letf (((symbol-function 'romacs-animate-motion-p) #'always) ((symbol-function 'romacs-animate-seen-p) #'always)
              ((symbol-function 'run-at-time) #'ignore))
      (with-temp-buffer
        (romacs-mail-home-mode)
        (romacs-mail-home--build)
        (let ((before (buffer-string))
              (marks (mapcar (lambda (work) (romacs-mail-home--find-span 'romacs-mail-home-work work)) '(index "Work" "Home"))))
          (cl-flet ((bright () (mapcar (lambda (mark) (eq (get-text-property (car mark) 'face) 'romacs-working-news)) marks)))
            (should (equal (mapcar (lambda (mark) (- (cdr mark) (car mark))) marks) '(4 4 4)))
            (romacs-mail-home--heard "Home")
            (should (equal (bright) '(nil nil t)))
            (let ((romacs-working--news-time -1)) (romacs-working--unhear))
            (setq romacs-working--heard nil)
            (romacs-mail-home--build)
            (setf (romacs-mail--conn-status romacs-mail--conn) (funcall status 60))
            (romacs-mail-home--update-status)
            (should (equal (bright) '(t t t)))
            ;; Below the title, all but the marks' faces is what it was.
            (cl-flet ((rest-of (text)
                        (pcase-dolist (`(,start . ,end) marks) (put-text-property (1- start) (1- end) 'face nil text))
                        (substring text (1- (caar marks)))))
              (should (equal-including-properties (rest-of (buffer-string)) (rest-of before))))))))))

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

(ert-deftest romacs-mail-home-counts-take-the-last-answer-of-each-search ()
  "Two rounds are asked, and answered newest first."
  (let ((held nil) (romacs-mail-saved-searches '((:name "A" :query "tag:a") (:name "B" :query "tag:b"))))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (if (equal method "count") (progn (push (cons id (gethash "query" params)) held) nil)
            (romacs-mail-tests--default-handler method params id)))
      (save-window-excursion
        (romacs-mail)
        (should (romacs-mail-tests--wait (lambda () (= (length held) 2))))
        (romacs-mail-home-refresh)
        (should (romacs-mail-tests--wait (lambda () (= (length held) 4))))
        (let ((n 40))
          (pcase-dolist (`(,id . ,_) held)
            (romacs-agent-rpc-send fake-peer (romacs-agent-rpc-result id (romacs-agent-rpc-object "count" n)))
            (cl-decf n 10)))
        (should (romacs-mail-tests--wait (lambda () (not (romacs-mail-awaiting-p "count")))))
        (should (equal '(30 40) (mapcar (lambda (query) (gethash query romacs-mail-home--counts)) '("tag:a" "tag:b"))))))))

(defun romacs-mail-home-tests--show (buffer)
  "Show BUFFER in the selected window, as redisplay notices it."
  (set-window-buffer (selected-window) buffer)
  (romacs--run-window-change-functions))

(ert-deftest romacs-mail-home-asks-again-once-shown-or-after-a-burst ()
  "Mail that changes while the view is covered is counted when it shows, and
several changes at once are one round of counts and tags."
  (let ((romacs-mail-saved-searches '((:name "Inbox" :query "tag:inbox") (:name "All" :query "*")))
        (changed (romacs-agent-rpc-object "threads" [1])))
    (romacs-mail-tests--with-daemon #'romacs-mail-tests--default-handler
      (cl-flet ((asked () (list (cl-count "count" fake-requests :key #'car :test #'equal)
                                (cl-count "tags" fake-requests :key #'car :test #'equal)))
                (rest-a-while () (romacs-mail-tests--wait #'ignore 0.15)))
        (save-window-excursion
          (delete-other-windows)
          (romacs-mail)
          (romacs--run-window-change-functions)
          (should (romacs-mail-tests--wait (lambda () (equal (asked) '(2 1)))))
          (let ((home (current-buffer)))
            ;; Shown, a burst.
            (dotimes (_ 3) (run-hook-with-args 'romacs-mail-changed-functions changed))
            (rest-a-while)
            (should (equal (asked) '(4 2)))
            ;; Covered, nothing; shown again, one round.
            (romacs-mail-home-tests--show (get-buffer-create "*scratch*"))
            (dotimes (_ 2) (run-hook-with-args 'romacs-mail-changed-functions changed))
            (rest-a-while)
            (should (equal (asked) '(4 2)))
            (romacs-mail-home-tests--show home)
            (rest-a-while)
            (should (equal (asked) '(6 3)))
            ;; Nothing changed.
            (romacs-mail-home-tests--show (get-buffer "*scratch*"))
            (romacs-mail-home-tests--show home)
            (rest-a-while)
            (should (equal (asked) '(6 3)))
            ;; The command asks by itself, not twice.
            (romacs-mail-home-tests--show (get-buffer "*scratch*"))
            (run-hook-with-args 'romacs-mail-changed-functions changed)
            (romacs-mail)
            (romacs--run-window-change-functions)
            (rest-a-while)
            (should (equal (asked) '(8 4)))))))))

(provide 'romacs-mail-home-tests)
;;; romacs-mail-home-tests.el ends here
