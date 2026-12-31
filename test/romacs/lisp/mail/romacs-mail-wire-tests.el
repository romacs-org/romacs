;;; romacs-mail-wire-tests.el --- A failure in a mail callback fails its test  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Mail goes on when a callback fails, as it should.  These hold the wire of
;; romacs-mail-wire-test-support.el to failing the test all the same, on each
;; way Mail calls one, and to leaving the session it runs in as it was.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-mail)
(require 'romacs-mail-search)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-wire-test-support))

(defun romacs-mail-wire-tests--outcome (body)
  "What ERT says of a test that calls BODY with a new wire: the form that
failed, or `passed'."
  ;; Entered here too, so that in a session in use it is this test that is
  ;; refused, not the one it runs.
  (romacs-mail-test-buffers--excursion
    (let ((result (cl-letf (((symbol-function 'romacs-layer-notify) #'ignore))
                    (ert-run-test (make-ert-test :name 'romacs-mail-wire-inner
                                                 :body (lambda () (romacs-mail-wire-test--run nil body)))))))
      (if (ert-test-passed-p result) 'passed
        (should (ert-test-failed-p result))
        (caadr (ert-test-result-with-condition-condition result))))))

(defun romacs-mail-wire-tests--fail (&rest _)
  "Fail, as a callback."
  (should nil))

(defun romacs-mail-wire-tests--drop (wire)
  "Have WIRE's process end, and Mail see that."
  (delete-process (romacs-agent-rpc-process (romacs-mail--conn-rpc (romacs-mail-wire-test-conn wire))))
  (with-timeout (3) (while romacs-mail--conn (accept-process-output nil 0.01)))
  (should-not romacs-mail--conn))

(ert-deftest romacs-mail-wire-a-should-in-a-reply-fails-the-test ()
  (should (equal '(should nil)
                 (romacs-mail-wire-tests--outcome
                  (lambda (wire)
                    (romacs-mail-wire-test--greet wire)
                    (romacs-mail-request "status" nil #'romacs-mail-wire-tests--fail)))))
  (should (eq 'passed
              (romacs-mail-wire-tests--outcome
               (lambda (wire)
                 (romacs-mail-wire-test--greet wire)
                 (romacs-mail-request "status" nil (lambda (result err) (should result) (should-not err))))))))

(ert-deftest romacs-mail-wire-a-should-as-the-daemon-drops-fails-the-test ()
  "For a request it had, and for one that was still queued."
  (dolist (sent '(t nil))
    (let ((kind nil))
      (should (equal '(should nil)
                     (romacs-mail-wire-tests--outcome
                      (lambda (wire)
                        (when sent (romacs-mail-wire-test--greet wire))
                        (setf (romacs-mail-wire-test-holding wire) t)
                        (romacs-mail-request "search" nil
                                             (lambda (_ err) (setq kind (romacs-mail-error-kind err)) (should nil)))
                        (should-not kind)
                        (romacs-mail-wire-tests--drop wire)))))
      (should (equal kind (if sent "disconnected" "unavailable"))))))

(ert-deftest romacs-mail-wire-a-should-in-a-withdrawal-fails-the-test ()
  "Though the test ends before the timer that calls it."
  (let ((kind nil))
    (should (equal '(should nil)
                   (romacs-mail-wire-tests--outcome
                    (lambda (wire)
                      (romacs-mail-wire-test--greet wire)
                      (romacs-mail-request "send" nil
                                           (lambda (_ err) (setq kind (romacs-mail-error-kind err)) (should nil))
                                           #'ignore)
                      (should-not kind)))))
    (should (equal kind "withdrawn"))))

(ert-deftest romacs-mail-wire-a-test-s-own-failure-is-the-one-told ()
  (should (equal '(should (eq 'its 'own))
                 (romacs-mail-wire-tests--outcome
                  (lambda (wire)
                    (romacs-mail-wire-test--greet wire)
                    (romacs-mail-request "status" nil #'romacs-mail-wire-tests--fail)
                    (should (eq 'its 'own)))))))

(ert-deftest romacs-mail-wire-admission-is-asked-as-the-queue-is-sent ()
  "What is not admitted is not sent, and keeps nothing behind it."
  (let ((events nil))
    (romacs-mail-wire-test--run
     nil
     (lambda (wire)
       (cl-flet ((ask (method admitted)
                   (romacs-mail-request method nil
                                        (lambda (_ err) (push (list method (or (romacs-mail-error-kind err) 'answered)) events))
                                        (lambda () (push (list method 'asked) events) admitted))))
         (ask "status" t)
         (ask "send" nil)
         (ask "sync" t)
         (should-not events)
         (romacs-mail-wire-test--greet wire)
         (should (equal '("client" "configure" "status" "sync")
                        (reverse (mapcar #'car (romacs-mail-wire-test-sent wire)))))
         ;; Nor when nothing is queued.
         (ask "send" nil)
         (should (= 4 (length (romacs-mail-wire-test-sent wire)))))))
    (should (equal '(("status" asked) ("status" answered) ("send" asked) ("sync" asked) ("sync" answered)
                     ("send" asked) ("send" "withdrawn") ("send" "withdrawn"))
                   (reverse events)))))

(ert-deftest romacs-mail-wire-answers-come-in-the-order-of-what-was-asked ()
  "The first ones once they are let go; held searches when the test says."
  (let ((came nil))
    (romacs-mail-wire-test--run
     nil
     (lambda (wire)
       (cl-flet ((ask (method &optional query)
                   (romacs-mail-request method (romacs-agent-rpc-object "query" query)
                                        (lambda (result err)
                                          (should-not err)
                                          (push (if query (gethash "args" result) method) came)))))
         (romacs-mail-wire-test--greet wire)
         (setf (romacs-mail-wire-test-deferring wire) t (romacs-mail-wire-test-holding wire) t)
         (let ((first (ask "search" "subject:one")) (second (ask "search" "subject:two")))
           (ask "status")
           (ask "cancel")
           (ask "sync")
           (should (equal '("cancel") came))
           (romacs-mail-wire-test--deliver wire)
           (should (equal '("sync" "status" "cancel") came))
           (should (equal (list (list first "subject:one") (list second "subject:two"))
                          (mapcar (lambda (held) (list (car held) (gethash "query" (cadr held))))
                                  (romacs-mail-wire-test-held wire))))
           (romacs-mail-wire-test--answer wire 1)
           (romacs-mail-wire-test--answer wire 0)
           (should (equal '(["One"] ["Two"]) (take 2 came)))))))))

(defun romacs-mail-wire-tests--session ()
  "What a session has that a wire has its own of."
  (list timer-list timer-idle-list undo-auto-current-boundary-timer completions--background-update-timer
        romacs-mail--autostart-timer romacs-mail--conn romacs-mail-send--last-failed))

(ert-deftest romacs-mail-wire-leaves-the-session-as-it-was ()
  "Also when a search is typed, which starts timers of the session's."
  (romacs-mail-test-buffers--excursion
    (let* ((draft (generate-new-buffer "*unsent mail*")) (view (generate-new-buffer "*Mail: open*"))
           (timer (run-at-time 600 nil #'ignore)) (idle (run-with-idle-timer 600 nil #'ignore))
           (romacs-mail--autostart-timer idle) (undo-auto-current-boundary-timer nil)
           (romacs-mail-send--last-failed (list :spool "theirs")) (before nil) (made nil))
      (unwind-protect
          (progn
            (with-current-buffer view (romacs-mail-search-mode))
            (with-current-buffer draft (insert "Unsent") (set-buffer-modified-p t))
            ;; The draft's own, without which the search starts one.
            (setq undo-auto-current-boundary-timer nil
                  before (romacs-mail-wire-tests--session))
            (romacs-mail-wire-test--with-view
             'list nil (lambda (_wire buffer _one _two)
                         (setq made buffer)
                         (should-not (memq timer timer-list))
                         (should-not romacs-mail--autostart-timer)
                         (should-not romacs-mail-send--last-failed)
                         (setq romacs-mail-send--last-failed (list :spool "its own"))
                         (condition-case nil (execute-kbd-macro (kbd "s a n n C-g")) (quit nil))))
            (should-not (buffer-live-p made))
            (should (buffer-live-p view))
            (should (equal "Unsent" (with-current-buffer draft (and (buffer-modified-p) (buffer-string)))))
            (should (equal before (romacs-mail-wire-tests--session)))
            (should (memq timer timer-list))
            (should (memq idle timer-idle-list)))
        (mapc #'cancel-timer (list timer idle))
        (with-current-buffer draft (set-buffer-modified-p nil))
        (mapc #'kill-buffer (list draft view))))))

(provide 'romacs-mail-wire-tests)
;;; romacs-mail-wire-tests.el ends here
