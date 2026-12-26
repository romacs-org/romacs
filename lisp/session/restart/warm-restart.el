;;; warm-restart.el --- Carry a session into a new Romacs process  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
;; Derived from warm-restart.el (a GNU Emacs package for the same hand-off
;; between two Emacs processes) by Thanos Apollo, version 0.4.1.

;;; Commentary:

;; A session image is the work a user has open: buffers with their unsaved
;; text, point, mark, narrowing and undo; the window layout of each frame;
;; the kill ring and registers.  A new process, of this build or a newer
;; one, reads it after its own init and recreates that state; all code
;; comes from the new build.  Unsaved text always travels in the image, so
;; a restart never loses it: a restore that fails keeps the image and says
;; where it is.  An image is made first and the session looked at again
;; before it is written, so what other turns did meanwhile is in it.
;;
;; How a buffer behaves is not in it: the new session's init and mode hooks
;; decide that, so a restarted session is the one its init makes.  A file
;; gets its mode from `normal-mode'; a buffer without one keeps its major
;; mode when the new session defines it, and is plain text otherwise.
;; Histories and recent files are savehist's and recentf's, which save them
;; as this process ends.
;;
;; `romacs-restart' writes an image, ends this process and starts the next
;; one with `--restore IMAGE'.  `warm-restart-plan' says, as data, what an
;; image would carry and why each other buffer is not carried.  The
;; keeper holds resources for the new session to reclaim.
;;
;; Packages take part without loading this file:
;; - `warm-restart-blocker-functions' (global or buffer-local) name why a
;;   buffer cannot be handed over now; a restart refuses until none does.
;; - `warm-restart-regenerable' (buffer-local) marks a view its package
;;   rebuilds, which is listed and not carried.
;; - `warm-restart-left-out' (buffer-local) keeps a buffer out of every
;;   image, unsaved edits and all; the restored session names it.  So
;;   are decrypted and memory-only files (warm-restart-kept-out.el).
;; - `warm-restart-text-elsewhere' (buffer-local) is the hash of a text
;;   not lost with its file (a sent message's draft never saved).
;; - desktop.el's `desktop-save-buffer' and `desktop-buffer-mode-handlers'
;;   carry a buffer as its package's own data instead of its text;
;;   `warm-restart-unsaved-data-function' (buffer-local) says what of it a
;;   user typed and nothing else holds.
;; - A package whose buffer is carried as text but has data of its own (a
;;   mail draft's transport) makes `desktop-locals-to-save' buffer-local and
;;   adds its variables; they are carried, and so are its minor modes with
;;   a `desktop-minor-mode-handlers' entry, restored through it.
;; - A handler that would attach live resources checks
;;   `warm-restart-passive' and defers to `warm-restart-activate-functions',
;;   which run once every buffer exists.
;;
;; The image is `romacs--session-image-write''s container: one printed
;; plist, read back with `read', and the raw text of each carried buffer
;; beside it.  Buffers are named in it by `warm-restart-buffer-id', never
;; by name.
;;
;; warm-restart-image.el defines the format and package hooks.
;; warm-restart-capture.el writes records for both restarts and checkpoints.
;; warm-restart-restore.el coordinates warm-restart-buffer.el and
;; warm-restart-windows.el.  warm-restart-launch.el starts the next process.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(require 'warm-restart-image)
(require 'warm-restart-paths)
(require 'warm-restart-capture)
(require 'warm-restart-windows)
(require 'warm-restart-restore)
(require 'warm-restart-launch)
(require 'romacs-checkpoint)

(declare-function romacs--isolate-pump "isolate" (timeout &optional park))
(declare-function romacs--timer-check "timer.rs" ())

(declare-function romacs-agent-load-session "romacs-agent-fold" (id))
(declare-function romacs-agent-tools--deliver "romacs-agent-wake" (session text delivered &optional valid messages kind))
(declare-function romacs-agent-tools--restart-wake-file "romacs-agent-tools" (session))
(declare-function romacs-agent-mark "romacs-agent-core" (id kind on))
(declare-function romacs-agent-id "romacs-agent-core" (session))

(defvar romacs-keeper-restarting)

;;;; Planning and writing a session

;;;###autoload
(defun warm-restart-plan ()
  "What a session image made now would carry, as a plist.
:buffers lists (:name NAME :strategy STRATEGY :reason REASON :modified
FLAG :unsaved FLAG) per buffer, internal ones aside, :unsaved when it
holds unsaved typed text (`warm-restart-unsaved-p'); :processes lists the
live processes."
  (list :buffers (cl-loop for buffer in (buffer-list)
                          for entry = (with-current-buffer buffer (warm-restart--classify))
                          when entry
                          collect (list :name (buffer-name buffer) :strategy (car entry) :reason (cdr entry)
                                        :modified (and (buffer-modified-p buffer) t)
                                        :unsaved (with-current-buffer buffer (warm-restart-unsaved-p))
                                        :buffer buffer))
        :processes (warm-restart--processes)))

(defun warm-restart--register (value)
  "Register VALUE as data: a position becomes (file-query FILE POS) in a
file's buffer or (warm-restart-position ID POS) in another carried one.
nil when it cannot be carried, or is a secret."
  (cond ((warm-restart--secret-p value) nil)
        ((markerp value)
         (let ((buffer (marker-buffer value)))
           (cond ((null buffer) nil)
                 ((buffer-file-name buffer) (list 'file-query (warm-restart--file-name buffer) (marker-position value)))
                 (t (list 'warm-restart-position (with-current-buffer buffer (warm-restart--buffer-id))
                          (marker-position value))))))
        (t (let ((value (warm-restart--strip value))) (and (warm-restart--portable-p value) value)))))

(defun warm-restart--globals ()
  "The session-wide part of an image, and what of it is lost.
The kill ring's secrets (`warm-restart--secret-p') are left out."
  (let ((registers (mapcar (lambda (cell) (cons (car cell) (warm-restart--register (cdr cell)))) register-alist))
        (kills (seq-remove #'warm-restart--secret-p kill-ring)))
    (list :kill-ring (mapcar #'substring-no-properties kills)
          :yank-index (- (length kills) (length (seq-remove #'warm-restart--secret-p kill-ring-yank-pointer)))
          :registers (cl-remove-if-not #'cdr registers)
          :lost (cl-loop for (char . value) in registers unless value
                         collect (list :register (if (characterp char) (single-key-description char) char) :reason "not data")))))

(defun warm-restart--omissions (plan records globals)
  "List what PLAN, RECORDS and GLOBALS leave out of the image, a buffer
whose text is nowhere else marked `:unsaved'."
  (append (cl-loop for entry in (plist-get plan :buffers)
                   when (eq (plist-get entry :strategy) 'dropped)
                   collect (append (list :buffer (plist-get entry :name) :reason (plist-get entry :reason))
                                   (and (or (plist-get entry :unsaved)
                                            (and (buffer-live-p (plist-get entry :buffer))
                                                 (with-current-buffer (plist-get entry :buffer) (warm-restart--file-gone-p))))
                                        (list :unsaved t))))
          (cl-loop for record in records when (plist-member record :lost)
                   collect (append (list :buffer (plist-get record :lost) :reason (plist-get record :reason))
                                   (and (plist-get record :failed) (list :failed t))))
          (mapcar (lambda (process) (append process (list :reason "ends with this process")))
                  (plist-get plan :processes))
          (plist-get globals :lost)))

(defun warm-restart--session-form (plan records renames)
  "Build PLAN's session image form from RECORDS and their window RENAMES."
  (let ((globals (unless warm-restart-fresh (warm-restart--globals))))
    (append (list :schema warm-restart--schema :pid (emacs-pid) :created (format-time-string "%FT%T%z")
                  :transcripts t :emacs-version emacs-version
                  :buffers (cl-remove-if (lambda (r) (plist-member r :lost)) records)
                  :frames (and (not (eq warm-restart-fresh 'unsaved))
                               (warm-restart--renamed-in (warm-restart--frames) renames))
                  :parts (and (not warm-restart-fresh) (warm-restart--parts))
                  :lost (warm-restart--omissions plan records globals))
            (cl-loop for (key value) on globals by #'cddr
                     unless (eq key :lost) append (list key value)))))

(defun warm-restart--session-record (entry blobs)
  "Plan ENTRY's record in a session image.  An edited file's says which
file on disk its buffer read, as a checkpoint's does."
  (let ((record (warm-restart--record-or-companion entry blobs)))
    (if (plist-get record :blob)
        (with-current-buffer (plist-get entry :buffer) (romacs-checkpoint--disk-meta record))
      record)))

(defun warm-restart--refuse-blocked (plan)
  "Signal `warm-restart-blocked' when a buffer of PLAN is."
  (when-let* ((blocked (warm-restart--entries plan 'blocked)))
    (signal 'warm-restart-blocked
            (mapcar (lambda (e) (format "%s: %s" (plist-get e :name) (plist-get e :reason))) blocked))))

(defun warm-restart--write-true (file planner)
  "Write FILE of the plan PLANNER makes: (TICKET . HELD), HELD what it holds
\(`warm-restart--held-in').
Packages are asked for their data meanwhile, and one that waits lets other
turns run.  So the image is made first and the session looked at again
\(`warm-restart--look'); when that differs it is all made anew, at most
four times.  Signal an error then, naming the buffers that kept changing."
  (pcase-let ((`(,plan . ,seen) (warm-restart--look planner)) (moved nil))
    (or (cl-loop repeat 4 do (warm-restart--refuse-blocked plan)
                 thereis (pcase (warm-restart--write-records
                                 file (cl-remove 'dropped (plist-get plan :buffers) :key (lambda (e) (plist-get e :strategy)))
                                 #'warm-restart--session-record
                                 (lambda (records renames) (warm-restart--session-form plan records renames))
                                 (lambda ()
                                   (pcase-let ((`(,again . ,now) (warm-restart--look planner)))
                                     (setq moved (cl-set-exclusive-or seen now :test #'equal) plan again seen now)
                                     (null moved))))
                           (`(,form . ,ticket) (cons ticket (warm-restart--held-in form seen)))))
        (error "What an image would hold keeps changing: %s"
               (string-join (delete-dups (mapcar (lambda (e) (plist-get (car e) :name)) moved)) ", ")))))

(defun warm-restart--write (&optional plan file)
  "Write FILE of PLAN as `warm-restart-write' does: (FILE . HELD), HELD what
it holds (`warm-restart--held-in')."
  (when (eq warm-restart--operation 'restore)
    (signal 'warm-restart-blocked (list (warm-restart--obstacle))))
  (let* ((file (or file (warm-restart--image-name))) (landed nil)
         (written (warm-restart--write-true file (lambda () (warm-restart--fresh-plan (or plan (warm-restart-plan)))))))
    ;; Late, after a C-g or the time-out, it would be a restart's nobody made.
    (unwind-protect (setq landed (romacs-checkpoint--landed (car written) t))
      (unless landed (romacs--session-image-remove file)))
    (if landed (cons file (cdr written)) (error "The disk has not taken the session image: %s" file))))

;;;###autoload
(defun warm-restart-write (&optional plan file)
  "Write a session image to FILE: of every buffer, or of PLAN's (a
`warm-restart-plan').  Return FILE once it is on the disk.  Signal
`warm-restart-blocked' during restore or when a buffer is blocked."
  (car (warm-restart--write plan file)))

;;;; Immediate restore

(defcustom warm-restart-part-wait 30
  "Seconds to wait for image part readers in an interactive restore.
On timeout the restore stops before applying buffers and keeps the image."
  :group 'warm-restart
  :type 'number)

(defun warm-restart--restore-parts-now (form)
  "The problems of FORM's parts, waiting for their readers here, at most
`warm-restart-part-wait' seconds: a restore asked of a running session.
The wait pumps what readers wait on, processes, timers and worker VMs'
answers, never the keyboard; past it the restore stops before any buffer
comes back, the image kept."
  (let ((result :pending) (deadline (+ (float-time) warm-restart-part-wait)))
    (warm-restart--restore-parts form (lambda (problems) (setq result problems)))
    (while (and (eq result :pending) (< (float-time) deadline))
      ;; Subprocesses, then worker VMs, then timers: a reader may be told
      ;; it is through by any of them.
      (accept-process-output nil 0.02)
      (when (fboundp 'romacs--isolate-pump) (romacs--isolate-pump 0.02))
      (when (fboundp 'romacs--timer-check) (romacs--timer-check)))
    (when (eq result :pending)
      (error "A part of the image was not through in %s s: no buffer restored" warm-restart-part-wait))
    result))

(defun warm-restart--apply (form blobs)
  "Recreate FORM's buffers with BLOBS, and its globals.
Return the restore's state: FORM, the records, the buffers by id, and
the problems so far."
  (let ((records (warm-restart--prepare form)) (buffers (make-hash-table :test #'equal))
        (problems (warm-restart--restore-parts-now form)))
    (dolist (record (warm-restart--ordered records))
      (setq problems (nconc (warm-restart--restore-one record blobs buffers) problems)))
    (warm-restart--applied form records buffers problems)))

;;;###autoload
(defun warm-restart-adopt-pending (server)
  "Restore the image a restart of server SERVER left, when this server was
started by someone else (a launcher) before the restart's successor."
  (when-let* ((image (and (not warm-restart--operation) (warm-restart--pending-image server))))
    (warm-restart-restore-image image)))

;;;###autoload
(defun warm-restart-restore-image (file &optional startup)
  "Restore the session image FILE over this session; return the report.
Under STARTUP, as `--restore' passes it, the restore begins once the
session serves, a record a turn of the command loop
\=(`warm-restart--restore-later'), and the value is nil.  An image a
restart wrote is claimed first, by a rename, and deleted once its text is
back and this session's own checkpoint holds what is unsaved of it; it
stays, and the report's :file names it, when any may not have arrived."
  (interactive (list (read-file-name "Session image: " (warm-restart--directory) nil t)))
  (warm-restart--begin 'restore)
  (let (scheduled)
    (unwind-protect
        (if startup
            (progn
              (run-at-time 0 nil #'warm-restart--restore-later file)
              (setq warm-restart-windows-awaited t)
              (setq scheduled t)
              nil)
          (warm-restart--restore-now file))
      (unless scheduled (setq warm-restart--operation nil)))))

(defun warm-restart--restore-now (file)
  "Apply FILE synchronously and return its restore report."
  (warm-restart-locally
    (let* ((start (float-time)) (image (romacs-checkpoint--image file))
           (state (condition-case err
                      (pcase-let ((`(,form . ,blobs) (warm-restart--read (warm-restart--claim image))))
                        (warm-restart--apply form blobs))
                    ((error quit) (list :error (error-message-string err))))))
      (warm-restart--report image start state))))

;;;; Commands

(defun warm-restart--describe (entry)
  "One line describing a `lost' or problem ENTRY."
  (let ((what (cl-loop for key in '(:process :buffer :register :variable :lock :activate :frame :image :part)
                       when (plist-member entry key) return (format "%s %s" (substring (symbol-name key) 1)
                                                                    (plist-get entry key)))))
    (format "  %s: %s" (or what "?") (plist-get entry :reason))))

;;;###autoload
(defun warm-restart-report ()
  "Show what the last restore carried, did not carry, and what went wrong."
  (interactive)
  (let ((report warm-restart-last-report))
    (with-current-buffer (get-buffer-create "*Warm Restart*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "Image: %s\nBuffers restored: %s\n\nCarried in companions:\n" (plist-get report :file)
                        (plist-get report :buffers))
                (mapconcat (lambda (c) (format "  buffer %s: its text is in %s" (plist-get c :buffer) (plist-get c :carried-in)))
                           (plist-get report :companions) "\n")
                "\n\nNot carried:\n"
                (mapconcat #'warm-restart--describe (plist-get report :lost) "\n")
                "\n\nProblems:\n"
                (mapconcat #'warm-restart--describe (append (plist-get report :problems) (plist-get report :locks)) "\n")
                (format "\n\nSteps (%.2f s in all; waited, took):\n" (or (plist-get report :seconds) 0))
                (mapconcat (lambda (step)
                             (format "  %6.3f %6.3f  %s" (plist-get step :wait) (plist-get step :seconds)
                                     (if (plist-member step :part) (format "part %s" (plist-get step :part))
                                       (format "%s (%s)" (plist-get step :name) (plist-get step :mode)))))
                           (plist-get report :steps) "\n")
                "\n"))
      (special-mode)
      (display-buffer (current-buffer)))))

;;;; Supervised restart

(defun romacs-restart-record (&optional id)
  "The record of restart ID, the newest when nil, as a hash table; nil when
there is none."
  (warm-restart-locally
    (let* ((dir (romacs-restart--directory))
           (file (if id (expand-file-name (concat id ".json") dir)
                   (and (file-directory-p dir)
                        (car (sort (directory-files dir t "\\`[^.].*[0-9]\\.json\\'" t) #'file-newer-than-file-p))))))
      (when (and file (file-readable-p file))
        (with-temp-buffer (insert-file-contents file) (json-parse-buffer))))))

(defun romacs-restart-verdict (file)
  "Say how the restart whose record is FILE ended: in the echo area, and
to the agent session that asked for it.  One that went well is only in
*Messages*, as the restore has said it already.  The supervisor calls
this in the session that serves once it has judged it."
  (let* ((record (warm-restart-locally (with-temp-buffer (insert-file-contents file) (json-parse-buffer))))
         (text (romacs-restart--summary record))
         (requester (gethash "requester" (gethash "plan" record))))
    (let ((inhibit-message (or inhibit-message (equal (gethash "verdict" record) "verified"))))
      (message "%s" text))
    (when (and (stringp requester) (require 'romacs-agent nil t) (fboundp 'romacs-agent-tools--deliver))
      (when-let* ((session (romacs-agent-load-session requester)))
        (romacs-agent-tools--deliver session (format "%s\nRecord: %s" text file)
                                     (lambda ()
                                       (warm-restart-locally
                                         (ignore-errors (delete-file (romacs-agent-tools--restart-wake-file session))))
                                       (romacs-agent-mark (romacs-agent-id session) 'wake nil)))))
    text))

(defun warm-restart--confirm (plan force asked)
  "Refuse PLAN while a buffer of it is blocked; unless FORCE, ask whether
the processes that would end and ask on exit, those not in ASKED, may end.
Return ASKED with the processes asked about, ASKED itself when none was:
processes, not names, as a name freed meanwhile may be taken again."
  (when-let* ((blocked (warm-restart--entries plan 'blocked)))
    (user-error "Cannot restart now: %s"
                (mapconcat (lambda (e) (format "%s (%s)" (plist-get e :name) (plist-get e :reason))) blocked "; ")))
  (let ((asking (and (not force)
                     (cl-loop for process in (process-list)
                              when (and (process-live-p process) (process-query-on-exit-flag process)
                                        (not (memq process asked)))
                              collect process))))
    (when (and asking
               (not (yes-or-no-p (format "Not carried, they end: %s.  Restart anyway? "
                                         (mapconcat #'process-name asking ", ")))))
      (user-error "Restart cancelled"))
    (append asking asked)))

;;;###autoload
(defun romacs-restart (&optional force)
  "Restart into a new process, carrying this session.
Write a session image, start the supervisor, run `kill-emacs-hook'
and exit.  The successor restores the image and can reclaim children
and descriptors held by the keeper.  Unless FORCE, ask about processes
that would query on exit.  A blocked buffer or an ongoing restore always
prevents restart.  See `romacs-restart-command' for running a newer build."
  (interactive)
  (warm-restart-locally
    (warm-restart--begin 'restart)
    (unwind-protect
        (let ((romacs-restart--checked
               (or romacs-restart--checked (romacs-restart--identity (romacs-restart--side)))))
          (warm-restart--handover force))
      (setq warm-restart--operation nil))))

(defun warm-restart--claim-own (image)
  "Claim IMAGE, just written by this session, which is no server; the claim.
No record leads to such an image: as a claim it is found once this process
is gone.  Refuse the restart when it cannot be one, no copy left behind."
  (condition-case err (romacs-checkpoint--take image)
    (error (delete-file image)
           (error "No later session would find its image: %s" (error-message-string err)))))

(defun warm-restart--start-successor (written server)
  "Start the successor restoring WRITTEN, this session's image, SERVER's
when it is one.  An error or a C-g before it is started takes everything
back, the image too, and this session goes on.  Once it is, the restart is: its
supervisor waits for this session's end, and ends it past a deadline, so
`inhibit-quit', which the caller binds, holds off a C-g from there on."
  (let ((image written))
    (condition-case err
        (progn
          ;; Before anything closes the endpoint: whoever starts this server
          ;; next restores the image, the successor or a server a launcher
          ;; started first (`warm-restart-adopt-pending').
          (if server (warm-restart--publish-pending image server)
            (let ((inhibit-quit t)) (setq image (warm-restart--claim-own written))))
          (romacs-restart--spawn image)
          (setq inhibit-quit t))
      ((error quit)
       (let ((inhibit-quit t))
         (when server (warm-restart--withdraw-pending image server))
         (romacs-restart--withdraw image)
         ;; Every text it holds is in a buffer here.
         (ignore-errors (delete-file image)))
       (user-error "Restart failed, this session goes on: %s" (error-message-string err))))))

(defun warm-restart--end-session (held)
  "End this session, whose successor, started, has HELD (`warm-restart--write').
Its hooks run each alone, and asking nothing, since nobody may be there
to answer: one that fails, or that a C-g cuts short, is said, and the
others run.  Other turns run while a hook waits, as they did while the
successor started, and may edit: what they left unsaved is looked at last
\(`romacs-checkpoint--at-handover')."
  ;; A restart, not a quit: what the keeper holds for this session stays
  ;; for the successor (romacs-keeper.el).
  (let ((romacs-keeper-restarting t) (inhibit-interaction t))
    (run-hook-wrapped 'kill-emacs-hook
                      (lambda (function)
                        ;; A C-g from before this hook is not for it.
                        (setq quit-flag nil)
                        (condition-case err (let ((inhibit-quit nil)) (funcall function))
                          ((error quit) (message "Restart: %s failed: %s" function (error-message-string err))))
                        nil)))
  ;; `kill-emacs' auto-saves and unlocks past its hook.  Both are done
  ;; here, before the last look, which leaves it neither.  And the new
  ;; process locks these files again; this one's locks would name a pid
  ;; that is about to end.
  (with-demoted-errors "Restart: auto-save failed: %S" (do-auto-save t))
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (and buffer-file-name (buffer-modified-p)) (ignore-errors (unlock-buffer)))
      (setq buffer-auto-save-file-name nil)))
  (dolist (process (process-list)) (set-process-query-on-exit-flag process nil))
  ;; A turn holding a window configuration waits in place
  ;; (`Vm::turn_blocks_at'): from here to the end no other turn runs.
  (save-window-excursion
    (let ((inhibit-interaction t)) (romacs-checkpoint--at-handover held))
    (let ((kill-emacs-hook nil) (auto-save-hook nil) (file-name-handler-alist nil)) (kill-emacs 0))))

(defun warm-restart--handover (force)
  "Hand this session to the supervisor, skipping process questions if FORCE."
  (let ((asked (warm-restart--confirm (warm-restart-plan) force (plist-get warm-restart--running :approved))))
    (warm-restart--check-first force asked)
    ;; What the successor reads is on disk before it starts, and before
    ;; its supervisor's deadline runs.
    (run-hooks 'warm-restart-before-handover-functions)
    ;; Timers and process output run while those hooks wait, and while a
    ;; question waits for its answer: the plan is made again until one
    ;; needs no question, so what they made is carried, refused or asked
    ;; about.
    (while (let ((before asked))
             (setq asked (warm-restart--confirm (warm-restart-plan) force asked))
             (not (eq asked before))))
    ;; The successor's start first: from there nothing a hook does can hold
    ;; the restart.
    (let ((written (warm-restart--write)) (inhibit-quit inhibit-quit))
      (warm-restart--start-successor (car written) (bound-and-true-p romacs-server-name))
      (warm-restart--end-session (cdr written)))))

;;;; Requests

;; An agent's restart: once the plan has nothing BLOCKED, READY holds and
;; the editor waits between commands, for `warm-restart-request-delay'
;; seconds, it restarts, if the build it goes to can start, which
;; warm-restart-check.el finds out meanwhile.  It never interrupts a
;; command and never asks: what `romacs-restart' would ask about counts
;; as BLOCKED unless FORCE.

(require 'warm-restart-check)

(defcustom warm-restart-request-delay 2
  "Seconds a `warm-restart-request' must find nothing in its way before it
restarts."
  :group 'warm-restart
  :type 'number)

(defcustom warm-restart-request-interval 1
  "Seconds between checks of a pending `warm-restart-request'."
  :group 'warm-restart
  :type 'number)

(defcustom warm-restart-request-expiry 900
  "Seconds a `warm-restart-request' waits for what is in its way to clear."
  :group 'warm-restart
  :type 'number)

(defvar warm-restart-last-result nil
  "The last request's state as a plist.
Its :status is scheduled, deferred, expired, restarting, cancelled or
failed.  One that failed says why in :error, and in :failure when its
build could not start (`warm-restart-check').")

(defvar romacs-mcp-admission-paused)
(declare-function romacs-mcp-in-flight-p "romacs-mcp")
(declare-function romacs-mcp-resume-admission "romacs-mcp")

(defvar warm-restart-obstacle-functions nil
  "Functions, each saying what keeps a requested restart from starting now:
a list of reasons (strings), or nil when it has none.  A request waits
while any names one, as it waits for an idle session, never blocking the
editor: work a restart must not cut short (records still being written)
is done in the background meanwhile.")

(defun warm-restart--hook-obstacles ()
  "The reasons `warm-restart-obstacle-functions' give, in their order."
  (let ((reasons nil))
    (run-hook-wrapped 'warm-restart-obstacle-functions
                      (lambda (function) (setq reasons (append reasons (funcall function))) nil))
    reasons))

(defun warm-restart--obstacles (request)
  "Why REQUEST cannot restart now, as strings; nil when it can."
  (let ((ready (plist-get request :ready)))
    (cond (warm-restart--operation (list (warm-restart--obstacle)))
          ((not (current-idle-time)) (list "a command is running"))
          ((or (> (minibuffer-depth) 0) (> (recursion-depth) 0)) (list "the minibuffer or a recursive edit is open"))
          ((and ready (funcall ready)))
          ((and (fboundp 'romacs-mcp-in-flight-p) (romacs-mcp-in-flight-p)) (list "a Romacs tool call is in flight"))
          (t (let ((plan (warm-restart-plan)))
               (append (warm-restart--hook-obstacles)
                       (mapcar (lambda (e) (format "%s (%s)" (plist-get e :name) (plist-get e :reason)))
                               (warm-restart--entries plan 'blocked))
                       (unless (plist-get request :force)
                         (cl-loop for process in (process-list)
                                  when (and (process-live-p process) (process-query-on-exit-flag process)
                                            (not (memq process (plist-get request :approved))))
                                  collect (format "process %s would end" (process-name process))))))))))

(defun warm-restart--request-side (request)
  "What REQUEST restarts into now, in the environment it was made in.
A target is resolved anew: a link may name a newer build since."
  (if-let* ((target (plist-get request :target)))
      (let* ((process-environment (plist-get (plist-get request :side) :inherited))
             (build (warm-restart--target target))
             (romacs-restart-command (car build)) (romacs-restart-environment (cdr build)))
        (romacs-restart--side))
    (plist-get request :side)))

(defun warm-restart--request-target-check (request)
  "REQUEST's check of the build it goes to now, started when that build is
not the one checked last."
  (let ((side (warm-restart--request-side request)) (check (plist-get request :check)))
    (unless (and check (equal (warm-restart-check-identity check) (romacs-restart--identity side)))
      (when check (warm-restart-check-cancel check))
      (setf (plist-get request :check) (setq check (warm-restart-check-start side))))
    check))

(defun warm-restart-request-state ()
  "The last request as `warm-restart-last-result' has it.
A pending one's :check is the state of its build's check
\(`warm-restart-check-state')."
  (let ((check (plist-get warm-restart--request :check)))
    (append warm-restart-last-result (and check (list :check (warm-restart-check-state check))))))

(defun warm-restart--request-check (request)
  "Restart for REQUEST when it is time, or say what it waits for."
  (warm-restart-locally
    (when (eq request warm-restart--request)
      (condition-case err
          (let ((check (warm-restart--request-target-check request)))
            (if (eq 'failed (warm-restart-check-state check))
                (warm-restart--request-fail request (warm-restart-check-describe check)
                                            :check 'failed :failure (warm-restart-check-failure check))
              (warm-restart--request-advance request check)))
        (error (warm-restart--request-fail request (error-message-string err)))))))

(defun warm-restart--request-next (request obstacles ready now idle)
  "What REQUEST, looked at NOW, does next, as (STEP . SINCE).
OBSTACLES are in its way, READY says its build can start, and the editor
has been IDLE that many seconds.  STEP is `expire', `defer', `wait' or
`run', and SINCE when the quiet it waits for began, or nil."
  (let ((since (plist-get request :since)) (delay (plist-get request :delay)))
    (cond ((> now (plist-get request :deadline)) (cons 'expire since))
          (obstacles (cons 'defer nil))
          ((null since) (cons 'wait now))
          ;; Quiet since the first clean look, and idle all that time.  Quiet
          ;; while the build is checked counts: that holds only the restart back.
          ((and (>= (- now since) delay) (>= idle delay)) (cons (if ready 'run 'defer) since))
          ;; A command between two looks starts the wait again.
          ((< idle (- now since)) (cons 'wait now))
          (t (cons 'wait since)))))

(defun warm-restart--request-advance (request check)
  "Take REQUEST, whose build CHECK has not refused, a step further."
  (let* ((obstacles (warm-restart--obstacles request)) (now (float-time))
         (ready (eq 'ready (warm-restart-check-state check)))
         (waits (append obstacles (unless ready (list (warm-restart-check-describe check)))))
         (next (warm-restart--request-next request obstacles ready now (float-time (or (current-idle-time) 0)))))
    (setf (plist-get request :since) (cdr next))
    (pcase (car next)
      ('expire
       (warm-restart--request-end (list :status 'expired :target (plist-get request :target) :obstacles waits))
       (warm-restart--request-tell request (format "it waited %d s and these were still in the way: %s"
                                                   (round (- now (plist-get request :since-request)))
                                                   (string-join waits "; "))))
      ('defer (warm-restart--request-defer request waits))
      ('run (warm-restart--request-run request)))))

(defun warm-restart--request-defer (request obstacles)
  "Say that REQUEST waits for OBSTACLES."
  (setq warm-restart-last-result
        (list :status 'deferred :target (plist-get request :target) :obstacles obstacles)))

(defun warm-restart--request-tell (request why)
  "Tell whoever made REQUEST that it did not restart, and WHY."
  (if-let* ((failed (plist-get request :failed))) (ignore-errors (funcall failed why))
    (message "Romacs did not restart: %s" why)))

(defun warm-restart--request-fail (request why &rest details)
  "End REQUEST, which cannot restart, with WHY and the plist DETAILS."
  (when (eq warm-restart--request request) (warm-restart--request-end nil))
  (setq warm-restart-last-result
        (append (list :status 'failed :target (plist-get request :target) :error why) details))
  (warm-restart--request-tell request why))

(defun warm-restart--request-end (result)
  "End the pending request with RESULT, then what still runs for it."
  (let ((request warm-restart--request))
    (setq warm-restart--request nil warm-restart-last-result result)
    (when-let* ((timer (plist-get request :timer))) (cancel-timer timer))
    (when-let* ((check (plist-get request :check)))
      (with-demoted-errors "The restart's check goes on: %S" (warm-restart-check-cancel check)))))

(defun warm-restart--resume-admission ()
  (if (fboundp 'romacs-mcp-resume-admission) (romacs-mcp-resume-admission)
    (setq romacs-mcp-admission-paused nil)))

(defun warm-restart--request-schedule (request)
  "Look at REQUEST every `warm-restart-request-interval' seconds."
  (setf (plist-get request :since) nil
        (plist-get request :timer) (run-at-time warm-restart-request-interval warm-restart-request-interval
                                                #'warm-restart--request-check request)))

(defun warm-restart--request-handover (request)
  "Restart into the build REQUEST's check found ready, asking nothing."
  (let* ((romacs-restart--checked (warm-restart-check-identity (plist-get request :check)))
         (side (car romacs-restart--checked))
         ;; Blockers ask the build that starts what it can take over
         ;; (`romacs-term--restart-blocker').
         (romacs-restart-command (cons (plist-get side :exe) (plist-get side :flags)))
         (warm-restart--running request)
         (warm-restart-fresh (plist-get request :fresh))
         (inhibit-interaction t))
    (setq warm-restart-last-result (list :status 'restarting :target (plist-get request :target)))
    (when (plist-get request :before) (funcall (plist-get request :before)))
    (romacs-restart (plist-get request :force))))

(defun warm-restart--request-run (request)
  "Restart for REQUEST: new tool calls wait from here, and what is in the
way is asked once more first.  What comes in the way later, as a process
that would have to be asked about, defers it again.  Any failure lets tool
calls run again and says why, unless REQUEST ended meanwhile."
  (cancel-timer (plist-get request :timer))
  (let (obstacles failed)
    (setq romacs-mcp-admission-paused t)
    (unwind-protect
        (condition-case err
            (condition-case question
                (unless (setq obstacles (warm-restart--obstacles request)) (warm-restart--request-handover request))
              ;; A question it may not ask is about something new in the way.
              (inhibited-interaction (unless (setq obstacles (warm-restart--obstacles request))
                                       (signal (car question) (cdr question)))))
          ((error quit) (setq failed err)))
      (warm-restart--resume-admission))
    ;; Here, no restart came of it, whatever ended it or put it off.
    (when-let* ((undo (plist-get request :undo))) (ignore-errors (funcall undo)))
    (cond ((not (eq request warm-restart--request)))
          (failed (warm-restart--request-fail request (error-message-string failed)))
          (t (warm-restart--request-schedule request)
             (warm-restart--request-defer request obstacles)))))

(cl-defun warm-restart-request (&key ready target delay expiry force approved before undo failed fresh)
  "Restart once nothing is in the way, as an agent asks.
Nothing BLOCKED, the editor between commands with no minibuffer open, no
Romacs tool call in flight and READY (a function, when given, returning
nil when ready or a list of reasons) for DELAY seconds (default
`warm-restart-request-delay'), checked every `warm-restart-request-interval';
up to EXPIRY seconds (default `warm-restart-request-expiry').  TARGET is a
build directory or binary to restart into (`warm-restart--target'), else
`romacs-restart-command''s.  Another build than this session's is checked
in the background from now on (warm-restart-check.el): the request fails
when that build cannot start, and waits while its world is built.  A
process that would end counts as in the way unless FORCE or among
APPROVED; nothing is asked.  BEFORE runs just before the restart, and
UNDO takes back what it did whenever none came of it: it failed, was
cancelled or put off, when BEFORE runs again at the next try.  FAILED is
called with the error when the restart fails (the session goes on), and
without it the echo area says so.  FRESH, `buffers' or `unsaved',
makes it a reset (`warm-restart-fresh').  A new request replaces a
pending one.  Return `warm-restart-last-result'."
  (warm-restart-locally
    (when target (warm-restart--target target))
    (warm-restart-cancel)
    ;; Every key the checks set is present: `setf' of a missing one would
    ;; cons a new head the timer's copy never sees.
    (let ((request (list :timer nil :since nil :since-request (float-time) :ready ready :target target :force force
                         :side (romacs-restart--side) :check nil
                         :approved approved :before before :undo undo :failed failed :fresh fresh
                         :delay (or delay warm-restart-request-delay)
                         :deadline (+ (float-time) (or expiry warm-restart-request-expiry)))))
      (warm-restart--request-target-check request)
      (warm-restart--request-schedule request)
      (setq warm-restart--request request
            warm-restart-last-result (list :status 'scheduled :target target)))))

(defun warm-restart-cancel ()
  "Cancel a pending `warm-restart-request'."
  (interactive)
  (when warm-restart--request (warm-restart--request-end (list :status 'cancelled))))

;; A batch session ends without closing its processes.
(add-hook 'kill-emacs-hook #'warm-restart-cancel)

(defun warm-restart--check-first (force approved)
  "Leave a restart into another build to a request, which checks it first.
The command returns, the editor stays usable, and the restart follows once
that build can start and the editor is idle.  This session's own build
restarts at once.  FORCE and APPROVED are the request's."
  (unless (or warm-restart--running (romacs-restart--own-side-p (car romacs-restart--checked)))
    (warm-restart-request :force force :approved approved :fresh warm-restart-fresh)
    (user-error "Romacs restarts once idle: %s in the background (%s cancels)"
                (warm-restart-check-describe (plist-get warm-restart--request :check))
                (substitute-command-keys "\\[warm-restart-cancel]"))))

(provide 'warm-restart)
;;; warm-restart.el ends here
