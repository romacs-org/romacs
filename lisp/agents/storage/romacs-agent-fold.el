;;; romacs-agent-fold.el --- Background journal folding and session loading -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Lazy session loading (`romacs-agent-load-session'), startup restoration,
;; quiet-session watching, and relay attachment.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'romacs-agent-kept)
(require 'romacs-agent-queue)
(require 'romacs-agent-sqlite)
(require 'romacs-agent-events)
(require 'romacs-agent-store)

(defvar romacs-agent--fold-drivers nil
  "The driver sources the editor gives a background worker.")

(defun romacs-agent--fold-bindings (&optional harnesses)
  "This editor's values of the agents' options for worker VMs.
HARNESSES names the drivers the worker will use to decode records."
  (let ((options
         (cl-loop for (symbol kind) in (get 'romacs-agent 'custom-group)
                  when (and (eq kind 'custom-variable) (boundp symbol)
                            (let ((value (symbol-value symbol))) (not (and (functionp value) (not (symbolp value))))))
                  collect (cons symbol (symbol-value symbol)))))
    (if harnesses
        (cons (cons 'romacs-agent--fold-drivers (romacs-agent--driver-sources harnesses)) options)
      options)))

;;;###autoload
(defvar romacs-agent-restored-hook nil
  "Run after `romacs-agent-restore' has loaded every recorded session.")

(defvar romacs-agent-unloaded-hook nil
  "Run once after `romacs-agent-unload-idle' unloads sessions: they are
known by their rows again, which views read anew.")

(defvar romacs-agent--restored nil
  "The session table (`romacs-agent--sessions') the recorded sessions were
restored into (`romacs-agent-restore'), once: another table, as a test
binds, is restored anew.")

(defvar romacs-agent-mark-kinds nil
  "What can wait on a session left unloaded, so a restore loads it: a list
of (KIND . FUNCTION), FUNCTION of a session's directory and its manifest
\(a table) saying whether KIND waits on it (a watch kept, a resume due).
The code that makes or ends one updates its mark (`romacs-agent-mark').")

(defun romacs-agent--marked ()
  "The ids of the sessions something waits on, as a table, from one
listing of the marks directory: each id to the kinds it is marked for."
  (let ((dir (romacs-agent--marks-dir))
        (table (make-hash-table :test #'equal)))
    (when (file-directory-p dir)
      (dolist (file (romacs-agent--mark-files dir))
        (push (intern (or (file-name-extension file) "")) (gethash (file-name-sans-extension file) table))))
    table))

(defun romacs-agent--unmark (id kinds)
  "Take the marks of KINDS off the session ID names."
  (dolist (kind kinds) (romacs-agent-mark id kind nil)))

(defun romacs-agent--prune-orphan-marks (marked)
  "Take every mark of MARKED (`romacs-agent--marked') off the sessions
no longer recorded, their directory or its manifest gone: none is ever
loaded for them.  MARKED is left with the others."
  (dolist (id (hash-table-keys marked))
    (unless (file-readable-p (expand-file-name "manifest.json" (expand-file-name id (romacs-agent--state-root))))
      (romacs-agent--unmark id (gethash id marked))
      (remhash id marked))))

(defun romacs-agent--kind-waits-p (kind dir manifest)
  "Whether KIND still waits on the session recorded in DIR with MANIFEST,
as its entry in `romacs-agent-mark-kinds' says; a kind none says of, or
whose saying fails, waits."
  (let ((waiting (cdr (assq kind romacs-agent-mark-kinds))))
    (or (not waiting) (condition-case nil (funcall waiting dir manifest) (error t)))))

(defun romacs-agent--heal-marks (marked dirs)
  "MARKED (`romacs-agent--marked'), its marks on the sessions of DIRS that
nothing waits on any more taken off, on disk too: a session left with
none is no longer marked.  Only DIRS' marked sessions are read."
  (dolist (dir dirs marked)
    (let* ((id (file-name-nondirectory dir)) (kinds (gethash id marked))
           (manifest (and kinds (romacs-agent--read-json (expand-file-name "manifest.json" dir))))
           (stale (and (hash-table-p manifest)
                       (cl-remove-if (lambda (kind) (romacs-agent--kind-waits-p kind dir manifest)) kinds))))
      (when stale
        (romacs-agent--unmark id stale)
        (if (cl-subsetp kinds stale) (remhash id marked) (puthash id (cl-set-difference kinds stale) marked))))))

(defun romacs-agent--dir-activity (dir manifest)
  "The seq of the last activity of the session recorded in DIR, with
MANIFEST, its own files tell: the last its `status.json' says (its turn,
its end, its last record), else its journal's last record, and no older
than the last its chat showed (`seenSeq'); nil when none tells."
  (let* ((seen (gethash "seenSeq" manifest))
         (status (romacs-agent--dir-status dir))
         (last (if status
                   (apply #'max (mapcar (lambda (key) (let ((seq (gethash key status))) (if (integerp seq) seq 0)))
                                        '("turnSeq" "doneSeq" "seq")))
                 (romacs-agent-store--last-seq (expand-file-name "journal.jsonl" dir)))))
    (and last (max last (if (integerp seen) seen 0)))))

(defun romacs-agent--dir-settled-p (dir manifest)
  "Whether the session recorded in DIR, with MANIFEST, is settled: until
brought back, or through its last activity (`romacs-agent--dir-activity');
an activity none of its files tells is never taken as settled."
  (let ((settled (gethash "settledSeq" manifest)))
    (or (eql settled romacs-agent--inactive-settlement)
        (and (integerp settled)
             (when-let* ((activity (romacs-agent--dir-activity dir manifest)))
               (>= settled activity))))))

(defun romacs-agent--waits-on (dir)
  "The kinds of what waits on the session recorded in DIR, from its own
files (`romacs-agent-mark-kinds')."
  (let ((manifest (or (romacs-agent--read-json (expand-file-name "manifest.json" dir)) (make-hash-table))))
    (cl-loop for (kind . waiting) in romacs-agent-mark-kinds
             when (funcall waiting dir manifest) collect kind)))

(defun romacs-agent--waiting-p (dir)
  "Whether anything waits on the session recorded in DIR, from its own files."
  (and (romacs-agent--waits-on dir) t))

(defun romacs-agent--live-at-start ()
  "The ids of the sessions whose supervisor's socket is there, from one
listing of the runtime directory: each socket's directory names an id's
short form and its digest (`romacs-agent--key').  The sessions, a row
written yet or not, are looked up once for all the sockets, which may wait."
  (let ((root (romacs-agent--runtime-root)) (keys (make-hash-table :test #'equal)) (shorts nil))
    (when (file-directory-p root)
      (dolist (key (directory-files root nil "-[0-9a-f]\\{8\\}\\'"))
        (when (file-exists-p (expand-file-name "host.sock" (expand-file-name key root)))
          (puthash key t keys)
          (push (substring key 0 -9) shorts))))
    (and shorts
         (seq-filter (lambda (id) (gethash (romacs-agent--key id) keys))
                     (funcall romacs-agent-prefixed-ids shorts t)))))

(defvar romacs-agent--rows-seen nil
  "(SESSIONS . PLACE): for the session table SESSIONS, the place in the
listing its sessions were last looked for up to (`romacs-agent-rows-since').")

(defun romacs-agent--start-quick ()
  "Whether an editor's start may ask only of the marked and the live
sessions (`romacs-agent--start-dirs'): its marks known and the listing
answering; then the listing's place now."
  (and (not noninteractive)
       (romacs-agent--marked)
       romacs-agent-prefixed-ids romacs-agent-rows-since
       (if romacs-agent-rows-place
           (cons nil (funcall romacs-agent-rows-place))
         (funcall romacs-agent-rows-since nil))))

(defun romacs-agent--start-choice ()
  "(DIRS . QUICK): the directories a start asks of
\(`romacs-agent--start-dirs'), and whether it took the quick way, decided
once, for `romacs-agent--to-load' to know."
  (let ((quick (romacs-agent--start-quick)))
    (cons (romacs-agent--start-dirs quick) (and quick t))))

(defun romacs-agent--start-dirs (quick)
  "The session directories an editor's start asks whether to load
\(`romacs-agent--to-load').  On a quick start, only those something waits
on and those whose supervisor's socket is there: every other recorded
session stays unloaded on disk until asked for.  Else every session
recorded (`romacs-agent--new-session-dirs').  QUICK is
`romacs-agent--start-quick''s answer.  Either way the marks of sessions
no longer recorded are taken off first (`romacs-agent--prune-orphan-marks')."
  ;; The live first: their lookup may wait, and the marks are read after it.
  (let* ((alive (and quick (romacs-agent--live-at-start)))
         (marked (romacs-agent--marked)))
    (romacs-agent--prune-orphan-marks marked)
    (if (not quick)
        (romacs-agent--new-session-dirs)
      (let ((dirs nil))
        ;; Every session recorded by now chosen among: a view's later look
        ;; asks only of those whose rows were written since.
        (setq romacs-agent--rows-seen (cons romacs-agent--sessions (cdr quick)))
        (dolist (id (delete-dups (append (hash-table-keys marked) alive)) dirs)
          (let ((dir (expand-file-name id (romacs-agent--state-root))))
            (unless (or (gethash id romacs-agent--sessions) (not (file-directory-p dir)))
              (push dir dirs))))))))

(defun romacs-agent--recorded-since ()
  "(DIRS . FEW): the directories of the sessions recorded since this
session table's last look, not known: those whose rows were written
since, from the listing, few; at its first look, a start's
\(`romacs-agent--start-choice')."
  (let* ((sessions romacs-agent--sessions)
         (kept romacs-agent--rows-seen)
         (seen (and (eq (car kept) sessions) (cdr kept)))
         (since (and seen romacs-agent-rows-since (funcall romacs-agent-rows-since seen))))
    ;; The listing's answer may wait, other looks running meanwhile: one
    ;; that moved the place, or another table, keeps it.
    (when (and since (eq romacs-agent--rows-seen kept) (eq romacs-agent--sessions sessions))
      (setq romacs-agent--rows-seen (cons sessions (cdr since))))
    (if (not since)
        ;; Its first look, or no listing: as a start's.
        (romacs-agent--start-choice)
      (cons (delq nil (mapcar (lambda (id) (unless (gethash id romacs-agent--sessions)
                                             (expand-file-name id (romacs-agent--state-root))))
                              (delete-dups (car since))))
            t))))

(defun romacs-agent--live-ids (ids)
  "Those of IDS whose supervisor's socket is there, as a table: from one
listing of the runtime directory, where each has a directory named by its
key (`romacs-agent--key'); a socket's path made, and asked of, only for an
id whose short form one is named by, never every session's."
  (let ((root (romacs-agent--runtime-root)) (shorts (make-hash-table :test #'equal))
        (live (make-hash-table :test #'equal)))
    (when (file-directory-p root)
      (dolist (key (directory-files root nil "-[0-9a-f]\\{8\\}\\'"))
        (puthash (substring key 0 -9) t shorts)))
    (dolist (id ids)
      (when (and (gethash (romacs-agent--short id) shorts) (file-exists-p (romacs-agent--host-socket id)))
        (puthash id t live)))
    live))

(defvar romacs-agent--settled-live (make-hash-table :test #'equal)
  "The settled sessions left unloaded whose supervisor ran when last seen,
id to t: their harness is stopped to sleep once idle
\(`romacs-agent-tools--reap-sweep'), never loaded for it.")

(defun romacs-agent--unloaded-p (dir &optional listed marked live)
  "Whether the session recorded in DIR is left unloaded at a start: listed,
nothing waiting on it (`romacs-agent-mark-kinds'), and either no
supervisor's socket or its row quiet (`romacs-agent-quiet-p').  A quiet
session whose supervisor runs attaches when first asked for or when its
supervisor writes more (`romacs-agent--quiet-watch').  An explicitly
settled session is left until asked for unless it has work marked, a
supervisor of its kept to be stopped once idle (`romacs-agent--settled-live').
LISTED, MARKED and LIVE, tables of ids, answer for every session at once
\(`romacs-agent--to-load'); without them DIR's own files are asked."
  (let* ((id (file-name-nondirectory dir))
         (live (if live (gethash id live) (file-exists-p (romacs-agent--host-socket id))))
         (quiet nil))
    (and romacs-agent-listed-p
         (or (and listed (gethash id listed)) (funcall romacs-agent-listed-p dir))
         (not (if marked (gethash id marked) (romacs-agent--waiting-p dir)))
         (or (not live)
             (when (and romacs-agent-quiet-p (setq quiet (funcall romacs-agent-quiet-p dir)))
               (if (eq quiet 'settled)
                   (puthash id t romacs-agent--settled-live)
                 (romacs-agent--quiet-watch dir quiet))
               t)))))

(defun romacs-agent--to-load (dirs &optional few)
  "Those of the session directories DIRS a start loads: not left unloaded
\(`romacs-agent--unloaded-p'), asked of the listing, the marks and the
runtime directory once for them all, so a start costs the sessions it
loads, not those recorded.  FEW: DIRS are a quick start's, their rows
asked of one at a time, never every row."
  (let* (;; Every row asked at once for many; a row each for few.
         (listed (and romacs-agent-listed-ids (not few) (> (length dirs) 64) (funcall romacs-agent-listed-ids)))
         (marked (romacs-agent--heal-marks (romacs-agent--marked) dirs))
         (live (romacs-agent--live-ids (mapcar #'file-name-nondirectory dirs)))
         (load (seq-remove (lambda (dir) (romacs-agent--unloaded-p dir listed marked live)) dirs)))
    load))

(defvar romacs-agent--chat-open-function nil
  "Function of a session saying whether this editor shows it in a chat.")

(defun romacs-agent--holds-p (session)
  "Whether SESSION holds anything only memory has: a connection, a chat,
work queued or dispatched, an approval asked, a renewal, a start or a
switch under way, state not yet kept, or an attach or relaunch going."
  (or (process-live-p (romacs-agent-connection session))
      (and romacs-agent--chat-open-function (funcall romacs-agent--chat-open-function session))
      (memq (romacs-agent-state session) '(starting running))
      (romacs-agent-queue session) (romacs-agent-dispatch session)
      (> (hash-table-count (romacs-agent-approvals session)) 0)
      (romacs-agent-renewing session) (romacs-agent-startup-pending session)
      (eq (plist-get (romacs-agent-pending-selection session) :state) 'armed)
      (gethash session romacs-agent--reattaching) (gethash session romacs-agent--attempts)
      (gethash session romacs-agent--relaunching)
      (gethash session romacs-agent-tools--held)
      (romacs-agent--replay-copy-p session)))

(defun romacs-agent-unload-idle ()
  "Unload every loaded session a start would leave unloaded
\(`romacs-agent--to-load') that holds nothing only memory has
\(`romacs-agent--holds-p'): it is known by its row again, and loads
when next asked for.  Return how many were unloaded."
  (interactive)
  (let* ((idle (seq-remove #'romacs-agent--holds-p (hash-table-values romacs-agent--sessions)))
         (load (make-hash-table :test #'equal)))
    (dolist (dir (romacs-agent--to-load (mapcar #'romacs-agent-dir idle)))
      (puthash dir t load))
    ;; Choosing may have waited: one given work or unloaded since is left.
    (let ((gone (seq-remove (lambda (session)
                              (or (gethash (romacs-agent-dir session) load)
                                  (not (eq session (gethash (romacs-agent-id session) romacs-agent--sessions)))
                                  (romacs-agent--holds-p session)))
                            idle)))
      (dolist (session gone)
        (romacs-agent--unpublish session)
        (romacs-agent--summary-stale (romacs-agent-id session)))
      (when gone (romacs-agent--run-hook 'romacs-agent-unloaded-hook))
      (when (called-interactively-p 'interactive)
        (message "Unloaded %d idle sessions, %d loaded" (length gone) (hash-table-count romacs-agent--sessions)))
      (length gone))))

;; A quiet session whose supervisor runs is left a row; what its supervisor
;; writes meanwhile (a message come in, a task's end, an ask) is seen in its
;; records, and loads it: attached, it reads them as it would have live.  A
;; timer looks while any is left, reading a status only once its file's
;; stamp moved, one query for every quiet session in SQLite, a file's size
;; for one still in a journal, and stops when none is: the editor at rest
;; does nothing.  (A watch on the database's log was tried instead: this
;; build delivered it no file-notify event in a batch process, so the timer
;; is what can be relied on.  `romacs-agent-rows-since' says no more: where
;; the store is not watched it looks each 10 s alone, it sees no socket go,
;; and its answer may wait for the whole store's first read.)

(defvar romacs-agent--quiet (make-hash-table :test #'equal)
  "The quiet sessions left unloaded whose supervisor runs: id to its
`romacs-agent--quiet-look'.")

(cl-defstruct (romacs-agent--quiet-look (:constructor romacs-agent--quiet-look-make) (:copier nil))
  "What the looks at one quiet session's files go by: MARK, how far its
records went when it was left (`romacs-agent--journal-end'), its DIR and
its supervisor's SOCKET, and the END its `status.json' told when read,
the file then as STAMP says."
  mark dir socket stamp end)

(defvar romacs-agent--quiet-timer nil "The timer looking at the quiet sessions' records.")

(defconst romacs-agent--quiet-every 2 "Seconds between looks at the quiet sessions' records.")

(defun romacs-agent--quiet-watch (dir mark)
  "Look at the records of the session recorded in DIR, left unloaded with
its supervisor running, until it is loaded or its supervisor ends: from
MARK, the place they were found quiet to end at, so a record written
since is new."
  (let ((id (file-name-nondirectory dir)))
    (unless (gethash id romacs-agent--quiet)
      (puthash id (romacs-agent--quiet-look-make :mark mark :dir dir :socket (romacs-agent--host-socket id))
               romacs-agent--quiet))
    (unless (timerp romacs-agent--quiet-timer)
      (setq romacs-agent--quiet-timer
            (run-with-timer romacs-agent--quiet-every romacs-agent--quiet-every #'romacs-agent--quiet-tick)))))

(defun romacs-agent--quiet-status-end (look)
  "How far LOOK's `status.json' says its records go, past any place when
it is active or awaits attention; nil with none that reads.  The file is
read only when its inode, size or time is not as when last read."
  (let* ((file (expand-file-name "status.json" (romacs-agent--quiet-look-dir look)))
         (now (file-attributes file))
         ;; Taken before the read: one written meanwhile differs from it.
         (stamp (and now (list (file-attribute-inode-number now) (file-attribute-size now)
                               (file-attribute-modification-time now)))))
    (unless (and stamp (equal stamp (romacs-agent--quiet-look-stamp look)))
      (let ((status (and stamp (romacs-agent--read-json file))))
        ;; One that does not read is read again at the next look.
        (setf (romacs-agent--quiet-look-stamp look) (and status stamp)
              (romacs-agent--quiet-look-end look)
              (and status (if (romacs-agent--status-active-p status) most-positive-fixnum
                            (or (gethash "seq" status) 0))))))
    (romacs-agent--quiet-look-end look)))

(defun romacs-agent--quiet-record-ends (looks)
  "How far the records of LOOKS, (ID . LOOK) of sessions no status tells
of, go now, as (ID . PLACE): one query for those in SQLite, a journal's
size for the others.  None while the store is not read."
  (ignore-error romacs-agent-store-unread
    (let* ((imported (and looks (romacs-agent-sqlite-ids-in 'imported))) (ends nil)
           (in-sqlite (make-hash-table :test #'equal)))
      (pcase-dolist (`(,id . ,look) looks)
        (let ((journal (expand-file-name "journal.jsonl" (romacs-agent--quiet-look-dir look))))
          (if (and imported (gethash id imported)) (puthash id journal in-sqlite)
            (push (cons id (or (file-attribute-size (file-attributes journal)) 0)) ends))))
      ;; Past SQLite's records, an old chat resumed writes its journal.
      (pcase-dolist (`(,id . ,end) (and (< 0 (hash-table-count in-sqlite))
                                      (romacs-agent-sqlite-events-ends (hash-table-keys in-sqlite)))
                    ends)
        (push (cons id (max end (1+ (or (romacs-agent-store--last-seq (gethash id in-sqlite)) 0)))) ends)))))

(defun romacs-agent--quiet-due ()
  "The ids of the quiet sessions to load: whose supervisor wrote more, its
exit too.  One whose supervisor ended with nothing more to tell is let go,
its records read when it is asked for."
  (let ((due nil) (untold nil)
        ;; Whose socket is gone: id to t, or `untold' until its records are read.
        (gone (make-hash-table :test #'equal)))
    (maphash (lambda (id look)
               ;; The socket before the records: a supervisor writes its
               ;; exit, then lets its socket go.
               (let* ((there (file-exists-p (romacs-agent--quiet-look-socket look)))
                      (end (romacs-agent--quiet-status-end look)))
                 (cond ((not end) (push (cons id look) untold))
                       ((> end (romacs-agent--quiet-look-mark look)) (setq there t) (push id due)))
                 (unless there (puthash id (if end t 'untold) gone))))
             romacs-agent--quiet)
    (pcase-dolist (`(,id . ,end) (romacs-agent--quiet-record-ends untold))
      ;; Gone when reading them let another turn settle it.
      (if-let* ((look (gethash id romacs-agent--quiet)) ((> end (romacs-agent--quiet-look-mark look))))
          (progn (remhash id gone) (push id due))
        (when (gethash id gone) (puthash id t gone))))
    ;; One whose records could not be read is looked at again.
    (maphash (lambda (id told)
               (when (eq told t)
                 (remhash id romacs-agent--quiet)
                 (romacs-agent--summary-stale id)))
             gone)
    due))

(defun romacs-agent--clear-dead-sockets ()
  "Have the sockets killed supervisors left removed, of the sessions left
unloaded as theirs is there, so no later start asks of them: a unit's stop
ends a supervisor before it removes its socket.  The supervisor's program
does it beside the editor, asking under each session's lock, so one
starting or running keeps its own.  A quiet session whose socket goes is
let go at the next look (`romacs-agent--quiet-due')."
  (when-let* ((ids (delete-dups (append (hash-table-keys romacs-agent--quiet)
                                        (hash-table-keys romacs-agent--settled-live)))))
    (with-demoted-errors "romacs-agent: clearing dead sockets: %S"
      (make-process :name "romacs-agent-clear" :noquery t :connection-type 'pipe :sentinel #'ignore
                    :command (cl-list* (romacs-agent--program "romacs-agent-host") "--clear-sockets"
                                       (mapcan (lambda (id) (list (expand-file-name id (romacs-agent--state-root))
                                                                  (romacs-agent--host-socket id)))
                                               ids))))))

(defun romacs-agent--quiet-tick ()
  "Load each quiet session whose supervisor wrote more since it was left:
attached, it reads what came.  One loaded otherwise, or whose supervisor
ended, is no longer looked at; with none left, the timer stops."
  (dolist (id (hash-table-keys romacs-agent--quiet))
    (when (gethash id romacs-agent--sessions) (remhash id romacs-agent--quiet)))
  (dolist (id (romacs-agent--quiet-due))
    (when (gethash id romacs-agent--quiet)
      (remhash id romacs-agent--quiet)
      (with-demoted-errors "romacs-agent: loading a quiet session: %S" (romacs-agent-load-session id))))
  (when (zerop (hash-table-count romacs-agent--quiet)) (romacs-agent--quiet-stop)))

(defun romacs-agent--quiet-stop ()
  "Nothing is quiet: no timer."
  (when (timerp romacs-agent--quiet-timer) (cancel-timer romacs-agent--quiet-timer))
  (setq romacs-agent--quiet-timer nil))

(defun romacs-agent--restore-load (dir)
  "Load the session recorded in DIR as a restore does: its directory was
chosen to (`romacs-agent--to-load')."
  (romacs-agent--load dir))

(defun romacs-agent--load-new (&optional strict)
  "Load each session recorded since this process knew the others: a
directory named by no known session's id, its records not read for one
that is, and none left unloaded (`romacs-agent--unloaded-p').  Non-nil
when any was loaded.  The store not read yet: none loaded now, a later
view asks again; STRICT, `romacs-agent-store-unread' says so."
  (let ((loaded nil))
    (dolist (dir (condition-case err
                     (pcase-let ((`(,dirs . ,few) (romacs-agent--recorded-since)))
                       ;; Mostly none: then no directory is listed either.
                       (and dirs (romacs-agent--to-load dirs few)))
                   (romacs-agent-store-unread (when strict (signal (car err) (cdr err))))))
      ;; One removed since is said too.
      (when (file-directory-p dir) (romacs-agent--load dir))
      (when (gethash (file-name-nondirectory dir) romacs-agent--sessions) (setq loaded t)))
    loaded))

(defun romacs-agent-know-sessions ()
  "Know every recorded session, cheaply after the first time: restored
\(attached, swept) once in this process, then only those recorded since
loaded, none attached again.  What a view of the sessions calls as it
opens."
  (cond
   ;; A restore under way: the sessions known so far, the rest as they load
   ;; (a view refreshes as each changes).
   (romacs-agent--restoring)
   ((not (eq romacs-agent--restored romacs-agent--sessions)) (romacs-agent-restore))
   ;; A session recorded since is known as a restore knows one: its
   ;; watches, missed wakes and the rest (`romacs-agent-restored-hook').
   ((romacs-agent--load-new) (run-hooks 'romacs-agent-restored-hook))))

(declare-function romacs-startup-progress "animate.rs" (stage &optional label state))

(defconst romacs-agent--restore-turn 0.05
  "Seconds of loading `romacs-agent-restore-soon' does in one turn of the
command loop, past the turn's first session: short enough that a key
waits for no step.")

(defvar romacs-agent--restore-pending nil
  "The session directories `romacs-agent-restore-soon' has still to load.")

(defvar romacs-agent--restore-count 0
  "How many sessions the running `romacs-agent-restore-soon' loads in all.")

(defvar romacs-agent--restoring nil
  "Non-nil from a `romacs-agent-restore-soon''s start until its tail.")

(defun romacs-agent--new-session-dirs ()
  "The directories of the recorded sessions this process does not know yet."
  (and (file-directory-p (romacs-agent--state-root))
       (cl-remove-if (lambda (dir) (gethash (file-name-nondirectory dir) romacs-agent--sessions))
                     (directory-files (romacs-agent--state-root) t "\\`[0-9a-f]\\{8\\}-"))))

(defun romacs-agent-restore ()
  "Know every recorded session, and attach to those whose supervisor runs.
A server runs this at its start, so sessions survive it; a restore
`romacs-agent-restore-soon' began ends here, at once."
  (let ((pending romacs-agent--restore-pending) (unread nil) (before romacs-agent--restored))
    ;; Its tail tells what loads now, late loads too: once.
    (setq romacs-agent--restore-pending nil romacs-agent--restoring nil romacs-agent--late-loads nil)
    (if pending (mapc #'romacs-agent--restore-load pending)
      (condition-case nil (romacs-agent--load-new t)
        (romacs-agent-store-unread (setq unread t))))
    (cond
     ;; Not restored: the store read, it goes on (`romacs-agent--restore-later').
     (unread (romacs-agent--restore-later))
     ;; Another view's restore ended while this one's choice waited.
     ((and (not (eq before romacs-agent--restored)) (eq romacs-agent--restored romacs-agent--sessions)))
     (t (romacs-agent--restore-tail)
        (when pending (romacs-agent--restore-progress 'done))))))

(declare-function romacs-agent-cost-start "romacs-agent-cost" ())

(defun romacs-agent-restore-soon ()
  "`romacs-agent-restore' from the command loop, `romacs-agent--restore-turn'
seconds of it a turn: a server's start answers its socket and shows its
window first, and the editor answers between turns however many sessions
are recorded.  Its progress is the `agents' stage of
`romacs-startup-progress', a session at a time.  A server runs this at its
start, so sessions survive it.  The sessions are chosen from a timer, whose
turn can wait for a scan: a caller's own Lisp may not."
  (unless (or romacs-agent--restore-pending romacs-agent--restoring)
    ;; Restoring as the sessions to load are chosen: one with no row yet
    ;; is listed while a start's fill runs (`romacs-agent-listed-p').
    (setq romacs-agent--restoring t)
    (require 'romacs-agent-cost)
    (romacs-agent-cost-start)
    (run-at-time 0 nil #'romacs-agent--restore-choose romacs-agent--restored)))

(defun romacs-agent--restore-choose (before)
  "Choose the sessions a `romacs-agent-restore-soon' loads, then load them.
BEFORE is what `romacs-agent--restored' was when it was asked for."
  (when romacs-agent--restoring
    (pcase (condition-case err (pcase-let ((`(,dirs . ,quick) (romacs-agent--start-choice)))
                                 (cons 'chosen (romacs-agent--to-load dirs quick)))
             ;; Not chosen: no start under way, so the next view's asks again.
             ;; A session's queue not read (an I/O error) is no rows
             ;; unknown: chosen once it is, never every session loaded as
             ;; unlisted.  A quit while the choice waited is no answer either.
             ((romacs-agent-store-unread quit)
              (setq romacs-agent--restoring nil romacs-agent--rows-seen nil)
              (romacs-agent--restore-later)
              nil)
             (error (setq romacs-agent--restoring nil romacs-agent--rows-seen nil)
                    (signal (car err) (cdr err))))
      (`(chosen . ,(and dirs (pred consp)))
       (setq romacs-agent--restore-pending dirs romacs-agent--restore-count (length dirs))
       (romacs-agent--restore-progress 'running)
       (run-at-time 0 nil #'romacs-agent--restore-step))
      ;; A view restored them all while this one was due or waited.
      ((and `(chosen . ,_) (guard (and (not (eq before romacs-agent--restored))
                                       (eq romacs-agent--restored romacs-agent--sessions))))
       (setq romacs-agent--restoring nil))
      ;; Its tail waits for sessions loaded earlier and folded aside still.
      (`(chosen . ,_) (romacs-agent--restore-finish)))))

(defvar romacs-agent--restore-retry nil
  "The timer trying a start's restore again, held by an unread store.")

(defconst romacs-agent--restore-retry-after 10
  "Seconds after which a restore an unread store held is tried again.")

(defun romacs-agent--restore-later ()
  "Restore a while later: a read that failed for a moment goes again."
  (unless (timerp romacs-agent--restore-retry)
    (setq romacs-agent--restore-retry
          (run-at-time romacs-agent--restore-retry-after nil #'romacs-agent--restore-when-readable))))

(defun romacs-agent--restore-when-readable ()
  "A while has passed: the start's restore an unread store held goes on,
once, unless one ran meanwhile."
  (when (timerp romacs-agent--restore-retry) (cancel-timer romacs-agent--restore-retry))
  (setq romacs-agent--restore-retry nil)
  (unless (or romacs-agent--restoring romacs-agent--restore-pending
              (eq romacs-agent--restored romacs-agent--sessions))
    (romacs-agent-restore-soon)))

(defun romacs-agent--restore-step ()
  "Load the next turn's sessions of a `romacs-agent-restore-soon'; the last
turn ends it.  A session that fails to load is reported and the others go
on."
  (when romacs-agent--restore-pending
    (let ((until (+ (float-time) romacs-agent--restore-turn)))
      (while (when-let* ((dir (pop romacs-agent--restore-pending)))
               (with-demoted-errors "romacs-agent: loading a session: %S" (romacs-agent--restore-load dir))
               (< (float-time) until))))
    ;; Said once a turn, not a session at a time.  Sessions loaded after
    ;; startup are no start's progress.
    (when romacs-agent--restoring (romacs-agent--restore-progress 'running))
    (if romacs-agent--restore-pending
        (run-at-time 0 nil #'romacs-agent--restore-step)
      (romacs-agent--restore-finish))))

(defvar romacs-agent--late-loads nil
  "Non-nil while sessions found after a start's restore ended load:
known as a restore knows them once they have (`romacs-agent-restored-hook').")

(defun romacs-agent--restore-finish ()
  "Finish `romacs-agent-restore-soon' once nothing is left to load."
  (when (and romacs-agent--late-loads (not romacs-agent--restoring) (null romacs-agent--restore-pending))
    (setq romacs-agent--late-loads nil)
    (run-hooks 'romacs-agent-restored-hook))
  (when romacs-agent--restoring
    (if romacs-agent--restore-pending
        (romacs-agent--restore-progress 'running)
      (setq romacs-agent--restoring nil)
      (romacs-agent--restore-tail)
      (romacs-agent--restore-progress 'done))))

(defun romacs-agent--restore-progress (status)
  "Say where a `romacs-agent-restore-soon' is, its STATUS `running' or `done'."
  (let ((done (max 0 (- romacs-agent--restore-count (length romacs-agent--restore-pending)))))
    (romacs-startup-progress 'agents (format "Agent sessions %d/%d" done romacs-agent--restore-count)
                             (list :status status :done done :of romacs-agent--restore-count))))

(defun romacs-agent-load-session (id)
  "Return session ID, restoring it if necessary.
Attach a newly restored session if its supervisor listens."
  (or (gethash id romacs-agent--sessions)
      (when-let* ((dir (romacs-agent--recorded-dir id))
                  ((require 'romacs-agent-session))
                  (session (romacs-agent--load dir id)))
        (romacs-agent--attach-listening session)
        session)))

(defun romacs-agent--attach-listening (session)
  "Attach SESSION when it is detached and its supervisor listens."
  (when (and (romacs-agent-p session) (eq (romacs-agent-state session) 'detached) (not (romacs-agent-cancelled session))
             (not (process-live-p (romacs-agent-connection session)))
             (file-exists-p (romacs-agent-host-socket session)))
    (remhash session romacs-agent--reattaching)
    (romacs-agent--attach session 0)))

(defun romacs-agent--restore-tail ()
  "Every recorded session is known: attach to the supervisors still
listening, serve their relays, sweep what ended processes left, and say so."
  ;; Known and detached, its supervisor still listening: attached again.
  ;; One folded aside attaches once its kept state is back.
  (dolist (session (hash-table-values romacs-agent--sessions))
    (romacs-agent--attach-listening session))
  ;; A session whose supervisor runs may call a tool any moment, a quiet
  ;; one left a row too: the endpoint listens now, where its relay looks.
  (when (or (> (hash-table-count romacs-agent--quiet) 0)
            (cl-some (lambda (session) (file-exists-p (romacs-agent-host-socket session)))
                     (hash-table-values romacs-agent--sessions)))
    (romacs-agent--endpoint))
  (romacs-agent--sweep)
  (romacs-agent--clear-dead-sockets)
  (setq romacs-agent--restored romacs-agent--sessions)
  (run-hooks 'romacs-agent-restored-hook))

;;; Recover messages waiting when the editor stopped

(defun romacs-agent--unsure-text (id title texts)
  "Warning message for task ID (TITLE) whose kept TEXTS could not be checked."
  (format "Messages queued for task %s (%s) may not have reached it, delivery unconfirmed: %s.  They stay saved until delivery can be checked; none is sent twice automatically.  Use romacs-agent-resolve-queued to review them."
          id title
          (mapconcat (lambda (text)
                       (let ((body (or text "")))
                         (format "%S" (substring body 0 (string-search "\n" body)))))
                     texts ", ")))

(defun romacs-agent--delivery-status (session kept &optional quiet)
  "Return (SENT . UNSURE) for messages KEPT for SESSION.
Warn once in queue order unless QUIET.  A sending row needs positive proof."
  (let* ((check (mapcar #'romacs-agent-item-id kept))
         (records (and check (romacs-agent--sent-queued session check)))
         (known (romacs-agent--queued-id-set (append (car records) (cdr records))))
         (unsure (append (cdr records)
                         (cl-loop for item in kept for id = (romacs-agent-item-id item)
                                  when (and (eq (romacs-agent-item-held item) 'sending)
                                            (not (and known (gethash id known))))
                                  collect id))))
    (when-let* (((not quiet)) (ids (romacs-agent--queued-id-set unsure))
                (texts (cl-loop for item in kept
                                when (gethash (romacs-agent-item-id item) ids)
                                collect (romacs-agent-item-text item))))
      (romacs-agent--raise
       session (list :type 'error :unsure t
                     :text (romacs-agent--unsure-text (romacs-agent-id session) (romacs-agent-title session) texts))))
    (cons (car records) unsure)))

(defun romacs-agent--restore-queue (session _manifest)
  "Restore queued messages for loaded SESSION, preserving order."
  (if (romacs-agent-cancelled session)
      (romacs-agent--clear-queue session)
    (condition-case saved
        (romacs-agent-store-queued (romacs-agent-id session))
      (romacs-agent-store-unread
       (message "Romacs: %s's queued messages could not be read: %s"
                (romacs-agent-id session) (nth 2 saved))
       nil)
      (:success (romacs-agent--recover-queue session saved)))))

(defun romacs-agent-unconfirmed-messages (session)
  "Return SESSION's unresolved saved items, with their full text and attachments."
  (let* ((rows (romacs-agent--inactive-rows session (romacs-agent-store-queued (romacs-agent-id session))))
         (unsure (romacs-agent--queued-id-set (cdr (romacs-agent--delivery-status session rows t)))))
    (when unsure (cl-loop for item in rows when (gethash (romacs-agent-item-id item) unsure) collect item))))

(defun romacs-agent-resolve-queued (session id action)
  "Resolve SESSION's unconfirmed message ID by explicit ACTION.
Choose `discard' to remove its saved copy or `resend' to queue it again.
Resending can duplicate a message the harness has already received."
  (interactive
   (let* ((names (cl-loop for id being the hash-keys of (romacs-agent--marked) using (hash-values kinds)
                          when (memq 'queued kinds)
                          collect (let ((row (romacs-agent-get id t)))
                                    (cons (format "%s  %s" (or (and row (romacs-agent-title row)) "") id) id))))
          (name (and names (completing-read "Review messages for session: " names nil t)))
          (session (and name (romacs-agent-get (cdr (assoc name names)))))
          (_ (unless session (user-error "No saved queue")))
          (rows (cl-loop for item in (romacs-agent-unconfirmed-messages session)
                         for id = (romacs-agent-item-id item)
                         collect (cons (concat (romacs-agent-item-text item) "  " id) id))))
     (unless rows (user-error "No unconfirmed messages"))
     (let* ((choice (completing-read "Unconfirmed message: " rows nil t))
            (action (completing-read "Resending may duplicate this message: " '("discard" "resend") nil t)))
       (unless (yes-or-no-p (romacs-icons-question (and (equal action "discard") 'delete) (format "%s %s? " (capitalize action) choice))) (user-error "Message kept"))
       (list session (cdr (assoc choice rows)) (intern action)))))
  (let ((item (cl-find id (romacs-agent-unconfirmed-messages session) :key #'romacs-agent-item-id :test #'equal)))
    (unless item (user-error "That message is no longer unconfirmed"))
    (pcase action
      ('discard
       (when (eq (car (romacs-agent--unkeep-items session (list item))) 'error)
         (user-error "Could not discard the saved message")))
      ('resend
       (when (romacs-agent-cancelled session) (user-error "Session cancelled"))
       (setf (romacs-agent-item-held item) nil)
       (romacs-agent-store-queued-update (romacs-agent-id session) item)
       (romacs-agent--enqueue session item)
       (romacs-agent--dispatch-soon session))
      (_ (user-error "Choose discard or resend")))))

(defun romacs-agent--recover-queue (session saved)
  "Recover only messages from SAVED known to be unsent and new to SESSION."
  (let* ((id (romacs-agent-id session))
         (waiting (romacs-agent-queue session))
         (pending (romacs-agent--inactive-rows session saved))
         (found (and pending (romacs-agent--delivery-status session pending)))
         (kept (romacs-agent--queued-except pending (append (car found) (cdr found))))
         (order (and kept (romacs-agent--restored-order waiting kept)))
         (answer (romacs-agent-store-queued-reorder id (and waiting order) (car found))))
    (cond ((eq (car answer) 'error)
           (message "Romacs: %s's queue could not be updated: %s" id (error-message-string (cadr answer))))
          ((not (or kept waiting (cdr found))) (romacs-agent-mark id 'queued nil)))
    (when kept
      (romacs-agent--rebuild-queue session order)
      (romacs-agent--dispatch session)
      (run-at-time 0 nil #'romacs-agent--resume-restored session)
      (when (cl-find romacs-agent--limit-continue kept :key #'romacs-agent-item-own :test #'equal)
        (romacs-agent--go-on session)))))

(defun romacs-agent--resume-restored (session)
  "Resume SESSION, its kept messages restored, when it was stopped with
them waiting (`romacs-agent--resume-promised'): a restart lost the resume
its stop promised them.  One ended otherwise says they wait for a resume
in its chat (romacs#313).  A resume refused is said on SESSION."
  (when (eq (romacs-agent-loaded (romacs-agent-id session)) session)
    (condition-case err (romacs-agent--resume-promised session)
      (error (romacs-agent--raise session (list :type 'error :text (error-message-string err)))))))

(add-hook 'romacs-agent-loaded-functions #'romacs-agent--restore-queue)
;; A session with messages kept waiting is loaded as a restore runs.
(add-to-list 'romacs-agent-mark-kinds
             (cons 'queued (lambda (dir _manifest)
                             (condition-case nil
                                 (and (romacs-agent-store-queued (file-name-nondirectory (directory-file-name dir))) t)
                               (romacs-agent-store-unread t)))))

(provide 'romacs-agent-fold)
;;; romacs-agent-fold.el ends here
