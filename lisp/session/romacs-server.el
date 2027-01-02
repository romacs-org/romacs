;;; romacs-server.el --- Server-first sessions: native clients and emacsclient -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A server session (`romacs --server NAME' starts one) outlives its
;; window: it listens before any window shows, a client asks for one, and
;; closing it keeps the session (ledger/divergences SERVER2).  Two ways in:
;;
;; - The native endpoint (romacs-mcp.el) on
;;   $XDG_RUNTIME_DIR/romacs/NAME/server.sock, with the client methods
;;   `romacs/frame' (show the window and visit files, answering when they
;;   are done), `romacs/eval' and `romacs/stop'.
;; - GNU's server.el on $XDG_RUNTIME_DIR/emacs/NAME for emacsclient.  A
;;   text-terminal frame is refused (SERVER1); `-c' shows the window.
;;
;; A native client waiting on files is not one of GNU's `server-clients':
;; GNU's completion walks every client per finished buffer.  Waiters are
;; kept in two hash tables, buffer to its waiters and waiter to its pending
;; buffers, so finishing a buffer costs that buffer's waiters and a
;; disconnect costs that client's buffers.  `server-edit' (C-x #),
;; `server-done' and killing the buffer finish native waiters through
;; advice, keeping GNU's save question and recursion guard; GNU's own
;; clients of the same buffer are finished by GNU's code as always.

;;; Code:
(require 'cl-lib)
(require 'server)
(require 'romacs-build)
(require 'romacs-mcp)
(require 'romacs-rpc)
(require 'warm-restart-paths)
(require 'romacs-service-socket)
(require 'xdg)

(defgroup romacs-server nil
  "Server-first Romacs sessions."
  :group 'external)

(defcustom romacs-server-exit-with-last-frame nil
  "Non-nil means closing the server's window ends the session.
Nil keeps the session, as a daemon keeps its frames' session; the
next `romacs' shows the window again."
  :type 'boolean :group 'romacs-server)

(defcustom romacs-server-gnu-socket t
  "Non-nil means a server also listens for emacsclient through server.el."
  :type 'boolean :group 'romacs-server)

(defvar romacs-server-name nil
  "The name this session serves as, or nil when it is not a server.")

(defvar romacs-server-window-closed-hook nil
  "Hook run after the server's window closed and the session goes on.")

