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
        (later)
        (should (equal (kept) " \n"))
        (setq chat (open) this-command nil)
        (should (equal (draft chat) " \n"))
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
          (let ((want (pcase then ('close "words") ('sent "") ('typed "wordsother"))))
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
      (should (equal (draft chat) "gone\n\n image")))))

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
        (should (equal (draft chat) (if gone "queued\n\n image" " image")))))))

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

(ert-deftest romacs-agent-draft-table-of-late-acceptance-after-reopen ()
  ;; Retain a reopened recall, including any edits, but remove the accepted
  ;; draft from behind it.  Recreating a composer also leaves nothing to send.
  (pcase-dolist (`(,action ,visible)
                 '((none "") (composer-gone "") (composer-remade "") (m-p "old") (m-p-edited "old!")))
    (ert-info ((format "%s" action))
      (romacs-agent-draft-tests--with
        (let ((chat (open)) (answer nil) (sent nil))
          (cl-letf (((symbol-function 'romacs-agent-composer-open) #'ignore)
                    ((symbol-function 'romacs-agent-composer-hide) #'ignore)
                    ((symbol-function 'romacs-agent-log--act)
                     (lambda (act &optional intent then)
                       (when (eq act #'romacs-agent-log-source-submit)
                         (push (plist-get intent :text) sent)
                         (setq answer (lambda ()
                                        (funcall then (list :status 'accepted :draft-id (plist-get intent :draft-id)))))))))
            (type chat "mine")
            (with-current-buffer chat (romacs-agent-log--submit 'send))
            (kill-buffer chat)
            (later)
            (setq chat (open))
            (pcase action
              ((or 'composer-gone 'composer-remade)
               (when floating
                 (kill-buffer (buffer-local-value 'romacs-agent-log--composer chat))
                 (when (eq action 'composer-remade) (later))))
              ((or 'm-p 'm-p-edited)
               (with-current-buffer chat
                 (setq romacs-agent-log--prompts '("old"))
                 (romacs-agent-log-history-previous))
               (when (eq action 'm-p-edited) (type chat "!"))))
            (funcall answer)
            (later)
            (should (equal (draft chat) visible))
            (should (equal (kept) (if (eq action 'm-p-edited) "old!" "")))
            (with-current-buffer chat
              (when romacs-agent-log--recalled (romacs-agent-log-history-next))
              (romacs-agent-log--submit 'send))
            (later)
            (should (equal sent '("mine")))
            (should (equal (draft chat) ""))
            (should (equal (kept) ""))))))))

(ert-deftest romacs-agent-draft-table-of-late-acceptance-during-queue-edit ()
  (pcase-dolist (`(,origin ,edit ,sent ,saved ,rest)
                 '((recalled "" "old!" "mine" "mine") (recalled "?" "old!" "queued?\n\nmine" "mine")
                   (own "" "mine" "" "") (own "?" "mine" "queued?" "")))
    (ert-info ((format "%s, queue edit %S" origin edit))
      (romacs-agent-draft-tests--with
        (let* ((process-environment (cons (concat "XDG_STATE_HOME=" dir) process-environment))
               (item (romacs-agent-item "queued" :id "item" :position 0 :kept t :user t))
               (chat (open)) (answer nil) (submissions nil)
               (queued (concat "queued" edit)))
          (unwind-protect
              (cl-letf (((symbol-function 'romacs-agent-composer-open) #'ignore)
                        ((symbol-function 'romacs-agent-composer-hide) #'ignore)
                        ((symbol-function 'romacs-agent--dispatch-soon) #'ignore)
                        ((symbol-function 'romacs-agent-log--act)
                         (lambda (act &optional intent then)
                           (when (eq act #'romacs-agent-log-source-submit)
                             (push (plist-get intent :text) submissions)
                             (setq answer (lambda ()
                                            (funcall then (list :status 'accepted :draft-id (plist-get intent :draft-id)))))))))
                (should (eq (car (romacs-agent-store-queued-put "D" item)) 'ok))
                (setf (romacs-agent-queue session) (list item))
                (type chat "mine")
                (when (eq origin 'recalled)
                  (with-current-buffer chat
                    (setq romacs-agent-log--prompts '("old"))
                    (romacs-agent-log-history-previous))
                  (type chat "!"))
                (with-current-buffer chat
                  (romacs-agent-log--submit 'send)
                  (romacs-agent-log-queue-edit)
                  (should-not romacs-agent-log-queue--editing))
                (kill-buffer chat)
                (later)
                (setq chat (open))
                (with-current-buffer chat
                  (setq romacs-agent-log--prompts '("old"))
                  (romacs-agent-log-history-previous)
                  (romacs-agent-log--edit-draft (lambda () (delete-region romacs-agent-log--input (point-max))))
                  (goto-char romacs-agent-log--end)
                  (romacs-agent-log-queue-next)
                  (romacs-agent-log-queue-edit))
                (type chat edit)
                (funcall answer)
                (later)
                (should (equal (mapcar #'romacs-agent-item-text (romacs-agent-store-queued "D")) '("queued")))
                (let ((visible (draft chat)) (kept-during-edit (kept)))
                  (with-current-buffer chat (romacs-agent-log--submit 'send))
                  (later)
                  (should (equal (mapcar #'romacs-agent-item-text (romacs-agent-store-queued "D")) (list queued)))
                  (should (equal visible queued))
                  (should (equal (or kept-during-edit "") saved)))
                (should (equal submissions (list sent)))
                (should (equal (mapcar #'romacs-agent-item-text (romacs-agent-queue session)) (list queued)))
                (should (equal (draft chat) rest))
                (should (equal (or (kept) "") rest)))
            (romacs-agent-store--release-owner)))))))

(ert-deftest romacs-agent-draft-sending-recall-keeps-the-unsent-draft ()
  (dolist (scenario '(accepted edited composer-gone composer-remade refused
                      closed closed-edited reopened reopened-changed closed-refused))
    (ert-info ((format "%s" scenario))
      (romacs-agent-draft-tests--with
        (let* ((chat (open)) (answer nil) (holds nil)
               (hold (symbol-function 'romacs-agent-log--draft-hold))
               (mine (concat "mine " (propertize "secret" 'romacs-secret t)))
               (remainder "mine ******\n\nloose")
               (edited (memq scenario '(edited closed-edited reopened reopened-changed closed-refused)))
               (closed (memq scenario '(closed closed-edited reopened reopened-changed closed-refused)))
               (refused (memq scenario '(refused closed-refused)))
               (prompt (if edited "old!" "old"))
               (saved-before (if edited "mine ******\n\nold!\n\nloose" remainder)))
          (cl-letf (((symbol-function 'romacs-agent-composer-open) #'ignore)
                    ((symbol-function 'romacs-agent-composer-hide) #'ignore)
                    ((symbol-function 'romacs-agent-log--draw-sent) #'ignore)
                    ((symbol-function 'romacs-agent-log--draft-hold)
                     (lambda (file text) (push text holds) (funcall hold file text)))
                    ((symbol-function 'romacs-agent-log--act)
                     (lambda (act &optional intent then)
                       (when (eq act #'romacs-agent-log-source-submit)
                         (should (equal (plist-get intent :text) prompt))
                         (setq answer (lambda ()
                                        (funcall then (list :status (if refused 'refused 'accepted)
                                                            :message "Test reply"
                                                            :draft-id (plist-get intent :draft-id)))))))))
            (type chat mine)
            (with-current-buffer chat
              (setq romacs-agent-log--prompts '("old") romacs-agent-log--draft-loose "loose")
              (romacs-agent-log-history-previous))
            (when edited (type chat "!"))
            (when (and floating (memq scenario '(composer-gone composer-remade)))
              (kill-buffer (buffer-local-value 'romacs-agent-log--composer chat))
              (when (eq scenario 'composer-remade) (later)))
            (with-current-buffer chat (romacs-agent-log--submit 'send))
            (when closed (kill-buffer chat))
            (later)
            (should (equal (kept) saved-before))
            (when (memq scenario '(reopened reopened-changed))
              (setq chat (open))
              (should (equal (draft chat) saved-before))
              (when (eq scenario 'reopened-changed) (type chat " newer")))
            (funcall answer)
            (later)
            (should-not (member "" holds))
            (unless closed
              (with-current-buffer chat
                (if refused
                    (progn (should (equal (romacs-agent-log--draft-raw) prompt))
                           (should romacs-agent-log--draft-id)
                           (romacs-agent-log-history-next)
                           (should (equal (romacs-agent-log--draft-text) mine)))
                  (should-not romacs-agent-log--draft-id)
                  (should-not romacs-agent-log--recalled)
                  (should (equal (romacs-agent-log--draft-raw) "mine secret\n\nloose")))
                (should (get-text-property 5 'romacs-secret (romacs-agent-log--draft-text)))))
            (let ((expected (cond (refused saved-before)
                                  ((eq scenario 'reopened-changed) (concat saved-before " newer"))
                                  (t remainder))))
              (should (equal (kept) expected))
              (when (buffer-live-p chat) (kill-buffer chat))
              (later)
              (should (equal (draft (open)) expected)))))))))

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

;;; A queued message in the composer to edit

(defmacro romacs-agent-draft-tests--editing (&rest body)
  "BODY for a chat whose queued message, \"queued\", is taken into its
composer to edit by the command that does it.  `chat' is the chat and
`item' the message; `lose' has a floating composer go alone and come
back, and `put-back' ends the edit as RET does."
  (declare (indent 0))
  `(romacs-agent-draft-tests--with
     (let ((chat (open)) (item (romacs-agent-item "queued" :user t)))
       (setf (romacs-agent-queue session) (list item))
       (cl-letf (((symbol-function 'romacs-agent-composer-open) #'ignore)
                 ((symbol-function 'romacs-agent-composer-hide) #'ignore)
                 ((symbol-function 'romacs-agent-store-queued-update) #'ignore)
                 ((symbol-function 'romacs-agent--dispatch-soon) #'ignore)
                 ((symbol-function 'romacs-agent-log-queue--target) (lambda () item)))
         (cl-flet ((lose () (when floating (kill-buffer (buffer-local-value 'romacs-agent-log--composer chat))) (later))
                   (put-back () (with-current-buffer chat (romacs-agent-log-queue-put-back))))
           (ignore #'lose #'put-back)
           (with-current-buffer chat (romacs-agent-log-queue-edit))
           ,@body)))))

(ert-deftest romacs-agent-draft-edited-queued-message-outlives-its-composer ()
  (romacs-agent-draft-tests--editing
    (type chat ", edited")
    (lose)
    ;; Still the edit of that message, which waits as it was.
    (should (equal (draft chat) "queued, edited"))
    (should (eq (buffer-local-value 'romacs-agent-log-queue--editing chat) item))
    (should (eq (romacs-agent-item-held item) t))
    (should (equal (romacs-agent-item-text item) "queued"))
    (should (equal (kept) "queued, edited"))
    (lose)
    (should (equal (draft chat) "queued, edited"))
    ;; Put back, it is there once, and no draft beside it.
    (put-back)
    (should (equal (draft chat) ""))
    (should (equal (romacs-agent-queue session) (list item)))
    (should (equal (romacs-agent-item-text item) "queued, edited"))
    (should-not (romacs-agent-item-held item))
    (later)
    (should (equal (kept) ""))))

(ert-deftest romacs-agent-draft-edited-queued-message-put-back-before-its-composer-is-again ()
  (dolist (typed '(", edited" ""))
    (romacs-agent-draft-tests--editing
      (type chat typed)
      (when floating (kill-buffer (buffer-local-value 'romacs-agent-log--composer chat)))
      (put-back)
      (later)
      (should (equal (draft chat) ""))
      (should (equal (or (kept) "") ""))
      (should (equal (romacs-agent-item-text item) (concat "queued" typed)))
      (should-not (romacs-agent-item-held item)))))

(ert-deftest romacs-agent-draft-unedited-queued-message-is-none ()
  ;; As it is, but for a newline put-back trims, or behind a prompt M-p shows.
  (dolist (how '("" "\n" recalled))
    (romacs-agent-draft-tests--editing
      (if (stringp how) (type chat how)
        (with-current-buffer chat
          (setq romacs-agent-log--prompts '("older prompt"))
          (romacs-agent-log-history-previous)))
      (let ((noninteractive nil) (this-command 'kill-buffer))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) (ert-fail "Asked")))) (lose)))
      (should (equal (string-trim (draft chat)) (if (stringp how) "queued" "older prompt")))
      (should (eq (buffer-local-value 'romacs-agent-log-queue--editing chat) item))
      (should (member (kept) '(nil "")))
      (kill-buffer chat)
      (should-not (romacs-agent-item-held item))
      (later)
      (should (equal (draft (open)) ""))
      (should (equal (romacs-agent-queue session) (list item))))))

(ert-deftest romacs-agent-draft-edited-queued-message-outlives-its-chat ()
  ;; Closed, also before its composer is made again, or restarted.
  (dolist (go '(close close-in-between restart))
    (romacs-agent-draft-tests--editing
      (type chat ", edited")
      (let ((image (with-current-buffer chat (romacs-agent-log--desktop-save nil))))
        (should (equal (plist-get image :draft) "queued, edited"))
        (when (and floating (eq go 'close-in-between)) (kill-buffer (buffer-local-value 'romacs-agent-log--composer chat)))
        (kill-buffer chat)
        (when (eq go 'restart) (clrhash romacs-agent-log--drafts))
        (later)
        (setq chat (if (eq go 'restart) (romacs-agent-log-desktop-restore nil nil image) (open)))
        ;; Beside the message, let go as it was.
        (should (equal (draft chat) "queued, edited"))
        (should-not (buffer-local-value 'romacs-agent-log-queue--editing chat))
        (should (equal (romacs-agent-item-text item) "queued"))
        (should-not (romacs-agent-item-held item))))))

(ert-deftest romacs-agent-draft-edited-queued-message-put-back-is-not-in-an-older-image ()
  (romacs-agent-draft-tests--editing
    (type chat ", edited")
    (let ((image (with-current-buffer chat (romacs-agent-log--desktop-save nil))))
      (put-back)
      (kill-buffer chat)
      (later)
      (should (equal (draft (romacs-agent-log-desktop-restore nil nil image)) "")))))

(ert-deftest romacs-agent-draft-edited-queued-message-discarded-stays-so ()
  ;; Also one behind an earlier prompt.
  (dolist (how '(edited recalled))
    (romacs-agent-draft-tests--editing
      (when floating
        (type chat ", edited")
        (with-current-buffer chat
          (pcase how
            ('recalled (setq romacs-agent-log--prompts '("older prompt"))
                       (romacs-agent-log-history-previous))
            ('waiting (romacs-agent-log--draft-from-image "image" (+ (float-time) 1000)))))
        (let ((noninteractive nil) (this-command 'kill-buffer) (asked 0))
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) (cl-incf asked) t))) (lose))
          (should (= asked 1)))
        (should (equal (draft chat) ""))
        (should (equal (with-current-buffer chat (romacs-agent-log--draft-unsent)) ""))
        (should (equal (kept) ""))
        ;; The edit ended: the message waits as it was, and can go.
        (should-not (buffer-local-value 'romacs-agent-log-queue--editing chat))
        (should-not (romacs-agent-item-held item))
        (should (equal (romacs-agent-item-text item) "queued"))
        (should (equal (romacs-agent-queue session) (list item)))))))

(ert-deftest romacs-agent-draft-edited-queued-message-is-asked-about ()
  (romacs-agent-draft-tests--editing
    (type chat ", edited")
    (let ((noninteractive nil) (this-command 'kill-buffer) (asked 0)
          (composer (if floating (buffer-local-value 'romacs-agent-log--composer chat) chat)))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) (cl-incf asked) nil)))
        (should-not (kill-buffer composer))
        (should-not (kill-buffer chat)))
      (should (= asked 2))
      (should (equal (draft chat) "queued, edited"))
      (should (eq (romacs-agent-item-held item) t))
      ;; Given up with the chat, it is gone; the message is not.
      (cl-letf (((symbol-function 'y-or-n-p) #'always)) (kill-buffer chat)))
    (later)
    (should (equal (kept) ""))
    (should (equal (draft (open)) ""))
    (should-not (romacs-agent-item-held item))
    (should (equal (romacs-agent-queue session) (list item)))))

(ert-deftest romacs-agent-draft-behind-an-earlier-prompt-is-not-doubled ()
  (romacs-agent-draft-tests--with
    (when floating
      (let ((chat (open)))
        (type chat "mine")
        (with-current-buffer chat
          (setq romacs-agent-log--prompts '("older prompt"))
          (cl-letf (((symbol-function 'romacs-agent-composer-open) #'ignore)) (romacs-agent-log-history-previous)))
        (kill-buffer (buffer-local-value 'romacs-agent-log--composer chat))
        (later)
        (should (equal (with-current-buffer chat (romacs-agent-log--draft-unsent)) "mine"))
        (should (equal (kept) "mine"))))))

(ert-deftest romacs-agent-draft-edited-queued-message-behind-an-earlier-prompt ()
  (romacs-agent-draft-tests--editing
    (type chat ", edited")
    (with-current-buffer chat
      (setq romacs-agent-log--prompts '("older prompt"))
      (romacs-agent-log-history-previous))
    (lose)
    (should (equal (kept) "queued, edited"))
    (should (equal (draft chat) "older prompt"))
    (with-current-buffer chat (romacs-agent-log-history-next))
    (should (equal (draft chat) "queued, edited"))))

(ert-deftest romacs-agent-draft-edited-queued-message-gone-is-a-draft ()
  (romacs-agent-draft-tests--editing
    (type chat ", edited")
    (setf (romacs-agent-queue session) nil)
    (lose)
    (should (equal (kept) "queued, edited"))
    (should-error (put-back) :type 'user-error)
    (should (equal (draft chat) "queued, edited"))
    (later)
    (should (equal (kept) "queued, edited"))))

(ert-deftest romacs-agent-draft-edited-queued-message-keeps-no-secret-on-disk ()
  (romacs-agent-draft-tests--editing
    (type chat (concat " " (propertize "hunter2" 'romacs-secret t)))
    (lose)
    (should (equal (kept) "queued *******"))
    (should (equal (plist-get (with-current-buffer chat (romacs-agent-log--desktop-save nil)) :draft) "queued *******"))
    (should (equal (draft chat) "queued hunter2"))))

;;; Every state of the composer, by every way out of it

(defun romacs-agent-draft-tests--state (state type)
  "Bring this chat's composer to STATE; TYPE adds to it."
  (pcase state
    ('own (funcall type "mine"))
    ('recalled (funcall type "mine") (romacs-agent-log-history-previous))
    ('recalled-blank (funcall type "    ") (romacs-agent-log-history-previous))
    ('unedited (romacs-agent-log-queue-edit))
    ('edited (romacs-agent-log-queue-edit) (funcall type "!"))
    ('edited-recalled (romacs-agent-log-queue-edit) (funcall type "!") (romacs-agent-log-history-previous))
    ;; An own draft M-p put aside, its prompt cleared, then a queue edit.
    ('aside (funcall type "mine") (romacs-agent-log-history-previous)
            (romacs-agent-log--edit-draft (lambda () (delete-region romacs-agent-log--input (point-max))))
            (romacs-agent-log-queue-edit))
    ('aside-edited (romacs-agent-draft-tests--state 'aside type) (funcall type "!"))
    ('aside-recalled (romacs-agent-draft-tests--state 'aside-edited type) (romacs-agent-log-history-previous))))

(defun romacs-agent-draft-tests--act (act)
  "Do ACT in this chat; t when it is an error of the user's."
  (condition-case nil
      (progn (pcase act
               ('ret (romacs-agent-log--submit 'send))
               ('m-p (romacs-agent-log-history-previous))
               ('m-n (romacs-agent-log-history-next))
               ('edit (romacs-agent-log-queue-edit)))
             nil)
    (user-error t)))

(defconst romacs-agent-draft-tests--table
  ;; STATE ACT COMPOSER SAVED QUEUED HELD: ACT done, also right after the
  ;; composer was killed, before it is made again, which changes nothing.
  '((own none "mine" "mine" "queued" nil)
    (own ret "" "" "queued" nil)
    (own m-p "old" "mine" "queued" nil)
    (own m-n "mine" "mine" "queued" nil)
    (own edit "mine" "mine" "queued" nil)
    (recalled none "old" "mine" "queued" nil)
    (recalled ret "mine" "mine" "queued" nil)
    (recalled m-p "older" "mine" "queued" nil)
    (recalled m-n "mine" "mine" "queued" nil)
    (recalled edit "old" "mine" "queued" nil)
    (unedited none "queued" "" "queued" t)
    (unedited ret "" "" "queued" nil)
    (unedited m-p "old" "" "queued" t)
    (unedited m-n "queued" "" "queued" t)
    (edited none "queued!" "queued!" "queued" t)
    (edited ret "" "" "queued!" nil)
    (edited m-p "old" "queued!" "queued" t)
    (edited m-n "queued!" "queued!" "queued" t)
    (edited-recalled none "old" "queued!" "queued" t)
    (edited-recalled ret "" "" "old" nil)
    (edited-recalled m-p "older" "queued!" "queued" t)
    (edited-recalled m-n "queued!" "queued!" "queued" t)
    (aside none "queued" "mine" "queued" t)
    (aside ret "mine" "mine" "queued" nil)
    (aside m-p "old" "mine" "queued" t)
    (aside-edited none "queued!" "queued!\n\nmine" "queued" t)
    (aside-edited ret "mine" "mine" "queued!" nil)
    (aside-edited m-p "old" "queued!\n\nmine" "queued" t)
    (aside-recalled ret "mine" "mine" "old" nil)
    (aside-recalled m-n "queued!" "queued!\n\nmine" "queued" t)))

(defmacro romacs-agent-draft-tests--in-state (state &rest body)
  "BODY in a chat with a queued message, its composer brought to STATE.
`check' tests what the composer, both savers and the queue hold."
  (declare (indent 1))
  `(romacs-agent-draft-tests--with
     (let ((chat (open)) (item (romacs-agent-item "queued" :user t)) (sent nil))
       (setf (romacs-agent-queue session) (list item))
       (cl-letf (((symbol-function 'romacs-agent-composer-open) #'ignore)
                 ((symbol-function 'romacs-agent-composer-hide) #'ignore)
                 ((symbol-function 'romacs-agent-store-queued-update) #'ignore)
                 ((symbol-function 'romacs-agent--dispatch-soon) #'ignore)
                 ((symbol-function 'romacs-agent-log-queue--target) (lambda () item))
                 ((symbol-function 'romacs-agent-log--draw-sent) #'ignore)
                 ((symbol-function 'romacs-agent-log--act)
                  (lambda (act &optional intent then)
                    (when (eq act #'romacs-agent-log-source-submit)
                      (push (plist-get intent :text) sent)
                      (funcall then (list :status 'accepted :draft-id (plist-get intent :draft-id)))))))
         (cl-flet ((kill-composer () (when floating (kill-buffer (buffer-local-value 'romacs-agent-log--composer chat))))
                   (check (composer saved queued held)
                     (should (equal (draft chat) composer))
                     (should (equal (plist-get (with-current-buffer chat (romacs-agent-log--desktop-save nil)) :draft) saved))
                     (should (equal (or (kept) "") saved))
                     (should (equal (romacs-agent-item-text item) queued))
                     (should (eq (romacs-agent-item-held item) held))
                     (should (equal (romacs-agent-queue session) (list item)))
                     (should (eq (buffer-local-value 'romacs-agent-log-queue--editing chat) (and held item)))))
           (ignore #'kill-composer #'check)
           (with-current-buffer chat
             (setq romacs-agent-log--prompts '("old" "older"))
             (romacs-agent-draft-tests--state ,state (lambda (text) (type chat text))))
           ,@body)))))

(ert-deftest romacs-agent-draft-table ()
  (pcase-dolist (`(,state ,act ,composer ,saved ,queued ,held) romacs-agent-draft-tests--table)
    ;; The composer kept, killed and made again, or killed just before ACT.
    (dolist (killed '(nil again just))
      (ert-info ((format "%s %s, killed %s" state act killed))
        (romacs-agent-draft-tests--in-state state
          (when killed (kill-composer))
          (when (eq killed 'again) (later))
          (with-current-buffer chat (romacs-agent-draft-tests--act act))
          (later)
          (check composer saved queued held)
          (should (equal sent (and (eq act 'ret) (pcase state ('own '("mine")) ('recalled '("old")))))))))))

(ert-deftest romacs-agent-draft-table-of-closing ()
  ;; The chat killed: by an agent what is unsent comes back, by the user it
  ;; is asked about once, and given up; the message waits as it was.
  (pcase-dolist (`(,state ,saved) '((own "mine") (recalled "mine") (recalled-blank "    ") (unedited "") (edited "queued!")
                                    (edited-recalled "queued!") (aside "mine")
                                    (aside-edited "queued!\n\nmine") (aside-recalled "queued!\n\nmine")))
    (dolist (how '(agent killed-just agent-both user))
      (ert-info ((format "%s %s" state how))
        (romacs-agent-draft-tests--in-state state
          (when (memq how '(killed-just agent-both)) (kill-composer))
          (when (eq how 'agent-both) (later))
          (if (not (eq how 'user)) (kill-buffer chat)
            (let ((noninteractive nil) (this-command 'kill-buffer) (asked 0))
              (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) (cl-incf asked) t))) (kill-buffer chat))
              (should (= asked (if (string-blank-p saved) 0 1)))))
          (later)
          (setq chat (open))
          (let ((want (if (and (eq how 'user) (not (string-blank-p saved))) "" saved)))
            (check want want "queued" nil)))))))

(ert-deftest romacs-agent-draft-table-of-a-message-gone ()
  ;; The message under edit leaves its queue: RET says so, and all that is
  ;; unsent is in the composer, the prompt M-p showed no part of it.
  (pcase-dolist (`(,state ,want) '((unedited "queued") (edited "queued!") (edited-recalled "queued!")
                                   (aside "queued\n\nmine") (aside-edited "queued!\n\nmine")
                                   (aside-recalled "queued!\n\nmine")))
    (dolist (killed '(nil again just))
      (ert-info ((format "%s, killed %s" state killed))
        (romacs-agent-draft-tests--in-state state
          (romacs-agent--dequeue session item)
          (when killed (kill-composer))
          (when (eq killed 'again) (later))
          (with-current-buffer chat
            (should (romacs-agent-draft-tests--act 'ret))
            (should-not romacs-agent-log-queue--editing)
            (should (romacs-agent-draft-tests--act 'm-n)))
          (later)
          (should (equal (draft chat) want))
          (should (equal (kept) want))
          (should-not sent))))))

(ert-deftest romacs-agent-draft-table-of-images-restored-in-an-edit ()
  ;; An image's draft held already, whole or as a piece, comes once; any
  ;; other waits for the edit's end, however alike.
  (pcase-dolist (`(,state ,image ,saved ,after)
                 '((edited "queue" "queued!\n\nqueue" "queue")
                   (edited "queued!" "queued!" "")
                   (aside "image" "mine\n\nimage" "mine\n\nimage")
                   (aside-edited "image" "queued!\n\nmine\n\nimage" "mine\n\nimage")
                   (aside-edited "mine" "queued!\n\nmine" "mine")
                   (aside-edited "queued!\n\nmine" "queued!\n\nmine" "mine")))
    (ert-info ((format "%s %S" state image))
      (romacs-agent-draft-tests--in-state state
        (with-current-buffer chat
          (romacs-agent-log--draft-from-image image (+ (float-time) 1000))
          (should (equal (romacs-agent-log--draft-saved) saved))
          (romacs-agent-log--edit-draft (lambda () (delete-region romacs-agent-log--input (point-max))))
          (romacs-agent-draft-tests--act 'ret))
        (later)
        (check after after "queued" nil)))))

(ert-deftest romacs-agent-draft-table-of-a-late-desktop ()
  ;; The chat is opened and a queued message edited before the desktop is
  ;; restored: the draft in it, older than the edit, comes back, whether the
  ;; edit goes on, was saved meanwhile or is over, and whatever it says.
  (pcase-dolist (`(,state ,image ,queued ,after)
                 '((unedited "before" "queued" "before")
                   (edited "before" "queued!" "before")
                   (edited "queued!" "queued!?" "queued!")
                   (aside "before" "queued" "mine\n\nbefore")))
    (dolist (saved '(nil idle desktop))
      (dolist (when '(during after))
        (ert-info ((format "%s %S, saved %s, restored %s" state image saved when))
          (romacs-agent-draft-tests--in-state state
            (let ((restore (lambda () (romacs-agent-log-desktop-restore nil nil (list :session "D" :draft image :at 1000.0)))))
              (cl-letf (((symbol-function 'romacs-agent-get) (lambda (_) session)))
                (pcase saved
                  ('idle (later))
                  ('desktop (with-current-buffer chat (romacs-agent-log--desktop-save nil))))
                (when (eq when 'during) (funcall restore))
                (when (string-suffix-p "?" queued) (type chat "?"))
                (with-current-buffer chat (romacs-agent-draft-tests--act 'ret))
                (when (eq when 'after) (funcall restore))
                ;; Once, however often.
                (funcall restore)))
            (later)
            (let ((after (if (and (eq state 'aside) (eq when 'after)) "minebefore" after)))
              (check after after queued nil))))))))

(ert-deftest romacs-agent-draft-table-of-discarding ()
  ;; The composer killed by the user: what is typed in it goes, asked about
  ;; once, and an own draft waiting for the edit's end comes back.
  (pcase-dolist (`(,state ,after) '((own "") (recalled "") (edited "") (edited-recalled "")
                                    (aside-edited "mine") (aside-recalled "mine")))
    (ert-info ((format "%s" state))
      (romacs-agent-draft-tests--in-state state
        (when floating
          (let ((noninteractive nil) (this-command 'kill-buffer) (asked 0) (late nil) (next (romacs-agent-item "next" :user t)))
            ;; Observers held, another message is taken to edit first.
            (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) (cl-incf asked) t))
                      ((symbol-function 'romacs-agent--run-hook) (lambda (&rest call) (push call late))))
              (kill-composer)
              (should (= asked 1))
              (later)
              (check after after "queued" nil)
              (when (equal after "")
                (setf (romacs-agent-queue session) (list item next))
                (cl-letf (((symbol-function 'romacs-agent-log-queue--target) (lambda () next)))
                  (with-current-buffer chat (romacs-agent-log-queue-edit)))))
            (dolist (call late) (apply #'run-hook-with-args call))
            (when (equal after "")
              (should (eq (romacs-agent-item-held next) t))
              (should (eq (buffer-local-value 'romacs-agent-log-queue--editing chat) next))
              (should (equal (draft chat) "next")))))))))

(ert-deftest romacs-agent-draft-composer-with-only-a-draft-waiting-asks-nothing ()
  ;; Nothing typed in it is lost: the edit goes on, and the draft waits.
  (romacs-agent-draft-tests--in-state 'aside
    (when floating
      (let ((noninteractive nil) (this-command 'kill-buffer))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) (ert-fail "Asked")))) (kill-composer)))
      (later)
      (check "queued" "mine" "queued" t))))

(provide 'romacs-agent-log-draft-keep-tests)
;;; romacs-agent-log-draft-keep-tests.el ends here
