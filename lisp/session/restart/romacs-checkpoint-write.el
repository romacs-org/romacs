;;; romacs-checkpoint-write.el --- The session's image, written while idle  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; While `romacs-checkpoint-mode' (romacs-checkpoint.el) is on, an idle
;; session writes its session image (warm-restart.el's records, written by
;; `romacs--session-image-write', whole or not at all): the one file, under
;; the warm-restart directory's checkpoints/, that a restart, a crash and a
;; reboot all go on from.  Its `:checkpoint' plist names the process that
;; wrote it.  It replaces auto-save files.  A confirmed quit deletes it.
;; An end nobody confirmed (a signal, a logout) writes it afresh and keeps
;; it, as GNU auto-saves then.
;;
;; An idle image costs what changed since the last one: a buffer is captured
;; again only once it did (`romacs-checkpoint--capture').  Changed text is
;; written at the next idle time, a moved point or window only every
;; `romacs-checkpoint-view-interval' seconds.  Between two buffers a waiting
;; key ends the round, and the disk is not waited for: the image counts as
;; written only once it is there (`romacs-checkpoint--collect').  Whoever
;; relies on one (a recovery about to delete another, the session's end)
;; waits for it.
;;
;; What warm restart leaves out never reaches it: decrypted and memory-only
;; text (warm-restart-kept-out.el), buffers a `warm-restart-blocker-functions'
;; entry blocks (an unsaved password-store entry), and secrets, which are
;; starred.  Nor, but in a planned restart's, do the kill ring and registers.
;; No file name handler (a remote file's) is asked anything.  An image is
;; written only into a private directory of this user's.
;; ledger/divergences VM2-SESSION-IMAGE.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'warm-restart-kept-out)
(require 'warm-restart-paths)

(declare-function warm-restart--blocker "warm-restart-capture" ())
(declare-function warm-restart--processes "warm-restart-capture" ())
(declare-function warm-restart--capture "warm-restart-capture" (entry))
(declare-function warm-restart--captured-record "warm-restart-capture" (captured) t)
(declare-function warm-restart--captured-blob "warm-restart-capture" (captured) t)
(declare-function warm-restart--image "warm-restart-capture" (session captured again))
(declare-function warm-restart--write-image "warm-restart-capture" (file image head))
(declare-function warm-restart--entry "warm-restart-capture" (buffer))
(declare-function warm-restart--session "warm-restart-capture" (plan))
(declare-function warm-restart--file-gone-p "warm-restart-capture" ())
(declare-function warm-restart--head "warm-restart-capture" ())
(declare-function romacs--session-image-remove "session_image.rs" (file))
(declare-function romacs--session-image-settle "session_image.rs" (ticket &optional seconds))
(defvar warm-restart-exclude-reason)
(defvar warm-restart-left-out)
(defvar desktop-save-buffer)
(defvar warm-restart-unattended)
(defvar romacs-server-name)
(defvar romacs-keeper-restarting)
(defvar warm-restart--operation)

;;;; Options

(defgroup romacs-checkpoint nil
  "The session's image: written while idle, and gone on from after its end."
  :group 'environment)

(defcustom romacs-checkpoint-idle-delay 15
  "Seconds of idleness after which the session's image is written.
Takes effect when `romacs-checkpoint-mode' is next turned on."
  :type 'number)

(defcustom romacs-checkpoint-view-interval 300
  "Seconds between checkpoints while only the view changes: where point
is, the windows, a saved buffer's mode.  Changed work is checkpointed at
the next idle time, and all of it when the session ends."
  :type 'number)

(defcustom romacs-checkpoint-directory nil
  "Directory of session images.
nil means checkpoints/ in the warm-restart directory."
  :type '(choice (const nil) directory))

(defcustom romacs-checkpoint-auto-recover t
  "Non-nil means a starting session goes on from the last one's image, and
recovers what others left unsaved.  nil means it only says that there is
unsaved text, and which commands recover or discard it."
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

(defvar romacs-checkpoint--written nil
  "This session's image on the disk, or nil: (:file FILE :marks MARKS :ids
IDS :text TEXT :time TIME), MARKS each `romacs-checkpoint--mark' of a
buffer captured for it, IDS those of the buffers in it, TEXT all of it but
the buffers' own text and its date, and TIME when it was last found true.
Nobody relies on one that is `:uncertain', which may not outlive a power
cut.")

(defvar romacs-checkpoint--writing nil
  "The image on its way to the disk, (TICKET . WRITTEN), or nil: WRITTEN is
what `romacs-checkpoint--written' says once it is there, and not before.")

(defvar romacs-checkpoint--timer nil "The idle timer writing checkpoints.")

(defvar romacs-checkpoint--exit-confirmed nil
  "Non-nil when the user confirmed the session's end, letting its unsaved
text go: bound around `kill-emacs' by `save-buffers-kill-emacs' once
every question was answered, and by the server's stop.  The GUI's quit,
which runs no `kill-emacs-hook', deletes the checkpoint itself
\(`romacs-gui-quit-confirmed').")

;;;; Pure decisions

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
          romacs-checkpoint--written nil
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
      (user-error "Not writing a checkpoint: %s is not a private directory of yours" directory))
    directory))

(defun romacs-checkpoint--own-file ()
  "This session's checkpoint file, in `romacs-checkpoint--private-directory'."
  (expand-file-name (format "checkpoint-%d-%s.image" (emacs-pid) romacs-checkpoint--token)
                    (romacs-checkpoint--private-directory)))

;;;; Which buffers

(defun romacs-checkpoint--kept-out (buffer)
  "Why BUFFER's own text stays out of every checkpoint, or nil: no image
holds it (`warm-restart-kept-out-reason'), `warm-restart-exclude-reason'
says why, it edits a password-store entry, or a
`warm-restart-blocker-functions' entry blocks it."
  (with-current-buffer buffer
    (or (warm-restart-kept-out-reason)
        (and (bound-and-true-p warm-restart-exclude-reason) (format "%s" warm-restart-exclude-reason))
        (and (derived-mode-p 'romacs-pass-edit-mode) "an unsaved password-store entry")
        (warm-restart--blocker))))

(defun romacs-checkpoint--entry (buffer)
  "BUFFER's entry (`warm-restart--entry') in this session's own image, one
kept out of it (`romacs-checkpoint--kept-out', itself or its base buffer)
left out and named.  A buffer that fails is left out alone."
  (condition-case err
      (when-let* ((entry (warm-restart--entry buffer)))
        (if-let* ((why (or (romacs-checkpoint--kept-out buffer)
                           (and-let* ((base (buffer-base-buffer buffer))) (romacs-checkpoint--kept-out base)))))
            (append (list :strategy 'dropped :reason why) entry)
          entry))
    (error (list :name (buffer-name buffer) :strategy 'dropped :buffer buffer
                 :reason (format "it cannot be told what it holds: %s" (error-message-string err))
                 :unsaved (buffer-modified-p buffer)))))

(defun romacs-checkpoint--mark (captured)
  "What in the current buffer, CAPTURED for an image, a change of the
user's work changes: its id, text, names, what is unsaved of it and
whether the image has its text, as when its file goes.  A view its package
restores changes its text by itself; what counts of it is what the user
typed there."
  (let ((record (warm-restart--captured-record captured)))
    (append (list (plist-get record :id) (buffer-name) buffer-file-name (and (warm-restart--captured-blob captured) t))
            (if (eq (plist-get record :strategy) 'handler)
                (list (plist-get record :unsaved))
              (list (buffer-modified-p) (buffer-chars-modified-tick))))))

(defun romacs-checkpoint--local-p (file)
  "Non-nil when no file name handler serves FILE's attributes (a remote
file's would): asked without calling one."
  (not (or (find-file-name-handler file 'file-attributes)
           (find-file-name-handler file 'verify-visited-file-modtime))))

(defun romacs-checkpoint--visited-attributes (file)
  "Return local FILE's attributes, following links as the visit did."
  (warm-restart--locally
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

(cl-defstruct (romacs-checkpoint--seen (:constructor romacs-checkpoint--seen (key entry captured mark)))
  "A buffer as an image found it: its ENTRY (`romacs-checkpoint--entry', nil
for an internal one), CAPTURED unless it is left out
\(`warm-restart--capture'), and its MARK (`romacs-checkpoint--mark'), all
true while its KEY (`romacs-checkpoint--key') is."
  key entry captured mark)

(defvar romacs-checkpoint--captured (make-hash-table :test #'eq)
  "The `romacs-checkpoint--seen' of each buffer that need not be looked at
again until its key changes.")

(defun romacs-checkpoint--key ()
  "What an image's idea of the current buffer was made from."
  (list (buffer-modified-tick) (buffer-modified-p) (buffer-name) buffer-file-name major-mode buffer-read-only
        default-directory buffer-file-coding-system (visited-file-modtime) (point) (mark t) mark-active
        (point-min) (point-max) (get-buffer-process (current-buffer)) desktop-save-buffer warm-restart-left-out
        (bound-and-true-p warm-restart-exclude-reason) (warm-restart--file-gone-p)))

(defun romacs-checkpoint--lasting-p (entry)
  "Whether a buffer's ENTRY and what is captured by it hold until its key
changes.  Not where they come from elsewhere: a view's package keeps its
data itself, and what keeps unsaved text out may end."
  (pcase (plist-get entry :strategy)
    ('handler nil)
    ('dropped (not (plist-get entry :unsaved)))
    (_ t)))

(defun romacs-checkpoint--look (buffer)
  "BUFFER's `romacs-checkpoint--seen', the one kept while its key is true."
  (with-current-buffer buffer
    (let ((key (romacs-checkpoint--key)) (seen (gethash buffer romacs-checkpoint--captured)))
      (if (and seen (equal (romacs-checkpoint--seen-key seen) key))
          seen
        (let* ((entry (romacs-checkpoint--entry buffer))
               (captured (and entry (not (eq (plist-get entry :strategy) 'dropped)) (warm-restart--capture entry)))
               (seen (romacs-checkpoint--seen
                      key entry captured
                      (and captured (romacs-checkpoint--mark captured)))))
          (if (romacs-checkpoint--lasting-p entry)
              (puthash buffer seen romacs-checkpoint--captured)
            (remhash buffer romacs-checkpoint--captured))
          seen)))))

(defun romacs-checkpoint--view (patient)
  "Each buffer's `romacs-checkpoint--seen', or `interrupted' when a key
waits and PATIENT is nil: what was captured by then is kept."
  (catch 'key
    (maphash (lambda (buffer _) (unless (buffer-live-p buffer) (remhash buffer romacs-checkpoint--captured)))
             romacs-checkpoint--captured)
    (cl-flet ((yield () (when (and (not patient) (input-pending-p)) (throw 'key 'interrupted))))
      (prog1 (mapcar (lambda (buffer) (yield) (romacs-checkpoint--look buffer)) (buffer-list))
        (yield)))))

(defun romacs-checkpoint--image-of (view)
  "VIEW (`romacs-checkpoint--view') as an image (`warm-restart--image')."
  (let ((plan (list :buffers (delq nil (mapcar #'romacs-checkpoint--seen-entry view))
                    :processes (warm-restart--processes))))
    (warm-restart--image (warm-restart--session plan) (delq nil (mapcar #'romacs-checkpoint--seen-captured view))
                         (lambda (buffer) (romacs-checkpoint--seen-captured (romacs-checkpoint--look buffer))))))

;;;; Writing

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
        (message "The disk has not taken the session image yet; C-g stops waiting")
        (redisplay)
        (romacs--session-image-settle ticket (1- romacs-checkpoint--patience)))))

(defun romacs-checkpoint--landed (ticket wait)
  "What became of TICKET, waited for with WAIT (`romacs-checkpoint--settled');
nil while it is on its way.  Say when it may not last."
  (let ((landed (if wait (romacs-checkpoint--settled ticket) (romacs--session-image-settle ticket))))
    (when (cdr landed)
      (message "Session image written, but it may not outlive a power cut: %s" (cdr landed)))
    landed))

(defun romacs-checkpoint--collect (&optional wait)
  "Take what became of the checkpoint on its way, and say what went wrong:
the one place that does, so whoever asks first tells the user, once.
With WAIT, wait for it (`romacs-checkpoint--settled').  Non-nil when
none is on its way any more.  One the disk did not take leaves the one
before it this session's."
  (or (null romacs-checkpoint--writing)
      (pcase-let ((`(,ticket . ,written) romacs-checkpoint--writing))
        (condition-case err
            (when-let* ((landed (romacs-checkpoint--landed ticket wait)))
              (setq romacs-checkpoint--writing nil
                    romacs-checkpoint--written (append (and (cdr landed) '(:uncertain t)) written))
              t)
          (error (setq romacs-checkpoint--writing nil)
                 (message "Checkpoint not written: %s" (error-message-string err))
                 t)))))

(defun romacs-checkpoint--remove (file)
  "Remove the image FILE behind what is on its way to the disk, so no late
write undoes it, waiting for the disk as `romacs-checkpoint--settled' does;
nil when that has not removed it yet."
  (romacs-checkpoint--settled (romacs--session-image-remove file)))

(defun romacs-checkpoint--handed-over-p ()
  "Non-nil once this session's image is its successor's."
  (bound-and-true-p romacs-keeper-restarting))

(defun romacs-checkpoint--log (format &rest args)
  "Say FORMAT with ARGS where a log keeps it after the session's end."
  (princ (concat "romacs: " (apply #'format format args) "\n") #'external-debugging-output))

(defun romacs-checkpoint--clear ()
  "Delete this session's image, if it has one, also one on its way, and
stop following it: nothing writes it again but the next idle time.  One
the disk does not remove stays this session's, and is named."
  (warm-restart--locally
    (romacs-checkpoint--own)
    (cancel-function-timers #'romacs-checkpoint--follow)
    (unless (romacs-checkpoint--handed-over-p)
      (let ((files (list (plist-get romacs-checkpoint--written :file) (plist-get (cdr romacs-checkpoint--writing) :file))))
        (setq romacs-checkpoint--writing nil romacs-checkpoint--written nil)
        (dolist (file (delete-dups (delq nil files)))
          (let ((removed (condition-case nil (romacs-checkpoint--remove file) ((error quit) nil))))
            (cond ((null removed)
                   (setq romacs-checkpoint--written (list :file file :time 0))
                   (romacs-checkpoint--log "the disk has not removed the session image, which the next session may go on from: %s" file))
                  ((cdr removed)
                   (romacs-checkpoint--log "the session image is removed, but a power cut may bring it back: %s (%s)" file (cdr removed)))))))
      (clrhash romacs-checkpoint--captured))))

(defun romacs-checkpoint--due (marks last interval)
  "How far a session whose buffers have MARKS is from LAST, what
`romacs-checkpoint--written' says of its image on the disk: `work' when
there is none or the user's work changed, `view' when INTERVAL seconds
have gone, in which anything else may have, as where point is, else nil."
  (cond ((or (null last) (not (seq-set-equal-p marks (plist-get last :marks)))) 'work)
        ((>= (- (float-time) (plist-get last :time)) interval) 'view)))

;;;###autoload
(defun romacs-checkpoint-now (&optional background)
  "Write this session's image now, unless nothing changed.
Return (:status STATUS :file FILE :buffers COUNT), COUNT those the image
holds.  STATUS is `written', `skipped', `failed', which was said, or
`writing' when the disk has not taken it yet.  From Lisp, with BACKGROUND,
neither the user nor the disk is waited for: the status is then `writing',
`skipped' also when only the view changed less than
`romacs-checkpoint-view-interval' ago, or `interrupted' by a key."
  (interactive)
  (warm-restart--locally
    (require 'warm-restart)
    (romacs-checkpoint--own)
    (let ((warm-restart-unattended t))
      (cond ((romacs-checkpoint--handed-over-p) (list :status 'handed-over))
            ;; One that failed is no loss: this one is written in its place.
            ;; One the disk does not take leaves none a chance.
            ((not (romacs-checkpoint--collect (not background))) (list :status 'writing))
            (t (romacs-checkpoint--write-view background))))))

(defun romacs-checkpoint--write-view (background)
  "Look at this session and write its image if due: `romacs-checkpoint-now'."
  (let* ((view (romacs-checkpoint--view (not background))) (last romacs-checkpoint--written)
         (marks (and (listp view) (delq nil (mapcar #'romacs-checkpoint--seen-mark view))))
         (due (and (listp view) (romacs-checkpoint--due marks last (if background romacs-checkpoint-view-interval 0))))
         (file (and due (romacs-checkpoint--own-file))) (head (and due (warm-restart--head)))
         (image (and due (romacs-checkpoint--image-of view))))
    (cond ((eq view 'interrupted) (list :status 'interrupted))
          ((and image (or (eq due 'work) (not (equal (car image) (plist-get last :text)))))
           (romacs-checkpoint--write-image file image head marks background))
          (t (when image (plist-put romacs-checkpoint--written :time (float-time)))
             (list :status 'skipped :file (plist-get last :file) :buffers (length (plist-get last :ids)))))))

(defun romacs-checkpoint--write-image (file image head marks &optional background)
  "Write IMAGE, of buffers with MARKS, and its HEAD to FILE as this
session's; what `romacs-checkpoint-now' returns."
  (let* ((ids (mapcar (lambda (record) (plist-get record :id)) (nth 2 image)))
         (written (list :file file :marks marks :ids ids :text (car image) :time (float-time)))
         (before romacs-checkpoint--written))
    (setq romacs-checkpoint--writing (cons (warm-restart--write-image file image head) written))
    (list :status (cond ((or background (not (romacs-checkpoint--collect t))) 'writing)
                        ((eq romacs-checkpoint--written before) 'failed)
                        (t 'written))
          :file file :buffers (length ids))))

(defun romacs-checkpoint--step (write)
  "Collect the checkpoint on its way; when none is and WRITE is non-nil,
start the next.  Look again in a second while one is.  After a failure
the next idle time tries again."
  (with-demoted-errors "Checkpoint not written: %S"
    (when (and (romacs-checkpoint--collect) write) (romacs-checkpoint-now t)))
  (when romacs-checkpoint--writing
    (cancel-function-timers #'romacs-checkpoint--follow)
    (run-with-timer 1 nil #'romacs-checkpoint--follow)))

(defun romacs-checkpoint--busy-p ()
  "Non-nil when a key, a prompt or a recursive edit waits, or while a
session is handed over: its image is a successor's, or not yet all here."
  (or (input-pending-p) (> (minibuffer-depth) 0) (> (recursion-depth) 0) (bound-and-true-p warm-restart--operation)))

(defun romacs-checkpoint--on-idle ()
  "Checkpoint from the idle timer, in the background."
  (unless noninteractive (romacs-checkpoint--step (not (romacs-checkpoint--busy-p)))))

(defun romacs-checkpoint--follow ()
  "Look what became of the checkpoint on its way.  Text typed since, when
the session is idle again, may have found it still there."
  (romacs-checkpoint--step (and (not (romacs-checkpoint--busy-p)) (current-idle-time)
                                (>= (float-time (current-idle-time)) romacs-checkpoint-idle-delay))))

(defun romacs-checkpoint--at-exit ()
  "On `kill-emacs-hook': delete this session's image when the user
confirmed the end, else write it afresh and keep it for the next session:
no C-g cuts that short, but where the disk does not answer
\(`romacs-checkpoint--settled'); the session then ends all the same, its
last image kept, and says so.  A planned restart's is the successor's."
  (let ((inhibit-quit t))
    (condition-case err
        (if romacs-checkpoint--exit-confirmed
            (romacs-checkpoint--clear)
          (clrhash romacs-checkpoint--captured)
          (when (memq (plist-get (romacs-checkpoint-now) :status) '(writing failed)) (romacs-checkpoint--say-lost)))
      ((error quit) (message "Checkpoint at exit: %s" (error-message-string err))
                    (unless romacs-checkpoint--exit-confirmed (romacs-checkpoint--say-lost))))))

(defun romacs-checkpoint--say-lost ()
  "Say, where a log keeps it too, that this session ends without its text."
  (let ((last romacs-checkpoint--written))
    (romacs-checkpoint--log "ending without the newest unsaved text: %s"
                            (if last (format "%s is from %s" (plist-get last :file)
                                             (format-time-string "%F %T" (plist-get last :time)))
                              "no session image was written"))))

(provide 'romacs-checkpoint-write)
;;; romacs-checkpoint-write.el ends here
