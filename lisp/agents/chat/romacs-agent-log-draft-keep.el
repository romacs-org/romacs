;;; romacs-agent-log-draft-keep.el --- A chat's unsent draft outlives it  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What a chat's composer holds unsent is kept beside its session's
;; records, `draft.txt', written by a worker once the user stops typing:
;; a crash, or a chat killed by a program, loses at most the last words.
;; The chat takes it back when it is made again.  A desktop image carries
;; the draft too, and the newer of both is taken: so the file of a draft
;; sent or discarded is emptied, never deleted.  Closing a chat with a
;; draft asks first.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-agent-composer)
(require 'romacs-agent-log-core)
(require 'romacs-agent-log-source)
(require 'romacs-agent-log-draft)

(declare-function romacs--agent-draft-write "crates/romacs-vm/src/prims/agent_log.rs" (file text))

(defcustom romacs-agent-log-draft-save-delay 2
  "Idle seconds after which a chat's unsent draft is saved, nil for never."
  :type '(choice (const :tag "Never" nil) number)
  :group 'romacs-agent)

(defvar-local romacs-agent-log--draft-timer nil
  "The timer that saves this chat's draft, while its last edit is not saved.")
(defvar-local romacs-agent-log--draft-saved ""
  "This chat's draft as its file has it, nil when that is not known.")
(defvar-local romacs-agent-log--draft-discarded nil
  "Non-nil once the user gave up this chat's draft to close it.")

(defun romacs-agent-log--draft-unsent ()
  "This chat's draft, untrimmed, \"\" for none.  A queued message in the
composer to edit is none: it waits where it was, as it was.  Gone from
the queue meanwhile, the composer's text is all there is of it: a draft.
Behind an earlier prompt M-p shows as it was sent, the draft it found is."
  (let ((text (romacs-agent-log--draft-raw)) (recalled (car romacs-agent-log--recalled)))
    (cond ((and romacs-agent-log-queue--editing
                (memq romacs-agent-log-queue--editing
                      (romacs-agent-log-source-queue romacs-agent-log--source romacs-agent-log--session)))
           "")
          ((and recalled (equal text (car recalled))) (or romacs-agent-log--draft-kept ""))
          (t text))))

;;; Saving

(defun romacs-agent-log--draft-file ()
  "The file this chat's draft is kept in, or nil: another machine's chat."
  (when-let* (((romacs-agent-log-source-restorable-p romacs-agent-log--source))
              (session romacs-agent-log--session)
              (dir (romacs-agent-dir session)))
    (expand-file-name "draft.txt" dir)))

(defun romacs-agent-log--draft-write (file text)
  "Write TEXT to FILE, the turn parked meanwhile; whether it is written.
A session deleted meanwhile takes no draft, and is no error."
  (condition-case err
      (progn (romacs--agent-draft-write file text) t)
    (error (when (file-directory-p (file-name-directory file))
             (message "Draft not saved: %s" (error-message-string err)))
           nil)))

(defun romacs-agent-log--draft-save (chat)
  "Save CHAT's draft unless its file has it."
  (when (buffer-live-p chat)
    (with-current-buffer chat
      (setq romacs-agent-log--draft-timer nil)
      (when-let* ((file (romacs-agent-log--draft-file))
                  (text (romacs-agent-log--draft-unsent))
                  ((not (equal text romacs-agent-log--draft-saved))))
        ;; Not known until it is written: edited meanwhile, it is saved again.
        (setq romacs-agent-log--draft-saved nil)
        (when (and (romacs-agent-log--draft-write file text) (buffer-live-p chat))
          (with-current-buffer chat (setq romacs-agent-log--draft-saved text)))))))

(defun romacs-agent-log--draft-changed (&optional now)
  "Save this chat's draft once the user is idle; NOW, once this turn ends."
  (when (and now romacs-agent-log--draft-timer)
    (cancel-timer romacs-agent-log--draft-timer)
    (setq romacs-agent-log--draft-timer nil))
  (when (and romacs-agent-log-draft-save-delay (not romacs-agent-log--draft-timer))
    (setq romacs-agent-log--draft-timer
          (if now (run-with-timer 0 nil #'romacs-agent-log--draft-save (current-buffer))
            (run-with-idle-timer romacs-agent-log-draft-save-delay nil
                                 #'romacs-agent-log--draft-save (current-buffer))))))

(defun romacs-agent-log--draft-edited (beg _end _length)
  "Save the draft typed in this chat after an edit of it, from BEG."
  (when (and (not romacs-agent-log--draft-timer) (markerp romacs-agent-log--input)
             (>= beg romacs-agent-log--input))
    (romacs-agent-log--draft-changed)))

(defun romacs-agent-log--draft-composed (&rest _)
  "Save the draft of this composer's chat after an edit of it."
  (when-let* ((chat romacs-agent-composer--chat)
              ((buffer-live-p chat))
              ((not (buffer-local-value 'romacs-agent-log--draft-timer chat))))
    (with-current-buffer chat (romacs-agent-log--draft-changed))))

(defun romacs-agent-log--draft-replaced ()
  "Forget a draft just sent at once: a crash gives back no sent one."
  (when (string-empty-p (romacs-agent-log--draft-raw)) (romacs-agent-log--draft-changed t)))

;;; Closing

(defun romacs-agent-log--draft-close-p ()
  "Ask before the user closes a chat, or its composer, with a draft.
A program that kills one is not held up: the draft stays in its file."
  (let ((chat (or (bound-and-true-p romacs-agent-composer--chat) (current-buffer))))
    (or noninteractive (not this-command) (not (buffer-live-p chat))
        (with-current-buffer chat
          (or romacs-agent-log--sending
              (string-blank-p (romacs-agent-log--draft-unsent))
              (and (y-or-n-p "Discard this chat's unsent draft? ")
                   (setq romacs-agent-log--draft-discarded t)))))))

(defun romacs-agent-log--draft-closed ()
  "Leave this chat's draft in its file as the chat is killed: the last
edit, or nothing of one the user discarded."
  (when romacs-agent-log--draft-timer (cancel-timer romacs-agent-log--draft-timer))
  (when-let* ((file (romacs-agent-log--draft-file))
              (text (if romacs-agent-log--draft-discarded "" (romacs-agent-log--draft-unsent)))
              ((not (equal text romacs-agent-log--draft-saved)))
              (romacs-agent-log-draft-save-delay))
    (run-with-timer 0 nil #'romacs-agent-log--draft-write file text)))

(defun romacs-agent-log--draft-composer-closed ()
  "Its composer killed alone, this chat's draft is none."
  (when-let* ((chat romacs-agent-composer--chat)
              ((buffer-live-p chat)) (composer (current-buffer)))
    (with-current-buffer chat
      ;; The chat's own end lets go of its composer first.
      (when (eq romacs-agent-log--composer composer)
        (setq romacs-agent-log--composer nil romacs-agent-log--draft-discarded nil)
        (romacs-agent-log--draft-changed t)))))

(defun romacs-agent-log--draft-keep-composer ()
  "Keep what is typed in this composer as its chat's draft."
  (add-hook 'after-change-functions #'romacs-agent-log--draft-composed nil t)
  (add-hook 'kill-buffer-query-functions #'romacs-agent-log--draft-close-p t t)
  (add-hook 'kill-buffer-hook #'romacs-agent-log--draft-composer-closed nil t))

(add-hook 'romacs-agent-composer-mode-hook #'romacs-agent-log--draft-keep-composer)

;;; Taking it back

(defvar romacs-agent-log--draft-given nil
  "The draft a desktop image has for the chat being made, as (TEXT . AT),
AT when it was taken, or nil.")

(defun romacs-agent-log--draft-put (text)
  "Put TEXT after what this chat's composer holds."
  (unless (string-empty-p text)
    (romacs-agent-log--edit-draft
     (lambda () (save-excursion (goto-char (point-max)) (insert text))))
    (when romacs-agent-log--floating (romacs-agent-composer-sync-pill (current-buffer)))))

(defun romacs-agent-log--draft-read (file)
  "FILE's draft as (TEXT . TIME), or nil when none was ever kept."
  (when-let* ((attributes (file-attributes file)))
    (cons (if (zerop (file-attribute-size attributes)) ""
            (with-temp-buffer
              (let ((coding-system-for-read 'utf-8-unix)) (insert-file-contents file))
              (buffer-string)))
          (float-time (file-attribute-modification-time attributes)))))

(defun romacs-agent-log--draft-keep ()
  "Keep this new chat's draft from now on, and take back the one kept."
  (add-hook 'kill-buffer-query-functions #'romacs-agent-log--draft-close-p t t)
  (add-hook 'kill-buffer-hook #'romacs-agent-log--draft-closed -90 t)
  (add-hook 'romacs-agent-log-draft-replaced-hook #'romacs-agent-log--draft-replaced nil t)
  (unless romacs-agent-log--floating
    (add-hook 'after-change-functions #'romacs-agent-log--draft-edited nil t))
  (let* ((file (romacs-agent-log--draft-file))
         (kept (and file (ignore-errors (romacs-agent-log--draft-read file))))
         (given romacs-agent-log--draft-given))
    (setq romacs-agent-log--draft-saved (or (car kept) ""))
    (romacs-agent-log--draft-put
     (if (and given (or (null kept) (> (or (cdr given) 0) (cdr kept)))) (car given)
       (or (car kept) "")))))

(provide 'romacs-agent-log-draft-keep)
;;; romacs-agent-log-draft-keep.el ends here
