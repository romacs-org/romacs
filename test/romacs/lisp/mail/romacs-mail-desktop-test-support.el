;;; romacs-mail-desktop-test-support.el --- Mail views across restarts  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'warm-restart)
(require 'romacs-desktop-view)
(eval-and-compile
  (when-let* ((file (or (macroexp-file-name) buffer-file-name))
              (load-path (cons (file-name-directory file) load-path)))
    (require 'romacs-mail-test-support)))
(require 'romacs-mail-home)
(require 'romacs-mail-search)
(require 'romacs-mail-show)
(require 'romacs-mail-tree)

(defvar romacs-mail-desktop-tests--rows nil "The rows the fake daemon's `tree' gives.")
(defvar romacs-mail-desktop-tests--messages nil "The messages its `show' gives.")
(defvar romacs-mail-desktop-tests--deaf nil "Whether it answers no `show' or `tree'.")
(defvar romacs-mail-desktop-tests--error nil "The error text it answers every request with, or nil.")

(defvar romacs-mail-desktop-tests--thread 7 "The number its index has for their thread.")

(defun romacs-mail-desktop-tests--message (id message-id &rest tags)
  "A `show' message ID named MESSAGE-ID with TAGS."
  (romacs-agent-rpc-object
   "id" id "thread" romacs-mail-desktop-tests--thread "mail" message-id "message_id" message-id "subject" (format "Topic %d" id) "from" "Ann <ann@example.org>"
   "to" "me@example.org" "date" (+ 1764900000 id) "tags" (vconcat tags)
   "body" (format "body of %s\nsecond line\nthird line\n" message-id) "attachments" []))

(defun romacs-mail-desktop-tests--named (params mails)
  "Those of MAILS, one thread's, that PARAMS name: its `message', or all when
`thread' is one or more of them."
  (let ((mails (append mails nil)) (one (gethash "message" params)) (thread (gethash "thread" params)))
    (cl-flet ((named (names) (seq-filter (lambda (m) (or (member (romacs-mail-name m) names)
                                                         (member (romacs-mail-message-id (romacs-mail-name m)) names)))
                                         mails)))
      (if one (named (list one))
        (and (named (if (vectorp thread) (append thread nil) (list thread))) mails)))))

(defun romacs-mail-desktop-tests--answer (method params id)
  "The fake daemon's reply to request ID for METHOD with PARAMS."
  (cond
   ((and romacs-mail-desktop-tests--deaf (member method '("show" "tree"))) nil)
   ((and romacs-mail-desktop-tests--error (not (member method '("client" "configure"))))
    (romacs-agent-rpc-error id -32000 "internal" romacs-mail-desktop-tests--error))
   ((member method '("show" "tree"))
    (let ((found (romacs-mail-desktop-tests--named
                  params (if (equal method "show") romacs-mail-desktop-tests--messages romacs-mail-desktop-tests--rows))))
      (if found
          (romacs-agent-rpc-result
           id (romacs-agent-rpc-object "thread" romacs-mail-desktop-tests--thread
                                       (if (equal method "show") "messages" "rows") (vconcat found)))
        (romacs-agent-rpc-error id -32001 "not_found" "no mail has that Message-ID"))))
   ((equal method "tags")
    (romacs-agent-rpc-result
     id (romacs-agent-rpc-object
         "tags" (vector (romacs-agent-rpc-object "tag" "inbox" "threads" 4)
                        (romacs-agent-rpc-object "tag" "project" "threads" 3)
                        (romacs-agent-rpc-object "tag" "travel" "threads" 2))
         "folders" [])))
   (t (romacs-mail-tests--default-handler method params id))))

(defmacro romacs-mail-desktop-tests--with (&rest body)
  "BODY with a fake daemon, its windows and session put back after."
  (declare (indent 0) (debug t))
  `(let ((romacs-mail-tests--capabilities
          ["client" "seen" "search" "count" "show" "tag" "status" "configure" "tree" "tags"])
         (romacs-mail-desktop-tests--rows (romacs-mail-tests--tree-rows))
         (romacs-mail-desktop-tests--messages
          (list (romacs-mail-desktop-tests--message 1 "m1@example.org" "inbox")
                (romacs-mail-desktop-tests--message 2 "m2@example.org" "inbox" "unread")
                (romacs-mail-desktop-tests--message 3 "m3@example.org" "inbox")))
         (romacs-mail-desktop-tests--error nil)
         (romacs-mail--tag-counts nil)
         (romacs-mail-saved-searches '((:name "Inbox" :query "tag:inbox") (:name "All" :query "*")))
         (warm-restart-activate-functions nil))
     (romacs-mail-tests--with-daemon #'romacs-mail-desktop-tests--answer
       (save-window-excursion
         (delete-other-windows)
         ,@body))))

(defun romacs-mail-desktop-tests--record (buffer)
  "BUFFER's session record."
  (let ((entry (seq-find (lambda (item) (eq buffer (plist-get item :buffer)))
                         (plist-get (warm-restart-plan) :buffers))))
    (should (eq (plist-get entry :strategy) 'handler))
    (warm-restart--record entry (list 0))))

(defun romacs-mail-desktop-tests--away ()
  "Show something else in the selected window."
  (set-window-buffer (selected-window) (get-buffer-create "*scratch*"))
  (romacs--run-window-change-functions))

(defun romacs-mail-desktop-tests--restart (buffer &optional record)
  "Save BUFFER, unless RECORD is what was, kill it, and return it restored into a
session where the daemon has not been asked for anything."
  (let ((record (or record (romacs-mail-desktop-tests--record buffer)))
        (buffers (make-hash-table :test #'equal)))
    (romacs-mail-desktop-tests--away)
    (kill-buffer buffer)
    (should-not (warm-restart--restore-one record nil buffers))
    (should-not (warm-restart--activate))
    (let ((restored (gethash (plist-get record :id) buffers)))
      (should (eq (buffer-local-value 'major-mode restored) (plist-get record :mode)))
      (should (equal (plist-get (romacs-mail-desktop-tests--record restored) :misc) (plist-get record :misc)))
      restored)))

(defun romacs-mail-desktop-tests--show (buffer)
  "Show BUFFER in the selected window, as redisplay notices it."
  (set-window-buffer (selected-window) buffer)
  (set-buffer buffer)
  (romacs--run-window-change-functions))

(defun romacs-mail-desktop-tests--settled (buffer)
  "Wait until BUFFER, restored and shown, has its data."
  (should (romacs-mail-tests--wait
           (lambda () (not (buffer-local-value 'romacs-desktop-view--recipe buffer))))))

(defun romacs-mail-desktop-tests--methods (requests)
  "The methods of REQUESTS, oldest first."
  (reverse (mapcar #'car requests)))

(defmacro romacs-mail-desktop-tests--asks (count method &rest body)
  "Run BODY, then check it sent COUNT requests of METHOD (nil: of any)."
  (declare (indent 2) (debug t))
  `(progn
     (setq fake-requests nil)
     ,@body
     (accept-process-output nil 0.05)
     (should (= ,count (cl-count-if (lambda (r) (or (null ,method) (equal (car r) ,method)))
                                    fake-requests)))))

(defun romacs-mail-desktop-tests--events (threads)
  "What the daemon can tell the session: mail of THREADS changed, its
status, a new connection, the tags read."
  (run-hook-with-args 'romacs-mail-changed-functions (romacs-agent-rpc-object "threads" (vconcat threads)))
  (run-hook-with-args 'romacs-mail-changed-functions (romacs-agent-rpc-object))
  (run-hook-with-args 'romacs-mail-status-functions
                      (romacs-agent-rpc-object
                       "accounts" (vector (romacs-agent-rpc-object "name" "Work" "state" "syncing" "error" :null))
                       "index" (romacs-agent-rpc-object "messages" 9 "threads" 9 "indexing" :null)))
  (run-hooks 'romacs-mail-reconnect-functions)
  (run-hooks 'romacs-mail-tags-functions))

(defun romacs-mail-desktop-tests--search (query)
  "A search of QUERY, shown with its rows."
  (romacs-mail-search query)
  (let ((buffer (window-buffer)))
    (should (romacs-mail-tests--wait
             (lambda () (with-current-buffer buffer
                          (and romacs-mail-search--source (> (length (romacs-list-shown-rows)) 0))))))
    (set-buffer buffer)))

(defun romacs-mail-desktop-tests--tree ()
  "Thread 7 as a tree, shown with its rows."
  (let ((buffer (romacs-mail-tree "m1@example.org")))
    (should (romacs-mail-tests--wait (lambda () (buffer-local-value 'romacs-mail-tree--rows buffer))))
    (set-buffer buffer)))

(defun romacs-mail-desktop-tests--thread (&optional terms)
  "Thread 7 flat with TERMS marked, shown with its messages, its unread
message left so."
  (romacs-mail-show-flat "m1@example.org" t terms)
  (let ((buffer (window-buffer)))
    (should (romacs-mail-tests--wait (lambda () (buffer-local-value 'romacs-mail-show--messages buffer))))
    (set-buffer buffer)))

(defun romacs-mail-desktop-tests--explained (buffer text)
  "Wait for BUFFER to explain TEXT and name a key that tries again."
  (should (romacs-mail-tests--wait
           (lambda () (with-current-buffer buffer (string-search text (buffer-string))))))
  (with-current-buffer buffer
    (should (string-match "^\\(.\\) tries again\\." (buffer-string)))
    (should (eq (key-binding (match-string-no-properties 1 (buffer-string))) (key-binding "g")))))

(defun romacs-mail-desktop-tests--views ()
  "Each view as (METHOD . BUFFER), METHOD the request it is read by."
  (romacs-mail)
  (list (cons "status" (get-buffer romacs-mail-home-buffer-name))
        (cons "search" (romacs-mail-desktop-tests--search "tag:inbox"))
        (cons "tree" (romacs-mail-desktop-tests--tree))
        (cons "show" (romacs-mail-desktop-tests--thread))))

(defmacro romacs-mail-desktop-tests--holding (&rest body)
  "BODY with every request kept in `held' as (METHOD . CALLBACK), newest first."
  (declare (indent 0) (debug t))
  `(let ((held nil))
     (cl-letf (((symbol-function 'romacs-mail-request)
                (lambda (method _params callback &rest _) (push (cons method callback) held))))
       ,@body)))

(defvar romacs-mail-desktop-tests--peer nil "The daemon's end of the connection `--drop' closes.")

(defun romacs-mail-desktop-tests--drop ()
  "Have the daemon drop the connection, and wait until that is noticed."
  (romacs-agent-rpc-close romacs-mail-desktop-tests--peer)
  (should (romacs-mail-tests--wait (lambda () (and (null romacs-mail--conn) romacs-mail--reconnect-timer)))))

(defun romacs-mail-desktop-tests--reconnect ()
  "Connect to the daemon again and let the views hear its answers."
  (timer-event-handler romacs-mail--reconnect-timer)
  (should (romacs-mail-tests--wait #'romacs-mail-connected-p))
  (accept-process-output nil 0.1))

(defmacro romacs-mail-desktop-tests--dropped (&rest body)
  "BODY while the daemon is away; it is back after."
  (declare (indent 0) (debug t))
  `(let ((romacs-mail-desktop-tests--peer fake-peer))
     (romacs-mail-desktop-tests--drop)
     ,@body
     (romacs-mail-desktop-tests--reconnect)))

(defun romacs-mail-desktop-tests--viewer ()
  "Message 1 alone, opened from thread 7's tree."
  (romacs-mail-desktop-tests--tree)
  (romacs-mail-tree--goto "m1@example.org")
  (romacs-mail-point-seen)
  (romacs-mail-tree-show-message)
  (let ((buffer (window-buffer)))
    (should (romacs-mail-tests--wait (lambda () (buffer-local-value 'romacs-mail-show--messages buffer))))
    (set-buffer buffer)))

(defun romacs-mail-desktop-tests--index-anew ()
  "Give thread 7 and its messages' numbers to other mail."
  (setq romacs-mail-desktop-tests--messages
        (list (romacs-mail-desktop-tests--message 1 "other@example.org" "inbox"))
        romacs-mail-desktop-tests--rows
        (vector (romacs-mail-tests--tree-row 90 nil 0 "Eve <eve@example.org>" '("inbox") "Else." "Private" t))))

(defmacro romacs-mail-desktop-tests--refuses (commands)
  "Check each of COMMANDS refuses and asks the daemon for nothing."
  (declare (debug t))
  `(let ((buffer (current-buffer)))
     (romacs-mail-desktop-tests--asks 0 nil
       (dolist (command ,commands)
         (should-error (funcall command) :type 'user-error)
         (should (eq (window-buffer) buffer))))))

(defun romacs-mail-desktop-tests--home-on (name)
  "Mail's home, with its tags read, on the item NAME."
  (unless (get-buffer romacs-mail-home-buffer-name) (romacs-mail))
  (set-buffer romacs-mail-home-buffer-name)
  (should (romacs-mail-tests--wait (lambda () (romacs-page--find '(tags "tag:travel")))))
  (apply #'romacs-page-goto name))

(provide 'romacs-mail-desktop-test-support)
;;; romacs-mail-desktop-test-support.el ends here
