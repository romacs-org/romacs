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
(require 'romacs-mcp)

(defmacro romacs-agent-draft-tests--with (&rest body)
  "BODY for a chat typed in, then for one with a floating composer.
`open' makes the chat of session \"D\", kept in `dir'; `draft' is what it
holds, `type' adds to it, `kept' reads its file and `later' runs the
timers left, those they leave too; `floating' says which."
  (declare (indent 0))
  `(dolist (floating '(nil t))
     (let* ((dir (make-temp-file "romacs-draft-" t))
            (romacs-agent-log--chats (make-hash-table :test #'equal))
            (session (romacs-agent--make :id "D" :dir dir :harness 'claude :state 'idle :title "Draft"))
            (romacs-agent-log--drafts (make-hash-table :test #'equal))
            (romacs-agent-log--drafts-writing nil) (romacs-agent-log--drafts-sending nil)
            (timers nil))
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
                    (later () (while timers
                                (let ((timer (car (last timers))))
                                  (setq timers (butlast timers))
                                  (apply (nth 1 timer) (nth 2 timer)))))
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
           (image (lambda (text at)
                    (romacs-agent-log-desktop-restore nil nil (list :session "D" :draft text :at at))))
           (restore (lambda (text at)
                      (let ((chat (funcall image text at)))
                        (prog1 (draft chat)
                          (cl-letf (((symbol-function 'romacs-agent-log--draft-hold) #'cons))
                            (kill-buffer chat))
                          (setq timers nil))))))
      (should (equal (funcall restore "image" 1000.0) "image"))
      (should (equal (funcall restore "image" nil) "image"))
      (romacs--agent-draft-write file "file" 2000.0)
      (should (equal (funcall restore "image" 1000.0) "file"))
      (should (equal (funcall restore "image" 3000.0) "image"))
      (should (equal (funcall restore "" 3000.0) ""))
      ;; A chat open already is told the same, once.
      (let ((chat (open)))
        (should (equal (draft chat) "file"))
        (dolist (case '(("image" 1000.0 "file") ("file" 3000.0 "file") ("image" 3000.0 "image")))
          (funcall image (nth 0 case) (nth 1 case))
          (should (equal (draft chat) (nth 2 case))))
        ;; What was typed in it since stays.
        (type chat "!")
        (funcall image "more" 3000.0)
        (should (equal (draft chat) "image!more"))
        (with-current-buffer chat (romacs-agent-log--sent))
        (later)
        (funcall image "image" 3000.0)
        (should (equal (draft chat) ""))))))

(ert-deftest romacs-agent-draft-given-up-is-not-in-an-older-image-either ()
  ;; Never saved: only the image has it.
  (dolist (give-up '(sent discarded))
    (romacs-agent-draft-tests--with
      (let* ((chat (open)) (image (progn (type chat "words") (with-current-buffer chat (romacs-agent-log--desktop-save nil)))))
        (should (equal (plist-get image :draft) "words"))
        (if (eq give-up 'sent) (with-current-buffer chat (romacs-agent-log--sent))
          (let ((noninteractive nil) (this-command 'kill-buffer))
            (cl-letf (((symbol-function 'y-or-n-p) #'always)) (kill-buffer chat))))
        (later)
        (should (equal (kept) ""))
        (when (buffer-live-p chat) (kill-buffer chat))
        (should (equal (draft (romacs-agent-log-desktop-restore nil nil image)) ""))))))

(ert-deftest romacs-agent-draft-outlives-a-composer-that-goes-alone ()
  (dolist (go (list #'kill-buffer (lambda (composer) (with-current-buffer composer (text-mode)))))
    (dolist (saved '(nil t))
      (romacs-agent-draft-tests--with
        (when floating
          (let ((chat (open)))
            (type chat "words")
            (when saved (later))
            (funcall go (buffer-local-value 'romacs-agent-log--composer chat))
            (later)
            (should (equal (kept) "words"))
            (should (equal (draft chat) "words"))
            (type chat " more")
            (later)
            (should (equal (kept) "words more"))))))))

(ert-deftest romacs-agent-draft-of-a-composer-gone-is-the-chat-s-at-once ()
  (dolist (then '(close sent typed))
    (romacs-agent-draft-tests--with
      (when floating
        (let ((chat (open)))
          (type chat "words")
          (kill-buffer (buffer-local-value 'romacs-agent-log--composer chat))
          ;; Before its composer is made again.
          (pcase then
            ('close (kill-buffer chat) (setq chat (open)))
            ('sent (with-current-buffer chat (romacs-agent-log--sent)))
            ('typed (type chat "other")))
          (later)
          (let ((want (pcase then ('close "words") ('sent "") ('typed "otherwords"))))
            (should (equal (draft chat) want))
            (should (equal (kept) want))))))))

(ert-deftest romacs-agent-draft-in-another-mode-leaves-no-composer ()
  (romacs-agent-draft-tests--with
    (when floating
      (let* ((chat (open)) (old (romacs-agent-composer-buffer chat)))
        (with-current-buffer old (text-mode))
        (should-not (romacs-agent-composer--session-of chat))
        (type chat "words")
        (should-not (eq old (buffer-local-value 'romacs-agent-log--composer chat)))
        (later)
        (should (equal (kept) "words"))
        (kill-buffer old)
        (should (equal (draft chat) "words"))))))

(ert-deftest romacs-agent-draft-a-full-disk-refused-is-tried-again ()
  (romacs-agent-draft-tests--with
    (let ((chat (open)) (tries 0) (inhibit-message t))
      (type chat "words")
      (cl-letf (((symbol-function 'romacs--agent-draft-write)
                 (lambda (&rest _) (cl-incf tries) (error "No space left"))))
        (later)
        (should (= tries 1))
        (kill-buffer chat)
        (later)
        (setq chat (open))
        (should (equal (draft chat) "words")))
      (should-not (kept))
      (kill-buffer chat)
      (later)
      (should (equal (kept) "words"))
      (should (hash-table-empty-p romacs-agent-log--drafts)))))

(ert-deftest romacs-agent-draft-of-an-image-waits-for-a-queued-message ()
  ;; The message is put back, as it was or as edited, or the chat closes.
  (dolist (then '("queued" "" close))
    (romacs-agent-draft-tests--with
      (let ((chat (open)) (item (romacs-agent-item "queued")) (noninteractive nil))
        (setf (romacs-agent-queue session) (list item))
        (with-current-buffer chat (setq romacs-agent-log-queue--editing item))
        (unless (eq then 'close) (type chat then))
        (with-current-buffer chat
          (romacs-agent-log--draft-from-image "image" 3000.0)
          (should (equal (romacs-agent-log--draft-raw) (if (stringp then) then "")))
          (should (equal (romacs-agent-log--draft-unsent) "image")))
        ;; It waits for the edit's end, never for a clock.
        (should-not (cl-find #'romacs-agent-log--draft-put-back timers :key #'cadr))
        (if (eq then 'close) (progn (kill-buffer chat) (setq chat (open)))
          (cl-letf (((symbol-function 'romacs-agent-log-queue--change) #'always)
                    ((symbol-function 'romacs-agent-log-queue--goto) #'ignore))
            (with-current-buffer chat (romacs-agent-log-queue-put-back)))
          (should-not (buffer-local-value 'romacs-agent-log-queue--editing chat)))
        (later)
        (should (equal (draft chat) "image"))
        (should (equal (kept) "image"))))))

(ert-deftest romacs-agent-draft-of-an-image-comes-after-a-message-gone ()
  ;; The message went while it was edited: its text is a draft too.
  (romacs-agent-draft-tests--with
    (let ((chat (open)))
      (with-current-buffer chat (setq romacs-agent-log-queue--editing (romacs-agent-item "gone")))
      (type chat "gone")
      (with-current-buffer chat
        (romacs-agent-log--draft-from-image " image" 3000.0)
        (should-error (romacs-agent-log-queue-put-back) :type 'user-error)
        (should-not romacs-agent-log-queue--editing))
      (should (equal (draft chat) "gone image")))))

(ert-deftest romacs-agent-draft-of-an-image-comes-though-the-redraw-fails ()
  ;; The message is back in its queue, or it went.
  (dolist (gone '(nil t))
    (romacs-agent-draft-tests--with
      (let ((chat (open)) (item (romacs-agent-item "queued")))
        (unless gone (setf (romacs-agent-queue session) (list item)))
        (with-current-buffer chat (setq romacs-agent-log-queue--editing item))
        (type chat "queued")
        (with-current-buffer chat
          (romacs-agent-log--draft-from-image " image" 3000.0)
          (cl-letf (((symbol-function 'romacs-agent-log-queue--change) #'always)
                    ((symbol-function 'romacs-agent-log--separator) (lambda (&rest _) (error "No redraw"))))
            (should (equal (should-error (romacs-agent-log-queue-put-back)) '(error "No redraw"))))
          (should-not romacs-agent-log-queue--editing)
          (should-not romacs-agent-log--draft-loose))
        (should (equal (draft chat) (if gone "queued image" " image")))))))

(ert-deftest romacs-agent-draft-a-directory-out-of-reach-is-tried-again ()
  (skip-unless (/= (user-uid) 0))
  (romacs-agent-draft-tests--with
    (let ((chat (open)) (inhibit-message t))
      (setq dir (expand-file-name "in" dir))
      (make-directory dir)
      (setf (romacs-agent-dir session) dir)
      (type chat "words")
      (unwind-protect
          (progn (set-file-modes (file-name-directory dir) 0)
                 (later)
                 (should-not (hash-table-empty-p romacs-agent-log--drafts)))
        (set-file-modes (file-name-directory dir) #o700))
      (kill-buffer chat)
      (later)
      (should (equal (kept) "words"))
      ;; Its session deleted, there is nothing to keep it in.
      (setq chat (open))
      (type chat " more")
      (delete-directory dir t)
      (later)
      (should (hash-table-empty-p romacs-agent-log--drafts))
      (setq dir (file-name-directory dir)))))

(ert-deftest romacs-agent-draft-of-a-chat-opened-again-at-once ()
  (romacs-agent-draft-tests--with
    (let ((chat (open)))
      (type chat "old")
      (later)
      (type chat " new")
      (kill-buffer chat)
      (should (equal (kept) "old"))
      (setq chat (open))
      (should (equal (draft chat) "old new"))
      (later)
      (should (equal (kept) "old new")))))

(ert-deftest romacs-agent-draft-accepted-after-its-chat-closed ()
  (romacs-agent-draft-tests--with
    (let ((send (lambda (chat)
                  (let ((answer nil))
                    (cl-letf (((symbol-function 'romacs-agent-log--act)
                               (lambda (act &optional intent then)
                                 (when (eq act #'romacs-agent-log-source-submit)
                                   (setq answer (lambda (status)
                                                  (funcall then (list :status status
                                                                      :draft-id (plist-get intent :draft-id)))))))))
                      (with-current-buffer chat (romacs-agent-log--submit 'send)))
                    answer)))
          (chat nil) (answer nil))
      (setq chat (open))
      (type chat "refused")
      (setq answer (funcall send chat))
      (kill-buffer chat)
      (funcall answer 'refused)
      (later)
      (should (equal (kept) "refused"))
      (setq answer (funcall send (setq chat (open))))
      (kill-buffer chat)
      (later)
      (funcall answer 'accepted)
      (later)
      (should (equal (kept) ""))
      ;; Opened again before the answer, and edited there or not.
      (dolist (edit '("" " more"))
        (type (setq chat (open)) "words")
        (setq answer (funcall send chat))
        (kill-buffer chat)
        (setq chat (open))
        (type chat edit)
        (funcall answer 'accepted)
        (later)
        (should (equal (draft chat) (if (equal edit "") "" "words more")))
        (should (equal (kept) (draft chat)))
        (kill-buffer chat)))))

(ert-deftest romacs-agent-draft-an-agent-closes-without-a-question ()
  (romacs-agent-draft-tests--with
    (let ((noninteractive nil) (this-command 'some-command) (romacs-mcp-serving t) (chat (open)))
      (type chat "words")
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) (ert-fail "Asked"))))
        (should (kill-buffer chat)))
      (later)
      (should (equal (kept) "words")))))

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
        ;; Edited, that prompt is the user's too: neither is lost.
        (should (equal (romacs-agent-log--draft-unsent) "mine\n\nolder prompt!")))
      (later)
      (should (equal (kept) "mine\n\nolder prompt!")))))

(ert-deftest romacs-agent-draft-keeps-no-secret-on-disk ()
  (romacs-agent-draft-tests--with
    (let ((chat (open)) (answer nil))
      (type chat (concat "log in with " (propertize "hunter2" 'romacs-secret t)))
      (later)
      (should (equal (kept) "log in with *******"))
      (should (equal (draft chat) "log in with hunter2"))
      ;; Sent and closed before the answer: the starred one kept goes too.
      (cl-letf (((symbol-function 'romacs-agent-log--act)
                 (lambda (act &optional intent then)
                   (when (eq act #'romacs-agent-log-source-submit)
                     (should (equal (plist-get intent :text) "log in with hunter2"))
                     (setq answer (lambda () (funcall then (list :status 'accepted :draft-id (plist-get intent :draft-id)))))))))
        (with-current-buffer chat (romacs-agent-log--submit 'send)))
      (kill-buffer chat)
      (later)
      (should (equal (kept) "log in with *******"))
      (funcall answer)
      (later)
      (should (equal (kept) "")))))

(ert-deftest romacs-agent-draft-of-another-secret-is-not-the-one-sent ()
  ;; The stars of two secrets of one length are the same: a late answer
  ;; for one gives up no draft with the other, in a chat or closed again.
  (dolist (closed '(nil t))
    (romacs-agent-draft-tests--with
      (let ((chat (open)) (answer nil))
        (type chat (concat "draft " (propertize "first" 'romacs-secret t)))
        (later)
        (cl-letf (((symbol-function 'romacs-agent-log--act)
                   (lambda (act &optional intent then)
                     (when (eq act #'romacs-agent-log-source-submit)
                       (setq answer (lambda () (funcall then (list :status 'accepted :draft-id (plist-get intent :draft-id)))))))))
          (with-current-buffer chat (romacs-agent-log--submit 'send)))
        (kill-buffer chat)
        (later)
        (setq chat (open))
        (with-current-buffer chat
          (romacs-agent-log--edit-draft (lambda () (delete-region (- (point-max) 5) (point-max)))))
        (type chat (propertize "other" 'romacs-secret t))
        (if closed (kill-buffer chat) (later))
        (funcall answer)
        (later)
        (should (equal (kept) "draft *****"))
        (unless closed (should (equal (draft chat) "draft other")))))))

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
