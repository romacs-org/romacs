;;; romacs-agent-log-draft-keep.el --- A chat's unsent draft outlives it  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What a chat's composer holds unsent is kept beside its session's
;; records, `draft.txt', once the user stops typing: a crash, or a chat
;; killed by a program, loses at most the last words.  The chat takes it
;; back when it is made again, as a desktop image also does: the newer of
;; both counts, so a draft sent or discarded empties the file, dated, and
;; never deletes it.  Closing a chat with a draft asks first.
;;
;; A draft to write is held by its file (`romacs-agent-log--drafts'), not
;; by its chat: a turn of its own hands it to a worker, while the chat can
;; be edited, closed and opened again, and reads it from there meanwhile.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-agent-composer)
(require 'romacs-agent-log-core)
(require 'romacs-agent-log-source)
(require 'romacs-agent-log-draft)
(require 'warm-restart-kept-out)

(declare-function romacs--agent-draft-write "crates/romacs-vm/src/prims/agent_draft.rs" (file text at))
(defvar romacs-mcp-serving)

(defcustom romacs-agent-log-draft-save-delay 2
  "Idle seconds after which a chat's unsent draft is saved, nil for never."
  :type '(choice (const :tag "Never" nil) number)
  :group 'romacs-agent)

(defvar-local romacs-agent-log--draft-timer nil
  "The timer that takes this chat's draft, when it was edited since.")
(defvar-local romacs-agent-log--draft-held nil
  "This chat's draft as last taken or read, as (TEXT . AT), nil for none.")
(defvar-local romacs-agent-log--draft-discarded nil
  "Non-nil once the user gave up this chat's draft to close it.")

(defvar-local romacs-agent-log--draft-loose nil
  "Draft text of this chat its composer is yet to take back: a queued
message is in it to edit.")
(defvar-local romacs-agent-log--draft-left nil
  "What this chat's composer held when it went alone, until it is made
again: a draft, or the queued message under edit.")

(defvar romacs-agent-log-draft-discarded-functions nil
  "Functions called with a chat that stays, once its user gave up its draft.")

(defun romacs-agent-log--draft-queued-p (text)
  "Whether TEXT is the queued message under edit as it waits, or blank,
which leaves it so.  Gone from the queue, it waits no more."
  (when-let* ((item romacs-agent-log-queue--editing)
              ((memq item (romacs-agent-log-source-queue romacs-agent-log--source romacs-agent-log--session))))
    (member (string-trim text) (list "" (string-trim (romacs-agent-item-text item))))))

(defun romacs-agent-log--draft-unsent ()
  "This chat's draft, untrimmed, \"\" for none.  A queued message in the
composer is none until it is edited (`romacs-agent-log--draft-queued-p').
Behind an earlier prompt M-p shows, as it was sent or cleared away, the
draft it found is; that prompt, edited since, comes after it.
What the composer is yet to take back goes after it.  A secret in it is
still marked: only `romacs-agent-log--draft-saved' may reach a disk."
  (let* ((text (concat (romacs-agent-log--draft-text) romacs-agent-log--draft-left))
         (recalled (car romacs-agent-log--recalled))
         (own (lambda (text) (if (romacs-agent-log--draft-queued-p text) "" text)))
         (kept (funcall own (or romacs-agent-log--draft-kept ""))))
    (concat (cond ((null recalled) (funcall own text))
                  ((or (string-blank-p text) (equal text (car recalled))) kept)
                  ((string-blank-p kept) (funcall own text))
                  (t (concat kept "\n\n" text)))
            romacs-agent-log--draft-loose)))

(defun romacs-agent-log--draft-saved ()
  "This chat's draft (`romacs-agent-log--draft-unsent') as it may reach a
disk, its secrets starred."
  (warm-restart-redacted (romacs-agent-log--draft-unsent)))

;;; The files

(defvar romacs-agent-log--drafts (make-hash-table :test #'equal)
  "The drafts not written: a file to its (TEXT . AT), AT when taken.  One
a full disk refused stays, read from here, and is tried again with the next.")
(defvar romacs-agent-log--drafts-writing nil
  "Non-nil while a turn writes the drafts, or is about to.")

(defun romacs-agent-log--draft-file ()
  "The file this chat's draft is kept in, or nil: another machine's chat."
  (when-let* ((romacs-agent-log-draft-save-delay)
              ((romacs-agent-log-source-restorable-p romacs-agent-log--source))
              (session romacs-agent-log--session)
              (dir (romacs-agent-dir session)))
    (expand-file-name "draft.txt" dir)))

(defun romacs-agent-log--draft-write (file draft)
  "Write DRAFT to FILE; whether that is done with: a session deleted
meanwhile takes none, and a failure is tried again."
  (condition-case err
      (progn (romacs--agent-draft-write file (warm-restart-redacted (car draft)) (cdr draft)) t)
    (error (message "Draft not saved: %s" (error-message-string err))
           nil)))

(defun romacs-agent-log--drafts-write ()
  "Write the drafts held, this turn parked meanwhile, each once but for
one taken again while it was written."
  (let ((tried (make-hash-table :test #'eq)) (going t))
    (unwind-protect
        ;; A parked turn's buffer cannot be killed: no chat's.
        (with-current-buffer (get-buffer-create " *agent drafts*" t)
          (while going
            (setq going nil)
            (dolist (file (hash-table-keys romacs-agent-log--drafts))
              (when-let* ((draft (gethash file romacs-agent-log--drafts))
                          ((not (gethash draft tried))))
                (setq going t)
                (puthash draft t tried)
                (when (and (romacs-agent-log--draft-write file draft)
                           (eq draft (gethash file romacs-agent-log--drafts)))
                  (remhash file romacs-agent-log--drafts))))))
      (setq romacs-agent-log--drafts-writing nil))))

(defun romacs-agent-log--drafts-write-soon ()
  "Write the drafts held once this turn ends."
  (unless (or romacs-agent-log--drafts-writing (hash-table-empty-p romacs-agent-log--drafts))
    (setq romacs-agent-log--drafts-writing t)
    (run-with-timer 0 nil #'romacs-agent-log--drafts-write)))

(defun romacs-agent-log--draft-hold (file text)
  "Have FILE keep TEXT once this turn ends.  Return (TEXT . AT)."
  (let ((draft (cons text (float-time))))
    (when file
      (puthash file draft romacs-agent-log--drafts)
      (romacs-agent-log--drafts-write-soon))
    draft))

(defun romacs-agent-log--draft-of (file)
  "The draft FILE keeps, or is to, as (TEXT . AT), nil when none ever was."
  (or (gethash file romacs-agent-log--drafts)
      (when-let* ((attributes (file-attributes file)))
        (cons (if (zerop (file-attribute-size attributes)) ""
                (with-temp-buffer
                  (let ((coding-system-for-read 'utf-8-unix)) (insert-file-contents file))
                  (buffer-string)))
              (float-time (file-attribute-modification-time attributes))))))

;;; Taking a chat's

(defun romacs-agent-log--draft-take (text)
  "Keep TEXT as this chat's draft from now on, \"\" for none."
  (when romacs-agent-log--draft-timer
    (cancel-timer romacs-agent-log--draft-timer)
    (setq romacs-agent-log--draft-timer nil))
  (setq romacs-agent-log--draft-held (romacs-agent-log--draft-hold (romacs-agent-log--draft-file) text)))

(defun romacs-agent-log--draft-take-unsent (&optional chat)
  "Keep the draft of CHAT, this buffer by default, unless that is held."
  (when (buffer-live-p (or chat (current-buffer)))
    (with-current-buffer (or chat (current-buffer))
      (setq romacs-agent-log--draft-timer nil)
      (let ((text (romacs-agent-log--draft-unsent)))
        (unless (equal text (or (car romacs-agent-log--draft-held) ""))
          (romacs-agent-log--draft-take text)))
      ;; One the disk refused before is tried again.
      (romacs-agent-log--drafts-write-soon))))

(defun romacs-agent-log--draft-changed ()
  "Take this chat's draft once the user is idle."
  (when (and romacs-agent-log-draft-save-delay (not romacs-agent-log--draft-timer))
    (setq romacs-agent-log--draft-timer
          (run-with-idle-timer romacs-agent-log-draft-save-delay nil
                               #'romacs-agent-log--draft-take-unsent (current-buffer)))))

(defun romacs-agent-log--draft-edited (beg _end _length)
  "Take the draft typed in this chat after an edit of it, from BEG."
  (when (and (not romacs-agent-log--draft-timer) (markerp romacs-agent-log--input)
             (>= beg romacs-agent-log--input))
    (romacs-agent-log--draft-changed)))

(defun romacs-agent-log--draft-composed (&rest _)
  "Take the draft of this composer's chat after an edit of it."
  (when-let* ((chat romacs-agent-composer--chat)
              ((buffer-live-p chat))
              ((not (buffer-local-value 'romacs-agent-log--draft-timer chat))))
    (with-current-buffer chat (romacs-agent-log--draft-changed))))

(defun romacs-agent-log--draft-replaced ()
  "Give up a draft just sent, now and for whatever image has it.  A queued
message put back was none."
  (when (and (not romacs-agent-log-queue--editing) (string-empty-p (romacs-agent-log--draft-raw)))
    (setq romacs-agent-log--draft-loose nil romacs-agent-log--draft-left nil)
    (romacs-agent-log--draft-take "")))

;;; Closing

(defvar romacs-agent-log--drafts-sending nil
  "Drafts whose chat closed before their answer, each (ID CHAT-ID FILE TEXT).")

(defun romacs-agent-log--draft-close-p ()
  "Ask before the user closes a chat, or its composer, with a draft.
An agent or a timer that kills one is not held up: the draft stays."
  (let ((chat (or (bound-and-true-p romacs-agent-composer--chat) (current-buffer))))
    (or noninteractive (not this-command) (bound-and-true-p romacs-mcp-serving)
        (not (buffer-live-p chat))
        (with-current-buffer chat
          (or romacs-agent-log--sending
              (string-blank-p (romacs-agent-log--draft-unsent))
              (and (y-or-n-p "Discard this chat's unsent draft? ")
                   (setq romacs-agent-log--draft-discarded t)))))))

(defun romacs-agent-log--draft-closed ()
  "Keep this chat's draft as the chat goes, or none the user discarded."
  (when romacs-agent-log--draft-timer (cancel-timer romacs-agent-log--draft-timer))
  (if romacs-agent-log--draft-discarded (romacs-agent-log--draft-take "")
    (romacs-agent-log--draft-take-unsent)
    (when-let* ((id romacs-agent-log--sending) (file (romacs-agent-log--draft-file)))
      (push (list id romacs-agent-log--session-id file (romacs-agent-log--draft-unsent))
            romacs-agent-log--drafts-sending))))

(defun romacs-agent-log--draft-same-p (sent kept)
  "Whether KEPT, a draft that may come from its file, is the text SENT, or
the stars its file has for that.  KEPT is taken as it is: the stars of
another secret as long are the same."
  (and kept (or (equal sent kept) (equal (warm-restart-redacted sent) kept))))

(defun romacs-agent-log--draft-answered-closed (answer)
  "Give up the draft ANSWER accepted after its chat closed: the one kept,
and the one a chat opened since took back, unless edited meanwhile."
  (when-let* ((sent (assoc (plist-get answer :draft-id) romacs-agent-log--drafts-sending)))
    (setq romacs-agent-log--drafts-sending (delq sent romacs-agent-log--drafts-sending))
    (when (eq (plist-get answer :status) 'accepted)
      (pcase-let* ((`(,_ ,id ,file ,text) sent) (chat (gethash id romacs-agent-log--chats)))
        (cond ((not (buffer-live-p chat))
               (when (romacs-agent-log--draft-same-p text (car (ignore-errors (romacs-agent-log--draft-of file))))
                 (romacs-agent-log--draft-hold file "")))
              ((romacs-agent-log--draft-same-p text (with-current-buffer chat (romacs-agent-log--draft-unsent)))
               (with-current-buffer chat (romacs-agent-log--sent))))))))

(add-hook 'romacs-agent-log-draft-answered-closed-functions #'romacs-agent-log--draft-answered-closed)

(defun romacs-agent-log--draft-composer-closed ()
  "This composer goes and its chat stays: what it held too, in a composer
made again, still the edit of a queued message when it was.  Discarded by
the user, it is gone, and that message waits as it was."
  (when-let* ((chat romacs-agent-composer--chat)
              ((buffer-live-p chat)) (composer (current-buffer)))
    (with-current-buffer chat
      ;; The chat's own end lets go of its composer first.
      (when (eq romacs-agent-log--composer composer)
        (let ((text (romacs-agent-log--draft-text)) (discarded romacs-agent-log--draft-discarded))
          (setq romacs-agent-log--composer nil romacs-agent-log--draft-discarded nil)
          (if discarded
              (setq romacs-agent-log--draft-loose nil romacs-agent-log--draft-left nil
                    romacs-agent-log--recalled nil romacs-agent-log--draft-kept nil)
            (setq romacs-agent-log--draft-left (concat text romacs-agent-log--draft-left)))
          (romacs-agent-log--draft-take (romacs-agent-log--draft-unsent))
          ;; In another mode, it is no composer to open again.
          (when-let* ((input (romacs-agent-composer--session-of chat)))
            (romacs-input-destroy input)
            (setq romacs-agent-composer--session nil))
          (if discarded (romacs-agent--run-hook 'romacs-agent-log-draft-discarded-functions chat)
            ;; Its composer is made again once this one is gone.
            (run-with-timer 0 nil #'romacs-agent-log--draft-put-left chat)))))))

(defun romacs-agent-log--draft-keep-composer ()
  "Keep what is typed in this composer as its chat's draft."
  (add-hook 'after-change-functions #'romacs-agent-log--draft-composed nil t)
  (add-hook 'kill-buffer-query-functions #'romacs-agent-log--draft-close-p t t)
  (dolist (hook '(kill-buffer-hook change-major-mode-hook))
    (add-hook hook #'romacs-agent-log--draft-composer-closed nil t)))

(add-hook 'romacs-agent-composer-mode-hook #'romacs-agent-log--draft-keep-composer)

;;; Taking it back

(defun romacs-agent-log--draft-put (text)
  "Put TEXT after what this chat's composer holds."
  (unless (string-empty-p text)
    (romacs-agent-log--edit-draft
     (lambda () (save-excursion (goto-char (point-max)) (insert text))))
    (when romacs-agent-log--floating (romacs-agent-composer-sync-pill (current-buffer)))))

(defun romacs-agent-log--draft-put-left (chat)
  "Have CHAT's composer, made again, take back what the one that went held."
  (when (buffer-live-p chat)
    (with-current-buffer chat
      (when romacs-agent-log--draft-left
        (romacs-agent-log--draft-put
         (prog1 romacs-agent-log--draft-left (setq romacs-agent-log--draft-left nil)))))))

(defun romacs-agent-log--draft-put-back (chat)
  "Have CHAT's composer take back `romacs-agent-log--draft-loose', unless
that was given up.  Behind a queued message under edit it waits: the
end of that edit calls this again (`romacs-agent-log-queue--let-go')."
  (when (buffer-live-p chat)
    (with-current-buffer chat
      (when (and romacs-agent-log--draft-loose (not romacs-agent-log-queue--editing))
        (romacs-agent-log--draft-put
         (prog1 romacs-agent-log--draft-loose (setq romacs-agent-log--draft-loose nil)))))))

(defun romacs-agent-log--draft-from-image (text at)
  "Take this chat's draft from a desktop image, TEXT as it was AT, unless
the one kept is newer.  One edited here since goes before it; behind a
queued message under edit it is kept at once, and shown after."
  (let ((held romacs-agent-log--draft-held) (now (romacs-agent-log--draft-raw)))
    (cond ((or romacs-agent-log--sending
               (and held (<= (or at 0) (cdr held)))))
          (romacs-agent-log-queue--editing
           (unless (or (string-empty-p text) (equal text (romacs-agent-log--draft-saved)))
             (setq romacs-agent-log--draft-loose text)
             (romacs-agent-log--draft-take-unsent)))
          ((equal text now))
          (t (when (equal now (or (car held) ""))
               (romacs-agent-log--edit-draft
                (lambda () (save-restriction (widen) (delete-region romacs-agent-log--input (point-max))))))
             (romacs-agent-log--draft-put text)))))

(defun romacs-agent-log--draft-keep ()
  "Keep this new chat's draft from now on, and take back the one kept."
  (add-hook 'kill-buffer-query-functions #'romacs-agent-log--draft-close-p t t)
  (dolist (hook '(kill-buffer-hook change-major-mode-hook))
    (add-hook hook #'romacs-agent-log--draft-closed -90 t))
  (add-hook 'romacs-agent-log-draft-replaced-hook #'romacs-agent-log--draft-replaced nil t)
  (unless romacs-agent-log--floating
    (add-hook 'after-change-functions #'romacs-agent-log--draft-edited nil t))
  (when-let* ((file (romacs-agent-log--draft-file))
              (held (ignore-errors (romacs-agent-log--draft-of file))))
    (setq romacs-agent-log--draft-held held)
    (romacs-agent-log--draft-put (car held))))

(provide 'romacs-agent-log-draft-keep)
;;; romacs-agent-log-draft-keep.el ends here
