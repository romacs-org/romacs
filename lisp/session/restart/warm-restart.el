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
;; where it is.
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
(defun warm-restart-plan (&optional buffers)
  "What a session image made now would carry, of BUFFERS or all, as a plist.
:buffers lists (:name NAME :strategy STRATEGY :reason REASON :modified
FLAG :unsaved FLAG) per buffer, internal ones aside, :unsaved when it
holds unsaved typed text (`warm-restart-unsaved-p'); :processes lists the
live processes."
  (list :buffers (delq nil (mapcar #'warm-restart--entry (or buffers (buffer-list))))
        :processes (warm-restart--processes)))

(defun warm-restart--carried (plan)
  "PLAN's entries of the buffers an image holds."
  (cl-remove-if (lambda (e) (memq (plist-get e :strategy) '(blocked dropped))) (plist-get plan :buffers)))

;;;###autoload
(defun warm-restart-write (&optional plan file)
  "Write a session image of PLAN (default: `warm-restart-plan') to FILE,
by default this session's (`romacs-checkpoint--own-file').
Return FILE once it is on the disk.  Signal `warm-restart-blocked' during
restore or when a buffer is blocked.  This session's own goes with it: a
confirmed end deletes it, and the next idle time replaces it."
  (when (eq warm-restart--operation 'restore)
    (signal 'warm-restart-blocked (list (warm-restart--obstacle))))
  (let ((plan (warm-restart--fresh-plan (or plan (warm-restart-plan)))) (theirs file)
        (file (or file (progn (romacs-checkpoint--own) (romacs-checkpoint--collect) (romacs-checkpoint--own-file)))))
    (let* ((head (warm-restart--head)) (session (warm-restart--session plan))
           (image (warm-restart--image session (warm-restart--captures plan)
                                       (lambda (buffer) (car (warm-restart--captures (warm-restart-plan (list buffer))))))))
      (unless (if theirs (romacs-checkpoint--landed (warm-restart--write-image file image head) t)
                ;; No buffer has the mark `restart': replaced when next idle.
                (eq (plist-get (romacs-checkpoint--write-image file image head '(restart)) :status) 'written))
        (error "The disk does not take the session image: %s" file)))
    file))

