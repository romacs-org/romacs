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

(defvar-local romacs-agent-log--draft-since nil
  "When the edit of a queued message began, and when the draft held then
was taken, as (BEGAN . AT), until a draft of the chat's own is taken.  What
is taken of the edit says nothing of an image made before it.")

(defun romacs-agent-log--draft-queued-p (text)
  "Whether TEXT is the queued message under edit as it waits, or blank,
which leaves it so.  Gone from the queue, it waits no more."
  (when-let* ((item romacs-agent-log-queue--editing)
              ((memq item (romacs-agent-log-source-queue romacs-agent-log--source romacs-agent-log--session))))
    (member (string-trim text) (list "" (string-trim (romacs-agent-item-text item))))))

(defun romacs-agent-log--draft-composed-pieces ()
  "What is typed in this chat's composer and unsent, a list of texts.  A
queued message there is none until it is edited
\(`romacs-agent-log--draft-queued-p').  Behind an earlier prompt M-p shows,
as it was sent or cleared away, the draft it found is one; that prompt,
edited since, comes after it."
  (let ((text (romacs-agent-log--draft-text)) (recalled (car romacs-agent-log--recalled)))
    (seq-remove (lambda (piece) (or (string-empty-p piece) (romacs-agent-log--draft-queued-p piece)))
                (list (or (and recalled romacs-agent-log--draft-kept) "")
                      (if (or (equal text (car recalled)) (and recalled (string-blank-p text)))
                          "" text)))))

(defun romacs-agent-log--draft-pieces ()
  "All this chat holds unsent, a list of texts: the composer's, then what
waits for it."
  (append (romacs-agent-log--draft-composed-pieces)
          (and (not (string-blank-p (or romacs-agent-log--draft-loose ""))) (list romacs-agent-log--draft-loose))))

(defun romacs-agent-log--draft-unsent ()
  "This chat's draft, untrimmed, \"\" for none: its pieces, a blank line
between them.  A secret is still marked: only
`romacs-agent-log--draft-saved' may reach a disk."
  (string-join (romacs-agent-log--draft-pieces) "\n\n"))

(defun romacs-agent-log--draft-saved ()
  "This chat's draft (`romacs-agent-log--draft-unsent') as it may reach a
disk, its secrets starred.  It is held from now on: what gives it up is
newer than the image it goes to."
  (romacs-agent-log--draft-take-unsent)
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
  (unless romacs-agent-log-queue--editing (setq romacs-agent-log--draft-since nil))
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

;;; Closing

(defvar romacs-agent-log--drafts-sending nil
  "Drafts awaiting an answer after closing, each (ID CHAT-ID FILE TEXT REST).
REST is the unsent remainder of a recalled prompt, or nil for an ordinary send.")

(defun romacs-agent-log--draft-close-p ()
  "Ask before the user closes a chat, or its composer, with a draft.
An agent or a timer that kills one is not held up: the draft stays."
  (let* ((closing (current-buffer)) (chat (or (bound-and-true-p romacs-agent-composer--chat) closing)))
    (or noninteractive (not this-command) (bound-and-true-p romacs-mcp-serving)
        (not (buffer-live-p chat))
        (with-current-buffer chat
          (or romacs-agent-log--sending
              ;; What waits for a composer outlives it.
              (seq-every-p #'string-blank-p
                           (if (eq chat closing) (romacs-agent-log--draft-pieces)
                             (romacs-agent-log--draft-composed-pieces)))
              (and (y-or-n-p (romacs-icons-question 'delete "Discard this chat's unsent draft? "))
                   (setq romacs-agent-log--draft-discarded t)))))))

(defun romacs-agent-log-queue--release ()
  "This chat lets go of the message it held to edit, unchanged."
  (when romacs-agent-log-queue--editing
    (ignore-error user-error
      (romacs-agent-log-source-queue-change romacs-agent-log--source romacs-agent-log--session
                                            'hold romacs-agent-log-queue--editing nil))
    (setq romacs-agent-log-queue--editing nil)))

(defun romacs-agent-log--draft-closed ()
  "Keep this chat's draft as the chat goes, or none the user discarded."
  (when romacs-agent-log--draft-timer (cancel-timer romacs-agent-log--draft-timer))
  (if romacs-agent-log--draft-discarded
      ;; Its composer goes next, and has nothing left to ask about.
      (progn (setq romacs-agent-log--draft-loose nil romacs-agent-log--draft-left nil)
             (romacs-agent-log--recall-end)
             (romacs-agent-log--draft-take ""))
    (romacs-agent-log--draft-take-unsent)
    (when-let* ((id romacs-agent-log--sending) (file (romacs-agent-log--draft-file)))
      (push (list id romacs-agent-log--session-id file (romacs-agent-log--draft-unsent)
                  (and romacs-agent-log--recalled (romacs-agent-log--draft-remainder)))
            romacs-agent-log--drafts-sending))))

(defun romacs-agent-log--draft-same-p (sent kept)
  "Whether KEPT is the text SENT, or its redacted form read from disk."
  (and kept (or (equal sent kept) (equal (warm-restart-redacted sent) kept))))

(defun romacs-agent-log--draft-answered-closed (answer)
  "Keep the unsent remainder after ANSWER accepts a closed chat's draft.
Update the file or a reopened composer if it still holds the saved draft."
  (when-let* ((sent (assoc (plist-get answer :draft-id) romacs-agent-log--drafts-sending)))
    (setq romacs-agent-log--drafts-sending (delq sent romacs-agent-log--drafts-sending))
    (when (eq (plist-get answer :status) 'accepted)
      (pcase-let* ((`(,_ ,id ,file ,text ,rest) sent) (chat (gethash id romacs-agent-log--chats)))
        (cond ((equal text rest))
              ((not (buffer-live-p chat))
               (when (romacs-agent-log--draft-same-p text (car (ignore-errors (romacs-agent-log--draft-of file))))
                 (romacs-agent-log--draft-hold file (or rest ""))))
              (t (with-current-buffer chat
                   (cond (romacs-agent-log-queue--editing
                          (when (romacs-agent-log--draft-same-p text romacs-agent-log--draft-loose)
                            (setq romacs-agent-log--draft-loose rest)
                            (romacs-agent-log--draft-take-unsent)))
                         (romacs-agent-log--recalled
                          (when (romacs-agent-log--draft-same-p text romacs-agent-log--draft-kept)
                            (setq romacs-agent-log--draft-kept rest)
                            (romacs-agent-log--draft-take-unsent)))
                         ((romacs-agent-log--draft-same-p text (romacs-agent-log--draft-unsent))
                          (romacs-agent-log--sent (or rest "")))))))))))

(add-hook 'romacs-agent-log-draft-answered-closed-functions #'romacs-agent-log--draft-answered-closed)

(defun romacs-agent-log--draft-composer-closed ()
  "This composer goes and its chat stays: what it held too, in a composer
made again, still the edit of a queued message when it was.  Discarded by
the user, it is gone, that message waits as it was, and the draft that
waited for the edit's end comes back."
  (when-let* ((chat romacs-agent-composer--chat)
              ((buffer-live-p chat)) (composer (current-buffer)))
    (with-current-buffer chat
      ;; The chat's own end lets go of its composer first.
      (when (eq romacs-agent-log--composer composer)
        (let ((text (romacs-agent-log--draft-text)) (discarded romacs-agent-log--draft-discarded))
          (setq romacs-agent-log--composer nil romacs-agent-log--draft-discarded nil)
          (when discarded
            (setq text (or romacs-agent-log--draft-loose "") romacs-agent-log--draft-loose nil)
            (romacs-agent-log--recall-end)
            (romacs-agent-log-queue--release))
          (setq romacs-agent-log--draft-left (and (not (string-empty-p text)) text))
          (romacs-agent-log--draft-take (romacs-agent-log--draft-unsent))
          ;; In another mode, it is no composer to open again.
          (when-let* ((input (romacs-agent-composer--session-of chat)))
            (romacs-input-destroy input)
            (setq romacs-agent-composer--session nil))
          ;; Its composer is made again once this one is gone.
          (when romacs-agent-log--draft-left (run-with-timer 0 nil #'romacs-agent-log--draft-show-left chat))
          (when discarded (romacs-agent-log--separator t)))))))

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

(defun romacs-agent-log--draft-show-left (chat)
  "Make CHAT's composer again, with what the one that went held."
  (when (buffer-live-p chat)
    (with-current-buffer chat
      (when romacs-agent-log--draft-left
        (romacs-agent-composer-buffer chat)
        (romacs-agent-composer-sync-pill chat)))))

(defun romacs-agent-log--draft-put-back ()
  "The edit of a queued message, or a recall in it, is over: have this
chat's composer hold all that is unsent, and keep that from now on, when
anything else was kept of the edit."
  (let ((text (romacs-agent-log--draft-unsent)) (since romacs-agent-log--draft-since))
    (romacs-agent-log--draft-take-unsent)
    (setq romacs-agent-log--draft-since since romacs-agent-log--draft-loose nil)
    (romacs-agent-log--recall-end)
    (unless (equal text (romacs-agent-log--draft-text))
      (romacs-agent-log--edit-draft
       (lambda () (save-restriction (widen) (delete-region romacs-agent-log--input (point-max)))))
      (romacs-agent-log--draft-put text))))

(defun romacs-agent-log--draft-from-image (text at)
  "Take this chat's draft from a desktop image, TEXT as it was AT, unless
the one kept is newer.  One edited here since goes before it; behind a
queued message under edit it is kept at once, and shown after.  Older than
that edit, it is none of it (`romacs-agent-log--draft-since')."
  (let* ((at (or at 0)) (since romacs-agent-log--draft-since) (older (and since (< at (car since))))
         (kept-at (if older (cdr since) (cdr romacs-agent-log--draft-held)))
         (now (romacs-agent-log--draft-raw)))
    (unless (or romacs-agent-log--sending (and kept-at (<= at kept-at)))
      (when older (setcdr since at))
      (cond (romacs-agent-log-queue--editing (romacs-agent-log--draft-wait text older))
            ((equal text now))
            (t (when (and (not older) (equal now (or (car romacs-agent-log--draft-held) "")))
                 (romacs-agent-log--edit-draft
                  (lambda () (save-restriction (widen) (delete-region romacs-agent-log--input (point-max))))))
               (romacs-agent-log--draft-put text))))))

(defun romacs-agent-log--draft-wait (text older)
  "Have TEXT, an image's draft, wait for the end of the edit under way,
unless it is held: as it waits or, but for one OLDER than the edit, in it."
  (let ((loose (or romacs-agent-log--draft-loose "")))
    (unless (or (string-blank-p text)
                (member text (mapcar #'warm-restart-redacted
                                     (if older (list loose)
                                       (cons (romacs-agent-log--draft-unsent) (romacs-agent-log--draft-pieces))))))
      (setq romacs-agent-log--draft-loose (if (string-blank-p loose) text (concat loose "\n\n" text)))
      (romacs-agent-log--draft-take-unsent))))

(defun romacs-agent-log--draft-keep ()
  "Keep this new chat's draft from now on, and take back the one kept."
  (add-hook 'kill-buffer-query-functions #'romacs-agent-log--draft-close-p t t)
  (dolist (hook '(kill-buffer-hook change-major-mode-hook))
    (add-hook hook #'romacs-agent-log--draft-closed -90 t))
  (setq-local romacs-agent-log--draft-save-function #'romacs-agent-log--draft-take)
  (unless romacs-agent-log--floating
    (add-hook 'after-change-functions #'romacs-agent-log--draft-edited nil t))
  (when-let* ((file (romacs-agent-log--draft-file))
              (held (ignore-errors (romacs-agent-log--draft-of file))))
    (setq romacs-agent-log--draft-held held)
    (romacs-agent-log--draft-put (car held))))

(provide 'romacs-agent-log-draft-keep)
;;; romacs-agent-log-draft-keep.el ends here
