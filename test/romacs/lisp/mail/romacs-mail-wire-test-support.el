;;; romacs-mail-wire-test-support.el --- A mail daemon within the test  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Real mail views on Mail's real connection, whose daemon is this file.  Only
;; `romacs-agent-rpc-send' is replaced, and only for that connection: a request
;; is answered as it is sent, by `romacs-mail--receive', unless the test holds
;; or defers it.  So requests are queued, admitted, numbered and routed by the
;; code that users run.
;;
;; That code goes on when a callback fails, so a `should' in one would fail no
;; test.  Here the first such failure is the test's, once the wire has ended.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'minibuffer)
(require 'romacs-agent-rpc)
(require 'romacs-list-rows)
(require 'romacs-mail)
(require 'romacs-mail-find)
(require 'romacs-mail-search)
(require 'romacs-mail-search-slot)
(require 'romacs-mail-send)
(require 'romacs-mail-show)
(require 'romacs-mail-tree)
(require 'romacs-mail-view)
(eval-and-compile
  (when-let* ((file (or (macroexp-file-name) buffer-file-name))
              (load-path (cons (file-name-directory file) load-path)))
    (require 'romacs-mail-buffer-test-support)))

(cl-defstruct (romacs-mail-wire-test (:constructor romacs-mail-wire-test--make) (:copier nil))
  "The daemon within the test, at the other end of CONN.
THREADS, (NUMBER SHORT SUBJECT) each, are in its index, the newest of DBS.
MESSAGES, (ID SHORT SUBJECT PARENT DEPTH BODY TAGS) each, are the one thread
it has for `tree' and `show'.
SENT has (METHOD . PARAMS) of each request, the last first.
While HOLDING, a `search' waits in HELD as (ID PARAMS), in order.
While DEFERRING, answers wait in DEFERRED as (ID . RESULT), the last first.
FAILURE is the first error of a callback."
  conn threads messages dbs sent holding held deferring deferred failure)

(defvar romacs-mail-wire-test--now nil
  "The wire of the test that runs, or nil.")

;;; The mail it has

(defun romacs-mail-wire-test--name (short)
  "The daemon's name for the mail SHORT."
  (format "%s@example.org~%032x" short (logand (sxhash-equal short) #xffffffff)))

(defun romacs-mail-wire-test--make-db (threads)
  "An index in memory of THREADS."
  (let ((db (sqlite-open)))
    (sqlite-execute
     db "create table threads (id integer primary key, newest integer not null, subject text not null,
         authors text not null, total integer not null, unread integer not null, tags text not null,
         attach integer not null, mail text not null, mails text not null)")
    (sqlite-execute db "create index threads_newest on threads (newest desc, id asc)")
    (pcase-dolist (`(,id ,short ,subject) threads)
      (let ((name (romacs-mail-wire-test--name short)))
        (sqlite-execute db "insert into threads values (?, 1764900000, ?, 'Ann', 1, 0, 'inbox', 0, ?, ?)"
                        (list id subject name (format "[\"%s\"]" name)))))
    db))

(defun romacs-mail-wire-test--index (wire threads)
  "Have WIRE's index be a new one, of THREADS."
  (let ((db (romacs-mail-wire-test--make-db threads)))
    (push db (romacs-mail-wire-test-dbs wire))
    (setf (romacs-mail-wire-test-threads wire) threads
          (romacs-mail--conn-db (romacs-mail-wire-test-conn wire)) db)))