(defun warm-restart--captures (plan)
  "PLAN's buffers captured (`warm-restart--capture'); signal
`warm-restart-blocked' when one is blocked."
  (when-let* ((blocked (warm-restart--entries plan 'blocked)))
    (signal 'warm-restart-blocked
            (mapcar (lambda (e) (format "%s: %s" (plist-get e :name) (plist-get e :reason))) blocked)))
  (mapcar #'warm-restart--capture (warm-restart--carried plan)))

;;;; Immediate restore

(defun warm-restart--restore-parts-now (form)
  "The problems of FORM's parts, waiting for their readers here: a restore
asked of a running session.  The wait pumps what readers wait on,
processes, timers and worker VMs' answers, never the keyboard."
  (let ((result :pending))
    (warm-restart--restore-parts form (lambda (problems) (setq result problems)))
    (while (eq result :pending)
      ;; Subprocesses, then worker VMs, then timers: a reader may be told
      ;; it is through by any of them.
      (accept-process-output nil 0.02)
      (when (fboundp 'romacs--isolate-pump) (romacs--isolate-pump 0.02))
      (when (fboundp 'romacs--timer-check) (romacs--timer-check)))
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
\=(`warm-restart--restore-later'), and the value is nil.  STARTUP `found'
means nobody told this session to go on from FILE, which it looked for: a
crash's, or a restart's that never came to its successor.  Its text is
checked against the disk then, and what only a restart hands over stays
out (`warm-restart--found').  An image of ours is claimed first
\(`romacs-checkpoint--claim'), and let go of by the one rule
\(`romacs-checkpoint--let-go'); the report's :file names one that stays."
  (interactive (list (read-file-name "Session image: " (warm-restart--directory) nil t)))
  (warm-restart--begin 'restore)
  (let (scheduled)
    (unwind-protect
        (if startup
            (progn
              (run-at-time 0 nil #'warm-restart--restore-later file (eq startup 'found))
              ;; A crashed session's image was found, not handed over: what is
              ;; typed at this start is meant for it.
              (setq warm-restart-windows-awaited (not (eq startup 'found)))
              (setq scheduled t)
              nil)
          (warm-restart--restore-now file))
      (unless scheduled (setq warm-restart--operation nil)))))

(setq romacs-checkpoint-restore-function #'warm-restart-restore-image)

(defun warm-restart--restore-now (file)
  "Apply FILE synchronously and return its restore report."
  (let* ((start (float-time)) (image (romacs-checkpoint--image file))
         (state (condition-case err
                    (pcase-let ((`(,form . ,blobs) (warm-restart--read (or (romacs-checkpoint--claim image) file))))
                      (warm-restart--apply form blobs))
                  ((error quit) (list :error (error-message-string err))))))
    (warm-restart--report image start state)))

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
  (let* ((dir (romacs-restart--directory))
         (file (if id (expand-file-name (concat id ".json") dir)
                 (and (file-directory-p dir)
                      (car (sort (directory-files dir t "\\`[^.].*[0-9]\\.json\\'" t) #'file-newer-than-file-p))))))
    (when (and file (file-readable-p file))
      (with-temp-buffer (insert-file-contents file) (json-parse-buffer)))))

(defun romacs-restart-verdict (file)
  "Say how the restart whose record is FILE ended: in the echo area, and
to the agent session that asked for it.  One that went well is only in
*Messages*, as the restore has said it already.  The supervisor calls
this in the session that serves once it has judged it."
  (let* ((record (with-temp-buffer (insert-file-contents file) (json-parse-buffer)))
         (text (romacs-restart--summary record))
         (requester (gethash "requester" (gethash "plan" record))))
    (let ((inhibit-message (or inhibit-message (equal (gethash "verdict" record) "verified"))))
      (message "%s" text))
    (when (and (stringp requester) (require 'romacs-agent nil t) (fboundp 'romacs-agent-tools--deliver))
      (when-let* ((session (romacs-agent-load-session requester)))
        (romacs-agent-tools--deliver session (format "%s\nRecord: %s" text file)
                                     (lambda () (ignore-errors (delete-file (romacs-agent-tools--restart-wake-file session)))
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
  (warm-restart--locally
    (warm-restart--begin 'restart)
    (unwind-protect
        (let ((romacs-restart--checked
               (or romacs-restart--checked (romacs-restart--identity (romacs-restart--side)))))
          (warm-restart--handover force))
      (setq warm-restart--operation nil))))

(defun warm-restart--handover (force)
  "Hand this session to the supervisor, skipping process questions if FORCE."
  (let ((asked (warm-restart--confirm (warm-restart-plan) force (plist-get warm-restart--running :approved))) plan)
    (warm-restart--check-first force asked)
    ;; What the successor reads is on disk before it starts, and before
    ;; its supervisor's deadline runs.
    (run-hooks 'warm-restart-before-handover-functions)
    ;; Timers and process output run while those hooks wait, and while a
    ;; question waits for its answer: the plan is made again until one
    ;; needs no question, so what they made is carried, refused or asked
    ;; about.
    (while (let ((before asked))
             (setq plan (warm-restart-plan) asked (warm-restart--confirm plan force asked))
             (not (eq asked before))))
    (let ((server (bound-and-true-p romacs-server-name))
          (image (warm-restart-write plan)))
      (condition-case err
          (progn
            ;; Before anything closes the endpoint: whoever starts this
            ;; server next restores the image, the successor or a server a
            ;; launcher started first (`warm-restart-adopt-pending').
            (when server (warm-restart--publish-pending image server))
            ;; The successor's start first: its supervisor waits for this
            ;; session's end, and ends it past a deadline, so from here
            ;; nothing a hook does can hold the restart.
            (romacs-restart--spawn image))
        ((error quit)
         (warm-restart--withdraw-pending image)
         (user-error "Restart failed, this session goes on: %s (image %s)" (error-message-string err) image)))
      ;; A restart, not a quit: what the keeper holds for this session
      ;; stays for the successor (romacs-keeper.el).  Each hook alone, and
      ;; asking nothing, since nobody may be there to answer: one that
      ;; fails is said, and the others run.
      (let ((romacs-keeper-restarting t) (inhibit-interaction t))
        (run-hook-wrapped 'kill-emacs-hook
                          (lambda (function)
                            (condition-case err (funcall function)
                              ((error quit) (message "Restart: %s failed: %s" function (error-message-string err))))
                            nil)))
      ;; The new process locks these files again; this one's locks would
      ;; name a pid that is about to end.
      (dolist (buffer (buffer-list))
        (with-current-buffer buffer (when (and buffer-file-name (buffer-modified-p)) (ignore-errors (unlock-buffer)))))
      (dolist (process (process-list)) (set-process-query-on-exit-flag process nil))
      (let ((kill-emacs-hook nil)) (kill-emacs 0)))))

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
  (warm-restart--locally
    (when (eq request warm-restart--request)
      (condition-case err
          (let ((check (warm-restart--request-target-check request)))
            (if (eq 'failed (warm-restart-check-state check))
                (warm-restart--request-fail request (warm-restart-check-describe check)
                                            :check 'failed :failure (warm-restart-check-failure check))
              (warm-restart--request-advance request check)))
        (error (warm-restart--request-fail request (error-message-string err)))))))

(defun warm-restart--request-advance (request check)
  "Take REQUEST, whose build CHECK has not refused, a step further."
  (let* ((obstacles (warm-restart--obstacles request)) (now (float-time))
         (ready (eq 'ready (warm-restart-check-state check)))
         ;; Quiet while the check runs counts: it holds only the restart back.
         (waits (append obstacles (unless ready (list (warm-restart-check-describe check))))))
    (cond ((> now (plist-get request :deadline))
           (warm-restart--request-end (list :status 'expired :target (plist-get request :target) :obstacles waits))
           (warm-restart--request-tell request (format "it waited %d s and these were still in the way: %s"
                                                       (round (- now (plist-get request :since-request)))
                                                       (string-join waits "; "))))
          (obstacles
           (setf (plist-get request :since) nil)
           (warm-restart--request-defer request waits))
          ((null (plist-get request :since)) (setf (plist-get request :since) now))
          ;; Quiet since the first clean check, and idle all that time: a
          ;; command between two checks starts the wait again.
          ((and (>= (- now (plist-get request :since)) (plist-get request :delay))
                (>= (float-time (or (current-idle-time) 0)) (plist-get request :delay)))
           (if ready (warm-restart--request-run request)
             (warm-restart--request-defer request waits)))
          ((< (float-time (or (current-idle-time) 0)) (- now (plist-get request :since)))
           (setf (plist-get request :since) now)))))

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
    (cond ((not (eq request warm-restart--request)))
          (failed (warm-restart--request-fail request (error-message-string failed)))
          (t (warm-restart--request-schedule request)
             (warm-restart--request-defer request obstacles)))))

(cl-defun warm-restart-request (&key ready target delay expiry force approved before failed fresh)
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
APPROVED; nothing is asked.  BEFORE runs just before the restart; FAILED
is called with the error when the restart fails (the session goes on),
and without it the echo area says so.  FRESH, `buffers' or `unsaved',
makes it a reset (`warm-restart-fresh').  A new request replaces a
pending one.  Return `warm-restart-last-result'."
  (warm-restart--locally
    (when target (warm-restart--target target))
    (warm-restart-cancel)
    ;; Every key the checks set is present: `setf' of a missing one would
    ;; cons a new head the timer's copy never sees.
    (let ((request (list :timer nil :since nil :since-request (float-time) :ready ready :target target :force force
                         :side (romacs-restart--side) :check nil
                         :approved approved :before before :failed failed :fresh fresh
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
