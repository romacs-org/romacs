;;; romacs-mail-test-support.el --- Fake mail daemon, index and views  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'ert-x)
(require 'cl-lib)
(require 'romacs-agent-rpc)
(require 'romacs-defaults)
(require 'romacs-mail)
(require 'romacs-mail-bridge)
(require 'romacs-mail-home)
(require 'romacs-mail-search)
(require 'romacs-mail-show)
(require 'romacs-mail-html)
(require 'romacs-mail-tree)
(require 'romacs-mail-send)
(require 'romacs-agent-mail)

;; Keep the view and message dependencies of the suites sharing this fixture
;; visible to related-test selection.
(require 'message)
(require 'sendmail)
(require 'romacs-mail-address)
(require 'romacs-mail-desktop)
(require 'romacs-mail-look)
(require 'romacs-mail-message)
(require 'romacs-mail-point)
(require 'romacs-mail-search-format)
(require 'romacs-mail-search-rows)
(require 'romacs-mail-search-slot)
(require 'romacs-mail-tag)
(require 'romacs-mail-tree-format)
(require 'romacs-mail-tree-rows)
(require 'romacs-mail-view)
(eval-and-compile
  (when-let* ((file (or (macroexp-file-name) buffer-file-name))
              (load-path (cons (file-name-directory file) load-path)))
    (require 'romacs-mail-buffer-test-support)))

(defun romacs-mail-tests--make-db (path)
  "Create a fixture SQLite index at PATH matching doc/mail-protocol.org."
  (let ((db (sqlite-open path)))
    (unwind-protect
        (progn
          (sqlite-execute db "pragma journal_mode=WAL")
          (sqlite-execute
           db
           "create table threads (
              id integer primary key,
              newest integer not null,
              subject text not null,
              authors text not null,
              total integer not null,
              unread integer not null,
              tags text not null,
              attach integer not null)")
          (sqlite-execute db "create index threads_newest on threads (newest desc, id asc)")
          (sqlite-execute db "insert into threads values (1, 1764900300, 'Alpha Subject', 'Alice', 2, 1, 'inbox unread', 1)")
          (sqlite-execute db "insert into threads values (2, 1764900200, 'Beta Subject', 'Bob', 1, 0, 'inbox flagged', 0)")
          (sqlite-execute db "insert into threads values (3, 1764900100, 'Gamma Archive', 'Carol', 3, 0, 'archived', 0)"))
      (sqlite-close db))))

(defun romacs-mail-tests--wait (pred &optional timeout)
  "Pump process output until PRED returns non-nil or TIMEOUT seconds elapse."
  (let ((deadline (+ (float-time) (or timeout 3.0))))
    (while (and (not (funcall pred)) (< (float-time) deadline))
      (accept-process-output nil 0.02)))
  (funcall pred))

(defvar romacs-mail-tests--capabilities
  ["client" "seen" "search" "count" "show" "part" "tag" "send" "sync" "status" "configure" "sent_copy_error"]
  "What the fake daemon's hello says it serves.")

(defun romacs-mail-tests--server-form (handler body)
  "Return the server setup and BODY for the fake daemon using HANDLER."
  `(progn
     (setq fake-server
           (make-network-process
            :name "fake-mail-daemon" :server t :family 'local :service sock
            :noquery t :coding 'no-conversion
            :filter #'ignore ; Each peer would have a buffer else.
            :log (lambda (_srv peer _msg)
                   (let ((rpc (romacs-agent-rpc-make peer)))
                     (push peer fake-peers)
                     (process-put peer 'rpc rpc)
                     (setq fake-peer rpc)
                     (set-process-filter
                      peer
                      (lambda (p chunk)
                        (let* ((r (process-get p 'rpc))
                               (lines (romacs-agent-rpc-lines r chunk)))
                          (when (listp lines)
                            (dolist (line lines)
                              (when-let* ((msg (romacs-agent-rpc-parse line)))
                                (let ((id (gethash "id" msg))
                                      (method (gethash "method" msg))
                                      (params (gethash "params" msg)))
                                  (push (list method params id) fake-requests)
                                  (let ((reply (funcall ,handler method params id)))
                                    (when reply (romacs-agent-rpc-send r reply))))))))))
                     (romacs-agent-rpc-send
                      rpc
                      (romacs-agent-rpc-object
                       "hello" "romacs-mail" "version" [1 1]
                       "capabilities" romacs-mail-tests--capabilities
                       "max_line" 1048576 "index" fake-db))))))
     (cl-flet ((fake-send-event (method params)
                 (romacs-agent-rpc-send fake-peer (romacs-agent-rpc-notification method params))))
       (ignore #'fake-send-event)
       ,@body)))

(defmacro romacs-mail-tests--with-daemon (handler &rest body)
  "Run BODY against a local fake daemon whose request handler is HANDLER.
Binds `fake-db', `fake-requests', `fake-peer', `fake-send-event',
and `fake-toasts'."
  (declare (indent 1) (debug t))
  `(romacs-mail-test-buffers--call
    (lambda ()
      (let* ((runtime (make-temp-file "rmail" t))
             (svc-dir (expand-file-name "romacs/services" runtime))
             (sock (expand-file-name "mail.sock" svc-dir))
             (fake-db (expand-file-name "index.sqlite" runtime))
             (fake-requests nil)
             (fake-peer nil) (fake-peers nil)
             (fake-toasts nil)
             (fake-server nil)
             (process-environment (append (list (concat "XDG_RUNTIME_DIR=" runtime)
                                                (concat "XDG_DATA_HOME=" (expand-file-name "data" runtime)))
                                          process-environment))
             (romacs-mail-accounts '(("Work" :address "me@example.org" :name "Me"
                                      :imap "imap.example.org" :smtp "smtp.example.org:587")))
             (romacs-mail--conn nil))
        (make-directory svc-dir t)
        (romacs-mail-tests--make-db fake-db)
        (cl-letf (((symbol-function 'romacs-layer-notify)
                   (lambda (text &optional kind) (push (cons text kind) fake-toasts))))
          (unwind-protect
              ,(romacs-mail-tests--server-form handler body)
            (romacs-mail-disconnect)
            (mapc #'delete-process fake-peers)
            (when (and fake-server (process-live-p fake-server))
              (delete-process fake-server))
            (delete-directory runtime t)))))))

(defconst romacs-mail-tests--name-column
  "(case subject when 'Private' then 'eve@example.org' else 'm' || (id % 27) || '@example.org' end)"
  "The SQL column by which a fake search names the fixture's threads.
These are m1@example.org...
Thread 3 numbered anew, 30, keeps its name;
the one that took its number has its own.")

(defconst romacs-mail-tests--names-column (format "json_array(%s)" romacs-mail-tests--name-column)
  "The SQL column that names every message of a fixture's thread.")

(defconst romacs-mail-tests--thread-of
  (format "select id from threads where %s = ?" romacs-mail-tests--name-column)
  "The SQL by which a fake search finds the thread of a mail's name.")

(defun romacs-mail-tests--default-handler (method params id)
  "Standard fake daemon responder for METHOD, PARAMS, and ID."
  (pcase method
    ("configure" (romacs-agent-rpc-result id (romacs-agent-rpc-object)))
    ("status"
     (romacs-agent-rpc-result
      id (romacs-agent-rpc-object
          "accounts" (vector (romacs-agent-rpc-object "name" "Work" "state" "idle" "error" :null "last" 1764900300))
          "index" (romacs-agent-rpc-object "messages" 6 "threads" 3 "indexing" :null))))
    ("count"
     (let ((q (gethash "query" params)))
       (romacs-agent-rpc-result
        id (romacs-agent-rpc-object
            "count" (cond ((equal q "tag:inbox") 2)
                          ((equal q "tag:unread") 1)
                          ((equal q "*") 3)
                          (t 0))))))
    ("search"
     (let ((q (gethash "query" params)))
       (if (equal q "tag:inbox")
           (romacs-agent-rpc-result
            id (romacs-agent-rpc-object "from" "threads" "mail" romacs-mail-tests--name-column "mails" romacs-mail-tests--names-column "seen" "1.0000000000000001" "thread" romacs-mail-tests--thread-of
                                        "where" "tags like ?" "args" ["%inbox%"]))
         (romacs-agent-rpc-result
          id (romacs-agent-rpc-object "from" "threads" "mail" romacs-mail-tests--name-column "mails" romacs-mail-tests--names-column "seen" "1.0000000000000001" "thread" romacs-mail-tests--thread-of
                                      "where" :null "args" [])))))
    ("tag" (romacs-agent-rpc-result id (romacs-agent-rpc-object "messages" 1)))
    (_ (romacs-agent-rpc-result id (romacs-agent-rpc-object)))))

(defun romacs-mail-tests--tree-row (id parent depth from tags snippet subject changed)
  "A `tree' reply row hash table for ID under PARENT."
  (romacs-agent-rpc-object
   "id" id "mail" (format "m%d@example.org" id) "message_id" (format "m%d@example.org" id) "parent" (or parent :null) "depth" depth
   "name" (car (split-string from " <")) "from" from "date" (+ 1764900000 id)
   "tags" (vconcat tags) "snippet" snippet "subject" subject
   "subject_changed" (if changed t :false)))

(defun romacs-mail-tests--tree-rows ()
  "A five-message thread: 1 ← (2 ← 4) (3 ← 5)."
  (vector
   (romacs-mail-tests--tree-row 1 nil 0 "Ann <ann@example.org>" '("inbox") "Start here." "Topic" t)
   (romacs-mail-tests--tree-row 2 1 1 "Bo <bo@example.org>" '("inbox") "First reply." "Re: Topic" nil)
   (romacs-mail-tests--tree-row 4 2 2 "Ann <ann@example.org>" '("inbox" "unread") "Deeper." "Re: Topic" nil)
   (romacs-mail-tests--tree-row 3 1 1 "Cy <cy@example.org>" '("inbox" "unread" "project") "Side." "Side topic" t)
   (romacs-mail-tests--tree-row 5 3 2 "Bo <bo@example.org>" '("inbox") "Last." "Re: Side topic" nil)))

(defmacro romacs-mail-home-tests--with-search (&rest body)
  "Run BODY on Mail's home in WINDOW, the one there is, its tags `mid' and `work'.
\(search KEYS DO ...) types a search by KEYS, where <f5> waits until its list is
there and each <f6> does the next DO, a function.  An error ends no search: the
rest of KEYS would go, and the prompt wait for ever."
  (declare (indent 0))
  `(let ((romacs-mail-find-live-delay 0) (romacs-mail-query-history nil) (enable-recursive-minibuffers t)
         (romacs-mail--tag-counts '(("mid" . 1) ("work" . 2))))
     (romacs-mail-tests--with-daemon #'romacs-mail-tests--default-handler
       (save-window-excursion
         (delete-other-windows)
         (romacs-mail)
         (should (romacs-mail-tests--wait (lambda () (and (romacs-mail-connected-p) (romacs-mail-status)))))
         (setq romacs-mail--tag-counts '(("mid" . 1) ("work" . 2)))
         (romacs-mail-home--draw)
         (let ((window (selected-window)) (home (current-buffer)) (dos nil) (wrong nil))
           (cl-labels ((preview () (get-buffer "*romacs-mail-search*"))
                       (found () (let ((typed (minibuffer-contents-no-properties)))
                                  (and (preview)
                                       (with-current-buffer (preview)
                                         (and (equal typed (romacs-mail-search--query))
                                              (romacs-mail-search-state-settled-p romacs-mail-search--state) (romacs-list-shown-rows))))))
                       (key (do) (lambda () (interactive) (condition-case err (funcall do) (error (push err wrong)))))
                       (search (keys &rest does)
                         ;; One within another has its keys in the same map.
                         (setq dos (append does dos))
                         (minibuffer-with-setup-hook
                             (lambda ()
                               (local-set-key [f5] (key (lambda () (should (romacs-mail-tests--wait #'found)))))
                               (local-set-key [f6] (key (lambda () (funcall (pop dos))))))
                           (condition-case nil (execute-kbd-macro (kbd keys)) (quit nil)))
                         (should-not wrong))
                       (left () (list (preview) (buffer-local-value 'romacs-desktop-view--held home)
                                      (with-current-buffer home (romacs-ui-field-typed-p window)))))
             (ignore #'search #'left)
             ,@body))))))

(provide 'romacs-mail-test-support)
;;; romacs-mail-test-support.el ends here