(cl-defstruct (romacs-server--client (:constructor romacs-server--client-make))
  "A held native request waiting on a window or files."
  handle peer opening (pending (make-hash-table :test #'eq)))

(defvar romacs-server--waiters (make-hash-table :test #'eq)
  "Buffer to the hash set of native clients waiting on it.")
(defvar romacs-server--peers (make-hash-table :test #'eq)
  "Peer process to the hash set of its waiting native clients.")
(defvar romacs-server--openings (make-hash-table :test #'eql)
  "Outstanding Show id to (STATUS . CLIENTS).
STATUS is pending until the host succeeds (nil) or returns an error
string, possibly while the request is still visiting its files.
CLIENTS maps native waiters to their request kind and server.el clients to t.")
(defvar romacs-server--order nil
  "The first of the buffers native clients wait on, in the order they
asked for them: a doubly linked list of [PREVIOUS NEXT BUFFER] nodes.")
(defvar romacs-server--order-last nil)
(defvar romacs-server--nodes (make-hash-table :test #'eq)
  "Buffer to its node in `romacs-server--order': a buffer no one waits on
any more is unlinked at once.")

(defun romacs-server--link (buffer)
  "Put BUFFER last in the order, unless it is in it."
  (unless (gethash buffer romacs-server--nodes)
    (let ((node (vector romacs-server--order-last nil buffer)))
      (if romacs-server--order-last
          (aset romacs-server--order-last 1 node)
        (setq romacs-server--order node))
      (setq romacs-server--order-last node)
      (puthash buffer node romacs-server--nodes))))

(defun romacs-server--unlink (buffer)
  "Take BUFFER out of the order."
  (when-let* ((node (gethash buffer romacs-server--nodes)))
    (remhash buffer romacs-server--nodes)
    (let ((previous (aref node 0)) (next (aref node 1)))
      (if previous (aset previous 1 next) (setq romacs-server--order next))
      (if next (aset next 0 previous) (setq romacs-server--order-last previous)))))

(defun romacs-server-directory (name)
  "Return the private directory shared by server NAME and its keeper."
  (file-name-directory (expand-file-name (romacs--keeper-call 'socket name))))

(defun romacs-server--make-directory (name)
  "Make server NAME's directory and return it.
Under `$XDG_RUNTIME_DIR' make it with its parents and give it mode 700.
In shared temporary space check each private directory from romacsUID
down.  Resolve only the temporary directory's own links for those
checks so that sockets keep their short /tmp names on macOS."
  (let ((directory (romacs-server-directory name)))
    (if (xdg-runtime-dir)
        (progn (make-directory directory t)
               (set-file-modes directory #o700))
      (let* ((temporary (file-truename (expand-file-name "../../.." directory)))
             (base (expand-file-name (format "romacs%d" (user-uid)) temporary))
             (servers (expand-file-name "romacs" base)))
        (dolist (dir (list base servers (expand-file-name name servers)))
          (romacs-service-ensure-private-dir dir))))
    directory))

;;; Native waiters

(defun romacs-server--opening ()
  "Return the current Show's shared status and waiting clients, if any."
  (when-let* ((id (romacs--native-window 'opening)))
    (or (gethash id romacs-server--openings)
        (puthash id (cons 'pending (make-hash-table :test #'eq)) romacs-server--openings))))

(defun romacs-server--detach (client)
  "Remove CLIENT from the indexes without affecting other requests."
  (when-let* ((opening (romacs-server--client-opening client)))
    (remhash client (cdr opening)))
  (let* ((peer (romacs-server--client-peer client))
         (clients (gethash peer romacs-server--peers)))
    (when clients
      (remhash client clients)
      (when (zerop (hash-table-count clients)) (remhash peer romacs-server--peers))))
  (maphash (lambda (buffer _)
             (when-let* ((waiters (gethash buffer romacs-server--waiters)))
               (remhash client waiters)
               (when (zerop (hash-table-count waiters))
                 (romacs-server--release buffer))))
           (romacs-server--client-pending client)))

(defun romacs-server--finish (client &optional failure kind)
  "Answer CLIENT with FAILURE or finish its request of KIND when ready."
  (when (or failure (and (not (romacs-server--client-opening client))
                         (zerop (hash-table-count (romacs-server--client-pending client)))))
    (romacs-server--detach client)
    (romacs-mcp-reply (romacs-server--client-handle client)
                      (unless failure
                        (if (eq kind 'ask) (romacs-server--ask)
                          (romacs-rpc-object "done" t)))
                      failure)))

(defun romacs-server--fail-emacsclient (proc failure)
  "Report FAILURE to PROC without giving up the session's buffers or frame."
  ;; Detach first.  Even with NOFRAME, server-delete-client may kill
  ;; sole-client buffers and leaves the client on retained buffers.
  (dolist (buffer (process-get proc 'buffers))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (setq server-buffer-clients (delq proc server-buffer-clients))
        (unless server-buffer-clients
          (remove-hook 'kill-buffer-hook #'server-kill-buffer t)))))
  (process-put proc 'buffers nil)
  (unwind-protect
      ;; server-return-error sits for two seconds before this reply.
      (when (process-live-p proc)
        (server-send-string proc (concat "-error " (server-quote-arg failure) "\n")))
    (server-delete-client proc t)))

(defun romacs-server--window-result (id failure)
  "Settle the clients of Show ID with FAILURE or nil for success."
  (when-let* ((opening (gethash id romacs-server--openings)))
    (remhash id romacs-server--openings)
    (setcar opening failure)
    (maphash (lambda (client kind)
               (condition-case err
                   (if (processp client)
                       (when failure (romacs-server--fail-emacsclient client failure))
                     (setf (romacs-server--client-opening client) nil)
                     (romacs-server--finish client failure kind))
                 (error (message "Window client reply failed: %s" (error-message-string err)))))
             (cdr opening))
    (clrhash (cdr opening))))

(defun romacs-server-native-waiting-p (&optional buffer)
  "Non-nil when a native client waits on BUFFER (default current)."
  (gethash (or buffer (current-buffer)) romacs-server--waiters))

(defun romacs-server--release (buffer)
  "Finish BUFFER for its native waiters; non-nil when it had any.
A waiter whose last buffer this was is answered."
  (when-let* ((waiters (gethash buffer romacs-server--waiters)))
    (remhash buffer romacs-server--waiters)
    (romacs-server--unlink buffer)
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (remove-hook 'kill-buffer-hook #'romacs-server--kill-buffer t)))
    (maphash (lambda (client _)
               (let ((pending (romacs-server--client-pending client)))
                 (remhash buffer pending)
                 (romacs-server--finish client)))
             waiters)
    t))

(cl-defun romacs-server--wait (handle peer buffers &optional opening kind)
  "Make HANDLE from PEER wait for OPENING and for BUFFERS to be done.
KIND defaults to `frame'.  An `ask' waits only for OPENING."
  ;; A visit can wait for input while the peer goes away.
  (unless (funcall (romacs-mcp-call-wanted-function))
    (cl-return-from romacs-server--wait nil))
  (let ((client (romacs-server--client-make :handle handle :peer peer)))
    (when (eq (car opening) 'pending)
      (setf (romacs-server--client-opening client) opening)
      (puthash client (or kind 'frame) (cdr opening)))
    (dolist (buffer buffers)
      (when (buffer-live-p buffer)
        (puthash buffer t (romacs-server--client-pending client))
        (let ((waiters (or (gethash buffer romacs-server--waiters)
                           (puthash buffer (make-hash-table :test #'eq) romacs-server--waiters))))
          (puthash client t waiters))
        (romacs-server--link buffer)
        (with-current-buffer buffer
          (add-hook 'kill-buffer-hook #'romacs-server--kill-buffer nil t))))
    (puthash client t (or (gethash peer romacs-server--peers)
                          (puthash peer (make-hash-table :test #'eq) romacs-server--peers)))
    ;; Selection may have killed the last buffer after the visit.
    (romacs-server--finish client nil kind)
    client))

(defun romacs-server--peer-closed (peer)
  "Forget PEER's waiting clients: it went away before its files were done."
  (when-let* ((clients (gethash peer romacs-server--peers)))
    (mapc #'romacs-server--detach (hash-table-keys clients))))

(put 'romacs-server--kill-buffer 'permanent-local-hook t)

(defun romacs-server--kill-buffer ()
  "Finish the current buffer's native waiters as it is killed.
Respects the `server-kill-buffer-running' guard."
  (unless server-kill-buffer-running
    (let ((server-kill-buffer-running t))
      (romacs-server--release (current-buffer)))))

(defun romacs-server--buffer-done (buffer &optional _for-killing)
  "Before `server-buffer-done': finish BUFFER's native waiters too."
  (romacs-server--release buffer))

(defun romacs-server--next-buffer ()
  "The buffer native clients asked for first that is still waited on and
is not the current one, or nil.  Every buffer in the order is waited on."
  (let ((node romacs-server--order))
    (when (and node (eq (aref node 2) (current-buffer))) (setq node (aref node 1)))
    (and node (aref node 2))))

(defun romacs-server--done (orig)
  "Around `server-done': a buffer only native clients wait on is finished
here, with server.el's save question; otherwise ORIG runs (its
`server-buffer-done' finishes native waiters too)."
  (if (or server-buffer-clients (not (romacs-server-native-waiting-p)))
      (funcall orig)
    (if (server-temp-file-p)
        (let ((version-control nil) (buffer-backed-up nil)) (save-buffer))
      (when (and (buffer-modified-p) buffer-file-name
                 (y-or-n-p (concat "Save file " buffer-file-name "? ")))
        (save-buffer)))
    (let ((buffer (current-buffer)))
      (romacs-server--release buffer)
      (let ((next (romacs-server--next-buffer)))
        (bury-buffer buffer)
        (list next nil)))))

(defun romacs-server--edit (orig &optional arg)
  "Around `server-edit' (C-x #): native-only buffers are done here too."
  (cond
   ((or arg server-clients) (funcall orig arg))
   ((romacs-server-native-waiting-p)
    (pcase-let ((`(,next ,_killed) (server-done)))
      (if (buffer-live-p next)
          (romacs-select-buffer next)
        (message "No server editing buffers exist"))))
   ((romacs-server--next-buffer) (romacs-select-buffer (romacs-server--next-buffer)))
   (t (funcall orig arg))))

;;; Client methods

(defun romacs-server--files (files cwd)
  "FILES, a vector of JSON objects with path, line and column, as
`server-visit-files' takes them, relative paths against CWD."
  (mapcar (lambda (file)
            (let ((line (gethash "line" file)) (column (gethash "column" file)))
              (cons (expand-file-name (gethash "path" file) cwd)
                    (and (integerp line) (cons line (if (integerp column) column 0))))))
          files))

(defun romacs-server--landing ()
  "A client with nothing to visit lands where the session is empty."
  (when (fboundp 'romacs-landing-new-client) (romacs-landing-new-client)))

(defun romacs-server--frame (peer params)
  "`romacs/frame': show the window, visit the files, and answer with
their buffers' names, or with `wait' once every one is done."
  (unless (romacs--native-window 'show)
    (error "The server could not show its window"))
  (let* ((opening (and (eq (gethash "wait" params) t) (romacs-server--opening)))
         (cwd (file-name-as-directory (or (gethash "cwd" params) default-directory)))
         (files (romacs-server--files (gethash "files" params []) cwd))
         (buffers (let ((default-directory cwd))
                    (nreverse (server-visit-files files nil t)))))
    (if buffers
        ;; At the line the client named, not where the window last was.
        (romacs-select-buffer (car (last buffers)))
      (romacs-server--landing))
    (if (and buffers (eq (gethash "wait" params) t))
        (progn
          (when (stringp (car opening)) (error "%s" (car opening)))
          (romacs-server--wait (romacs-mcp-hold) peer buffers opening)
          (message "%s" (substitute-command-keys "When done with a buffer, type \\[server-edit]"))
          nil)
      (romacs-mcp--object "buffers" (vconcat (mapcar #'buffer-name buffers))))))

(defun romacs-server--eval (_peer params)
  "`romacs/eval': the value of the forms in CODE, printed."
  (romacs-mcp--object "value" (romacs-mcp-eval-string (gethash "code" params))))

(defun romacs-server--modified ()
  "File buffers with unsaved changes."
  (cl-remove-if-not (lambda (buffer) (and (buffer-file-name buffer) (buffer-modified-p buffer)))
                    (buffer-list)))

(defvar romacs-checkpoint--exit-confirmed)

(defun romacs-server--end-if-saved ()
  "A client may edit a file between the stop reply and this timer."
  (if-let* ((left (romacs-server--modified)))
      (message "Not stopping: %s not saved" (mapconcat #'buffer-name left ", "))
    (kill-emacs)))

(defun romacs-server--end-confirmed ()
  "End the session as its user asked, letting unsaved text go: its crash
checkpoint goes with it (`romacs-checkpoint--exit-confirmed')."
  (let ((romacs-checkpoint--exit-confirmed t)) (kill-emacs)))

(defun romacs-server--ask ()
  "Schedule the save questions after replying to the stop request."
  (run-at-time 0 nil #'save-buffers-kill-emacs)
  (romacs-rpc-object "stopping" "asking in the window"))

(defun romacs-server--stop (peer params)
  "`romacs/stop': end the session after answering.  SAVE `all' saves every
modified file buffer and refuses to end while one stays unsaved; `none'
discards; `ask' shows the window and asks there, as `C-x C-c' would."
  (let ((save (or (gethash "save" params) "ask")))
    (pcase save
      ("all"
       ;; Every one, whatever `save-some-buffers-default-predicate' says.
       (dolist (buffer (romacs-server--modified))
         (with-current-buffer buffer (save-buffer)))
       (when-let* ((left (romacs-server--modified)))
         (error "Not stopping: %s not saved" (mapconcat #'buffer-name left ", ")))
       (run-at-time 0 nil #'romacs-server--end-if-saved)
       (romacs-mcp--object "stopping" t))
      ("none"
       (run-at-time 0 nil #'romacs-server--end-confirmed)
       (romacs-mcp--object "stopping" t))
      ("ask"
       ;; GNU's questions (unsaved files, processes, other clients) need a
       ;; window to be answered in.
       (unless (romacs--native-window 'show)
         (error "No window to ask in; use --stop=all or --stop=none"))
       (if-let* ((opening (romacs-server--opening)))
           (romacs-server--wait (romacs-mcp-hold) peer nil opening 'ask)
         (romacs-server--ask)))
      (_ (error "SAVE is ask, all or none")))))

;;; emacsclient

(defun romacs-server--create-frame (_display nowait proc &rest _)
  "Instead of `server-create-window-system-frame' (emacsclient -c):
the server's window is the frame.  It is not the client's, so the
client's end does not delete it."
  (unless (romacs--native-window 'show)
    (error "The server could not show its window"))
  (let ((frame (selected-frame)))
    (unless nowait (process-put proc 'romacs-opening (romacs-server--opening)))
    (process-put proc 'frame frame)
    frame))

(defun romacs-server--execute (orig proc files nowait commands evalexprs dontkill frame tty)
  "Around `server-execute': a client that opened only a frame (`emacsclient
-c') and was shown *scratch* lands (`romacs-server--landing').  Not where
`initial-buffer-choice' chose: its function may clear it."
  (let ((chosen initial-buffer-choice)
        (opening (process-get proc 'romacs-opening)))
    (when opening (process-put proc 'romacs-opening nil))
    (funcall orig proc files nowait commands evalexprs dontkill frame tty)
    ;; File visits run hooks and can themselves service a window result.
    ;; Wait until GNU has attached all buffers to PROC before detaching.
    ;; GNU also keeps a frame-only client when DONTKILL is set.
    (when (and opening (not nowait) (or dontkill (process-get proc 'buffers)))
      (cond ((eq (car opening) 'pending) (puthash proc t (cdr opening)))
            ((car opening) (romacs-server--fail-emacsclient proc (car opening)))))
    (when (and frame (not chosen) (not (or files commands evalexprs)))
      (romacs-server--landing))))

(defun romacs-server--filter (orig proc string)
  "Around `server-process-filter': emacsclient's -c asks for a window,
which server.el grants only where `x-create-frame' exists.  Romacs's frame
surface has another name (ledger/divergences VM2-WIN-SUBSTRATE), so the name is
bound while a request is read, and the window frame is the server's."
  (if (fboundp 'x-create-frame)
      (funcall orig proc string)
    (cl-letf (((symbol-function 'x-create-frame) #'romacs--create-frame))
      (funcall orig proc string))))

(defun romacs-server--kill-terminal (orig &optional arg)
  "Close this server frame.  Offer to save before hiding the last window."
  (cond ((not romacs-server-name) (funcall orig arg))
        ((catch 'peer
           (dolist (frame (frame-list))
             (when (and (not (eq frame (selected-frame))) (frame-visible-p frame)
                        (not (frame-parent frame)) (not (frame-parameter frame 'delete-before)))
               (throw 'peer t))))
         (delete-frame))
        (romacs-server-exit-with-last-frame (funcall orig arg))
        (t (save-some-buffers arg)
           (romacs-server-window-closed))))

;;; A newer build

;; A server keeps the build it started with: an install only repoints what
;; the next launch runs.  The launcher names that in ROMACS_BUILD_WATCH (its
;; `current' link, or the binary a checkout's launcher builds); once it
;; names another build, the server says so once, at its next idle with its
;; window shown.

(defcustom romacs-server-build-watch (getenv "ROMACS_BUILD_WATCH")
  "The file whose target is the build a new launch runs, or nil."
  :type '(choice (const nil) file) :group 'romacs-server)

(defvar romacs-layer-toast-timeout)
(declare-function romacs-layer-toast "romacs-layer")
(declare-function romacs-select-buffer "romacs-buffer-switch" (buffer &optional norecord))
(declare-function romacs-agent--route-attached "romacs-agent-relay")

(defvar romacs-server--build nil
  "The watched build's identity when this server started, then when it
last told of a newer one.")

(defun romacs-server--build-identity (file)
  "FILE's target and that target's file identity, or nil."
  (when-let* ((true (and file (file-truename file))) (attributes (file-attributes true)))
    (list true (file-attribute-inode-number attributes) (file-attribute-modification-time attributes))))

(defun romacs-server-build-notice (true)
  "What the server says when the build at TRUE was installed."
  (let ((label (romacs-build-label true))
        (switch (if (fboundp 'romacs-restart)
                    (substitute-command-keys "\\[romacs-restart] to switch")
                  "quit and relaunch to switch")))
    (if label (format "Romacs %s installed; %s" label switch)
      (format "A newer Romacs build is installed; %s" switch))))

(defun romacs-server--check-build ()
  "Tell once of a newer build than this server's, when the window shows."
  (when (and romacs-server--build (romacs--native-window 'query))
    (let ((now (romacs-server--build-identity romacs-server-build-watch)))
      (when (and now (not (equal now romacs-server--build)))
        (setq romacs-server--build now)
        (let ((text (romacs-server-build-notice (car now))))
          (let ((inhibit-message t)) (message "%s" text))
          (if (fboundp 'romacs-layer-toast)
              ;; Long enough to read: it is said once.
              (let ((romacs-layer-toast-timeout 15)) (romacs-layer-toast text 'romacs))
            (message "%s" text)))))))

(defun romacs-server--watch-build ()
  (when-let* ((identity (romacs-server--build-identity romacs-server-build-watch)))
    (setq romacs-server--build identity)
    ;; Every 2 s, acting only while idle: an idle timer runs once per idle
    ;; spell, and a window shown again by a client starts none.
    (run-at-time 2 2 (lambda () (when (current-idle-time) (romacs-server--check-build))))))

;;; Lifecycle

(defvar romacs-checkpoint--inhibit-recovery)

(defvar romacs-gui-pending)
(defvar romacs-gui-quit-requested)
(declare-function romacs-gui-quit "romacs-startup" ())
(declare-function romacs-gui-answer-no "romacs-startup" ())

(defun romacs-server-window-closed ()
  "The server's window was closed: non-nil when the session should end."
  (if romacs-server-exit-with-last-frame
      (progn
        (romacs-gui-quit)
        ;; A window closed while it opened is gone: nobody can answer there.
        (when (and romacs-gui-pending
                   (or (romacs--native-window 'opening) (not (romacs--native-window 'query))))
          (romacs-gui-answer-no)
          (message "Server still running: quitting would lose unsaved text, a running terminal or outgoing mail"))
        romacs-gui-quit-requested)
    (romacs--native-window 'hide)
    ;; Typed at the window until it went, perhaps at a prompt the close ended:
    ;; no command of the session behind.
    (discard-input)
    (run-hooks 'romacs-server-window-closed-hook)
    nil))

(defun romacs-server--adopt-restart (name)
  "Restore here, once, the session a restart of server NAME carries, when a
launcher started this server while it was under way."
  (if (not (warm-restart--pending-image name))
      ;; The record of an image already claimed: left, it would tell
      ;; agents' relays that a restart is still coming.
      (warm-restart-locally (ignore-errors (delete-file (warm-restart--pending-path name))))
    ;; Not a crash's session: no crash checkpoint is recovered over it.
    (setq romacs-checkpoint--inhibit-recovery t)
    (run-at-time 0 nil (lambda () (require 'warm-restart) (warm-restart-adopt-pending name)))))

;;;###autoload
(defun romacs-server-start (name)
  "Serve this session as NAME: a native socket and an emacsclient one."
  (let ((directory (romacs-server--make-directory name)))
    (setq romacs-server-name name)
    (romacs-mcp-register-method "romacs/frame" #'romacs-server--frame)
    (romacs-mcp-register-method "romacs/eval" #'romacs-server--eval)
    (romacs-mcp-register-method "romacs/stop" #'romacs-server--stop)
    (add-hook 'romacs-mcp-peer-close-functions #'romacs-server--peer-closed)
    (advice-add 'server-buffer-done :before #'romacs-server--buffer-done)
    (advice-add 'server-done :around #'romacs-server--done)
    (advice-add 'server-edit :around #'romacs-server--edit)
    (advice-add 'server-create-window-system-frame :override #'romacs-server--create-frame)
    (advice-add 'server-process-filter :around #'romacs-server--filter)
    (advice-add 'server-execute :around #'romacs-server--execute)
    (advice-add 'save-buffers-kill-terminal :around #'romacs-server--kill-terminal)
    ;; An endpoint started before this (agent sessions restored at
    ;; startup) gives way: a server serves its own name's.
    (when romacs-mcp--listener (romacs-mcp-stop))
    (romacs-mcp-start (expand-file-name "server.sock" directory))
    ;; Sessions attached here already lead to the endpoint just replaced.
    (when (fboundp 'romacs-agent--route-attached) (romacs-agent--route-attached))
    (when romacs-server-gnu-socket
      (setq server-name name)
      (server-start))
    (romacs-server--watch-build)
    ;; Its own session record, as the launcher keeps a session's.
    (require 'romacs-usage-log)
    (romacs-usage-log-server-session name)
    (romacs-server--adopt-restart name)
    ;; Agent sessions outlive servers: attach to the ones still running,
    ;; from the command loop, so the socket answers and the window paints
    ;; first, however many sessions are recorded.
    (when (file-directory-p (expand-file-name "romacs/agents/" (xdg-state-home)))
      (require 'romacs-agent)
      (romacs-agent-restore-soon))
    name))

(provide 'romacs-server)
;;; romacs-server.el ends here
