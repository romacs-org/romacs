;;; romacs-agent-log-draft-keep-tests.el --- A chat's unsent draft outlives it -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A chat's draft is saved, asked about before the chat is closed, and
;; taken back, whether it is typed in the chat or in a floating composer.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent)
(require 'romacs-agent-log)

(defmacro romacs-agent-draft-tests--with (&rest body)
  "BODY for a chat typed in, then for one with a floating composer.
`open' makes the chat of session \"D\", kept in `dir'; `draft' is what it
holds, `type' adds to it, `kept' reads its file and `later' runs the
timers it left; `floating' says which."
  (declare (indent 0))
  `(dolist (floating '(nil t))
     (let* ((dir (make-temp-file "romacs-draft-" t))
            (romacs-agent-log--chats (make-hash-table :test #'equal))
            (session (romacs-agent--make :id "D" :dir dir :harness 'claude :state 'idle :title "Draft"))
            (timers nil))
       (ignore timers)
       (cl-letf* (((symbol-function 'romacs-agent-composer-active-p) (lambda () floating))
                  ((symbol-function 'romacs-agent-composer-sync-pill) #'ignore)
                  ((symbol-function 'romacs-agent-loaded) (lambda (id) (and (equal id "D") session)))
                  (arm (lambda (_delay _repeat function &rest args)
                         (let ((timer (timer-create)))
                           (push (list timer function args) timers)
                           timer)))
                  ((symbol-function 'run-with-timer) arm)
                  ((symbol-function 'run-with-idle-timer) arm)
                  ((symbol-function 'cancel-timer)
                   (lambda (timer) (setq timers (assq-delete-all timer timers)))))
         (cl-flet* ((open () (romacs-agent-log-chat session t))
                    (draft (chat) (with-current-buffer chat (romacs-agent-log--draft-raw)))
                    (type (chat text)
                      (with-current-buffer chat
                        (romacs-agent-log--edit-draft (lambda () (goto-char (point-max)) (insert text)))))
                    (later () (dolist (timer (reverse (prog1 timers (setq timers nil))))
                                (apply (nth 1 timer) (nth 2 timer))))
                    (kept () (let ((file (expand-file-name "draft.txt" dir)))
                               (and (file-exists-p file)
                                    (with-temp-buffer (insert-file-contents file) (buffer-string))))))
           (ignore #'open #'draft #'type #'later #'kept)
           (ert-info ((format "floating %s" floating))
             (unwind-protect (progn ,@body)
               (when-let* ((chat (gethash "D" romacs-agent-log--chats)) ((buffer-live-p chat)))
                 (kill-buffer chat))
               (delete-directory dir t))))))))

(ert-deftest romacs-agent-draft-is-saved-once-idle-and-taken-back ()
  (romacs-agent-draft-tests--with
    (let ((chat (open)))
      ;; Nothing is written for a chat only opened.
      (later)
      (should-not (kept))
      (type chat "λέξη ")
      (type chat "two\n")
      (should (= (length timers) 1))
      (should-not (kept))
      (later)
      (should (equal (kept) "λέξη two\n"))
      ;; Killed by a program just after an edit.
      (type chat "three")
      (kill-buffer chat)
      (later)
      (should (equal (kept) "λέξη two\nthree"))
      (setq chat (open))
      (should (equal (draft chat) "λέξη two\nthree"))
      ;; Sent, it is none, at once.
      (with-current-buffer chat (romacs-agent-log--sent))
      (later)
      (should (equal (kept) ""))
      (kill-buffer chat)
      (should (equal (draft (open)) "")))))

(ert-deftest romacs-agent-draft-asks-before-the-user-closes-it ()
  (romacs-agent-draft-tests--with
    (let ((noninteractive nil) (this-command 'kill-buffer) (asked 0) (answer nil) (chat (open)))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) (cl-incf asked) answer)))
        (type chat "words")
        (later)
        (should (equal (kept) "words"))
        (should-not (kill-buffer chat))
        (should (= asked 1))
        (should (equal (draft chat) "words"))
        ;; Its composer alone is the draft's end too.
        (when floating
          (let ((composer (buffer-local-value 'romacs-agent-log--composer chat)))
            (should-not (kill-buffer composer))
            (setq answer t)
            (should (kill-buffer composer))
            (should (equal (draft chat) ""))
            (later)
            (should (equal (kept) ""))
            (type chat "words")))
        (later)
        (setq asked 0 answer t)
        (should (kill-buffer chat))
        (should (= asked 1))
        (later)
        (should (equal (kept) ""))
        ;; None, blank or a program's: not asked.
        (setq answer nil chat (open))
        (type chat " \n")
        (should (kill-buffer chat))
        (setq chat (open) this-command nil)
        (type chat "more")
        (should (kill-buffer chat))
        (should (= asked 1))))))

(ert-deftest romacs-agent-draft-the-newer-of-image-and-file-comes-back ()
  (romacs-agent-draft-tests--with
    (let* ((file (expand-file-name "draft.txt" dir))
           (restore (lambda (text at)
                      (let ((chat (romacs-agent-log-desktop-restore nil nil (list :session "D" :draft text :at at))))
                        (prog1 (draft chat) (kill-buffer chat) (setq timers nil))))))
      (should (equal (funcall restore "image" 1000.0) "image"))
      (should (equal (funcall restore "image" nil) "image"))
      (romacs--agent-draft-write file "file")
      (set-file-times file (seconds-to-time 2000))
      (should (equal (funcall restore "image" 1000.0) "file"))
      (should (equal (funcall restore "image" 3000.0) "image"))
      (should (equal (funcall restore "" 3000.0) ""))
      ;; Sent after the image was taken.
      (romacs--agent-draft-write file "")
      (set-file-times file (seconds-to-time 2000))
      (should (equal (funcall restore "image" 1000.0) "")))))

(ert-deftest romacs-agent-draft-is-not-what-the-composer-only-shows ()
  (romacs-agent-draft-tests--with
    (let ((chat (open)))
      (type chat "mine")
      (with-current-buffer chat
        (setq romacs-agent-log--prompts '("older prompt"))
        (cl-letf (((symbol-function 'romacs-agent-composer-open) #'ignore))
          (romacs-agent-log-history-previous))
        (should (equal (romacs-agent-log--draft-raw) "older prompt"))
        (should (equal (romacs-agent-log--draft-unsent) "mine")))
      (type chat "!")
      (with-current-buffer chat
        (should (equal (romacs-agent-log--draft-unsent) "older prompt!"))))))

(ert-deftest romacs-agent-draft-of-a-deleted-session-is-dropped-quietly ()
  (romacs-agent-draft-tests--with
    (let ((chat (open)) (said nil))
      (type chat "words")
      (delete-directory dir t)
      (cl-letf (((symbol-function 'message) (lambda (&rest args) (push args said))))
        (later))
      (should-not said)
      (should-not (file-exists-p dir))
      (make-directory dir))))

(provide 'romacs-agent-log-draft-keep-tests)
;;; romacs-agent-log-draft-keep-tests.el ends here
