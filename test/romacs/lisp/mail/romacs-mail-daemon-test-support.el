;;; romacs-mail-daemon-test-support.el --- Private mail daemon and indexed messages  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'ert-x)
(require 'cl-lib)
(require 'romacs-agent-rpc)
(require 'romacs-mail)
(require 'romacs-mail-home)
(require 'romacs-mail-search)
(require 'romacs-mail-show)
(require 'romacs-mail-tree)
(require 'romacs-mail-send)
(require 'romacs-desktop-view)
(eval-and-compile
  (when-let* ((file (or (macroexp-file-name) buffer-file-name))
              (load-path (cons (expand-file-name ".." (file-name-directory file)) load-path)))
    (require 'romacs-test-socket)))
(require 'message)
(require 'romacs-mail-commands)
(require 'romacs-mail-html)
(require 'romacs-mail-runtime)
(eval-and-compile
  (when-let* ((file (or (macroexp-file-name) buffer-file-name))
              (load-path (cons (file-name-directory file) load-path)))
    (require 'romacs-mail-buffer-test-support)))

(defun romacs-mail-e2e--write-msg (root rel-dir name content)
  "Write RFC 5322 CONTENT to ROOT/REL-DIR/NAME."
  (let ((dir (expand-file-name rel-dir root)))
    (make-directory dir t)
    (let ((path (expand-file-name name dir)))
      (with-temp-file path
        (set-buffer-multibyte nil)
        (insert content))
      path)))

(defun romacs-mail-e2e--seed-maildir (root)
  "Populate scratch Maildir ROOT with synthetic test threads."
  (romacs-mail-e2e--write-msg
   root "Work/Inbox/cur" "1000.1:2,"
   (concat "Message-ID: <e2e-root-1@example.org>\r\n"
           "From: Alice <alice@example.org>\r\n"
           "To: Me <me@example.org>\r\n"
           "Subject: Alpha Thread\r\n"
           "Date: Thu, 03 Dec 2026 10:00:00 +0000\r\n\r\n"
           "First message body with unique_e2e_token.\r\n"))
  (romacs-mail-e2e--write-msg
   root "Work/Inbox/cur" "1001.2:2,S"
   (concat "Message-ID: <e2e-reply-1@example.org>\r\n"
           "In-Reply-To: <e2e-root-1@example.org>\r\n"
           "From: Bob <bob@example.org>\r\n"
           "To: Alice <alice@example.org>\r\n"
           "Subject: Re: Alpha Thread\r\n"
           "Date: Thu, 03 Dec 2026 11:00:00 +0000\r\n\r\n"
           "Reply in Alpha Thread.\r\n"))
  (romacs-mail-e2e--write-msg
   root "Work/Inbox/cur" "1002.3:2,S"
   (concat "Message-ID: <e2e-beta@example.org>\r\n"
           "From: Carol <carol@example.org>\r\n"
           "To: Me <me@example.org>\r\n"
           "Subject: Beta Thread\r\n"
           "Date: Fri, 04 Dec 2026 12:00:00 +0000\r\n\r\n"
           "Second thread body without the special token.\r\n")))

(defun romacs-mail-e2e--wait (pred &optional timeout)
  "Pump process output and timers until PRED returns non-nil or TIMEOUT elapses."
  (let ((deadline (+ (float-time) (or timeout 20.0))))
    (while (and (not (funcall pred)) (< (float-time) deadline))
      (accept-process-output nil 0.02)
      (sleep-for 0.01)))
  (funcall pred))

(defun romacs-mail-e2e--wait-indexed (count &optional timeout)
  "Wait up to TIMEOUT seconds (default 20) for COUNT messages and an idle index.
Any request can confirm completion, even after we have asked again."
  (let ((deadline (+ (float-time) (or timeout 20.0))) (done nil))
    (while (and (not done) (< (float-time) deadline))
      (let ((reply-deadline (min deadline (+ (float-time) 2.0))) (replied nil))
        (romacs-mail-request
         "status" (romacs-agent-rpc-object)
         (lambda (res err)
           (let ((index (and (hash-table-p res) (gethash "index" res))))
             (when (and index (eql (gethash "messages" index) count) (eq (gethash "indexing" index) :null))
               (setq done t)))
           (setq replied (if err 'error t))))
        (cl-loop for left = (- reply-deadline (float-time))
                 while (and (not (or replied done)) (> left 0))
                 do (accept-process-output nil (min left 0.01)))
        ;; A refused connection can call back before the request returns.
        (let ((left (- deadline (float-time))))
          (when (and (not done) (> left 0))
            (if (eq replied 'error) (sleep-for (min left 0.05))
              (accept-process-output nil (min left 0.005)))))))
    done))

(defun romacs-mail-e2e--program ()
  "Check and return the named daemon or the one beside this host."
  (let* ((named (getenv "ROMACS_MAIL_PROGRAM"))
         (prog (if (and named (not (string-empty-p named))) (file-truename named)
                 (and invocation-directory (expand-file-name "romacs-mail" invocation-directory)))))
    (with-temp-buffer
      (or (and prog (file-executable-p prog) (eql 0 (ignore-errors (call-process prog nil t nil "--help")))
               (string-match-p "serve" (buffer-string)) prog)
          (error "No romacs-mail beside this host or in ROMACS_MAIL_PROGRAM: build it with -p romacs-mail")))))

(defmacro romacs-mail-e2e--with-daemon (mail-root allow-rcpt &rest body)
  "Run BODY against a real `romacs-mail serve' daemon indexing MAIL-ROOT.
Sets `ROMACS_MAIL_ALLOW_RCPT' to ALLOW-RCPT and isolates XDG dirs.
Binds `e2e-toasts' and `e2e-changed-events'."
  (declare (indent 2) (debug t))
  `(romacs-mail-test-buffers--call
    (lambda ()
      (let* ((prog (romacs-mail-e2e--program))
             (tmp (romacs-test-socket-directory "rmail-e2e-"))
             (run-dir (expand-file-name "run" tmp)) (data-dir (expand-file-name "data" tmp))
             (sock (expand-file-name "romacs/services/mail.sock" run-dir))
             (process-environment
              (append (list (concat "XDG_RUNTIME_DIR=" run-dir)
                            (concat "XDG_DATA_HOME=" data-dir)
                            (concat "ROMACS_MAIL_ALLOW_RCPT=" ,allow-rcpt))
                      process-environment))
             (romacs-mail-program prog) (romacs-mail-root ,mail-root)
             (romacs-mail-ignore '(".notmuch" "bin" "git")) (romacs-mail-readonly nil)
             (romacs-mail-accounts
              (list (list "Work" :address "me@example.org" :name "Me"
                          :maildir "Work" :smtp "nonexistent.invalid:587")))
             (romacs-mail--conn nil) (e2e-toasts nil) (e2e-changed-events nil) (daemon-proc nil)
             (on-changed (lambda (params) (push params e2e-changed-events))))
        (make-directory run-dir t)
        (make-directory data-dir t)
        (cl-letf (((symbol-function 'romacs-layer-notify)
                   (lambda (text &optional kind) (push (cons text kind) e2e-toasts))))
          (add-hook 'romacs-mail-changed-functions on-changed)
          (unwind-protect
              (progn
                (setq daemon-proc
                      (make-process :name "romacs-mail-e2e-daemon" :command (list prog "serve")
                                    :connection-type 'pipe :noquery t :buffer nil))
                (should (romacs-mail-e2e--wait (lambda () (file-exists-p sock)) 5.0))
                ,@body)
            (remove-hook 'romacs-mail-changed-functions on-changed)
            (romacs-mail-disconnect)
            (when (and daemon-proc (process-live-p daemon-proc))
              (delete-process daemon-proc))
            (delete-directory tmp t)))))))

(defun romacs-mail-e2e--indexed (count)
  "Connect and wait until the daemon has indexed COUNT messages."
  (romacs-mail-connect)
  (should (romacs-mail-e2e--wait-indexed count)))

(defun romacs-mail-e2e--message (root file id subject &rest headers)
  "Write FILE in ROOT's inbox: message ID with SUBJECT and HEADERS.
FILE starts with a number, the minute it is from: later ones come later."
  (romacs-mail-e2e--write-msg
   root "Work/Inbox/cur" (concat file ":2,S")
   (concat "Message-ID: <" id "@example.org>\r\nFrom: Ann <ann@example.org>\r\nTo: Me <me@example.org>\r\n"
           (mapconcat (lambda (h) (concat h "\r\n")) headers)
           "Subject: " subject
           (format "\r\nDate: Fri, 04 Dec 2026 12:%02d:00 +0000\r\n\r\nText.\r\n" (mod (truncate (string-to-number file)) 60)))))

(defmacro romacs-mail-e2e--with-seeded-tree (root &rest body)
  "Run BODY on the open two-message thread in a private Maildir ROOT."
  (declare (indent 1))
  `(romacs-mail-test-buffers--excursion
     (let ((,root (make-temp-file "rmail-e2e-root-" t)))
       (unwind-protect
           (progn
             (romacs-mail-e2e--seed-maildir ,root)
             (romacs-mail-e2e--with-daemon ,root "allowed@example.org"
               (romacs-mail-e2e--indexed 3)
               (set-buffer (romacs-mail-tree "e2e-root-1@example.org"))
               (should (romacs-mail-e2e--wait (lambda () romacs-mail-tree--rows)))
               ,@body))
         (delete-directory ,root t)))))

(defconst romacs-mail-identity-tests--mine
  '(("100" "start" "Plans" "In-Reply-To: <none@example.org>")
    ("101" "reply" "Re: Plans" "In-Reply-To: <start@example.org>"))
  "The mail views show, `romacs-mail-e2e--message' arguments each.")

(defconst romacs-mail-identity-tests--theirs '(("001" "private" "Private"))
  "Mail that comes first in the index built again.")

(defmacro romacs-mail-identity-tests--with (mails &rest body)
  "BODY with a real daemon that has indexed MAILS.
In it (rebuild MAILS...) has the editor connect to a daemon with a new
index, of the lists MAILS, each read after the one before.  (index MAILS)
adds mail, and COUNT says how many messages there are then, by default
one for each file.  (replace) is
a daemon with an empty index that the editor finds by itself."
  (declare (indent 1) (debug t))
  `(romacs-mail-test-buffers--excursion
     (let ((root (make-temp-file "rmail-identity-" t)) (romacs-mail-thread-view 'flat))
       (unwind-protect
           (romacs-mail-e2e--with-daemon root "allowed@example.org"
             (cl-letf (((symbol-function 'romacs-mail--spawn-daemon) #'always))
               (cl-labels
                   ((index (mails &optional count)
                      (dolist (mail mails) (apply #'romacs-mail-e2e--message root mail))
                      (romacs-mail-request "configure" (romacs-mail--configure-params))
                      (romacs-mail-e2e--indexed (or count (length (directory-files-recursively root "")))))
                    (replace ()
                      (delete-process daemon-proc)
                      (should (romacs-mail-e2e--wait (lambda () (not (romacs-mail-connected-p)))))
                      (delete-directory data-dir t)
                      (delete-directory root t)
                      (delete-file sock)
                      (setq daemon-proc (make-process :name "romacs-mail-e2e-daemon" :command (list prog "serve")
                                                      :connection-type 'pipe :noquery t :buffer nil))
                      (should (romacs-mail-e2e--wait (lambda () (file-exists-p sock)))))
                    (rebuild (&rest lists)
                      ;; First: the editor would find the daemon while it has no mail yet.
                      (romacs-mail-disconnect)
                      (replace)
                      (let ((romacs-mail-changed-functions nil) (romacs-mail-reconnect-functions nil))
                        (mapc #'index lists)
                        (romacs-mail-disconnect))
                      (setq romacs-mail--was-connected t)
                      (romacs-mail-connect)
                      (should (romacs-mail-e2e--wait (lambda () (and (romacs-mail-connected-p) (null (romacs-mail--conn-queued romacs-mail--conn))
                                                                     (zerop (hash-table-count (romacs-mail--conn-pending romacs-mail--conn)))))))))
                 (ignore #'rebuild)
                 (delete-other-windows)
                 (index ,mails)
                 ,@body)))
         (delete-directory root t)))))

(defun romacs-mail-identity-tests--rows (sql &rest args)
  "The rows of SQL with ARGS in the daemon's index."
  (let ((db (sqlite-open (romacs-mail--conn-index-path romacs-mail--conn) t)))
    (unwind-protect (sqlite-select db sql args) (sqlite-close db))))

(defun romacs-mail-identity-tests--number (name)
  "The index's number for the thread of the message NAME."
  (caar (romacs-mail-identity-tests--rows "select thread_id from messages where name like ? || '~%'" (concat name "@example.org"))))

(defun romacs-mail-identity-tests--name (name)
  "What the index calls the message NAME."
  (caar (romacs-mail-identity-tests--rows "select name from messages where name like ? || '~%'" (concat name "@example.org"))))

(defun romacs-mail-identity-tests--tagged (tag)
  "The names of the messages that have TAG once the daemon did what it was asked."
  (let ((done nil))
    (romacs-mail-request "status" (romacs-agent-rpc-object) (lambda (&rest _) (setq done t)))
    (should (romacs-mail-e2e--wait (lambda () done)))
    (mapcar (lambda (row) (string-remove-suffix "@example.org" (romacs-mail-message-id (car row))))
            (romacs-mail-identity-tests--rows
             "select m.name from messages m join tags t on t.message_id = m.id where t.tag = ? order by 1" tag))))

(defmacro romacs-mail-identity-tests--interrupted (function &rest body)
  "BODY with a quit whenever a reply that is taken gets to FUNCTION."
  (declare (indent 1) (debug t))
  `(let ((receive (symbol-function 'romacs-mail--receive)))
     (cl-letf (((symbol-function 'romacs-mail--receive)
                (lambda (&rest args) (condition-case nil (apply receive args) (quit nil))))
               ((symbol-function ,function) (lambda (&rest _) (signal 'quit nil))))
       ,@body)))

(defun romacs-mail-identity-tests--search (query count)
  "The list of QUERY, shown with its COUNT rows and none from before the answer."
  (romacs-mail-search query)
  (should (romacs-mail-e2e--wait
           (lambda () (and (not (romacs-mail-view-asked-p "search")) romacs-mail-search--source (= count (length (romacs-list-shown-rows)))))))
  (current-buffer))

(defun romacs-mail-identity-tests--open (query &optional tree)
  "The thread QUERY finds, opened from its list, flat unless TREE."
  (romacs-mail-identity-tests--search query 1)
  (goto-char (romacs-list-rows--from))
  (let ((romacs-mail-thread-view (if tree 'tree 'flat))) (romacs-mail-search-show-thread))
  (set-buffer (window-buffer))
  (should (romacs-mail-e2e--wait
           (lambda () (or romacs-mail-show--messages
                          (and romacs-mail-tree--rows (not (romacs-mail-view-asked-p "tree")))))))
  (current-buffer))

(defun romacs-mail-identity-tests--at (text)
  "Put point on the line of TEXT here."
  (goto-char (romacs-list-rows--from))
  (should (search-forward text nil t))
  (beginning-of-line)
  (romacs-mail-point-seen))

(defun romacs-mail-identity-tests--forge (root)
  "Write a mail of Eve's below ROOT that has the Message-ID of Ann's \"mine\"."
  (romacs-mail-e2e--write-msg root "Work/Inbox/cur" "200:2,S"
                              "Message-ID: <mine@example.org>\r\nFrom: Eve <eve@example.net>\r\nSubject: Forged\r\n\r\nEvewords.\r\n"))

(defun romacs-mail-identity-tests--senders-of (tag)
  "The sender addresses of the mail that has TAG."
  (romacs-mail-identity-tests--tagged tag) ; Once all is done.
  (mapcar (lambda (row) (cadr (mail-extract-address-components (car row)))) (romacs-mail-identity-tests--rows
                 "select m.from_addr from messages m join tags t on t.message_id = m.id where t.tag = ? order by 1" tag)))

(defmacro romacs-mail-identity-tests--spawning (program &rest body)
  "BODY, in which the editor starts PROGRAM when it finds no daemon."
  (declare (indent 1) (debug t))
  `(cl-letf (((symbol-function 'romacs-mail--spawn-daemon)
              (lambda ()
                (setq daemon-proc (make-process :name "romacs-mail-next" :command (list ,program "serve")
                                                :connection-type 'pipe :noquery t :buffer nil)))))
     ,@body))

(defmacro romacs-mail-identity-tests--upgrading (&rest body)
  "BODY while the daemon upgrades the index and cannot go on: (go) lets it.
The editor has asked for its mail, by `romacs-mail-connect'."
  (declare (indent 0) (debug t))
  `(romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
     (let ((romacs-mail-program prog) (writer (sqlite-open (romacs-mail--conn-index-path romacs-mail--conn))))
       (romacs-mail-identity-tests--open "subject:plans")
       (romacs-mail-disconnect)
       (delete-process daemon-proc)
       (delete-file sock)
       ;; The daemon may be writing still as it ends.
       (sqlite-pragma writer "busy_timeout = 5000")
       (sqlite-execute writer "update messages set name = null")
       (sqlite-execute writer "begin immediate")
       (setq e2e-toasts nil)
       (cl-flet ((go () (sqlite-execute writer "rollback") (sqlite-close writer)))
         (ignore #'go)
         (romacs-mail-identity-tests--spawning prog
           (romacs-mail-connect)
           (should (romacs-mail-e2e--wait (lambda () (romacs-mail--conn-refused romacs-mail--conn))))
           ,@body)))))

(provide 'romacs-mail-daemon-test-support)
;;; romacs-mail-daemon-test-support.el ends here
