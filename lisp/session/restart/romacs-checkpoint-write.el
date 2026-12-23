;;; romacs-checkpoint-write.el --- Unsaved buffers written to a checkpoint  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; While `romacs-checkpoint-mode' (romacs-checkpoint.el) is on, an idle
;; session writes the buffers holding unsaved typed text to a checkpoint
;; of its own: a schema-1 session image (warm-restart.el's records,
;; written by `romacs--session-image-write', whole or not at all), with a
;; `:checkpoint' plist naming the process that wrote it.  It replaces
;; auto-save files: one private file per session, under the warm-restart
;; directory's checkpoints/, rewritten only when a buffer's text changed,
;; and deleted when no unsaved text is left, when the mode is turned off,
;; and when the session ends with its text saved or let go when asked.  An
;; end nobody confirmed (a signal, a logout) writes it afresh and keeps it,
;; as GNU auto-saves then.  A planned restart's end deletes it only when
;; the restart's image has every unsaved text as it is at the very last;
;; else it writes it for the successor (`romacs-checkpoint--at-handover').
;;
;; The idle session does not wait for the disk: its checkpoint counts as
;; written only once it is there (`romacs-checkpoint--collect').  Whoever
;; relies on one (a recovery about to delete another, the session's end)
;; waits for it, half a minute at most.
;;
;; What warm restart leaves out never reaches a checkpoint: decrypted and
;; memory-only text (warm-restart-kept-out.el), buffers a
;; `warm-restart-blocker-functions' entry blocks (an unsaved
;; password-store entry), and secrets, which are starred.  The scan asks
;; no file name handler (a remote file's) anything; warm-restart.el loads
;; only once a buffer may hold unsaved text.  A checkpoint is written only
;; into a private directory of this user's.
;; ledger/divergences VM2-SESSION-IMAGE.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'warm-restart-kept-out)
(require 'warm-restart-paths)

(declare-function warm-restart-unsaved-p "warm-restart-capture" ())
(declare-function warm-restart--unheld-views "warm-restart-capture" (held))
(declare-function warm-restart--tick "warm-restart-capture" ())
(declare-function warm-restart--blocker "warm-restart-capture" ())
(declare-function warm-restart--classify "warm-restart-capture" ())
(declare-function warm-restart--buffer-id "warm-restart-image" ())
(declare-function warm-restart--record-or-companion "warm-restart-capture" (entry blobs))
(declare-function warm-restart--write-records "warm-restart-capture" (file entries capture assemble &optional true-p))
(declare-function romacs--session-image-settle "session_image.rs" (ticket &optional seconds))
(declare-function romacs--session-image-remove "session_image.rs" (file))
(defvar warm-restart-exclude-reason)
(defvar warm-restart-blocker-functions)
(defvar warm-restart--schema)
(defvar romacs-server-name)
(defvar romacs-keeper-restarting)

;;;; Options

(defgroup romacs-checkpoint nil
  "Unsaved buffers checkpointed while idle, and recovered after a crash."
  :group 'environment)

(defcustom romacs-checkpoint-idle-delay 15
  "Seconds of idleness after which the unsaved buffers are checkpointed.
Takes effect when `romacs-checkpoint-mode' is next turned on."
  :type 'number)

(defcustom romacs-checkpoint-directory nil
  "Directory of checkpoints; nil means checkpoints/ in the warm-restart directory."
  :type '(choice (const nil) directory))

(defcustom romacs-checkpoint-auto-recover t
  "Non-nil means a starting session recovers stale checkpoints itself.
nil means it only says that there are some, and which commands recover
or discard them."
  :type 'boolean)

(defcustom romacs-checkpoint-undo-limit 2000
  "Undo entries a checkpoint keeps of each buffer, the newest; nil keeps all."
  :type '(choice (const :tag "Unlimited" nil) natnum))

;;;; State

(defvar romacs-checkpoint--owner-pid nil
  "The process the state below belongs to: a child forked from this one,
or a session adopting its image, starts afresh (`romacs-checkpoint--own').")

(defvar romacs-checkpoint--token nil
  "What tells this process from an earlier one with its pid: its start time.")

(defvar romacs-checkpoint--file nil
  "This session's checkpoint, while it has one on disk.")

(defvar romacs-checkpoint--last-signature nil
  "The signature (`romacs-checkpoint--signature') of the last checkpoint.")

(defvar romacs-checkpoint--last-ids nil
  "The ids of the buffers the last checkpoint holds, as written.")

(defvar romacs-checkpoint--writing nil
  "What is on its way to the disk, (TICKET FILE SIGNATURE IDS), or nil: what
the three above say once it is there, and not before.  A removal's are nil.")

(defvar romacs-checkpoint--failure nil "The failure said last, nil once the disk took a checkpoint.")
(defvar romacs-checkpoint--timer nil "The idle timer writing checkpoints.")

(defvar romacs-checkpoint--exit-confirmed nil
  "Non-nil when the user confirmed the session's end, letting its unsaved
text go: bound around `kill-emacs' by `save-buffers-kill-emacs' once
every question was answered, and by the server's stop.  The GUI's quit,
which runs no `kill-emacs-hook', deletes the checkpoint itself
\(`romacs-gui-quit-confirmed').")

;;;; Pure decisions

(defun romacs-checkpoint--signature (keys)
  "KEYS, each (ID TICK FILE NAME) of a buffer, sorted by ID."
  (sort (copy-sequence keys) (lambda (a b) (string< (car a) (car b)))))

(defun romacs-checkpoint--decide (entries last-signature file-exists)
  "What a checkpoint of ENTRIES, a signature, should do: `skip', `clear' or
`write'.  LAST-SIGNATURE is the last checkpoint's; FILE-EXISTS non-nil
when this session has a checkpoint on disk."
  (cond ((null entries) (if (or last-signature file-exists) 'clear 'skip))
        ((and file-exists (equal entries last-signature)) 'skip)
        (t 'write)))

(defun romacs-checkpoint--exit-action (unsaved confirmed)
  "What a session's end does with its checkpoint: `clear' when no UNSAVED
text is left or the user CONFIRMED the exit; else `keep', as after a
signal, a logout or a bare `kill-emacs'."
  (if (or (not unsaved) confirmed) 'clear 'keep))

(defun romacs-checkpoint--bounded-undo (list limit)
  "LIST's first LIMIT entries, as (ENTRIES . CUT), CUT non-nil when some
were left: an undo list kept to LIMIT.  A nil LIMIT keeps all."
  (if (and limit (consp list) (consp (nthcdr limit list)))
      (cons (take limit list) t)
    (cons list nil)))

(defun romacs-checkpoint--private-attrs-p (attrs modes uid expect-dir)
  "Non-nil when ATTRS, `file-attributes' of a path not followed through a
symlink, and MODES, its permission bits, say a private one of user UID:
a directory when EXPECT-DIR, else a regular file, owned by UID, with no
permission for group or others."
  (and attrs (integerp modes)
       (eq (file-attribute-type attrs) (and expect-dir t))
       (eql (file-attribute-user-id attrs) uid)
       (zerop (logand modes #o077))))

(defun romacs-checkpoint--parse-stat (text)
  "The state and start time in TEXT, a /proc/PID/stat line, as
\(:state STATE :start TICKS), or nil."
  (when-let* ((close (and (stringp text) (cl-position ?\) text :from-end t)))
              (fields (split-string (substring text (1+ close)))))
    (list :state (nth 0 fields) :start (nth 19 fields))))

;;;; This process

(defun romacs-checkpoint--read-file (file)
  "FILE's text, or nil when it cannot be read."
  (ignore-errors (with-temp-buffer (insert-file-contents file) (buffer-string))))

(defun romacs-checkpoint--proc-info (pid)
  "Return local PID's liveness, zombie status and numeric start token.
Use Linux clock ticks or Darwin microseconds since the epoch."
  (let* ((default-directory temporary-file-directory)
         (stat (unless (eq system-type 'darwin)
                 (romacs-checkpoint--parse-stat
                  (romacs-checkpoint--read-file (format "/proc/%d/stat" pid)))))
         (attrs (and (not stat) (natnump pid) (process-attributes pid)))
         (state (or (plist-get stat :state) (alist-get 'state attrs)))
         (start (alist-get 'start attrs)))
    ;; Darwin may list a live process without disclosing its attributes.
    (list :alive (or (and state t)
                     (and (eq system-type 'darwin) (memq pid (list-system-processes)) t))
          :zombie (equal state "Z")
          :proc-start (or (plist-get stat :start)
                          (and (eq system-type 'darwin) start
                               (number-to-string (car (time-convert start 1000000))))))))

(defun romacs-checkpoint--proc-start (pid)
  "Return PID's start token as a string, or nil."
  (plist-get (romacs-checkpoint--proc-info pid) :proc-start))

(defun romacs-checkpoint--boot-id ()
  "This boot's id, or nil."
  (when-let* ((id (romacs-checkpoint--read-file "/proc/sys/kernel/random/boot_id"))) (string-trim id)))

(defun romacs-checkpoint--own ()
  "Make the state this process's: a process other than the one that wrote
it (a fork, an adopted image) forgets the other's checkpoint, never
writing or deleting it, and takes a token of its own."
  (unless (eql romacs-checkpoint--owner-pid (emacs-pid))
    (setq romacs-checkpoint--owner-pid (emacs-pid)
          romacs-checkpoint--token (or (romacs-checkpoint--proc-start (emacs-pid))
                                       (format "t%sr%d" (format-time-string "%s") (random 1000000)))
          romacs-checkpoint--file nil
          romacs-checkpoint--last-signature nil
          romacs-checkpoint--last-ids nil
          romacs-checkpoint--writing nil)))

(defun romacs-checkpoint--meta ()
  "The `:checkpoint' plist naming this process."
  (list :version 1 :pid (emacs-pid) :proc-start (romacs-checkpoint--proc-start (emacs-pid))
        :boot-id (romacs-checkpoint--boot-id) :host (system-name)
        :server (bound-and-true-p romacs-server-name) :created-at (float-time)))

(defun romacs-checkpoint--directory ()
  "The checkpoint directory (`romacs-checkpoint-directory')."
  (file-name-as-directory
   (expand-file-name (or romacs-checkpoint-directory
                         (expand-file-name "checkpoints/" (warm-restart--base-directory))))))

(defun romacs-checkpoint--private-p (path expect-dir)
  "Non-nil when PATH is this user's private directory (EXPECT-DIR) or
regular file, no symlink (`romacs-checkpoint--private-attrs-p')."
  (let ((name (directory-file-name path)))
    (and (not (file-symlink-p name))
         (romacs-checkpoint--private-attrs-p (file-attributes name) (file-modes name 'nofollow)
                                             (user-uid) expect-dir))))

(defun romacs-checkpoint--trusted-dir-p (directory)
  "Non-nil when DIRECTORY is this user's own, private and no symlink."
  (romacs-checkpoint--private-p directory t))

(defun romacs-checkpoint--trusted-file-p (file)
  "Non-nil when FILE is this user's own regular file, private and no symlink."
  (romacs-checkpoint--private-p file nil))

(defun romacs-checkpoint--private-directory ()
  "The checkpoint directory, made private when new.
Signal an error when it is not this user's private one."
  (let ((directory (romacs-checkpoint--directory)))
    (unless (file-exists-p directory) (with-file-modes #o700 (make-directory directory t)))
    (unless (romacs-checkpoint--trusted-dir-p directory)
      (error "Not writing a checkpoint: %s is not a private directory of yours" directory))
    directory))

(defun romacs-checkpoint--own-file ()
  "This session's checkpoint file, in `romacs-checkpoint--private-directory'."
  (expand-file-name (format "checkpoint-%d-%s.image" (emacs-pid) romacs-checkpoint--token)
                    (romacs-checkpoint--private-directory)))

;;;; Which buffers

(defun romacs-checkpoint--candidate-p (buffer)
  "Non-nil when BUFFER may hold unsaved typed text, checked in memory only:
modified, not internal, and visiting a file, writable, or made read-only
in a mode that is no view's (`warm-restart-unsaved-p' then decides)."
  (and (buffer-modified-p buffer)
       (not (string-prefix-p " " (buffer-name buffer)))
       (or (buffer-local-value 'buffer-file-name buffer)
           (not (buffer-local-value 'buffer-read-only buffer))
           (not (provided-mode-derived-p (buffer-local-value 'major-mode buffer) 'special-mode)))))

(defun romacs-checkpoint--blocked (buffer)
  "Why a `warm-restart-blocker-functions' entry blocks BUFFER, or nil."
  (with-current-buffer buffer
    (condition-case err (warm-restart--blocker)
      (error (format "its blocker failed: %s" (error-message-string err))))))

(defun romacs-checkpoint--kept-out (buffer)
  "Why BUFFER's own text stays out of every checkpoint, or nil: no image
holds it (`warm-restart-kept-out-reason'), `warm-restart-exclude-reason'
says why, or it edits a password-store entry."
  (with-current-buffer buffer
    (or (warm-restart-kept-out-reason)
        (and (bound-and-true-p warm-restart-exclude-reason) (format "%s" warm-restart-exclude-reason))
        (and (derived-mode-p 'romacs-pass-edit-mode) "an unsaved password-store entry"))))

(defun romacs-checkpoint--excluded (buffer)
  "Why BUFFER's text never goes in a checkpoint, or nil: it or its base
buffer is kept out (`romacs-checkpoint--kept-out') or blocked."
  (let ((base (or (buffer-base-buffer buffer) buffer)))
    (or (romacs-checkpoint--kept-out buffer)
        (romacs-checkpoint--blocked buffer)
        (and (not (eq base buffer))
             (or (romacs-checkpoint--kept-out base) (romacs-checkpoint--blocked base))))))

(defun romacs-checkpoint--assess (buffer)
  "BUFFER's part in a checkpoint: (entry . PLAN-ENTRY), carried as
`warm-restart-plan' lays an entry out; (lost . NOTE), an unsaved buffer
it leaves out; or nil, as when BUFFER's base carries its text."
  (when (with-current-buffer buffer (warm-restart-unsaved-p))
    (let* ((why (romacs-checkpoint--excluded buffer)) (class (with-current-buffer buffer (warm-restart--classify)))
           (indirect (eq (car class) 'indirect)))
      (cond (why (cons 'lost (list :buffer (buffer-name buffer) :reason why :unsaved t)))
            ((and indirect (with-current-buffer (buffer-base-buffer buffer) (warm-restart-unsaved-p))) nil)
            ((memq (car class) '(file text indirect))
             (cons 'entry (list :name (buffer-name buffer) :strategy (if indirect 'text (car class)) :reason (cdr class)
                                :modified t :unsaved t :buffer buffer)))
            (class (cons 'lost (list :buffer (buffer-name buffer) :reason (cdr class) :unsaved t)))))))

(defvar romacs-checkpoint--views nil
  "Plan entries of views a checkpoint takes besides, at a restart's end.")

(defun romacs-checkpoint--scan ()
  "The unsaved buffers, as (:entries PLAN-ENTRIES :lost NOTES).
warm-restart.el loads only when a buffer may hold unsaved text."
  (let ((candidates (seq-filter #'romacs-checkpoint--candidate-p (buffer-list))) entries lost)
    (when candidates
      (require 'warm-restart)
      (dolist (buffer candidates)
        (pcase (romacs-checkpoint--assess buffer)
          (`(entry . ,entry) (push entry entries))
          (`(lost . ,note) (push note lost)))))
    (list :entries (append romacs-checkpoint--views (nreverse entries)) :lost (nreverse lost))))

(defun romacs-checkpoint--keys (entries)
  "The signature of plan ENTRIES: each buffer's id, text tick, file and name."
  (romacs-checkpoint--signature
   (mapcar (lambda (entry)
             (with-current-buffer (plist-get entry :buffer)
               (list (warm-restart--buffer-id) (warm-restart--tick)
                     buffer-file-name (buffer-name))))
           entries)))

;;;; Writing

(defun romacs-checkpoint--local-p (file)
  "Non-nil when no file name handler serves FILE's attributes (a remote
file's would): asked without calling one."
  (not (or (find-file-name-handler file 'file-attributes)
           (find-file-name-handler file 'verify-visited-file-modtime))))

(defun romacs-checkpoint--visited-attributes (file)
  "Return local FILE's attributes, following links as the visit did."
  (warm-restart-locally
    (let ((attributes (file-attributes file)))
      (if (stringp (file-attribute-type attributes))
          (let ((file-name-handler-alist nil))
            (file-attributes (file-truename file)))
        attributes))))

(defun romacs-checkpoint--disk-meta (record)
  "Add `:disk-meta' to RECORD, nil unless the visited file still matches.
An atomic replacement can preserve the modification time, so also
check the inode and device against `buffer-file-number'."
  (let* ((file (plist-get record :file))
         (attributes (and file (eq (plist-get record :strategy) 'file) (romacs-checkpoint--local-p file)
                          (verify-visited-file-modtime (current-buffer))
                          (romacs-checkpoint--visited-attributes file))))
    (plist-put record :disk-meta
               (and attributes (equal buffer-file-number (file-attribute-file-identifier attributes))
                    (list :size (file-attribute-size attributes)
                          :inode (file-attribute-inode-number attributes))))))

(defun romacs-checkpoint--record (entry blobs)
  "Plan ENTRY's image record (`warm-restart--record-or-companion'), its undo
kept to `romacs-checkpoint-undo-limit', `:undo-cut' when it was cut, and
its file's `romacs-checkpoint--disk-meta'."
  (with-current-buffer (plist-get entry :buffer)
    (pcase-let ((`(,undo . ,cut) (romacs-checkpoint--bounded-undo buffer-undo-list romacs-checkpoint-undo-limit)))
      (let ((record (let ((buffer-undo-list undo)) (warm-restart--record-or-companion entry blobs))))
        (if (plist-member record :lost)
            record
          (romacs-checkpoint--disk-meta (if cut (plist-put record :undo-cut t) record)))))))

(defun romacs-checkpoint--form (records lost meta)
  "A schema-1 image form of RECORDS, naming the buffers LOST left out and
the process META describes: no window, no global, no part."
  (list :schema warm-restart--schema :pid (emacs-pid) :created (format-time-string "%FT%T%z")
        :transcripts t :emacs-version emacs-version :checkpoint meta
        :buffers (cl-remove-if (lambda (r) (plist-member r :lost)) records)
        :frames nil :parts nil
        :lost (append lost (cl-loop for r in records when (plist-member r :lost)
                                    collect (list :buffer (plist-get r :lost) :reason (plist-get r :reason))))))

;;;; On its way to the disk

(defconst romacs-checkpoint--patience 30
  "Seconds anything waits for the disk at most.")

(defun romacs-checkpoint--settled (ticket)
  "Wait for TICKET (`romacs--session-image-settle'); what became of it, or
nil when the disk still had not taken it after `romacs-checkpoint--patience'
seconds.  A wait of over a second is said, and from then on C-g ends it,
also at the session's end, where quits are inhibited."
  (or (romacs--session-image-settle ticket 1)
      (let ((inhibit-quit nil))
        (setq quit-flag nil)
        (message "The disk has not taken the session image yet; %s" (substitute-command-keys "\\[keyboard-quit] stops waiting"))
        (redisplay)
        (romacs--session-image-settle ticket (1- romacs-checkpoint--patience)))))

(defun romacs-checkpoint--landed (ticket wait &optional removed)
  "What became of TICKET, waited for with WAIT (`romacs-checkpoint--settled');
nil while it is on its way.  Say when it, or what it REMOVED, may not last."
  (let ((landed (if wait (romacs-checkpoint--settled ticket) (romacs--session-image-settle ticket))))
    (when (cdr landed)
      (message (if removed "Checkpoint removed, but a power cut may bring it back: %s"
                 "Session image written, but it may not outlive a power cut: %s")
               (cdr landed)))
    landed))

(defun romacs-checkpoint--say-failure (what err)
  "Say that the checkpoint was not WHAT for ERR, unless just said; `failed'."
  (let ((failure (format "Checkpoint not %s: %s" what (error-message-string err))))
    (unless (equal failure romacs-checkpoint--failure) (message "%s" (setq romacs-checkpoint--failure failure)))
    'failed))

(defun romacs-checkpoint--collect (&optional wait)
  "Take what became of the checkpoint on its way, waiting for it with WAIT
\(`romacs-checkpoint--settled'), and say what went wrong.  Nil while it is
on its way, `failed' when the disk did not take it, which leaves the one
before it this session's, else t.  One that may not last holds no buffer."
  (or (null romacs-checkpoint--writing)
      (pcase-let ((`(,ticket ,file ,signature ,ids) romacs-checkpoint--writing))
        (condition-case err
            (when-let* ((landed (romacs-checkpoint--landed ticket wait (null file))))
              (setq romacs-checkpoint--writing nil romacs-checkpoint--file file romacs-checkpoint--failure nil
                    romacs-checkpoint--last-signature signature
                    romacs-checkpoint--last-ids (and (not (cdr landed)) ids))
              t)
          (error (setq romacs-checkpoint--writing nil)
                 (romacs-checkpoint--say-failure (if file "written" "removed") err))))))

(defun romacs-checkpoint--log (format &rest args)
  "Say FORMAT with ARGS where a log keeps it after the session's end."
  (princ (concat "romacs: " (apply #'format format args) "\n") #'external-debugging-output))

(defun romacs-checkpoint--clear (&optional background)
  "Delete this session's checkpoint, if it has one, also one on its way.
With BACKGROUND, do not wait for the disk; else log one it does not remove."
  (warm-restart-locally
    (romacs-checkpoint--own)
    (cancel-function-timers #'romacs-checkpoint--follow)
    (let* ((file (or romacs-checkpoint--file (nth 1 romacs-checkpoint--writing)))
           (ticket (and file (romacs--session-image-remove file))))
      (when file
        (setq romacs-checkpoint--writing (list ticket nil nil nil))
        ;; This session's until it is gone: a removal that fails is tried again.
        (setq romacs-checkpoint--file file romacs-checkpoint--last-signature nil romacs-checkpoint--last-ids nil)
        (unless background (ignore-error quit (romacs-checkpoint--collect t))
          (when romacs-checkpoint--file
            (romacs-checkpoint--log "the disk has not removed the checkpoint, which the next session may recover: %s" file)))))))

;;;; Writing it

(defun romacs-checkpoint--write-image (scan signature)
  "Have SCAN's buffers written to this session's checkpoint, whole or not at
all, as SIGNATURE says they are; the ids of those it holds."
  (pcase-let* ((file (romacs-checkpoint--own-file))
               (`(,form . ,ticket)
                (warm-restart--write-records
                 file (plist-get scan :entries) #'romacs-checkpoint--record
                 (lambda (records _renames)
                   (romacs-checkpoint--form records (plist-get scan :lost) (romacs-checkpoint--meta)))))
               (ids (mapcar (lambda (record) (plist-get record :id)) (plist-get form :buffers))))
    (setq romacs-checkpoint--writing (list ticket file signature ids))
    ids))

;;;###autoload
(defun romacs-checkpoint-now (&optional background)
  "Checkpoint the buffers holding unsaved text now, unless nothing changed.
Write this session's checkpoint when an unsaved buffer's text changed
since the last one, delete it when none is left, and do nothing
otherwise.  Return (:status written, cleared or skipped :file FILE
:buffers COUNT :ids IDS), IDS those of the buffers the checkpoint
holds.  The status is `failed', which was said, when the disk did not do
it, and `writing' while it has not yet: from Lisp, with BACKGROUND, that
is not waited for."
  (interactive)
  (warm-restart-locally
    (romacs-checkpoint--own)
    (if (not (romacs-checkpoint--collect (not background)))
        (list :status 'writing)
      (let* ((scan (romacs-checkpoint--scan))
             (signature (and (plist-get scan :entries) (romacs-checkpoint--keys (plist-get scan :entries))))
             (count (length (plist-get scan :entries))))
        (pcase (romacs-checkpoint--decide signature romacs-checkpoint--last-signature
                                          (and romacs-checkpoint--file t))
          ('clear (romacs-checkpoint--clear background)
                  (list :status (cond (romacs-checkpoint--writing 'writing) (romacs-checkpoint--file 'failed) (t 'cleared))
                        :file romacs-checkpoint--file :buffers 0 :ids nil))
          ('skip (list :status 'skipped :file romacs-checkpoint--file :buffers count :ids romacs-checkpoint--last-ids))
          (_ (let ((ids (romacs-checkpoint--write-image scan signature)))
               (list :status (cond ((or background (not (romacs-checkpoint--collect t))) 'writing)
                                   ((eq romacs-checkpoint--last-signature signature) 'written)
                                   (t 'failed))
                     :file (romacs-checkpoint--own-file) :buffers count :ids ids))))))))

(defun romacs-checkpoint--step (write)
  "Collect the checkpoint on its way; when none is and WRITE is non-nil,
start the next.  Look again in a second while one is.  After a failure
the next idle time tries again."
  (condition-case err (when (and (eq (romacs-checkpoint--collect) t) write) (romacs-checkpoint-now t))
    (error (romacs-checkpoint--say-failure "written" err)))
  (when romacs-checkpoint--writing
    (cancel-function-timers #'romacs-checkpoint--follow)
    (run-with-timer 1 nil #'romacs-checkpoint--follow)))

(defun romacs-checkpoint--busy-p ()
  "Non-nil when a key, a prompt or a recursive edit waits."
  (or (input-pending-p) (> (minibuffer-depth) 0) (> (recursion-depth) 0)))

(defun romacs-checkpoint--on-idle ()
  "Checkpoint from the idle timer, in the background."
  (unless noninteractive (romacs-checkpoint--step (not (romacs-checkpoint--busy-p)))))

(defun romacs-checkpoint--follow ()
  "Look what became of the checkpoint on its way.  Text typed since, when
the session is idle again, may have found it still there."
  (romacs-checkpoint--step (and (not (romacs-checkpoint--busy-p)) (current-idle-time)
                                (>= (float-time (current-idle-time)) romacs-checkpoint-idle-delay))))

(defun romacs-checkpoint--end (action)
  "End with this session's checkpoint gone, when ACTION is `clear', or with
its unsaved text of now in it.  No C-g cuts that short but where the disk
does not answer (`romacs-checkpoint--settled'): the session then ends all
the same, and says so where a log keeps it."
  (if (eq action 'clear)
      (romacs-checkpoint--clear)
    (when (memq (condition-case nil (plist-get (romacs-checkpoint-now) :status) ((error quit) 'failed))
                '(writing failed))
      (romacs-checkpoint--log "ending without the newest unsaved text; the last checkpoint: %s"
                              (or romacs-checkpoint--file "none")))))

(defun romacs-checkpoint--at-exit ()
  "On `kill-emacs-hook': delete this session's checkpoint when its text is
saved or let go (`romacs-checkpoint--exit-action'); else write it afresh
and keep it for the next session to recover.  A planned restart's end
decides after every hook instead (`romacs-checkpoint--at-handover')."
  (unless (bound-and-true-p romacs-keeper-restarting)
    (romacs-checkpoint--own)
    (let ((inhibit-quit t))
      (with-demoted-errors "Checkpoint at exit: %S"
        (romacs-checkpoint--end (romacs-checkpoint--exit-action (plist-get (romacs-checkpoint--scan) :entries)
                                                                romacs-checkpoint--exit-confirmed))))))

(defun romacs-checkpoint--ticks ()
  "Each buffer that may hold unsaved text with its text's tick, read from
memory: no package is asked, and nothing waits."
  (cl-loop for buffer in (buffer-list) when (romacs-checkpoint--candidate-p buffer)
           collect (cons buffer (buffer-chars-modified-tick buffer))))

(defun romacs-checkpoint--at-handover (held)
  "The last a session does whose successor restores an image that has HELD,
each text's buffer id and tick, and each view's typed data
\(`warm-restart--held-in'): delete its checkpoint only when that is all
its unsaved text as it is now.  Else write it, whether the mode is on or
not, for the successor to bring back (`romacs-checkpoint--after-restart').
The look asks packages, and one may edit: look until nothing changed
since, four times at most."
  (romacs-checkpoint--own)
  (let ((inhibit-quit t) (romacs-checkpoint--views nil) seen)
    (or (cl-loop repeat 4 do (setq seen (romacs-checkpoint--ticks))
                 (with-demoted-errors "Checkpoint at restart: %S"
                   (setq romacs-checkpoint--views (warm-restart--unheld-views held))
                   (let ((keys (romacs-checkpoint--keys (plist-get (romacs-checkpoint--scan) :entries))))
                     (romacs-checkpoint--end (and (cl-every (lambda (key) (member (take 2 key) held)) keys) 'clear))))
                 thereis (equal seen (romacs-checkpoint--ticks)))
        (progn (romacs-checkpoint--end 'keep)
               (romacs-checkpoint--log "ending while a buffer keeps changing; the last checkpoint: %s"
                                       (or romacs-checkpoint--file "none"))))))

(defun romacs-checkpoint--after-save ()
  "Delete this session's checkpoint once a save leaves no unsaved buffer."
  (romacs-checkpoint--own)
  (when (and (or romacs-checkpoint--file (nth 1 romacs-checkpoint--writing))
             (null (plist-get (romacs-checkpoint--scan) :entries)))
    (romacs-checkpoint--clear t)))

(provide 'romacs-checkpoint-write)
;;; romacs-checkpoint-write.el ends here
