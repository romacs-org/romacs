;;; romacs-agent-room.el --- Account availability and pool selection -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Keep usage and sign-in state for each account and choose accounts
;; for new work.  Polling and moving live sessions belong to
;; `romacs-agent-pools'.

;;; Code:

(require 'cl-lib)
(require 'romacs-mcp)
(require 'romacs-agent-core)
(require 'romacs-agent-drivers)
(require 'romacs-agent-providers)
(require 'romacs-agent-usage)

;;; Usage reports

(defvar romacs-agent--room (make-hash-table :test #'equal)
  "An instance's name to what is known of its account's usage limits
\(`romacs-agent-usage': its windows, when they were checked, whether
they can be asked now).  Kept on disk (`romacs-agent--room-file') as
what a restart needs changes (`romacs-agent-usage-gist'): a restarted
server knows which accounts are spent, and how full each window was.")

(defvar romacs-agent--room-loaded nil
  "Whether `romacs-agent--room' holds what was kept on disk.")

(defun romacs-agent--room-file ()
  (expand-file-name "room.eld" (romacs-agent--state-root)))

(defun romacs-agent--room-entry-p (entry)
  "Whether ENTRY, of the kept room file, is an instance's limits: its name
and a plist whose :time is a number, its :resets one or none."
  (and (consp entry) (stringp (car entry)) (proper-list-p (cdr entry))
       (numberp (plist-get (cdr entry) :time))
       (let ((resets (plist-get (cdr entry) :resets))) (or (null resets) (numberp resets)))))

(defun romacs-agent--read-account-file (file updating decode)
  "Read FILE's list with DECODE.  A missing file holds no entries.
On failure return nil for display, but when UPDATING report the
failure and return :unreadable so the writer leaves FILE alone."
  (condition-case err
      (with-temp-buffer
        (when (condition-case missing
                  (insert-file-contents file)
                (file-missing
                 (when (file-attributes file)
                   (signal (car missing) (cdr missing)))))
          (let ((entries (read (current-buffer))))
            (unless (proper-list-p entries) (error "Expected a list of accounts"))
            (when updating
              (skip-chars-forward " \t\r\n")
              (unless (eobp) (error "Unexpected data after account list")))
            (funcall decode entries))))
    (error
     (when updating
       (message "romacs-agent: cannot read %s, update skipped: %s" file (error-message-string err))
       :unreadable))))

(defun romacs-agent--room-kept (&optional updating)
  "The limits kept in the room file, (NAME . LIMITS) each, those an older
Romacs kept in the shape of now (`romacs-agent-usage-upgrade'): what is
not an entry (`romacs-agent--room-entry-p') is not known, skipped.
When UPDATING, return :unreadable on read failure."
  (romacs-agent--read-account-file
   (romacs-agent--room-file) updating
   (lambda (kept)
     (mapcar (lambda (entry) (cons (car entry) (romacs-agent-usage-upgrade (cdr entry))))
             (cl-remove-if-not #'romacs-agent--room-entry-p kept)))))

(defconst romacs-agent--room-initial-delay 10
  "Seconds before checking whether accounts spent at startup have room again.")

(defvar romacs-agent--room-watch-function nil
  "Update the polling timer when availability changes.
The function takes an optional delay in seconds for the first check.
Nil until the session layer can ask accounts for usage.")

(defun romacs-agent--room-table ()
  "`romacs-agent--room', its kept limits read once."
  (unless romacs-agent--room-loaded
    (setq romacs-agent--room-loaded t)
    (pcase-dolist (`(,name . ,room) (romacs-agent--room-kept))
      (unless (gethash name romacs-agent--room) (puthash name room romacs-agent--room)))
    ;; Kept spent: they may have room by now, asked soon.
    (when romacs-agent--room-watch-function
      (funcall romacs-agent--room-watch-function romacs-agent--room-initial-delay)))
  romacs-agent--room)

(defun romacs-agent--room-get (provider)
  "What `romacs-agent--room' knows of instance PROVIDER's limits, in the
shape of now: one an older Romacs left in this editor's table, its Lisp
loaded again since, too (`romacs-agent-usage-upgrade')."
  (romacs-agent-usage-upgrade (gethash provider (romacs-agent--room-table))))

(defun romacs-agent--with-lock (file function &optional then)
  "Call FUNCTION holding FILE's lock, a directory FILE.lock made atomically,
so one process at a time reads, merges and replaces FILE.  Held by
another, FUNCTION is tried again shortly, never run without the lock and
never waited for on the command loop; a lock older than 10 s is a crashed
writer's, taken over.  THEN is called with its value, the lock released."
  (let ((lock (concat file ".lock")))
    (if (romacs-agent--take-lock lock)
        (let ((value (unwind-protect (funcall function) (ignore-errors (delete-directory lock)))))
          (when then (funcall then value)))
      (run-at-time 0.2 nil #'romacs-agent--with-lock file function then))))

(defun romacs-agent--take-lock (lock)
  "Take LOCK, a directory made atomically, its parent made first; one
older than 10 s is a crashed writer's, taken over.  Whether it was got."
  (make-directory (file-name-directory lock) t)
  (let ((made (file-attribute-modification-time (file-attributes lock))))
    (when (and made (> (float-time (time-since made)) 10)) (ignore-errors (delete-directory lock))))
  (condition-case nil (progn (make-directory lock) t) (file-already-exists nil)))

(defun romacs-agent--room-merged (mine theirs)
  "An account's limits MINE (this server's) and THEIRS (another's, read
from disk) as one: the newer checked, mine when as new."
  (if (and theirs (or (null mine) (> (plist-get theirs :time) (plist-get mine :time)))) theirs mine))

(defun romacs-agent--keep-room (then)
  "Write `romacs-agent--room' to its file, merged with what another server
wrote there meanwhile, under its lock: each account's newer limits win.
Then call THEN with those another's changed (`romacs-agent--merge-room')."
  (romacs-agent--with-lock (romacs-agent--room-file) #'romacs-agent--merge-room then))

(defun romacs-agent--merge-room ()
  "Merge the kept limits into this server's and write them.
Return each account whose limits here another server's newer ones
replaced, as (NAME . SPENT), SPENT whether it had no room before."
  (let ((file (romacs-agent--room-file)) (kept (romacs-agent--room-kept t)) rows changed)
    (unless (eq kept :unreadable)
      (pcase-dolist (`(,name . ,room) kept)
        (let ((mine (romacs-agent-usage-upgrade (gethash name romacs-agent--room))))
          (when (eq (romacs-agent--room-merged mine room) room)
            (push (cons name (not (romacs-agent-room name))) changed)
            (puthash name room romacs-agent--room))))
      (maphash (lambda (name room) (push (cons name room) rows)) romacs-agent--room)
      (make-directory (file-name-directory file) t)
      (romacs-mcp-write-private file (lambda () (prin1 rows (current-buffer)))))
    changed))

(defvar romacs-agent-room-functions nil
  "Functions called with an instance's name once a report gives it room
again, after it was at its limit: what waits for its reset goes on.")

(defvar romacs-agent-limits-functions nil
  "Functions called with an instance's name once what is known of its
account's limits changes (`romacs-agent-note-room'): a view of them
draws again.")

(defun romacs-agent--note-room (session event)
  "Keep EVENT, a `rate-limit' report of SESSION's harness, as its
instance's (`romacs-agent-note-room')."
  (romacs-agent-note-room (romacs-agent-provider session) event))

(defun romacs-agent-refuses-account-p (event)
  "Whether EVENT, a turn's `rate-limit' report, says its account refuses
requests: rejected at a window of the account's own, one it reports
\(its :windows), as what is kept of it then has no room
\(`romacs-agent-room'); not at its overage's, nor a model's own window,
which refuse only the models they limit."
  (and (eq (plist-get event :status) 'rejected)
       (not (string-match-p "overage" (format "%s" (plist-get event :window))))
       (assoc (plist-get event :window) (plist-get event :windows))
       t))

(defun romacs-agent-note-room (provider event)
  "Fold EVENT, a `rate-limit' report of instance PROVIDER's usage, into
what is known of its limits (`romacs-agent-usage-apply'), unless it is
older: a replay reports the past too.  Keeping it can bring newer limits
of any instance from disk: each one changed is told, once they are merged
\(`romacs-agent--room-changed')."
  (let* ((table (romacs-agent--room-table))
         (known (romacs-agent--room-get provider))
         (spent (not (romacs-agent-room provider)))
         (time (or (plist-get event :time) (float-time))))
    (when-let* ((room (romacs-agent-usage-apply known event time)))
      (puthash provider room table)
      (if (or (plist-get event :snapshot)
              (not (equal (romacs-agent-usage-gist known (float-time)) (romacs-agent-usage-gist room (float-time)))))
          (romacs-agent--keep-room
           (lambda (changed)
             (romacs-agent--room-changed provider spent)
             (pcase-dolist (`(,name . ,spent) changed)
               (unless (equal name provider) (romacs-agent--room-changed name spent)))))
        (romacs-agent--room-changed provider spent)))))

(defun romacs-agent--room-changed (provider spent)
  "Tell that instance PROVIDER's limits changed, SPENT whether it had no
room before.  One given room again runs `romacs-agent-room-functions';
any change runs `romacs-agent-limits-functions'."
  (unless (eq spent (not (romacs-agent-room provider)))
    (when romacs-agent--room-watch-function
      (funcall romacs-agent--room-watch-function))
    (when spent (romacs-agent--run-hook 'romacs-agent-room-functions provider)))
  (romacs-agent--run-hook 'romacs-agent-limits-functions provider))

;;; Instances whose sign-in is refused

;; An account whose login was refused is skipped until its user signs in
;; again or a turn on that login goes through.  Its own file, apart from
;; its usage (room.eld), read again by each editor as it changes.

(defun romacs-agent--credentials-stamp (instance)
  "Instance INSTANCE's credentials stamp now, of its configured directory
\(`romacs-agent--home-stamp')."
  (when-let* ((configured (romacs-agent--configured instance)))
    (romacs-agent--home-stamp (plist-get configured :harness) (plist-get configured :config-dir))))

(defun romacs-agent--sign-in-file ()
  (expand-file-name "sign-in.eld" (romacs-agent--state-root)))

(defvar romacs-agent--sign-in-cache nil
  "The sign-in file as this editor last read it: (FILE VERSION . ENTRIES),
VERSION its modification time and inode (each write a new file).")

(defun romacs-agent--sign-in-read (file &optional updating)
  "FILE's entries, (INSTANCE STAMP . REASON) each, STAMP a credentials
stamp (`romacs-agent--valid-stamp-p') and REASON a string: what is not
one is skipped, so nothing read from the file can signal later.
When UPDATING, return :unreadable on read failure."
  (romacs-agent--read-account-file
   file updating
   (lambda (kept)
     (cl-remove-if-not (lambda (entry) (and (consp entry) (stringp (car entry)) (consp (cdr entry))
                                            (romacs-agent--valid-stamp-p (cadr entry)) (stringp (cddr entry))))
                       kept))))

(defun romacs-agent--sign-in-entries ()
  "The refused sign-ins, as every editor has written them: the file read
again whenever it changed since this editor last read it."
  (let* ((file (romacs-agent--sign-in-file))
         (attributes (file-attributes file))
         (version (and attributes (cons (file-attribute-modification-time attributes)
                                        (file-attribute-inode-number attributes)))))
    (unless (and (equal (car romacs-agent--sign-in-cache) file) (equal (cadr romacs-agent--sign-in-cache) version))
      (setq romacs-agent--sign-in-cache (cons file (cons version (and version (romacs-agent--sign-in-read file))))))
    (cddr romacs-agent--sign-in-cache)))

(defun romacs-agent-sign-in-refused (instance)
  "Why instance INSTANCE's sign-in is refused, or nil: its login was
refused, and is the one it has now (its credentials stamp the refused
one's)."
  (when-let* ((entry (assoc instance (romacs-agent--sign-in-entries)))
              ((romacs-agent--same-stamp-p (cadr entry) (romacs-agent--credentials-stamp instance))))
    (cddr entry)))

(defconst romacs-agent--sign-in-wait 0.2
  "Seconds a sign-in write waits for another editor's to end.  Each holds
the lock for one read and one write of a file of a line or two, a few
milliseconds; waited for on the command loop, it is bounded below what a
user notices.  Not got by then, the observation is dropped: the next
launch or turn on that login says it again.")

(defun romacs-agent--sign-in-update (instance function)
  "Make INSTANCE's entry FUNCTION's of it ((STAMP . REASON), or nil for
none) in the sign-in file as it is now, holding its lock, waited for at
most `romacs-agent--sign-in-wait' seconds, the file replaced whole.  The
lock not got by then, nothing is written."
  (let* ((file (romacs-agent--sign-in-file)) (lock (concat file ".lock"))
         (deadline (+ (float-time) romacs-agent--sign-in-wait)) (held nil))
    (while (and (not (setq held (romacs-agent--take-lock lock))) (< (float-time) deadline))
      (sleep-for 0.01))
    (when held
      (unwind-protect
          (let ((entries (romacs-agent--sign-in-read file t)))
            (unless (eq entries :unreadable)
              (let* ((old (cdr (assoc instance entries)))
                     (new (funcall function old)))
                (unless (equal old new)
                  (setq entries (append (and new (list (cons instance new)))
                                        (cl-remove instance entries :key #'car :test #'equal)))
                  (romacs-mcp-write-private file (lambda () (prin1 entries (current-buffer))))
                  (setq romacs-agent--sign-in-cache nil)))))
        (ignore-errors (delete-directory lock))))))

(defun romacs-agent-sign-in-refuse (instance stamp reason)
  "Instance INSTANCE refused the login of credentials STAMP, for REASON:
skipped (`romacs-agent-room') while that login is its own.  Kept only
while it still is, as the lock is held: a login made since says nothing
of this one's refusal."
  (romacs-agent--sign-in-update
   instance (lambda (old)
              (if (romacs-agent--same-stamp-p stamp (romacs-agent--credentials-stamp instance))
                  (cons stamp (or reason "sign-in refused"))
                old))))

(defun romacs-agent-sign-in-holds (instance stamp)
  "A turn on instance INSTANCE with the login of credentials STAMP went
through: a refusal of that login is kept no more."
  (when (assoc instance (romacs-agent--sign-in-entries))
    (romacs-agent--sign-in-update
     instance (lambda (old) (unless (romacs-agent--same-stamp-p (car old) stamp) old)))))

;;; Choosing an account

(defun romacs-agent-room-of (provider)
  "What is known of instance PROVIDER's account's limits
\(`romacs-agent-usage'), with what they say of it now
\(`romacs-agent-usage-summary': :status, :window, :used, :resets), or nil
with nothing known.  While its sign-in is refused
\(`romacs-agent-sign-in-refused'), its :status is `unavailable', with
the :reason, and no reset brings it back."
  (let* ((room (romacs-agent--room-get provider))
         (summary (and room (romacs-agent-usage-summary room (float-time))))
         (reason (romacs-agent-sign-in-refused provider)))
    (when (or room reason)
      (append (if reason (list :status 'unavailable :reason reason :resets nil) summary)
              (romacs-agent--without summary '(:status :resets))
              room))))

(defun romacs-agent-room (provider)
  "Whether instance PROVIDER has room: nothing known of its limits, no
window of them full (`romacs-agent-usage-summary'), or the last of those
reset since; none while its sign-in is refused (status `unavailable')."
  (let ((room (romacs-agent-room-of provider)))
    (pcase (plist-get room :status)
      ('unavailable nil)
      ('rejected (and (plist-get room :resets) (> (float-time) (plist-get room :resets))))
      (_ t))))

(defcustom romacs-agent-pools nil
  "Each harness's accounts in the order new work draws on them: an alist
of (HARNESS NAME...), each NAME an instance of `romacs-agent-providers'
\(T3 Code's among them), where accounts are defined.  A harness not
listed pools its enabled instances in their order there.  A harness
where an instance is asked for (the symbol `claude'; \"claude\" in an
agent's tool call) means its pool: the first account with room
\(`romacs-agent-pool-pick'); an instance's name pins it."
  :type '(alist :key-type symbol :value-type (repeat string))
  :group 'romacs-agent)

(defun romacs-agent-pool (harness)
  "HARNESS's enabled instances, in its pool's order (`romacs-agent-pools')."
  (let ((instances (cl-remove-if-not (lambda (i) (and (plist-get i :enabled) (eq (plist-get i :harness) harness)))
                                     (romacs-agent-instances)))
        (order (alist-get harness (romacs-agent--here :pools romacs-agent-pools))))
    (if (null order) instances
      (delq nil (mapcar (lambda (name) (cl-find name instances :key (lambda (i) (plist-get i :name)) :test #'equal))
                        order)))))

(defun romacs-agent-pool-name (name)
  "NAME, a provider an agent's tool call names, as `romacs-agent-start'
takes it: a harness's name (\"claude\") its pool, the symbol; any other
an instance's name, as it is."
  (let ((harness (and (stringp name) (intern-soft name))))
    (if (and harness (gethash harness romacs-agent--driver-table)) harness name)))

(defun romacs-agent-pool-pick (harness &optional except model)
  "Pick an instance for new work on HARNESS, skipping EXCEPT.
Prefer known room for MODEL.  A full included allowance can still
permit extra usage, so fall back to the first with general room,
else the one whose limit resets first.
Keep pool order on ties.  Skip accounts whose sign-in was refused
\(`romacs-agent-sign-in-refused') and return nil if no account remains."
  (let ((pool (cl-remove except (romacs-agent-pool harness)
                         :key (lambda (i) (plist-get i :name)) :test #'equal)))
    (or (and model
             (cl-loop for instance in pool
                      for name = (plist-get instance :name)
                      when (and (eq (plist-get (romacs-agent--limit-room name model) :status) 'allowed)
                                (romacs-agent--model-room-p name model))
                      return instance))
        (cl-find-if (lambda (i) (romacs-agent-room (plist-get i :name))) pool)
        (cl-loop with pick
                 with earliest
                 for instance in pool
                 for room = (romacs-agent-room-of (plist-get instance :name))
                 for reset = (or (plist-get room :resets) most-positive-fixnum)
                 when (and (not (eq (plist-get room :status) 'unavailable))
                           (or (null earliest) (< reset earliest)))
                 do (setq pick instance earliest reset)
                 finally return pick))))

(defun romacs-agent-alternatives (session)
  "The enabled instances SESSION could go on under, with room
\(`romacs-agent--alternatives')."
  (romacs-agent--alternatives (romacs-agent-harness session) (romacs-agent-provider session)))

(defun romacs-agent--alternatives (harness provider)
  "The enabled instances a session of HARNESS on instance PROVIDER could go
on under, with room: of its harness first, in its pool's order (the same
conversation moves), then the others (a handoff), each a plist of
:provider and :lossless."
  (cl-loop for i in (append (romacs-agent-pool harness)
                            (cl-remove-if (lambda (i) (or (not (plist-get i :enabled)) (eq (plist-get i :harness) harness)))
                                          (romacs-agent-instances)))
           unless (or (equal (plist-get i :name) provider)
                      (not (romacs-agent-room (plist-get i :name))))
           collect (list :provider (plist-get i :name) :lossless (eq (plist-get i :harness) harness))))

(defun romacs-agent--agy-shared-quota-p (model)
  "Whether Agy reports MODEL under its shared Claude and GPT quota."
  (and (stringp model) (member (car (split-string (downcase model) "-")) '("claude" "gpt"))))

(defun romacs-agent--scope-matches-p (scope model)
  "Whether SCOPE names MODEL, without guessing at display labels."
  (and (stringp model) (stringp scope)
       (or (equal (downcase model) (downcase scope))
           (and (equal scope "Claude & GPT") (romacs-agent--agy-shared-quota-p model)))))

(defun romacs-agent--model-room-p (name model)
  "Whether NAME reports an active allowance remaining for MODEL."
  (let ((report (romacs-agent--room-get name)))
    (and (not (plist-get report :paused))
         (cl-loop for (_ . w) in (plist-get report :windows)
                  thereis (and (romacs-agent--scope-matches-p (plist-get w :scope) model)
                               (< (plist-get w :used) 1.0)
                               (not (romacs-agent-usage-past-p w (float-time))))))))

(defun romacs-agent--limit-room (name model)
  "Like `romacs-agent-room-of' for NAME, including MODEL's own windows."
  (let ((room (romacs-agent-room-of name)))
    (if (or (not model) (eq (plist-get room :status) 'unavailable)) room
      (romacs-agent-usage-summary
       (list :windows
             (cl-loop for (id . window) in (plist-get room :windows)
                      for scope = (plist-get window :scope)
                      when (or (not scope) (romacs-agent--scope-matches-p scope model))
                      collect (cons id (romacs-agent--without window '(:scope)))))
       (float-time)))))

(defun romacs-agent--earliest-reset (harness &optional model)
  "When the first of HARNESS's spent accounts gets room for MODEL again."
  (let ((resets (cl-loop for i in (romacs-agent-pool harness)
                         for room = (romacs-agent--limit-room (plist-get i :name) model)
                         when (and (eq (plist-get room :status) 'rejected) (plist-get room :resets))
                         collect (plist-get room :resets))))
    (and resets (apply #'min resets))))

(provide 'romacs-agent-room)
;;; romacs-agent-room.el ends here
