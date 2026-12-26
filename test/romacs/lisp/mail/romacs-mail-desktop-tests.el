;;; romacs-mail-desktop-tests.el --- Mail views across a restart  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Against the fake daemon of romacs-mail-tests.el: no mail but the
;; fixtures' is read.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'warm-restart)
(require 'romacs-desktop-view)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-tests))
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

(defun romacs-mail-desktop-tests--restart (buffer)
  "Save BUFFER, kill it, and return it restored into a session where the
daemon has not been asked for anything."
  (let ((record (romacs-mail-desktop-tests--record buffer))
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

;;; Unseen

(ert-deftest romacs-mail-desktop-unseen-views-ask-the-daemon-nothing ()
  (romacs-mail-desktop-tests--with
    (romacs-mail)
    (let* ((views (list (get-buffer romacs-mail-home-buffer-name)
                        (romacs-mail-desktop-tests--search "tag:inbox")
                        (romacs-mail-desktop-tests--tree)
                        (romacs-mail-desktop-tests--thread)))
           (restored nil))
      (accept-process-output nil 0.05)
      (romacs-mail-disconnect)
      (setq fake-requests nil)
      (dolist (view views) (push (romacs-mail-desktop-tests--restart view) restored))
      (should-not romacs-mail--conn)
      (let ((texts (mapcar (lambda (b) (with-current-buffer b (buffer-string))) restored)))
        (romacs-mail-desktop-tests--events '(1 7))
        (accept-process-output nil 0.05)
        ;; Reading the tag list again is no view's: nothing asked for it.
        (should-not romacs-mail--conn)
        (should-not fake-requests)
        (should (equal texts (mapcar (lambda (b) (with-current-buffer b (buffer-string))) restored)))))))

(ert-deftest romacs-mail-desktop-one-saved-with-message-ids-comes-back ()
  "As builds from before names saved it: point, what was open, and one message."
  (dolist (open (list #'romacs-mail-desktop-tests--tree #'romacs-mail-desktop-tests--thread #'romacs-mail-desktop-tests--viewer))
    (romacs-mail-desktop-tests--with
      (funcall open)
      (let* ((show (derived-mode-p 'romacs-mail-show-mode))
             (id-here (lambda () (if show (get-text-property (point) 'romacs-mail-message-id) (romacs-mail-tree--id-at-point))))
             (view (current-buffer)))
        (goto-char (point-max))
        (while (not (funcall id-here)) (forward-line -1))
        (romacs-mail-point-seen)
        (when (and show (= 3 (length romacs-mail-show--messages))) (romacs-mail-show-toggle))
        (let ((id (funcall id-here)) (shown (buffer-string)) (restored (romacs-mail-desktop-tests--restart view)))
          (dolist (mail (append romacs-mail-desktop-tests--messages romacs-mail-desktop-tests--rows nil))
            (puthash "mail" (concat (gethash "mail" mail) "~0123456789abcdef0123456789abcdef") mail))
          (romacs-mail-desktop-tests--show restored)
          (romacs-mail-desktop-tests--settled restored)
          (should (equal (concat id "~0123456789abcdef0123456789abcdef") (funcall id-here)))
          (should (equal shown (buffer-string))))))))

;;; One read at a time

(defun romacs-mail-desktop-tests--views ()
  "Each view as (METHOD . BUFFER), METHOD the request it is read by."
  (romacs-mail)
  (list (cons "status" (get-buffer romacs-mail-home-buffer-name))
        (cons "search" (romacs-mail-desktop-tests--search "tag:inbox"))
        (cons "tree" (romacs-mail-desktop-tests--tree))
        (cons "show" (romacs-mail-desktop-tests--thread))))

(ert-deftest romacs-mail-desktop-reverting-while-it-is-read-asks-again-and-keeps-its-place ()
  (romacs-mail-desktop-tests--with
    (pcase-dolist (`(,method . ,view) (romacs-mail-desktop-tests--views))
      (with-current-buffer view
        (goto-char (point-min))
        (forward-line 1)
        (romacs-desktop-view-goto (pos-bol)))
      (let ((line (with-current-buffer view (buffer-substring-no-properties (pos-bol) (pos-eol))))
            (buffer (romacs-mail-desktop-tests--restart view)))
        (romacs-mail-desktop-tests--asks 0 nil
          (with-current-buffer buffer (revert-buffer nil t)))
        (romacs-mail-desktop-tests--asks 2 method
          (romacs-mail-desktop-tests--show buffer)
          (revert-buffer nil t)
          (set-window-buffer (split-window) buffer)
          (romacs--run-window-change-functions)
          (romacs-mail-desktop-tests--settled buffer))
        (delete-other-windows)
        (unless (equal method "status")
          (should (equal (list method (buffer-substring-no-properties (pos-bol) (pos-eol))) (list method line))))
        ;; Read, it is read again when asked.
        (romacs-mail-desktop-tests--asks 1 method
          (with-current-buffer buffer (revert-buffer nil t))
          (should (romacs-mail-tests--wait (lambda () (assoc method fake-requests)))))))))

(defmacro romacs-mail-desktop-tests--holding (&rest body)
  "BODY with every request kept in `held' as (METHOD . CALLBACK), newest first."
  (declare (indent 0) (debug t))
  `(let ((held nil))
     (cl-letf (((symbol-function 'romacs-mail-request)
                (lambda (method _params callback &rest _) (push (cons method callback) held))))
       ,@body)))

(ert-deftest romacs-mail-desktop-a-view-opened-anew-drops-the-restored-ones-reply ()
  (romacs-mail-desktop-tests--with
    (pcase-dolist (`(,method . ,view) (cdr (romacs-mail-desktop-tests--views)))
      (let ((buffer (romacs-mail-desktop-tests--restart view)))
        (romacs-mail-desktop-tests--holding
          (romacs-mail-desktop-tests--show buffer)
          (let ((stale (cdr (assoc method held))))
            (pcase method
              ("search" (romacs-mail-search "tag:inbox"))
              ("tree" (romacs-mail-tree "m1@example.org"))
              ("show" (romacs-mail-show-flat "m1@example.org")))
            (should (eq (window-buffer) buffer))
            (should (= 2 (cl-count method held :key #'car :test #'equal)))
            (setq held nil)
            (funcall stale (romacs-agent-rpc-object
                            "rows" romacs-mail-desktop-tests--rows
                            "messages" (vconcat romacs-mail-desktop-tests--messages)
                            "from" "threads" "mail" romacs-mail-tests--name-column "mails" romacs-mail-tests--names-column "seen" "1.0000000000000001" "thread" romacs-mail-tests--thread-of "where" "" "args" [] "total" 3)
                     nil)
            (with-current-buffer buffer
              (should-not (or romacs-mail-tree--rows romacs-mail-show--messages romacs-mail-search--source))
              (should-not held))))))))

;;; Replies

(ert-deftest romacs-mail-desktop-a-reply-after-the-mode-changed-leaves-the-text ()
  (romacs-mail-desktop-tests--with
    (dolist (view (mapcar #'cdr (romacs-mail-desktop-tests--views)))
      (with-current-buffer view
        (romacs-mail-desktop-tests--holding
          (revert-buffer nil t)
          (should held)
          (let ((inhibit-read-only t))
            (text-mode)
            (setq buffer-read-only nil)
            (erase-buffer)
            (insert "my own words"))
          (pcase-dolist (`(,_ . ,callback) held)
            (when callback
              (funcall callback (romacs-agent-rpc-object
                                 "rows" romacs-mail-desktop-tests--rows
                                 "messages" (vconcat romacs-mail-desktop-tests--messages)
                                 "from" "threads" "mail" romacs-mail-tests--name-column "mails" romacs-mail-tests--names-column "seen" "1.0000000000000001" "thread" romacs-mail-tests--thread-of "where" "" "args" [] "total" 3 "count" 4 "tags" [] "folders" [])
                       nil)))
          (should (equal (buffer-string) "my own words"))
          (should (derived-mode-p 'text-mode)))))))

(ert-deftest romacs-mail-desktop-a-reply-that-cannot-be-shown-is-asked-for-by-the-key ()
  "However taking the reply ends, the view keeps its recipe and its key."
  (romacs-mail-desktop-tests--with
    (dolist (condition '((error "Broken") (quit)))
      (pcase-dolist (`(,method . ,view) (cdr (romacs-mail-desktop-tests--views)))
        (let ((buffer (romacs-mail-desktop-tests--restart view)))
          (romacs-mail-desktop-tests--holding
            (romacs-mail-desktop-tests--show buffer)
            (cl-letf (((symbol-function (pcase method
                                          ("search" 'romacs-list-rows-show) ("tree" 'romacs-mail-tree--apply)
                                          ("show" 'romacs-mail-show--render)))
                       (lambda (&rest _) (signal (car condition) (cdr condition)))))
              (should (equal condition
                             (condition-case err
                                 (progn (funcall (cdr (assoc method held))
                                                 (romacs-agent-rpc-object
                                                  "rows" romacs-mail-desktop-tests--rows
                                                  "messages" (vconcat romacs-mail-desktop-tests--messages)
                                                  "from" "threads" "mail" romacs-mail-tests--name-column "mails" romacs-mail-tests--names-column "seen" "1.0000000000000001" "thread" romacs-mail-tests--thread-of "where" "" "args" [] "total" 3)
                                                 nil)
                                        nil)
                               ((error quit) err))))))
          (should (romacs-desktop-view-recipe))
          (romacs-mail-desktop-tests--asks 1 method
            (call-interactively (key-binding "g"))
            (romacs-mail-desktop-tests--settled buffer))
          (kill-buffer buffer))))))

;;; Another connection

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

(defun romacs-mail-desktop-tests--tag-thread () "Tag the thread shown." (romacs-mail-tag-all '(("x"))))

(defun romacs-mail-desktop-tests--tagged (requests)
  "The queries of the tag requests among REQUESTS."
  (mapcar (lambda (r) (or (gethash "change" (nth 1 r)) (gethash "query" (nth 1 r)))) (seq-filter (lambda (r) (equal (car r) "tag")) requests)))

(defun romacs-mail-desktop-tests--thread-terms (buffer)
  "The query a change of the thread BUFFER shows has: its messages.
Nil for one message without its tree, which says nothing of the others."
  (with-current-buffer buffer
    (pcase major-mode
      ('romacs-mail-search-mode "id:\"<m1@example.org>\"")
      ((or 'romacs-mail-tree-mode (guard (and romacs-mail-show--message-id (romacs-mail-show--tree-op :thread))))
       (romacs-mail-names-terms (mapcar (lambda (n) (format "m%d@example.org" n)) '(1 2 4 3 5))))
      ((guard romacs-mail-show--message-id) nil)
      (_ (romacs-mail-names-terms (mapcar (lambda (n) (format "m%d@example.org" n)) '(1 2 3)))))))

(ert-deftest romacs-mail-desktop-an-open-view-never-takes-the-mail-its-number-has-now ()
  (dolist (open '(romacs-mail-desktop-tests--thread romacs-mail-desktop-tests--viewer romacs-mail-desktop-tests--tree))
    (romacs-mail-desktop-tests--with
      (let ((buffer (funcall open)) (rows romacs-mail-desktop-tests--rows) (messages romacs-mail-desktop-tests--messages))
        (romacs-mail-desktop-tests--dropped (romacs-mail-desktop-tests--index-anew))
        (set-buffer buffer)
        (romacs-mail-desktop-tests--explained buffer "not found")
        (should-not (string-search "other@example.org" (buffer-string)))
        (romacs-mail-desktop-tests--refuses
         (append (list #'romacs-mail-delete #'romacs-mail-archive #'romacs-mail-desktop-tests--tag-thread)
                 (if (derived-mode-p 'romacs-mail-tree-mode)
                     (list #'romacs-mail-tree-archive-thread #'romacs-mail-tree-toggle-view)
                   (list #'romacs-mail-show-archive-thread #'romacs-mail-show-toggle-view))))
        ;; Its own mail is there again: its key reads it.
        (setq romacs-mail-desktop-tests--rows rows romacs-mail-desktop-tests--messages messages)
        (call-interactively (key-binding "g"))
        (romacs-mail-desktop-tests--settled buffer)
        (setq fake-requests nil)
        (let ((terms (romacs-mail-desktop-tests--thread-terms buffer))
              (archive (if (derived-mode-p 'romacs-mail-tree-mode) #'romacs-mail-tree-archive-thread #'romacs-mail-show-archive-thread)))
          (if terms (romacs-mail-desktop-tests--asks 1 "tag" (funcall archive)) (should-error (funcall archive) :type 'user-error))
          (should (equal (romacs-mail-desktop-tests--tagged fake-requests) (ensure-list terms))))))))

(ert-deftest romacs-mail-desktop-a-thread-is-changed-by-its-messages-while-away ()
  "Its number is another thread's by the time the command goes out."
  (dolist (open '(romacs-mail-desktop-tests--thread romacs-mail-desktop-tests--viewer romacs-mail-desktop-tests--tree
                  (lambda () (romacs-mail-desktop-tests--search "*"))))
    (romacs-mail-desktop-tests--with
      (let* ((buffer (funcall open)) (terms (romacs-mail-desktop-tests--thread-terms buffer)))
        (romacs-mail-desktop-tests--dropped
          (romacs-mail-desktop-tests--index-anew)
          (setq fake-requests nil)
          (with-current-buffer buffer
            (pcase major-mode
              ('romacs-mail-show-mode (romacs-mail-show-archive-thread))
              ('romacs-mail-tree-mode (romacs-mail-tree-archive-thread))
              (_ (romacs-mail-archive)))))
        (should (equal (romacs-mail-desktop-tests--tagged fake-requests)
                       (list terms)))))))

(ert-deftest romacs-mail-desktop-a-message-is-changed-by-its-message-id-while-away ()
  (romacs-mail-desktop-tests--with
    (let ((buffers (list (romacs-mail-desktop-tests--viewer) (romacs-mail-desktop-tests--tree))))
      (romacs-mail-tree--goto "m1@example.org")
      (romacs-mail-point-seen)
      (romacs-mail-desktop-tests--dropped
        (romacs-mail-desktop-tests--index-anew)
        (setq fake-requests nil)
        (dolist (buffer buffers) (with-current-buffer buffer (romacs-mail-delete))))
      (should (equal (romacs-mail-desktop-tests--tagged fake-requests)
                     (make-list 2 "id:\"<m1@example.org>\""))))))

(ert-deftest romacs-mail-desktop-an-attachment-is-of-the-message-it-was-chosen-on ()
  "The index is built again while the file is chosen: the part asked for is
the shown file's, by Message-ID and digest."
  (romacs-mail-desktop-tests--with
    (let ((message (car romacs-mail-desktop-tests--messages)))
      (puthash "digest" "d1" message)
      (puthash "path" (locate-library "romacs-mail") message)
      (puthash "attachments" (vector (romacs-agent-rpc-object "name" "a.txt" "part" 2)) message))
    (romacs-mail-desktop-tests--viewer)
    (cl-letf (((symbol-function 'read-file-name)
               (lambda (&rest _)
                 (romacs-mail-desktop-tests--dropped (romacs-mail-desktop-tests--index-anew))
                 (setq fake-requests nil)
                 "/nonexistent/a.txt")))
      (romacs-mail-save-attachment)
      (should (romacs-mail-tests--wait (lambda () (assoc "part" fake-requests))))
      (let ((params (nth 1 (assoc "part" fake-requests))))
        (should (equal (mapcar (lambda (key) (gethash key params)) '("message" "digest" "part"))
                       '("m1@example.org" "d1" 2)))))))

(ert-deftest romacs-mail-desktop-an-open-thread-outlives-its-first-message ()
  "Point is on the message that goes; the others say it is the same thread."
  (dolist (open '(romacs-mail-desktop-tests--thread romacs-mail-desktop-tests--tree))
    (romacs-mail-desktop-tests--with
      (let ((buffer (funcall open)))
        (romacs-desktop-view-goto (point-min))
        (setq romacs-mail-desktop-tests--messages (cdr romacs-mail-desktop-tests--messages)
              romacs-mail-desktop-tests--rows (seq-subseq romacs-mail-desktop-tests--rows 1))
        (romacs-mail-desktop-tests--asks 1 nil
          (with-current-buffer buffer (revert-buffer nil t))
          (should (romacs-mail-tests--wait (lambda () fake-requests))))
        (with-current-buffer buffer
          (should-not (string-search "not found" (buffer-string)))
          (should-not (romacs-desktop-view-recipe)))))))

(ert-deftest romacs-mail-desktop-a-search-keeps-its-place-in-a-new-slot ()
  "The daemon numbers what a search found: another connection's number differs."
  (romacs-mail-desktop-tests--with
    (let ((slot 1) (answer (symbol-function 'romacs-mail-tests--default-handler)))
      (cl-letf (((symbol-function 'romacs-mail-tests--default-handler)
                 (lambda (method params id)
                   (if (not (equal method "search")) (funcall answer method params id)
                     (romacs-agent-rpc-result
                      id (romacs-agent-rpc-object "from" "threads" "mail" romacs-mail-tests--name-column "mails" romacs-mail-tests--names-column "seen" "1.0000000000000001" "thread" romacs-mail-tests--thread-of "where" "? > 0" "args" (vector slot)
                                                  "total" 3 "search" slot))))))
        (let ((buffer (romacs-mail-desktop-tests--search "*")))
          (romacs-desktop-view-goto (romacs-list-goto 3))
          (romacs-mail-point-seen)
          (romacs-mail-desktop-tests--dropped (setq slot 2))
          (set-buffer buffer)
          (should (romacs-mail-tests--wait (lambda () romacs-mail-search--source)))
          (should (eql (get-text-property (pos-bol) 'romacs-list-id) 3)))))))

(ert-deftest romacs-mail-desktop-mail-numbered-anew-shows-its-own-text ()
  "The thread is the one shown, with its messages' numbers dealt out anew."
  (romacs-mail-desktop-tests--with
    (let ((buffer (romacs-mail-desktop-tests--thread)))
      (goto-char (romacs-mail-desktop-start "m3@example.org"))
      (romacs-desktop-view-goto (point))
      (romacs-mail-point-seen)
      (romacs-mail-desktop-tests--dropped
        (setq romacs-mail-desktop-tests--messages
              (cl-loop for (id name . tags) in '((3 "m1@example.org" "inbox") (1 "m2@example.org" "inbox" "unread")
                                                 (2 "m3@example.org" "inbox"))
                       collect (apply #'romacs-mail-desktop-tests--message id name tags))))
      (set-buffer buffer)
      (should (equal (gethash "mail" (romacs-mail-show--current-message)) "m3@example.org"))
      (dolist (message romacs-mail-show--messages)
        (goto-char (romacs-mail-desktop-start (gethash "mail" message)))
        (romacs-mail-point-seen)
        (unless (gethash (gethash "mail" message) romacs-mail-show--expanded) (romacs-mail-show-toggle))
        (should (search-forward (format "body of %s" (gethash "mail" message)) nil t))
        (should (equal (gethash "mail" (romacs-mail-show--current-message)) (gethash "mail" message)))))))

(ert-deftest romacs-mail-desktop-a-reply-with-another-message-replaces-none ()
  (romacs-mail-desktop-tests--with
    (let ((buffer (romacs-mail-desktop-tests--viewer)))
      (romacs-mail-desktop-tests--index-anew)
      (call-interactively (key-binding "g"))
      (romacs-mail-desktop-tests--explained buffer "not found")
      (should-not (string-search "other@example.org" (buffer-string)))
      (romacs-mail-desktop-tests--refuses (list #'romacs-mail-delete #'romacs-mail-show-archive-thread)))))

(ert-deftest romacs-mail-desktop-a-view-not-read-yet-is-asked-for-again-by-name ()
  (pcase-dolist (`(,open . ,shown) '((romacs-mail-show-flat . romacs-mail-show--messages) (romacs-mail-tree . romacs-mail-tree--rows)))
    (romacs-mail-desktop-tests--with
      (romacs-mail-connect)
      (should (romacs-mail-tests--wait #'romacs-mail-connected-p))
      (let ((romacs-mail-desktop-tests--deaf t))
        (funcall open "m1@example.org")
        (should (romacs-mail-tests--wait (lambda () (or (assoc "show" fake-requests) (assoc "tree" fake-requests)))))
        (romacs-mail-desktop-tests--dropped (setq romacs-mail-desktop-tests--deaf nil))
        (should (romacs-mail-tests--wait (lambda () (buffer-local-value shown (window-buffer)))))
        (should-not (romacs-desktop-view-recipe))))))

(ert-deftest romacs-mail-desktop-a-search-reads-the-index-that-is-there-now ()
  (romacs-mail-desktop-tests--with
    (let ((buffer (romacs-mail-desktop-tests--search "*")))
      (romacs-desktop-view-goto (romacs-list-goto 3))
      (romacs-mail-point-seen)
      (romacs-mail-desktop-tests--dropped
        (mapc (lambda (suffix) (ignore-errors (delete-file (concat fake-db suffix)))) '("" "-wal" "-shm"))
        (romacs-mail-tests--make-db fake-db)
        (let ((db (sqlite-open fake-db)))
          (sqlite-execute db "update threads set id = 30 where id = 3")
          (sqlite-execute db "insert into threads values (3, 1764900400, 'Private', 'Eve', 1, 0, 'inbox', 0)")
          (sqlite-close db)))
      (set-buffer buffer)
      (should (romacs-mail-tests--wait (lambda () (eql (get-text-property (pos-bol) 'romacs-list-id) 30))))
      (romacs-list-rows-show romacs-mail-search--source)
      (should (string-search "Private" (buffer-substring-no-properties (pos-bol) (pos-eol)))))))

;;; Home

(defun romacs-mail-desktop-tests--home-on (name)
  "Mail's home, with its tags read, on the item NAME."
  (unless (get-buffer romacs-mail-home-buffer-name) (romacs-mail))
  (set-buffer romacs-mail-home-buffer-name)
  (should (romacs-mail-tests--wait (lambda () (romacs-page--find '(tags "tag:travel")))))
  (apply #'romacs-page-goto name))

(ert-deftest romacs-mail-desktop-home-comes-back-on-its-item ()
  "Also on one of the tags, which come late, that a saved search asks for too."
  (romacs-mail-desktop-tests--with
    (dolist (name '((saved (:name "All" :query "*")) (tags "tag:travel") (tags "tag:inbox") (saved (:name "Inbox" :query "tag:inbox"))))
      (should (romacs-mail-desktop-tests--home-on name))
      (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))))
        (setq romacs-mail--tag-counts nil)
        (romacs-mail-desktop-tests--asks 1 "status"
          (romacs-mail-desktop-tests--show buffer)
          (romacs-mail-desktop-tests--settled buffer))
        (should (equal (romacs-page-selected-name) name))
        (should (= (window-point) (point)))
        (should (equal (buffer-name) romacs-mail-home-buffer-name))
        (accept-process-output nil 0.05)))))

(ert-deftest romacs-mail-desktop-home-puts-each-window-on-a-late-tag ()
  "With nothing else to select meanwhile, too.  One that was moved stays."
  (dolist (moves '(nil t))
    (romacs-mail-desktop-tests--with
      (unless moves (setq romacs-mail-saved-searches nil))
      (should (romacs-mail-desktop-tests--home-on '(tags "tag:travel")))
      (delete-other-windows)
      (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))) (there (split-window)))
        (setq romacs-mail--tag-counts nil)
        (set-window-buffer there buffer)
        (romacs-mail-desktop-tests--show buffer)
        (should-not (romacs-page--find '(tags "tag:travel")))
        (when moves (romacs-page-down 1))
        (let ((here (if moves (romacs-page-selected-name) '(tags "tag:travel"))))
          (romacs-mail-desktop-tests--settled buffer)
          (should (equal (romacs-page-selected-name there) '(tags "tag:travel")))
          (should (equal (romacs-page-selected-name) here)))))))

(ert-deftest romacs-mail-desktop-home-that-was-stopped-waits-for-a-retry ()
  "Repeated quits stop it as it is drawn, and as that is undone: what is said
of it then stays, whatever is heard, until it is asked for again."
  (romacs-mail-desktop-tests--with
    (should (romacs-mail-desktop-tests--home-on '(tags "tag:travel")))
    (let* ((buffer (romacs-mail-desktop-tests--restart (current-buffer))) (writes 0) (undo (symbol-function 'primitive-undo))
           (stops (lambda (&rest _) (when (= (cl-incf writes) 4) (signal 'quit nil)))))
      (with-current-buffer buffer (add-hook 'after-change-functions stops nil t))
      (cl-letf (((symbol-function 'primitive-undo) (lambda (n list) (funcall undo n (take 1 list)) (signal 'quit nil))))
        (condition-case nil (romacs-mail-desktop-tests--show buffer) (quit nil)))
      (remove-hook 'after-change-functions stops t)
      (let ((said (buffer-string)))
        (should (string-prefix-p "Reading was stopped.\n" said))
        (romacs-mail--take-status (romacs-agent-rpc-object "accounts" [] "index" (romacs-agent-rpc-object "messages" 6 "threads" 3 "indexing" :null)))
        (run-hooks 'romacs-chrome-faces-functions)
        (should (equal-including-properties (buffer-string) said)))
      (call-interactively (key-binding "g"))
      (romacs-mail-desktop-tests--settled buffer)
      (should (equal (romacs-page-selected-name) '(tags "tag:travel")))
      (should (equal (mapcar #'car (romacs-page-items)) '(search search saved saved tags tags tags accounts))))))

(ert-deftest romacs-mail-desktop-home-stopped-as-it-is-read-again-comes-back ()
  "Its tags are still to come from the time before, and do."
  (romacs-mail-desktop-tests--with
    (should (romacs-mail-desktop-tests--home-on '(tags "tag:travel")))
    (let* ((buffer (romacs-mail-desktop-tests--restart (current-buffer))) (writes 0)
           (stops (lambda (&rest _) (when (= (cl-incf writes) 1) (signal 'quit nil)))))
      (setq romacs-mail--tag-counts nil)
      (romacs-mail-desktop-tests--show buffer)
      (should (romacs-mail-awaiting-p "tags"))
      ;; So that there is something to write.
      (setq romacs-mail--tag-counts '(("inbox" . 4)))
      (add-hook 'after-change-functions stops nil t)
      (should (eq 'quit (condition-case nil (call-interactively (key-binding "g")) (quit 'quit))))
      (remove-hook 'after-change-functions stops t)
      (should (romacs-mail-tests--wait (lambda () (not (romacs-mail-awaiting-p "tags")))))
      (should (string-prefix-p "Reading was stopped.\n" (buffer-string)))
      (call-interactively (key-binding "g"))
      (should (assq 'saved (romacs-page-items)))
      (romacs-mail-desktop-tests--settled buffer)
      (should (equal (romacs-page-selected-name) '(tags "tag:travel"))))))

(ert-deftest romacs-mail-desktop-home-is-read-when-asked-for-if-nobody-said-it-shows ()
  "A quit in what runs as windows change leaves out the rest of it."
  (romacs-mail-desktop-tests--with
    (should (romacs-mail-desktop-tests--home-on '(tags "tag:travel")))
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))))
      (set-window-buffer (selected-window) buffer)
      (set-buffer buffer)
      (call-interactively (key-binding "g"))
      (should (assq 'saved (romacs-page-items)))
      (romacs-mail-desktop-tests--settled buffer))))

(ert-deftest romacs-mail-desktop-opening-an-unseen-home-asks-once ()
  (romacs-mail-desktop-tests--with
    (romacs-mail)
    (accept-process-output nil 0.05)
    (romacs-mail-desktop-tests--restart (get-buffer romacs-mail-home-buffer-name))
    (romacs-mail-desktop-tests--asks 1 "status"
      (romacs-mail)
      (romacs--run-window-change-functions))))

(ert-deftest romacs-mail-desktop-home-says-why-it-has-no-status ()
  (romacs-mail-desktop-tests--with
    (setq romacs-mail-desktop-tests--error "the index is missing")
    (romacs-mail)
    (set-buffer romacs-mail-home-buffer-name)
    (should (romacs-mail-tests--wait (lambda () (string-search "the index is missing" (buffer-string)))))))

;;; Search

(ert-deftest romacs-mail-desktop-search-keeps-its-filter-and-row ()
  (romacs-mail-desktop-tests--with
    (romacs-mail-desktop-tests--search "*")
    (romacs-mail-search-filter "tag:any")
    (should (romacs-mail-tests--wait (lambda () (equal romacs-mail-search--filter "tag:any"))))
    (romacs-desktop-view-goto (romacs-list-goto 3))
    (romacs-mail-point-seen)
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))))
      (romacs-mail-desktop-tests--asks 1 "search"
        (romacs-mail-desktop-tests--show buffer)
        (romacs-mail-desktop-tests--settled buffer))
      (should (equal (gethash "query" (nth 1 (assoc "search" fake-requests))) "tag:any"))
      (should (equal (list romacs-mail-search--base-query romacs-mail-search--filter) '("*" "tag:any")))
      (should (= (get-text-property (pos-bol) 'romacs-list-id) 3))
      (should (= (window-point) (point)))
      ;; Settled, it is saved as it stands now.
      (romacs-desktop-view-goto (romacs-list-goto 2))
      (romacs-mail-point-seen)
      (should (equal (car (plist-get (cdr (romacs-desktop-view-save nil)) :spot)) 2)))))

(ert-deftest romacs-mail-desktop-search-row-gone-lands-beside-it ()
  (romacs-mail-desktop-tests--with
    (romacs-mail-desktop-tests--search "*")
    (romacs-desktop-view-goto (romacs-list-goto 2))
    (romacs-mail-point-seen)
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))) (db (sqlite-open fake-db)))
      (sqlite-execute db "delete from threads where id = 2")
      (sqlite-close db)
      (romacs-mail-desktop-tests--show buffer)
      (romacs-mail-desktop-tests--settled buffer)
      (should (= (get-text-property (pos-bol) 'romacs-list-id) 3)))))

(ert-deftest romacs-mail-desktop-search-explains-a-missing-index-and-retries ()
  (romacs-mail-desktop-tests--with
    (romacs-mail-desktop-tests--search "tag:inbox")
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))) (away (concat fake-db ".away")))
      (romacs-mail-disconnect)
      (rename-file fake-db away)
      (romacs-mail-desktop-tests--show buffer)
      (romacs-mail-desktop-tests--explained buffer "index")
      (should (equal (car (romacs-desktop-view-save nil)) "tag:inbox"))
      (rename-file away fake-db)
      (call-interactively (key-binding "g"))
      (romacs-mail-desktop-tests--settled buffer)
      (should (= (length (romacs-list-shown-rows)) 2)))))

(ert-deftest romacs-mail-desktop-search-explains-a-refused-query ()
  (romacs-mail-desktop-tests--with
    (romacs-mail-desktop-tests--search "*")
    (romacs-mail-search-filter "tag:any")
    (should (romacs-mail-tests--wait (lambda () (equal romacs-mail-search--filter "tag:any"))))
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))))
      (setq romacs-mail-desktop-tests--error "no such field")
      (romacs-mail-desktop-tests--asks 1 "search"
        (romacs-mail-desktop-tests--show buffer)
        (romacs-mail-desktop-tests--explained buffer "no such field"))
      (should (equal (plist-get (cdr (romacs-desktop-view-save nil)) :filter) "tag:any"))
      ;; The user drops the filter: the saved one is not put back.
      (romacs-mail-desktop-tests--asks 1 "search"
        (romacs-mail-search-clear-filter)
        (should (romacs-mail-tests--wait (lambda () fake-requests))))
      (romacs-mail-desktop-tests--explained buffer "no such field")
      (pcase-let ((`(,query :filter ,filter :spot ,spot . ,_) (romacs-desktop-view-save nil)))
        (should (equal (list query filter (car spot)) '("*" nil 1))))
      (setq romacs-mail-desktop-tests--error nil)
      (call-interactively (key-binding "g"))
      (romacs-mail-desktop-tests--settled buffer)
      (should (equal (list romacs-mail-search--query romacs-mail-search--filter) '("*" nil))))))

(ert-deftest romacs-mail-desktop-search-never-takes-another-thread-for-its-row ()
  (romacs-mail-desktop-tests--with
    (romacs-mail-desktop-tests--search "*")
    (romacs-desktop-view-goto (romacs-list-goto 3))
    (romacs-mail-point-seen)
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))) (db (sqlite-open fake-db)))
      ;; The index was built again: 3 is another thread now.
      (sqlite-execute db "update threads set id = 30 where id = 3")
      (sqlite-execute db "insert into threads values (3, 1764900400, 'Private', 'Eve', 1, 0, 'inbox', 0)")
      (sqlite-close db)
      (romacs-mail-desktop-tests--show buffer)
      (romacs-mail-desktop-tests--settled buffer)
      (should (= (get-text-property (pos-bol) 'romacs-list-id) 30))
      (should (= (window-point) (point))))))

(ert-deftest romacs-mail-desktop-a-preview-is-not-saved ()
  (with-temp-buffer
    (romacs-mail-search-mode)
    (should-not (romacs-desktop-view-save nil))))

;;; Tree

(ert-deftest romacs-mail-desktop-tree-keeps-its-row-and-filter ()
  (romacs-mail-desktop-tests--with
    (romacs-mail-desktop-tests--tree)
    (romacs-mail-tree-filter "tag:unread")
    (romacs-mail-tree--goto "m3@example.org")
    (romacs-mail-point-seen)
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))))
      (should (string-prefix-p "*Mail: Topic" (buffer-name buffer)))
      (romacs-mail-desktop-tests--asks 1 "tree"
        (romacs-mail-desktop-tests--show buffer)
        (romacs-mail-desktop-tests--settled buffer))
      (should (equal (list romacs-mail-tree--thread-id romacs-mail-tree--number) '("m1@example.org" 7)))
      (should (equal (romacs-mail-tree--filter) "tag:unread"))
      (should (equal (romacs-mail-tree--id-at-point) "m3@example.org"))
      (should (= (window-point) (point))))))

(ert-deftest romacs-mail-desktop-tree-finds-its-row-under-a-new-id ()
  (romacs-mail-desktop-tests--with
    (romacs-mail-desktop-tests--tree)
    (romacs-mail-tree--goto "m5@example.org")
    (romacs-mail-point-seen)
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))))
      (seq-doseq (row romacs-mail-desktop-tests--rows)
        (puthash "id" (+ 10 (gethash "id" row)) row)
        (when (integerp (gethash "parent" row)) (puthash "parent" (+ 10 (gethash "parent" row)) row)))
      (romacs-mail-desktop-tests--show buffer)
      (romacs-mail-desktop-tests--settled buffer)
      (should (equal (romacs-mail-tree--id-at-point) "m5@example.org")))))

(ert-deftest romacs-mail-desktop-tree-of-another-thread-is-never-shown ()
  (romacs-mail-desktop-tests--with
    (romacs-mail-desktop-tests--tree)
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer)))
          (own romacs-mail-desktop-tests--rows))
      (setq romacs-mail-desktop-tests--rows
            (vector (romacs-mail-tests--tree-row 90 nil 0 "Eve <eve@example.org>" '("inbox") "Else." "Private" t)))
      (romacs-mail-desktop-tests--show buffer)
      (romacs-mail-desktop-tests--explained buffer "not found")
      (should-not (string-search "Private" (concat (buffer-name) (buffer-string))))
      (should-not romacs-mail-tree--number)
      ;; New mail or a new connection may have its own: it is asked for, by name.
      (romacs-mail-desktop-tests--asks 1 "tree" (romacs-mail-desktop-tests--events '(7)))
      (romacs-mail-desktop-tests--explained buffer "not found")
      (should-not romacs-mail-tree--number)
      (setq romacs-mail-desktop-tests--rows own)
      (romacs-mail-desktop-tests--asks 1 "tree"
        (dotimes (_ 3)
          (run-hook-with-args 'romacs-mail-changed-functions (romacs-agent-rpc-object "threads" [90])))
        (romacs-mail-desktop-tests--settled buffer))
      (should (= (length (romacs-list-shown-rows)) 5)))))

(ert-deftest romacs-mail-desktop-tree-not-read-yet-acts-on-no-thread ()
  (romacs-mail-desktop-tests--with
    (romacs-mail-desktop-tests--tree)
    (romacs-mail-tree-filter "tag:unread")
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))))
      (setq romacs-mail-desktop-tests--rows
            (vector (romacs-mail-tests--tree-row 90 nil 0 "Eve <eve@example.org>" '("inbox") "Else." "Private" t)))
      (romacs-mail-desktop-tests--show buffer)
      (romacs-mail-desktop-tests--explained buffer "not found")
      (romacs-mail-desktop-tests--asks 0 nil
        (dolist (command (list #'romacs-mail-tree-archive-thread #'romacs-mail-tree-archive-thread-then-exit
                               #'romacs-mail-tree-toggle-view #'romacs-mail-tree-show-message
                               (lambda () (romacs-mail-tree-filter "ann")) #'romacs-mail-tree-clear-filter
                               (lambda () (romacs-mail-tag-all '(("x"))))))
          (should (string-match-p "not been read\\|No message" (cadr (should-error (funcall command) :type 'user-error))))
          (should (eq (window-buffer) buffer)))))))

(ert-deftest romacs-mail-desktop-opening-an-unseen-tree-uses-its-buffer ()
  (romacs-mail-desktop-tests--with
    (romacs-mail-desktop-tests--tree)
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))))
      (romacs-mail-desktop-tests--asks 1 "tree"
        (should (eq (romacs-mail-tree "m1@example.org") buffer))
        (romacs--run-window-change-functions)
        (should (romacs-mail-tests--wait (lambda () (buffer-local-value 'romacs-mail-tree--rows buffer))))))))

;;; Messages

(ert-deftest romacs-mail-desktop-thread-keeps-its-place-and-stays-unread ()
  (romacs-mail-desktop-tests--with
    (let ((auto-opened nil))
      (cl-letf (((symbol-function 'romacs-mail-html-maybe-auto-open) (lambda (&rest _) (setq auto-opened t))))
        (romacs-mail-desktop-tests--thread '("body"))
        ;; The first message opened, the unread one closed, point two lines into the third.
        (goto-char (romacs-mail-desktop-start "m1@example.org"))
        (romacs-mail-point-seen)
        (romacs-mail-show-toggle)
        (goto-char (romacs-mail-desktop-start "m2@example.org"))
        (romacs-mail-point-seen)
        (romacs-mail-show-toggle)
        (romacs-desktop-view-goto (romacs-mail-desktop-start "m3@example.org"))
        (forward-line 2)
        (romacs-desktop-view-goto (point))
        (romacs-mail-point-seen)
        (let* ((line (buffer-substring-no-properties (pos-bol) (pos-eol)))
               (text (buffer-substring-no-properties (point-min) (point-max)))
               (buffer (romacs-mail-desktop-tests--restart (current-buffer))))
          (romacs-mail-desktop-tests--asks 1 "show"
            (romacs-mail-desktop-tests--show buffer)
            (romacs-mail-desktop-tests--settled buffer))
          (should-not (string-empty-p line))
          (should (equal text (buffer-substring-no-properties (point-min) (point-max))))
          (should (equal line (buffer-substring-no-properties (pos-bol) (pos-eol))))
          (should (= (window-point) (point)))
          (should (equal romacs-mail-show-terms '("body")))
          (should-not auto-opened)
          (should-not (seq-intersection '("tag" "send" "sync" "html" "part")
                                        (romacs-mail-desktop-tests--methods fake-requests))))))))

(ert-deftest romacs-mail-desktop-one-message-is-verified-by-its-message-id ()
  (romacs-mail-desktop-tests--with
    (let ((buffer (get-buffer-create "*romacs-mail-message: m1@example.org*")))
      (set-window-buffer (selected-window) buffer)
      (romacs-mail-show-message-in buffer "m2@example.org" nil)
      (should (romacs-mail-tests--wait (lambda () (assoc "tag" fake-requests))))
      (let ((buffer (romacs-mail-desktop-tests--restart buffer))
            (own romacs-mail-desktop-tests--messages))
        ;; The index was built again: 2 is another message now, also unread.
        (setq romacs-mail-desktop-tests--messages
              (list (romacs-mail-desktop-tests--message 2 "other@example.org" "unread")))
        (romacs-mail-desktop-tests--asks 0 "tag"
          (romacs-mail-desktop-tests--show buffer)
          (romacs-mail-desktop-tests--explained buffer "not found"))
        (should-not (string-search "other@example.org" (buffer-string)))
        (should-not romacs-mail-show--messages)
        (should-not romacs-mail-show--number)
        (should-error (romacs-mail-show--current-message) :type 'user-error)
        (romacs-mail-desktop-tests--asks 1 "show"
          (romacs-mail-show--on-changed (romacs-agent-rpc-object "threads" [90])))
        ;; An index without it answers with no message, or with an error.
        (setq romacs-mail-desktop-tests--messages nil)
        (romacs-mail-desktop-tests--asks 1 "show" (call-interactively (key-binding "g")))
        (romacs-mail-desktop-tests--explained buffer "not found")
        (setq romacs-mail-desktop-tests--error "disk on fire")
        (call-interactively (key-binding "g"))
        (romacs-mail-desktop-tests--explained buffer "disk on fire")
        (setq romacs-mail-desktop-tests--error nil romacs-mail-desktop-tests--messages own)
        (romacs-mail-desktop-tests--asks 0 "tag"
          (call-interactively (key-binding "g"))
          (romacs-mail-desktop-tests--settled buffer))
        (should (string-search "body of m2@example.org" (buffer-string)))
        (should (equal romacs-mail-show--thread-id "m2@example.org"))))))

(ert-deftest romacs-mail-desktop-opening-a-thread-over-an-unseen-one-asks-once ()
  (romacs-mail-desktop-tests--with
    (let ((buffer (romacs-mail-desktop-tests--restart (romacs-mail-desktop-tests--thread))))
      (romacs-mail-desktop-tests--asks 1 "show"
        (romacs-mail-show-flat "m1@example.org")
        (romacs--run-window-change-functions)
        (should (romacs-mail-tests--wait (lambda () (assoc "tag" fake-requests)))))
      (should (eq (window-buffer) buffer))
      (should-not (buffer-local-value 'romacs-desktop-view--recipe buffer)))))

(ert-deftest romacs-mail-desktop-saves-no-message-text ()
  (romacs-mail-desktop-tests--with
    (dolist (buffer (list (romacs-mail-desktop-tests--thread) (romacs-mail-desktop-tests--tree)))
      (let ((saved (prin1-to-string (with-current-buffer buffer (romacs-desktop-view-save nil)))))
        (should (string-search "m1@example.org" saved))
        (should-not (string-match-p "body\\|First reply\\|#<\\|#s(" saved))
        (should (equal (car (read-from-string saved))
                       (with-current-buffer buffer (romacs-desktop-view-save nil))))))))

(provide 'romacs-mail-desktop-tests)
;;; romacs-mail-desktop-tests.el ends here
