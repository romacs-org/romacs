;;; romacs-agent-relay.el --- Relay routes, sockets and host control -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Lower-layer host I/O primitives for `romacs-agent':
;; - Relay socket routing, editor endpoints, liveness probing, and stale
;;   socket sweeping.
;; - Host process stopping (`romacs-agent--stop-harness',
;;   `romacs-agent--stop-then').
;; - Harness segments reconstructed from session records.
;; - Pure missing-directory (`cwd') helpers and `cwd' event folding.

;;; Code:
(require 'cl-lib)
(require 'json)
(require 'romacs-mcp)
(require 'romacs-agent-core)
(require 'romacs-agent-journal)
(require 'romacs-agent-events)

(declare-function warm-restart-pending-file "warm-restart-paths" (server))

(defun romacs-agent--peer-session (peer)
  "Return the id of the agent session whose relay is PEER, if any."
  (and (processp peer) (process-get peer 'romacs-agent-session)))

(defun romacs-agent-tools--caller ()
  "The id of the session calling the current tool, or nil."
  (romacs-agent--peer-session (plist-get romacs-mcp--active :peer)))

;;; Relay routes and endpoints

;; The endpoint harness relays reach.  A named server serves its own
;; name's socket (romacs-server.el); any other editor serves its own,
;; agents/editor/PID.sock.  Neither outlives its process, so a session's
;; relay names neither: it names the session's own route,
;; agents/route/KEY.sock, a link to the endpoint of the process attached to
;; that session.  Attachment is exclusive at the session's supervisor, so
;; exactly one live process leads each route, and the process attaching
;; after a restart (it restores at startup) leads it to itself.  Two
;; editors attached to different sessions each get their own sessions'
;; tools.  A relay an earlier build started names that editor's
;; romacs/session-PID/server.sock; the process attaching its session leads
;; that path to itself the same way.

(defun romacs-agent--own-socket ()
  "This editor's own endpoint, when it is no named server."
  (expand-file-name (format "editor/%d.sock" (emacs-pid)) (romacs-agent--runtime-root)))

(defun romacs-agent--relay-args (session)
  "The arguments of SESSION's relay (romacs-mcp, its harness's Romacs MCP
server): its route, its session, how long a call may take, and, for a
named server, where a restart of it says it is under way, so a call made
meanwhile waits for the successor rather than be refused."
  (append (list "--socket" (romacs-agent--route session) "--reconnect"
                "--session" (romacs-agent-id session)
                "--reply-timeout" (number-to-string romacs-agent-reply-timeout))
          (when-let* ((server (bound-and-true-p romacs-server-name))
                      ((require 'warm-restart nil t)))
            (list "--restart-pending" (warm-restart-pending-file server)))))

(defun romacs-agent--route (session)
  "The path SESSION's relays name: a link to its attached process's endpoint,
named by the session's id (its record's directory name)."
  (expand-file-name (format "route/%s.sock" (romacs-agent-id session)) (romacs-agent--runtime-root)))

(defun romacs-agent--sessions-base ()
  "Where earlier builds kept per-process endpoints: romacs/session-PID/."
  (expand-file-name "romacs/" (or (getenv "XDG_RUNTIME_DIR") temporary-file-directory)))

(defvar romacs-agent--pending-routes nil
  "Ids of sessions claimed while the endpoint was starting, oldest first.
Their routes lead here once it listens (`romacs-agent--route-pending').")

(defun romacs-agent--endpoint ()
  "This process's endpoint, started when first needed: a named server's,
else this editor's own.  Nil while another turn starts it (starting waits
on I/O): the routes claimed meanwhile wait for that start to end."
  (cond (romacs-mcp--socket)
        (romacs-mcp--starting nil)
        (t (romacs-mcp-start (romacs-agent--own-socket))
           romacs-mcp--socket)))

(defun romacs-agent--route-pending (socket)
  "As the endpoint's start ends, listening at SOCKET or failed (nil), lead
or drop the relays of sessions claimed meanwhile.  Each is taken in turn,
so one detached while an earlier one is led is never led here; once this
endpoint is stopped or replaced, draining stops."
  (if (not socket)
      (setq romacs-agent--pending-routes nil)
    (let ((generation romacs-mcp--generation))
      (while (and romacs-agent--pending-routes
                  (not romacs-mcp--starting)
                  (equal romacs-mcp--socket socket)
                  (eql romacs-mcp--generation generation))
        ;; No caller waits on this route: one failing spares the others.
        (with-demoted-errors "romacs-agent: leading a relay route: %S"
          (romacs-agent-relay-claimed (pop romacs-agent--pending-routes)))))))

(add-hook 'romacs-mcp-start-functions #'romacs-agent--route-pending)

(defun romacs-agent--listening-p (socket)
  "Whether something answers at SOCKET, a link followed."
  (condition-case nil
      (progn (delete-process (make-network-process :name "romacs-agent-probe" :family 'local
                                                   :service socket :noquery t))
             t)
    ;; Refused, absent, or a path no socket can have: nothing answers.
    (error nil)))

(defvar romacs-agent--leading (make-hash-table :test #'equal)
  "In-flight route publications by session ID, invalidated on detach.")

(defun romacs-agent--lead (path endpoint current)
  "Atomically lead PATH to ENDPOINT while CURRENT still holds.
Leave a socket at PATH alone.  Concurrent turns stage distinct links."
  (when (and (or (file-symlink-p path) (not (file-exists-p path)))
             (funcall current))
    (let ((temporary (make-temp-name (concat path ".")))
          (delete-by-moving-to-trash nil))
      (make-symbolic-link endpoint temporary)
      (unwind-protect
          (when (funcall current)
            (rename-file temporary path t)
            (setq temporary nil))
        (when temporary (delete-file temporary))))))

(defun romacs-agent--legacy-relays (session)
  "The romacs/session-PID/ endpoints SESSION's relays name, from an
earlier build."
  (let ((sockets nil))
    (dolist (file '("mcp.json" "manifest.json"))
      (let ((path (expand-file-name file (romacs-agent-dir session))))
        (when (file-readable-p path)
          (with-temp-buffer
            (let ((coding-system-for-read 'utf-8)) (insert-file-contents path))
            (while (re-search-forward "[^\"\\]*/session-[0-9]+/server\\.sock" nil t)
              (push (match-string 0) sockets))))))
    (delete-dups sockets)))

(defun romacs-agent--socket-pid (socket)
  "The process number an editor's own SOCKET path carries."
  (and (string-match "/\\(?:session-\\([0-9]+\\)/server\\|editor/\\([0-9]+\\)\\)\\.sock\\'" socket)
       (string-to-number (or (match-string 1 socket) (match-string 2 socket)))))

(defun romacs-agent--own-directory-p (directory)
  "Whether DIRECTORY is a private directory of this user, not a link."
  (let ((attributes (file-attributes directory 'integer)))
    (and (eq (file-attribute-type attributes) t)
         (eql (file-attribute-user-id attributes) (user-uid))
         (equal (file-attribute-modes attributes) "drwx------"))))

(defun romacs-agent--stale-p (path)
  "Whether PATH is a socket of ours its process left (that process gone,
nothing listening) or a link of ours to nothing that answers."
  (let ((attributes (file-attributes path 'integer)))
    (and attributes (eql (file-attribute-user-id attributes) (user-uid))
         (or (stringp (file-attribute-type attributes))
             (string-prefix-p "s" (file-attribute-modes attributes)))
         (not (process-attributes (or (romacs-agent--socket-pid path) 0)))
         (not (romacs-agent--listening-p path)))))

(defun romacs-agent--route-here (session)
  "Lead SESSION's relay routes to this editor.
Keep live listeners on legacy paths and replace their stale sockets.
While another turn starts the endpoint, wait for it: no route leads to an
endpoint that may never listen."
  (if romacs-mcp--starting
      (unless (member (romacs-agent-id session) romacs-agent--pending-routes)
        (setq romacs-agent--pending-routes
              (append romacs-agent--pending-routes (list (romacs-agent-id session)))))
    (let ((id (romacs-agent-id session)) (claim (list session)))
      (puthash id claim romacs-agent--leading)
      (unwind-protect
          (when-let* ((endpoint (romacs-agent--endpoint))
                      (generation romacs-mcp--generation))
            (romacs-agent--publish-routes
             session endpoint
             (lambda ()
               (and (eq claim (gethash id romacs-agent--leading))
                    (eql generation romacs-mcp--generation)
                    (equal endpoint romacs-mcp--socket)))))
        (when (eq claim (gethash id romacs-agent--leading))
          (remhash id romacs-agent--leading))))))

(defun romacs-agent--publish-routes (session endpoint current)
  "Lead SESSION's routes while CURRENT confirms ownership of ENDPOINT."
  (let ((path (romacs-agent--route session)))
    (romacs-agent--private-directory (file-name-directory path))
    (romacs-agent--lead path endpoint current))
  (dolist (socket (romacs-agent--legacy-relays session))
    (when (and (romacs-agent--own-directory-p (file-name-directory socket))
               (not (equal (file-symlink-p socket) endpoint)))
      (let ((delete-by-moving-to-trash nil))
        (when (and (file-exists-p socket) (not (file-symlink-p socket))
                   (romacs-agent--stale-p socket) (funcall current))
          (delete-file socket))
        (when (or (not (file-exists-p socket)) (romacs-agent--stale-p socket))
          (romacs-agent--lead socket endpoint current))))))

(defun romacs-agent--drop-relays (id)
  "Session ID is no longer attached here: its relays' connections to this
endpoint close, so they reconnect through its route to the process that
attaches it next."
  (dolist (peer (copy-sequence romacs-mcp--peers))
    (when (equal (process-get peer 'romacs-agent-session) id)
      (romacs-mcp--close peer))))

(defun romacs-agent-relay-claimed (id)
  "Lead loaded session ID's relays to this editor's endpoint."
  (when-let* ((session (romacs-agent-loaded id)))
    (romacs-agent--route-here session)))

(defun romacs-agent-relay-attached (id)
  "Lead session ID's relays here when its supervisor keeps the attachment.
Ignore an unloaded ID."
  (when-let* ((session (romacs-agent-loaded id)))
    (romacs-agent--route-here session)))

(defun romacs-agent-relay-detached (id)
  "Close session ID's relay connections so they reconnect through its route.
A route it waits for is no longer led here."
  (remhash id romacs-agent--leading)
  (setq romacs-agent--pending-routes (delete id romacs-agent--pending-routes))
  (romacs-agent--drop-relays id))

(defun romacs-agent--kept (session process)
  "PROCESS's first line from SESSION's supervisor that is no refusal: the
attachment is kept (a refusal is the only line a refused attach gets, and
a kept one always gets one: the replay starts at the last record seen, or
the acknowledgement {\"attached\": ID} a supervisor sends).  SESSION's
relays lead here from now."
  (unless (process-get process 'romacs-agent-kept)
    (process-put process 'romacs-agent-kept t)
    (romacs-agent--summary-stale (romacs-agent-id session))
    (when (and (eq (romacs-agent-connection session) process) (process-live-p process))
      (romacs-agent-relay-attached (romacs-agent-id session)))))

(defun romacs-agent--attached-p (id)
  "Whether loaded session ID has a live, acknowledged supervisor connection.
When its chat moves to its own owner, read the session summary's
`:attached' here."
  (when-let* ((session (romacs-agent-loaded id)))
    (let ((connection (romacs-agent-connection session)))
      (and (process-live-p connection) (process-get connection 'romacs-agent-kept)))))

(defun romacs-agent--route-attached ()
  "Redirect attached sessions' relays to the new endpoint
\(a named server took over)."
  (maphash (lambda (id _) (when (romacs-agent--attached-p id) (romacs-agent-relay-claimed id)))
           romacs-agent--sessions))

(defun romacs-agent--sweep ()
  "Remove what ended processes left: routes of sessions gone, other
editors' own sockets, and earlier builds' romacs/session-PID/ directories
no session's relay names.  Only nodes of this user whose process is gone
and that nothing answers at."
  (let ((runtime (romacs-agent--runtime-root))
        (legacy (make-hash-table :test #'equal)) (delete-by-moving-to-trash nil))
    (maphash (lambda (_ session)
               (dolist (socket (romacs-agent--legacy-relays session)) (puthash socket t legacy)))
             romacs-agent--sessions)
    ;; A route whose session's record is gone: its record is made before
    ;; its route (romacs-agent--create, then the launch), so a session
    ;; another process is creating keeps its route.  One that still answers
    ;; stays too: a process with another state root sees no records at all.
    (let ((routes (expand-file-name "route/" runtime)))
      (when (romacs-agent--own-directory-p routes)
        (dolist (route (directory-files routes t "\\.sock\\'"))
          (unless (file-directory-p (expand-file-name (file-name-base route) (romacs-agent--state-root)))
            ;; Another HOME's process sees no record of a live session here.
            (when (and (file-symlink-p route) (romacs-agent--stale-p route)) (delete-file route))))))
    (let ((editor (expand-file-name "editor/" runtime)))
      (when (romacs-agent--own-directory-p editor)
        (dolist (socket (directory-files editor t "\\`[0-9]+\\.sock\\'"))
          (when (and (not (equal socket romacs-mcp--socket)) (romacs-agent--stale-p socket))
            (delete-file socket)))))
    (let ((base (romacs-agent--sessions-base)))
      (dolist (directory (and (file-directory-p base) (directory-files base t "\\`session-[0-9]+\\'")))
        (let ((socket (expand-file-name "server.sock" directory)))
          (when (and (romacs-agent--own-directory-p directory) (not (gethash socket legacy))
                     (not (process-attributes (romacs-agent--socket-pid socket))))
            (when (romacs-agent--stale-p socket) (delete-file socket))
            ;; Only an emptied directory: anything else in it is not ours.
            (unless (or (file-exists-p socket) (file-symlink-p socket))
              (ignore-errors (delete-directory directory)))))))))

;;; Host liveness and process control

(defun romacs-agent--supervisor-listens-p (session)
  "Whether SESSION's supervisor answers at its socket, as a server's load
of its record asks.  A socket of this user's nothing answers at is one an
ended supervisor left (a unit stop ends it before it removes its socket):
it is dead, and removed, so SESSION and every later start load from what
it kept, as with no socket, instead of replaying its whole journal each
time.  One a supervisor starting now has bound there since it was looked
at is another file, and stays.  A session whose attachment just ended
looks again by the socket's presence (`romacs-agent--reattach-later'): its
supervisor may be starting again."
  (let* ((socket (romacs-agent-host-socket session))
         (seen (file-attributes socket 'integer)))
    (cond ((null seen) nil)
          ((romacs-agent--listening-p socket) t)
          (t (let ((now (file-attributes socket 'integer)) (delete-by-moving-to-trash nil))
               (when (and now (eql (file-attribute-inode-number now) (file-attribute-inode-number seen))
                          (eql (file-attribute-user-id now) (user-uid))
                          (string-prefix-p "s" (file-attribute-modes now)))
                 (ignore-errors (delete-file socket))))
             nil))))

(defun romacs-agent-host-count ()
  "How many loaded sessions have a live connection to their host now.
Counts this process's connections only and probes no socket, so it is
cheap enough for a redraw (`M-x romacs-services')."
  (let ((count 0))
    (maphash (lambda (_id session)
               (when (process-live-p (romacs-agent-connection session)) (cl-incf count)))
             romacs-agent--sessions)
    count))

(defun romacs-agent--live-host-p (session)
  "Whether SESSION has a live supervisor connection or listening host socket."
  (or (process-live-p (romacs-agent-connection session))
      (and (romacs-agent-host-socket session)
           (romacs-agent--supervisor-listens-p session))))

(defvar romacs-agent--relaunching (make-hash-table :test #'eq :weakness 'key)
  "The sessions a relaunch stopped and resumes once their run is gone
\(`romacs-agent--resume-when-gone'): the first resume takes one from here
\(`romacs-agent--resume-now'), and its old run's end resumes none
\(`romacs-agent--sentinel').")

(defun romacs-agent-tools--start-time (pid)
  "When process PID started, as its supervisor keeps its own (`startTime'), or nil.
Clock ticks since boot, field 22 of `/proc/PID/stat'; where there is no
/proc (macOS), microseconds since the epoch
\(crates/romacs-keeper/src/process.rs)."
  (ignore-errors
    (if (not (file-exists-p "/proc/self/stat"))
        (car (time-convert (alist-get 'start (process-attributes pid)) 1000000))
      (with-temp-buffer
        (insert-file-contents (format "/proc/%d/stat" pid))
        (goto-char (point-max))
        (search-backward ")")
        (string-to-number (nth 19 (split-string (buffer-substring (1+ (point)) (point-max)))))))))

(defun romacs-agent--host-dead-p (session)
  "Whether SESSION's last supervisor has died, by its record (`host.json'):
its pid is gone, a zombie's, or another process's, which started at
another time.  What cannot be told is no death, nor is a supervisor slow
or stopped (SIGSTOP).  A notes-only host's record is written with the
session's lock held, which the supervisor before it held for its life."
  (when-let* ((dir (romacs-agent-dir session))
              (host (ignore-error file-missing (romacs-agent--read-json (expand-file-name "host.json" dir))))
              ((hash-table-p host)))
    (let ((pid (gethash "pid" host)) (kept (gethash "startTime" host)))
      (or (eq (gethash "notesOnly" host) t)
          (and (integerp pid) (> pid 0)
               (or (not (eql (signal-process pid 0) 0))
                   (equal (alist-get 'state (process-attributes pid)) "Z")
                   (when-let* (((integerp kept)) (started (romacs-agent-tools--start-time pid)))
                     (/= started kept))))))))

(defun romacs-agent-tools--host-pid-p (pid host socket)
  "Whether PID is still the supervisor its HOST record (`host.json') names,
listening on SOCKET: alive, started when HOST says (its `startTime', when
it says), and its command naming SOCKET.  A pid used again by another
process is none."
  (and (> pid 0) (eql (signal-process pid 0) 0)
       (let ((kept (gethash "startTime" host)))
         (or (not (integerp kept)) (eql (romacs-agent-tools--start-time pid) kept)))
       (let ((attributes (process-attributes pid)))
         (and (not (equal (alist-get 'state attributes) "Z"))
              (string-search socket (or (alist-get 'args attributes) ""))))))

(defun romacs-agent--term-detached (pid harness)
  "Stop supervisor PID and its group when it leads one, as with `setsid'.
Signal HARNESS separately only if it is still PID's child.
Return non-nil if PID took the signal or is already gone."
  (let ((child (and (integerp harness) (> harness 0) (eql (alist-get 'ppid (process-attributes harness)) pid)))
        (target (if (eql (alist-get 'pgrp (process-attributes pid)) pid) (- pid) pid)))
    (prog1 (or (eql (signal-process target 'TERM) 0) (not (eql (signal-process pid 0) 0)))
      (when child (ignore-errors (signal-process harness 'TERM))))))

(defun romacs-agent--stop-current-p (session relaunch)
  "Whether SESSION still needs stopping after a possible resume elsewhere.
A RELAUNCH never writes a stop marker.  Cancellation must still work
when writing it failed.  Sessions without a directory are local."
  (or relaunch (romacs-agent-cancelled session) (null (romacs-agent-dir session))
      (romacs-agent-stopped session)))

(defun romacs-agent--verified-host (session)
  "Return SESSION's supervisor record only while its PID names its socket."
  (when-let* ((socket (romacs-agent-host-socket session))
              ((file-exists-p socket))
              (dir (romacs-agent-dir session))
              (host (ignore-error file-missing (romacs-agent--read-json (expand-file-name "host.json" dir))))
              (pid (and (hash-table-p host) (gethash "pid" host)))
              ((not (gethash "notesOnly" host)))
              ((integerp pid))
              ((romacs-agent-tools--host-pid-p pid host socket)))
    host))

(defun romacs-agent--host-tracking (system tracked)
  "How a supervisor started on SYSTEM is run and tracked.
TRACKED is non-nil when the start must be tracked.  On macOS
\(`darwin') it is `supervisor' when TRACKED: started directly, ready and
stopped by its verified supervisor record; else `direct'.  Elsewhere it
is `unit' when TRACKED: a user unit or no start; else `unit-or-setsid'."
  (if (eq system 'darwin)
      (if tracked 'supervisor 'direct)
    (if tracked 'unit 'unit-or-setsid)))

(defun romacs-agent--session-host-tracking (session)
  "How SESSION's supervisor is run and tracked (`romacs-agent--host-tracking')."
  (romacs-agent--host-tracking system-type (plist-get (romacs-agent-options session) :tracked)))

(defun romacs-agent--relaunch-gone-p (session)
  "Whether SESSION's stopped supervisor is gone before relaunch resumes.
For a tracked macOS supervisor, its verified supervisor must also have
exited so relaunch cannot attach to the old live socket."
  (and (not (process-live-p (romacs-agent-connection session)))
       (not (and (eq (romacs-agent--session-host-tracking session) 'supervisor)
                 (romacs-agent--verified-host session)))))

(defconst romacs-agent--exit-tries 50
  "How many tenths of a second a restart waits for its stopped run to go.")

(defun romacs-agent--when-gone (session tries current then expired)
  "Call THEN once SESSION's stopped run is gone (`romacs-agent--relaunch-gone-p'),
looking again every tenth of a second for TRIES more, else call EXPIRED.
Each look first asks CURRENT: nil means the wait was cancelled or taken
over, and nothing more runs."
  (cond ((not (funcall current)))
        ((romacs-agent--relaunch-gone-p session) (funcall then))
        ((> tries 0) (run-at-time 0.1 nil #'romacs-agent--when-gone session (1- tries) current then expired))
        (t (funcall expired))))

(defun romacs-agent--stop-detached (session relaunch)
  "Stop SESSION's verified supervisor for Stop, cancellation or RELAUNCH.
Recheck the marker after reading the host, since another editor clears
it before publishing a replacement."
  (let ((connection (romacs-agent-connection session)))
    (when-let* ((host (romacs-agent--verified-host session)))
      (or (not (eq connection (romacs-agent-connection session)))
          (not (romacs-agent--stop-current-p session relaunch))
          (romacs-agent--term-detached (gethash "pid" host) (gethash "harness" host))))))

(defun romacs-agent--stop-action (cancelled attached state tries)
  "Choose how to stop a supervisor in STATE, or nil to let the request expire.
A CANCELLED task stays eligible after detaching.  An ordinary stop
requires the original connection still ATTACHED, but can wait for the
supervisor during startup.  TRIES is nil on the initial request."
  (cond ((or cancelled attached) 'stop)
        ((and (null tries) (eq state 'starting)) 'wait)))

(defvar romacs-agent--pending-stops (make-hash-table :test #'eq :weakness 'key)
  "Map each session to its pending stop request ((TARGET . RELAUNCH) . TRIES).
TARGET is `wait' for a starting supervisor, otherwise the original connection.
A new launch or stop invalidates the timer by removing or replacing its pair.")

(defun romacs-agent--next-stop-retry (tries expected limit)
  "Return the next retry count, `exhausted', or nil to let the stop expire.
Start with LIMIT tries only for an EXPECTED supervisor.  Once retrying,
keep counting down TRIES even if the attachment disappears."
  (cond ((eql tries 0) 'exhausted)
        ((or tries expected) (1- (or tries limit)))))

(defvar romacs-agent--settle-function nil
  "Function called with (SESSION) at points where a waiting selection may apply.")

(defvar romacs-agent--stop-event-function nil
  "Report supervisor stop status or failure to the session.")

(defun romacs-agent--current-connection-p (session connection)
  "Whether CONNECTION still serves SESSION after a wait."
  (and (eq connection (romacs-agent-connection session)) (process-live-p connection)))

(defun romacs-agent--same-attachment-p (session connection)
  "Whether SESSION still has CONNECTION, or is still offline if nil."
  (if connection (romacs-agent--current-connection-p session connection)
    (null (romacs-agent-connection session))))

(defun romacs-agent--finish-reap (session &optional asked)
  "Finish a shared reap of SESSION once per attachment.
When ASKED by a message, retry even a refused user stop."
  (let ((request (gethash session romacs-agent--pending-stops))
        (connection (romacs-agent-connection session)))
    (when (process-live-p connection)
      (cond ((eq (caar request) 'wait) (setcar (car request) connection))
            ((and (not (eq (caar request) connection)) (or asked (romacs-agent-reaped-p session))
                  (romacs-agent--current-connection-p session connection))
             (romacs-agent--stop-harness session))))))

(add-hook 'romacs-agent-caught-up-functions #'romacs-agent--finish-reap -95)

(defvar romacs-agent--unit-stops (make-hash-table :test #'equal)
  "Each unit's stop: its client or retry timer, then callbacks in reverse order.")

(defun romacs-agent--end-unit-stop (unit ok)
  "End UNIT's stop before reuse or on completion.  Tell its callers OK."
  (when-let* ((job (gethash unit romacs-agent--unit-stops)))
    (remhash unit romacs-agent--unit-stops)
    (let ((owner (car job)))
      (cond ((timerp owner) (cancel-timer owner))
            ((and (processp owner) (process-live-p owner)) (delete-process owner))))
    (dolist (callback (nreverse (cdr job)))
      (romacs-agent--call-guarded "stopping a unit" callback ok))))

(defun romacs-agent--systemctl-stop (unit then)
  "Start or join UNIT's stop.  Call THEN with success in registration order.
A killed client says nothing about the manager's job.  Keep the slot
and retry after a pause unless a new launch has retired it."
  (if-let* ((job (gethash unit romacs-agent--unit-stops)))
      (push then (cdr job))
    (let ((job (list nil then)))
      (puthash unit job romacs-agent--unit-stops)
      (cl-labels
          ((current () (eq job (gethash unit romacs-agent--unit-stops)))
           (sentinel (process _event)
             (when (and (current) (not (process-live-p process)))
               (if (eq (process-status process) 'signal)
                   (setcar job (run-at-time 5 nil #'start))
                 (romacs-agent--end-unit-stop unit (zerop (process-exit-status process))))))
           (start ()
             (when (current)
               (condition-case nil
                   (let ((default-directory temporary-file-directory)) ; the current buffer's may be deleted
                     (setcar job (make-process :name "romacs-agent-stop" :noquery t :connection-type 'pipe
                                               :command (list "systemctl" "--user" "stop" unit)
                                               :sentinel #'sentinel)))
                 ((error quit) (when (current) (romacs-agent--end-unit-stop unit nil)))))))
        (start)))))

(defun romacs-agent--stop-unit (session unit target tries)
  "Stop UNIT for SESSION's TARGET with TRIES retries."
  (let* ((request (cons (cons target nil) tries))
         (done (lambda (ok)
                 (if (or ok (eq target 'wait))
                     (run-at-time 0.3 nil #'romacs-agent--stop-when-ready session request (if ok 'success t))
                   (romacs-agent--stop-when-ready session request t)))))
    (puthash session request romacs-agent--pending-stops)
    (romacs-agent--systemctl-stop unit done)))

(defun romacs-agent--schedule-stop (session target tries expected relaunch)
  "Retry SESSION's stop for TARGET with TRIES left if a host is EXPECTED.
Keep RELAUNCH distinct from a Stop that requires a shared marker."
  (pcase (romacs-agent--next-stop-retry tries expected romacs-agent--launch-tries)
    ('exhausted
     (remhash session romacs-agent--pending-stops)
     (let ((text (format "Could not verify or stop supervisor for session %s" (romacs-agent-id session))))
       (message "%s" text)
       (cond ((and (not relaunch) (not (romacs-agent-cancelled session))
                   (process-live-p (romacs-agent-connection session)) (romacs-agent-reaped-p session))
              (when (and (romacs-agent--set-stopped session nil) romacs-agent--settle-function)
                (funcall romacs-agent--settle-function session)))
             ((and (romacs-agent-dir session) romacs-agent--stop-event-function)
              (funcall romacs-agent--stop-event-function session (list :type 'error :text text))))))
    ((and (pred integerp) next)
     (let ((request (cons (cons target relaunch) next)))
       (puthash session request romacs-agent--pending-stops)
       (run-at-time 0.1 nil #'romacs-agent--stop-when-ready session request)))))

(defun romacs-agent--stop-when-ready (session request &optional check)
  "Continue REQUEST only for SESSION's original launch.
CHECK schedules a retry after an attempt, allowing time for attachment."
  (when (eq request (gethash session romacs-agent--pending-stops))
    (remhash session romacs-agent--pending-stops)
    (pcase-let ((`((,target . ,relaunch) . ,tries) request)
                (live (and (process-live-p (romacs-agent-connection session)) (romacs-agent-connection session))))
      (when (and (romacs-agent--stop-current-p session relaunch)
                 (if live (or (eq target 'wait) (eq target live))
                   (or (and (eq target 'wait) (not (eq check 'success)))
                       (and (not check) (not (romacs-agent-unit session))))))
        (cond (check (romacs-agent--schedule-stop session (or live target) tries t relaunch))
              ((romacs-agent-unit session)
               (romacs-agent--stop-unit session (romacs-agent-unit session) (or live target) tries))
              ((not (eq target 'wait)) (romacs-agent--try-stop session target tries relaunch))
              (live (romacs-agent--stop-harness session relaunch))
              ((not (romacs-agent--stop-detached session relaunch))
               (romacs-agent--schedule-stop session 'wait tries t relaunch)))))))

(defun romacs-agent--try-stop (session connection tries relaunch)
  "Stop SESSION on CONNECTION, with TRIES left or nil for a new request.
RELAUNCH is non-nil for an internal restart.
A cancellation takes over a pending startup stop even if attachment
failed and marked the session ended before its supervisor listened."
  (let ((attached (and (eq connection (romacs-agent-connection session)) (process-live-p connection)))
        (state (romacs-agent-state session))
        (pending (gethash session romacs-agent--pending-stops)))
    (pcase (romacs-agent--stop-action (romacs-agent-cancelled session) attached state tries)
      ('wait (romacs-agent--schedule-stop session 'wait nil t relaunch))
      ('stop
       (let ((request (and attached (not relaunch) (romacs-agent-stopped session)
                           (cons (cons connection nil) (min (or tries 2) 2)))))
         (if request (puthash session request romacs-agent--pending-stops)
           (remhash session romacs-agent--pending-stops))
         (cond ((romacs-agent--stop-detached session relaunch)
                (when request (run-at-time 0.3 nil #'romacs-agent--stop-when-ready session request t)))
               ((eq request (gethash session romacs-agent--pending-stops))
                (romacs-agent--schedule-stop
                 session connection tries
                 (and (null tries)
                      (or pending attached (eq state 'starting)
                          (when-let* ((socket (romacs-agent-host-socket session)))
                            (romacs-agent--listening-p socket))))
                 relaunch))))))))

(defun romacs-agent--stop-harness (session &optional relaunch)
  "Stop SESSION's unit or detached supervisor and everything it started.
RELAUNCH requests an internal restart without a stop marker."
  (if-let* ((unit (romacs-agent-unit session)))
      (let* ((conn (romacs-agent-connection session))
             (target (if (and (eq (romacs-agent-state session) 'starting) (not (process-live-p conn))) 'wait conn))
             (pending (gethash session romacs-agent--pending-stops)))
        (unless (and pending (memq (caar pending) (list 'wait target)))
          (when (and (romacs-agent--stop-unit session unit target 2) romacs-agent--stop-event-function)
            (funcall romacs-agent--stop-event-function session '(:type status :text "stopping")))))
    ;; A restored service session can have a verified host before attachment.
    (unless (and (eq (romacs-agent--session-host-tracking session) 'supervisor)
                 (not (process-live-p (romacs-agent-connection session)))
                 (romacs-agent--stop-detached session relaunch))
      (romacs-agent--try-stop session (romacs-agent-connection session) nil relaunch))))

(defun romacs-agent--stop-then (session then)
  "Stop SESSION's harness, then call THEN: once its unit is gone, as the
next run takes the unit's name; at once when it ran detached."
  (if-let* ((unit (romacs-agent-unit session)))
      (romacs-agent--systemctl-stop unit (lambda (_ok) (funcall then)))
    (romacs-agent--stop-harness session t)
    (funcall then)))

;;; Segments and journal reading

(defun romacs-agent--derive-legacy-segments (session)
  "Derive exact segments for legacy SESSION from `manifest.json' and `renew' notes.
Returns nil when SESSION switched harnesses (`startHarness' or `run' note),
lost its conversation on rehome, or has a `renew' note with a null id."
  (or (romacs-agent-segments session)
      (let* ((manifest (romacs-agent--manifest-of session))
             (start (or (and manifest (romacs-agent--value (gethash "startHarness" manifest)))
                        (romacs-agent--switched-from session)))
             (harness-name (and manifest (romacs-agent--value (gethash "harness" manifest))))
             (harness (if (and (stringp harness-name) (not (string-empty-p harness-name)))
                          (intern harness-name)
                        (romacs-agent-harness session)))
             (config-dir (or (and manifest (romacs-agent--value (gethash "configDir" manifest)))
                             (romacs-agent-config-dir session)))
             (current-id (or (and manifest (romacs-agent--value (gethash "harnessSession" manifest)))
                             (romacs-agent-harness-session session))))
        (when (and (not start) harness (stringp current-id) (not (string-empty-p current-id)))
          (unless (or (cl-some (lambda (n) (eq (gethash "lost" n) t))
                               (romacs-agent--journal-notes session "cwd"))
                      (cl-some (lambda (n)
                                 (let ((h (romacs-agent--value (gethash "harness" n))))
                                   (and (stringp h) (not (eq (intern h) harness)))))
                               (romacs-agent--journal-notes session "run")))
            (romacs-agent--legacy-chain
             (romacs-agent--journal-notes session "renew") harness config-dir current-id))))))

(defun romacs-agent--seed-segments (session)
  "Seed SESSION's segments from on-disk `manifest.json' or exact `renew' notes."
  (unless (romacs-agent-segments session)
    (when-let* ((manifest (romacs-agent--manifest-of session))
                (seed (or (romacs-agent--segments-of (gethash "segments" manifest))
                          (romacs-agent--derive-legacy-segments session)))
                ((not (romacs-agent-segments session))))
      (romacs-agent--set-segments session seed))))

(defun romacs-agent--note-segment (session native)
  "Record NATIVE, SESSION's harness conversation now, in its segments in
memory, under its harness now, seeding its exact legacy segments first."
  (let ((before (romacs-agent-harness-session session)))
    (romacs-agent--seed-segments session)
    (when (and native (not (romacs-agent--legacy-incomplete-p session))
               (equal before (romacs-agent-harness-session session)))
      (romacs-agent--record-segment session (romacs-agent-harness session)
                                    (romacs-agent-config-dir session) native))))

(defun romacs-agent--put-harness-session (session native &rest extra)
  "Write NATIVE as SESSION's `harnessSession' (and any EXTRA manifest fields),
seeding exact legacy segments and recording NATIVE in `segments'."
  ;; Rollback can name a new conversation before installing it in memory.
  (let ((before (romacs-agent-harness-session session)))
    (romacs-agent--note-segment session native)
    (romacs-agent--manifest-put
     session
     (lambda ()
       (let ((now (romacs-agent-harness-session session))
             (segments (romacs-agent-segments session)))
         (append (list "harnessSession" (or (if (equal before now) native now) :null))
                 (when segments (list "segments" (romacs-agent--segments-object segments)))
                 extra))))))

(defun romacs-agent--last-seq (session)
  "SESSION's last seq known, or 0: seen here, in SQLite
\(`romacs-agent-events-p'), which no host reads, or in its last host's
status, whose records a ring kept nowhere else."
  (max (romacs-agent-seq session)
       (if (romacs-agent-events-p session) (1- (romacs-agent-events-end session)) 0)
       (if-let* ((status (romacs-agent--read-status session))) (or (gethash "seq" status) 0) 0)))

(defun romacs-agent--seq-floor (session)
  "`--seq-floor' and SESSION's last seq (`romacs-agent--last-seq'), for a
host's journal or ring to number on from, or nil at none."
  (let ((seq (romacs-agent--last-seq session)))
    (and (> seq 0) (list "--seq-floor" (number-to-string seq)))))

;;; Missing-directory helpers

;; A task's directory can go while the task lives on: a worktree removed
;; once its branch merged.  Its harness then runs again from the nearest
;; of that directory's parents that exists: always there, closest to the
;; work it did, and no other writer's checkout it was not already in.

(defun romacs-agent--nearest-directory (directory exists)
  "DIRECTORY, or the nearest of its parents EXISTS (a predicate of a
directory) says is there, as an absolute name without its slash: the
root, when none is."
  (let ((dir (directory-file-name (expand-file-name directory))))
    (while (not (or (funcall exists dir)
                    (equal dir (directory-file-name (file-name-directory dir)))))
      (setq dir (directory-file-name (file-name-directory dir))))
    dir))

(defun romacs-agent--cwd-note (from to lost)
  "What a task's next message is told first once its directory FROM is
gone and it runs from TO.  LOST: its conversation could not be put where
its harness looks for it from TO."
  (concat (format "Romacs: this task's directory %s no longer exists, so it now runs from %s instead."
                  from to)
          (if lost " Its conversation could not follow it there: you may start fresh, without the turns before this one." "")
          "\n\n"))

(defun romacs-agent--with-note (brief note)
  "BRIEF with NOTE after it, once: a BRIEF holding NOTE already is BRIEF."
  (if (and brief (string-search note brief)) brief (concat brief note)))

(defun romacs-agent--cwd-gone-p (session)
  "Whether SESSION's directory, when it has one, no longer exists."
  (when-let* ((cwd (romacs-agent-cwd session))) (not (file-directory-p cwd))))

(defun romacs-agent--copy-once (copies)
  "Make each of COPIES, (SOURCE . TARGET), absolute, a file or a whole
directory, unless TARGET exists: copied under a temporary name beside
TARGET and renamed to it, so a TARGET there is a whole copy, kept as it
is.  A copy that fails leaves nothing.  SOURCE is never changed."
  (pcase-dolist (`(,source . ,target) copies)
    (unless (file-exists-p target)
      (make-directory (file-name-directory (directory-file-name target)) t)
      (let ((temporary (make-temp-name (concat (directory-file-name target) ".romacs-"))))
        (condition-case err
            (progn (if (file-directory-p source)
                       (copy-directory source temporary t nil t)
                     (copy-file source temporary nil t))
                   (rename-file temporary target))
          (error (if (file-directory-p temporary) (delete-directory temporary t)
                   (ignore-errors (delete-file temporary)))
                 ;; Made meanwhile, whole: kept.
                 (unless (eq (car err) 'file-already-exists) (signal (car err) (cdr err)))))))))

(defun romacs-agent--apply-cwd-event (session event)
  "Fold a `cwd' EVENT, SESSION's move from a directory gone: a conversation
begun anew is its conversation from here, in its manifest too, whatever
an earlier run named; replayed, not live, its note waits again for the
next message, unless an input since took it (`romacs-agent--rehome' gave
it live).  Its status line."
  (when-let* ((anew (plist-get event :anew))
              ((not (equal anew (romacs-agent-harness-session session)))))
    (setf (romacs-agent-harness-session session) anew)
    (romacs-agent--put-harness-session session anew))
  (unless (romacs-agent-caught-up session)
    (setf (romacs-agent-brief session)
          (romacs-agent--with-note (romacs-agent-brief session)
                                   (romacs-agent--cwd-note (plist-get event :from) (plist-get event :to)
                                                           (plist-get event :lost)))))
  (list :type 'status :text (format "runs from %s: %s is gone" (plist-get event :to) (plist-get event :from))))

(provide 'romacs-agent-relay)
;;; romacs-agent-relay.el ends here