(defun romacs-mail-wire-test--message (spec)
  "The message of SPEC, as `tree' and `show' answer it."
  (pcase-let ((`(,id ,short ,subject ,parent ,depth ,body ,tags) spec))
    (romacs-agent-rpc-object
     "id" id "thread" 7 "mail" (romacs-mail-wire-test--name short) "message_id" (concat short "@example.org")
     "from" "Ann <ann@example.org>" "to" "Me <me@example.org>"
     "subject" subject "date" (+ 1764900000 id) "parent" (or parent :null) "depth" (or depth 0)
     "tags" (vconcat (or tags '("inbox"))) "body" (or body "Text.\n")
     "snippet" (or body "Text.") "attachments" [])))

(defun romacs-mail-wire-test--short (wire name)
  "The short name of the mail that WIRE calls NAME, which it must have."
  (or (cl-loop for (_ short) in (append (romacs-mail-wire-test-messages wire) (romacs-mail-wire-test-threads wire))
               when (equal name (romacs-mail-wire-test--name short)) return short)
      (error "Unknown mail name: %S" name)))

(defun romacs-mail-wire-test--target (wire change)
  "The short names of the mail that CHANGE, a `tag' request's, is for on WIRE."
  (unless (and (stringp change) (not (string-empty-p change)))
    (error "Missing canonical tag `change' expression: %S" change))
  (let ((thread (mapcar #'cadr (romacs-mail-wire-test-messages wire))) (found nil))
    (dolist (term (split-string change " or " t))
      (unless (string-match "\\`\\(id\\|thread\\):\"\\([^\"]+\\)\"\\'" term)
        (error "Unexpected tag target expression: %S" change))
      (let* ((whole (equal "thread" (match-string 1 term)))
             (short (romacs-mail-wire-test--short wire (match-string 2 term))))
        (setq found (append (if (and whole (member short thread)) thread (list short)) found))))
    (sort (delete-dups found) #'string<)))

(defun romacs-mail-wire-test--tagged (wire tag)
  "The short names of the mail WIRE was asked to add TAG to."
  (sort (delete-dups
         (cl-loop for (method . params) in (romacs-mail-wire-test-sent wire)
                  when (and (equal method "tag") (seq-contains-p (gethash "add" params) tag #'equal))
                  append (romacs-mail-wire-test--target wire (gethash "change" params))))
        #'string<))

;;; What it answers

(defun romacs-mail-wire-test--search-result (query)
  "The answer to a `search' for QUERY, one of those the tests type."
  (pcase-let ((`(,where . ,args)
               (pcase (string-trim (or query ""))
                 ((or "*" "a" "an" "ann") '(:null . []))
                 ("subject:one" '("subject = ?" . ["One"]))
                 ("subject:two" '("subject = ?" . ["Two"]))
                 ("subject:zzz" '("subject = ?" . ["zzz"]))
                 (other (error "Unexpected in-process search query: %S" other)))))
    (romacs-agent-rpc-object
     "from" "threads" "mail" "mail" "mails" "mails" "seen" "1.0000000000000001"
     "thread" "select id from threads where mail = ?" "where" where "args" args)))

(defun romacs-mail-wire-test--result (wire method params)
  "What WIRE answers to METHOD with PARAMS."
  (cl-flet ((messages () (vconcat (mapcar #'romacs-mail-wire-test--message (romacs-mail-wire-test-messages wire)))))
    (pcase method
      ("search" (romacs-mail-wire-test--search-result (gethash "query" params)))
      ("tree" (romacs-agent-rpc-object "thread" 7 "rows" (messages)))
      ("show" (romacs-agent-rpc-object "thread" 7 "messages" (messages)))
      ("tag" (romacs-agent-rpc-object "messages" 1))
      (_ (romacs-agent-rpc-object)))))

(defun romacs-mail-wire-test--reply (wire id result)
  "Have RESULT, the answer to request ID, come in on WIRE."
  (romacs-mail--receive (romacs-mail-wire-test-conn wire) (romacs-agent-rpc-result id result)))

(defun romacs-mail-wire-test--take (wire message)
  "Take MESSAGE, a request just sent on WIRE, and answer it unless that waits."
  (let ((id (gethash "id" message)) (method (gethash "method" message)) (params (gethash "params" message)))
    (push (cons method params) (romacs-mail-wire-test-sent wire))
    (if (and (romacs-mail-wire-test-holding wire) (equal method "search"))
        (setf (romacs-mail-wire-test-held wire)
              (append (romacs-mail-wire-test-held wire) (list (list id params))))
      (let ((result (romacs-mail-wire-test--result wire method params)))
        (if (and (romacs-mail-wire-test-deferring wire) (not (equal method "cancel")))
            (push (cons id result) (romacs-mail-wire-test-deferred wire))
          (romacs-mail-wire-test--reply wire id result))))
    t))

(defun romacs-mail-wire-test--deliver (wire)
  "Defer no more on WIRE, and give the answers that wait, in order."
  (let ((waiting (nreverse (romacs-mail-wire-test-deferred wire))))
    (setf (romacs-mail-wire-test-deferring wire) nil
          (romacs-mail-wire-test-deferred wire) nil)
    (pcase-dolist (`(,id . ,result) waiting)
      (romacs-mail-wire-test--reply wire id result))))

(defun romacs-mail-wire-test--answer (wire n)
  "Answer the search N, from 0, of those held on WIRE."
  (pcase-let ((`(,id ,params) (or (nth n (romacs-mail-wire-test-held wire)) (error "No search %d is held" n))))
    (romacs-mail-wire-test--reply wire id (romacs-mail-wire-test--search-result (gethash "query" params)))))

(defun romacs-mail-wire-test--greet (wire)
  "Have WIRE say hello.  Mail queues what is asked before."
  (romacs-mail--receive
   (romacs-mail-wire-test-conn wire)
   (romacs-agent-rpc-object "hello" "romacs-mail" "version" [1 1] "index" ":memory:"
                            "capabilities" ["client" "seen" "cancel" "release" "sent_copy_error"])))

;;; Its connection

(defun romacs-mail-wire-test--connection ()
  "A connection as `romacs-mail--open-socket' makes it, of a pipe to nobody."
  (let ((conn (romacs-mail--conn-make))
        (process (make-pipe-process :name "romacs-mail-wire" :buffer nil :noquery t :coding 'no-conversion
                                    :filter #'romacs-mail--filter :sentinel #'romacs-mail--sentinel)))
    (process-put process 'romacs-mail-conn conn)
    (setf (romacs-mail--conn-rpc conn) (romacs-agent-rpc-make process conn))
    conn))

(defun romacs-mail-wire-test--watched (wire callback)
  "CALLBACK, with its error kept as WIRE's FAILURE if that is the first."
  (lambda (&rest args)
    (condition-case err (apply callback args)
      (error (unless (romacs-mail-wire-test-failure wire) (setf (romacs-mail-wire-test-failure wire) err))
             (signal (car err) (cdr err))))))

(defun romacs-mail-wire-test--end (wire)
  "End WIRE: its views, then its connection, then its indexes.
A withdrawn request's callback, which waits for a timer, is called first."
  (dolist (timer (copy-sequence timer-list))
    (when (eq (timer--function timer) #'romacs-mail--fail-callbacks) (timer-event-handler timer)))
  (unwind-protect (romacs-mail-test-buffers--kill)
    (unwind-protect (romacs-mail-disconnect)
      (dolist (db (romacs-mail-wire-test-dbs wire)) (ignore-errors (sqlite-close db))))))

(defun romacs-mail-wire-test--call (wire body)
  "Call BODY with WIRE, whose requests alone are taken here, and end WIRE.
A callback's failure is signaled then, unless BODY failed itself."
  (let ((conn (romacs-mail-wire-test-conn wire))
        (send (symbol-function 'romacs-agent-rpc-send))
        (request (symbol-function 'romacs-mail-request)))
    (cl-letf (((symbol-function 'romacs-agent-rpc-send)
               (lambda (rpc message)
                 (if (eq rpc (romacs-mail--conn-rpc conn)) (romacs-mail-wire-test--take wire message)
                   (funcall send rpc message))))
              ((symbol-function 'romacs-mail-request)
               (lambda (method params &optional callback admit)
                 ;; It would connect to the daemon of the user's own mail.
                 (unless (eq conn romacs-mail--conn) (error "The wire is down: nothing takes %s" method))
                 (funcall request method params (and callback (romacs-mail-wire-test--watched wire callback)) admit))))
      (prog1 (unwind-protect (save-window-excursion (funcall body wire))
               (romacs-mail-wire-test--end wire))
        (when-let* ((failure (romacs-mail-wire-test-failure wire))) (signal (car failure) (cdr failure)))))))

(defun romacs-mail-wire-test--run (messages body)
  "Call BODY with a new wire that has MESSAGES and has not said hello.
The session's own connection, timers and views are as they were after it."
  (romacs-mail-test-buffers--call
   (lambda ()
     (let* ((timer-list nil) (timer-idle-list nil)
            ;; It holds a timer, which would be waited for and never run.
            (completions--background-update-timer nil)
            (romacs-mail--reconnect-delay 1000.0) ; Longer than any test.
            (romacs-mail--replaced nil) (romacs-mail-accounts nil) (romacs-mail-status-functions nil)
            (romacs-mail--conn (romacs-mail-wire-test--connection))
            (wire (romacs-mail-wire-test--make :conn romacs-mail--conn :messages messages))
            (romacs-mail-wire-test--now wire))
       (romacs-mail-wire-test--index wire '((1 "one" "One") (2 "two" "Two")))
       (romacs-mail-wire-test--call wire body)))))

;;; Views on it

(defconst romacs-mail-wire-test--thread
  '((1 "start" "Plans" nil 0 "Text.\n" ("inbox")) (2 "reply" "Re: Plans" 1 1 "Text.\n" ("inbox")))
  "The messages there are unless a test has its own.")

(defun romacs-mail-wire-test--open (wire view)
  "Open VIEW on WIRE; its first answers come once it is displayed."
  (setf (romacs-mail-wire-test-deferring wire) t)
  (let ((buffer (pcase view
                  ('list (romacs-mail-search "*"))
                  ('tree (romacs-mail-tree (romacs-mail-wire-test--name "start")))
                  ('thread (romacs-mail-show-flat (romacs-mail-wire-test--name "start") t)))))
    (romacs-mail-wire-test--deliver wire)
    (when (eq view 'list) (with-current-buffer buffer (romacs-list-rows--freshen t)))
    buffer))

(defun romacs-mail-wire-test--with-view (view messages body)
  "Call BODY with a wire that has MESSAGES, nil for the usual, and with VIEW's
buffer and the short names of its first two mails.  SENT is empty then."
  (let ((romacs-mail-thread-view 'flat))
    (romacs-mail-wire-test--run
     (or messages romacs-mail-wire-test--thread)
     (lambda (wire)
       (delete-other-windows)
       (romacs-mail-wire-test--greet wire)
       (let ((buffer (romacs-mail-wire-test--open wire view)))
         (setf (romacs-mail-wire-test-sent wire) nil)
         (if (eq view 'list) (funcall body wire buffer "one" "two")
           (funcall body wire buffer "start" "reply")))))))

(defun romacs-mail-wire-test--refresh (buffer)
  "Have the view BUFFER ask again."
  (with-current-buffer buffer
    (cond ((derived-mode-p 'romacs-mail-search-mode) (romacs-mail-search-refresh) (romacs-list-rows--freshen t))
          ((derived-mode-p 'romacs-mail-tree-mode) (romacs-mail-tree-refresh))
          (t (romacs-mail-show-refresh)))))

(defun romacs-mail-wire-test--list-p (buffer)
  "Whether the view BUFFER shows threads, not messages."
  (provided-mode-derived-p (buffer-local-value 'major-mode buffer) 'romacs-mail-search-mode))

(defun romacs-mail-wire-test--redraw (wire buffer)
  "Have BUFFER drawn again: with a message more on WIRE, or, a list, from a
new index whose threads have each other's numbers."
  (if (romacs-mail-wire-test--list-p buffer)
      (let ((threads (romacs-mail-wire-test-threads wire)))
        (romacs-mail-wire-test--index
         wire (cl-mapcar (lambda (thread other) (cons (car other) (cdr thread))) threads (reverse threads))))
    (push '(3 "early" "Plans" 1 1 "Text.\n" ("inbox")) (romacs-mail-wire-test-messages wire)))
  (romacs-mail-wire-test--refresh buffer))

(defun romacs-mail-wire-test--lose (wire buffer gone)
  "Have BUFFER drawn again once WIRE has no mail GONE."
  (cl-flet ((less (mails) (cl-remove gone mails :key #'cadr :test #'equal)))
    (if (romacs-mail-wire-test--list-p buffer)
        (romacs-mail-wire-test--index wire (less (romacs-mail-wire-test-threads wire)))
      (setf (romacs-mail-wire-test-messages wire) (less (romacs-mail-wire-test-messages wire)))))
  (romacs-mail-wire-test--refresh buffer))

(provide 'romacs-mail-wire-test-support)
;;; romacs-mail-wire-test-support.el ends here
