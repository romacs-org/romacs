;;; romacs-mail-contract-tests.el --- Mail daemon connection contracts -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent-rpc)
(require 'romacs-mail)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-buffer-test-support))

(defun romacs-mail-contract--wait (predicate)
  "Pump socket output until PREDICATE succeeds or three seconds elapse."
  (let ((deadline (+ (float-time) 3)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (funcall predicate)))

(defun romacs-mail-contract--listen (log)
  "Listen on the private mail socket with LOG handling new peers."
  (let ((socket (romacs-mail-socket-path)))
    (make-directory (file-name-directory socket) t)
    (make-network-process :name "mail-contract" :server t :family 'local :service socket
                          :noquery t :coding 'no-conversion :buffer nil :log log)))

(defun romacs-mail-contract--serve (accept body)
  "Run BODY with a private listener calling ACCEPT for each new peer."
  (let* ((romacs-mail--conn nil)
         (romacs-mail--was-connected nil)
         (romacs-mail--autostart-timer nil)
         (romacs-mail--reconnect-timer nil)
         (romacs-mail--reconnect-delay 5.0)
         (romacs-mail--replaced nil)
         (romacs-mail-accounts nil)
         (romacs-mail-status-functions nil)
         (timer-list nil)
         (undo-auto-current-boundary-timer nil)
         (timer-idle-list nil)
         (existing (buffer-list))
         (runtime (make-temp-file "rmail" t))
         (process-environment (cons (concat "XDG_RUNTIME_DIR=" runtime) process-environment))
         (owned nil))
    (unwind-protect
        (progn
          (let ((server (romacs-mail-contract--listen
                         (lambda (_server peer _event)
                           (push (cons peer (process-buffer peer)) owned)
                           (funcall accept peer)))))
            (push (cons server (process-buffer server)) owned))
          (romacs-mail-connect)
          (funcall body))
      (romacs-mail-disconnect)
      (pcase-dolist (`(,process . ,buffer) owned)
        (when (process-live-p process) (delete-process process))
        (when (and (buffer-live-p buffer) (not (memq buffer existing)))
          (kill-buffer buffer)))
      (delete-directory runtime t))))

(defun romacs-mail-contract--peer (peer record)
  "Return the RPC for PEER and RECORD each (method . id) it receives."
  (let ((rpc (romacs-agent-rpc-make peer)))
    (set-process-filter
     peer (lambda (_process chunk)
            (dolist (line (romacs-agent-rpc-lines rpc chunk))
              (let ((msg (romacs-agent-rpc-parse line)))
                (funcall record (cons (gethash "method" msg) (gethash "id" msg)))))))
    rpc))

(defmacro romacs-mail-contract--with-daemon (&rest body)
  "Hold each peer's hello until `greet'.
Record writes, toasts and hooks in EVENTS."
  (declare (indent 0) (debug t))
  `(romacs-mail-test-buffers--excursion
     (let* ((fake-peer nil)
            (fake-requests nil)
            (fake-toasts nil)
            (events nil)
            (romacs-mail-reconnect-functions (list (lambda () (push 'reconnect events))))
            (send (symbol-function 'romacs-agent-rpc-send)))
       (cl-letf (((symbol-function 'romacs-agent-rpc-send)
                  (lambda (rpc msg)
                    (when (and (gethash "id" msg) (gethash "method" msg))
                      (push (gethash "method" msg) events))
                    (funcall send rpc msg)))
                 ((symbol-function 'romacs-layer-notify)
                  (lambda (text &optional kind)
                    (push (cons text kind) fake-toasts)
                    (when (string-match-p "index is upgraded" text)
                      (push 'upgraded events)))))
         (romacs-mail-contract--serve
          (lambda (peer)
            (setq fake-peer (romacs-mail-contract--peer
                             peer (lambda (request) (push request fake-requests)))))
          (lambda ()
            (should (romacs-mail-contract--wait (lambda () fake-peer)))
            (cl-flet ((greet ()
                        (romacs-agent-rpc-send
                         fake-peer (romacs-agent-rpc-object "hello" "romacs-mail" "version" [1 1]
                                                            "capabilities" ["client" "seen" "configure"]))
                        (cdr (should (romacs-mail-contract--wait
                                      (lambda () (assoc "client" fake-requests)))))))
              (ignore #'greet)
              ,@body)))))))

(ert-deftest romacs-mail-contract-fixture-preserves-draft-and-autostart ()
  (romacs-mail-test-buffers--excursion
    (let* ((draft (generate-new-buffer "*unsent mail*"))
           (timer (run-at-time 600 nil #'ignore))
           (original (copy-sequence timer))
           (romacs-mail--autostart-timer timer)
           peer-buffer)
      (unwind-protect
          (progn
            (romacs-mail-test-buffers--should-refuse
             (lambda (body) (romacs-mail-contract--with-daemon (funcall body))))
            (with-current-buffer draft
              (insert "Unsent draft")
              (set-buffer-modified-p t))
            (should (memq timer timer-list))
            (let ((undo-auto-current-boundary-timer nil))
              (romacs-mail-contract--with-daemon
                (should-not romacs-mail--autostart-timer)
                (setq peer-buffer (process-buffer (romacs-agent-rpc-process fake-peer))))
              (should-not undo-auto-current-boundary-timer))
            (should-not (buffer-live-p peer-buffer))
            (should (buffer-live-p draft))
            (with-current-buffer draft
              (should (buffer-modified-p))
              (should (equal (buffer-string) "Unsent draft")))
            (should (eq romacs-mail--autostart-timer timer))
            (should (equal timer original))
            (should (memq timer timer-list)))
        (cancel-timer timer)
        (when (buffer-live-p draft) (kill-buffer draft))))))

(defun romacs-mail-contract--ask (method record)
  "Report each answer to METHOD through RECORD, including its error kind."
  (romacs-mail-request
   method nil (lambda (result err)
                (funcall record (list method result (romacs-mail-error-kind err))))))

(defun romacs-mail-contract--refuse (peer method kind)
  "Check both queued and new requests refused with KIND after METHOD from PEER."
  (let* ((answers nil) (record (lambda (answer) (push answer answers))))
    (romacs-mail-contract--ask "status" record)
    (should-not answers)
    (romacs-agent-rpc-send
     peer (romacs-agent-rpc-notification
           method (romacs-agent-rpc-object "op" "index" "message" "failed")))
    (should (romacs-mail-contract--wait (lambda () answers)))
    (romacs-mail-contract--ask "sync" record)
    (should (equal answers (list (list "sync" nil kind) (list "status" nil kind))))
    (should-not (romacs-mail-connected-p))))

(defun romacs-mail-contract--drop (peer)
  "Close PEER and wait for its connection to leave."
  (let ((old romacs-mail--conn))
    (romacs-agent-rpc-close peer)
    (should (romacs-mail-contract--wait (lambda () (not (eq old romacs-mail--conn)))))))

(defun romacs-mail-contract--ended-p (toasts)
  "Whether TOASTS report an interrupted upgrade."
  (seq-some (lambda (toast) (string-search "ended before" (car toast))) toasts))

(ert-deftest romacs-mail-contract-upgrading-before-hello-ends-without-retry ()
  (romacs-mail-contract--with-daemon
    (romacs-mail-contract--refuse fake-peer "upgrading" "upgrading")
    (romacs-mail-contract--drop fake-peer)
    (should (romacs-mail-contract--ended-p fake-toasts))
    (should-not romacs-mail--conn)
    (should-not romacs-mail--reconnect-timer)))

(ert-deftest romacs-mail-contract-error-before-hello-ends-without-retry ()
  (romacs-mail-contract--with-daemon
    (romacs-mail-contract--refuse fake-peer "error" "unavailable")
    (romacs-mail-contract--drop fake-peer)
    (should-not (romacs-mail-contract--ended-p fake-toasts))
    (should-not romacs-mail--conn)
    (should-not romacs-mail--reconnect-timer)))

(ert-deftest romacs-mail-contract-drop-after-upgrade-hello-retries-during-client ()
  (romacs-mail-contract--with-daemon
    (romacs-mail-contract--refuse fake-peer "upgrading" "upgrading")
    (greet)
    (romacs-mail-contract--drop fake-peer)
    (should-not (romacs-mail-contract--ended-p fake-toasts))
    (should-not romacs-mail--conn)
    (should (memq romacs-mail--reconnect-timer timer-list))))

(defun romacs-mail-contract--retire (peer id)
  "Have PEER retire in reply to ID and check the immediate hand-over."
  (romacs-agent-rpc-send peer (romacs-agent-rpc-result id (romacs-agent-rpc-object "retiring" t)))
  (should (romacs-mail-contract--wait (lambda () romacs-mail--replaced)))
  (should-not (romacs-mail-connected-p))
  (romacs-mail-contract--drop peer)
  (should-not romacs-mail--reconnect-timer)
  (should (romacs-mail--socket-live-p romacs-mail--conn)))

(ert-deftest romacs-mail-contract-retirement-after-upgrade-opens-next-socket ()
  (romacs-mail-contract--with-daemon
    (romacs-mail-contract--refuse fake-peer "upgrading" "upgrading")
    (let ((first fake-peer))
      (romacs-mail-contract--retire first (greet))
      (should (romacs-mail-contract--wait (lambda () (not (eq first fake-peer)))))
      (should-not (romacs-mail-contract--ended-p fake-toasts))
      (should (equal events '("client"))))))

(defun romacs-mail-contract--ready (peer id)
  "Answer client ID normally on PEER and wait for readiness."
  (romacs-agent-rpc-send peer (romacs-agent-rpc-result id (romacs-agent-rpc-object)))
  (should (romacs-mail-contract--wait #'romacs-mail-connected-p)))

(ert-deftest romacs-mail-contract-upgrade-announced-before-configure-and-hook ()
  (romacs-mail-contract--with-daemon
    (romacs-mail-contract--refuse fake-peer "upgrading" "upgrading")
    (romacs-mail-contract--ready fake-peer (greet))
    (should (equal (reverse events) '("client" upgraded "configure" reconnect)))
    (romacs-mail-request "status" nil)
    (should (romacs-mail-contract--wait (lambda () (assoc "status" fake-requests))))))

(defun romacs-mail-contract--admission (retire)
  "Check admission at each write, across a hand-over if RETIRE."
  (romacs-mail-contract--with-daemon
    (let (answers)
      (romacs-mail-request "status" nil nil (lambda () (push 'first events)))
      (romacs-mail-request "send" nil
                           (lambda (result err)
                             (push (list result (romacs-mail-error-kind err)) answers))
                           (lambda () (push 'withdraw events) nil))
      (romacs-mail-request "sync" nil nil (lambda () (push 'last events)))
      (should-not events)
      (when retire
        (let ((first fake-peer))
          (romacs-mail-contract--retire first (greet))
          (should (romacs-mail-contract--wait (lambda () (not (eq first fake-peer)))))
          (should (equal events '("client")))
          (setq events nil fake-requests nil)))
      (romacs-mail-contract--ready fake-peer (greet))
      (should (equal (reverse events)
                     '("client" "configure" first "status" withdraw last "sync")))
      (should (romacs-mail-contract--wait (lambda () (assoc "sync" fake-requests))))
      (should (equal (mapcar #'car (reverse fake-requests))
                     '("client" "configure" "status" "sync")))
      ;; Batch process output need not run the deferred withdrawal.
      (dolist (timer timer-list)
        (when (eq (timer--function timer) #'romacs-mail--fail-callbacks)
          (timer-event-handler timer)))
      (should (equal answers '((nil "withdrawn")))))))

(ert-deftest romacs-mail-contract-withdrawal-at-write-lets-next-request-through ()
  (romacs-mail-contract--admission nil))

(ert-deftest romacs-mail-contract-retirement-preserves-admission-and-fifo ()
  (romacs-mail-contract--admission t))

(ert-deftest romacs-mail-contract-replies-route-once-by-id ()
  (romacs-mail-contract--with-daemon
    (romacs-mail-contract--ready fake-peer (greet))
    (let* ((answers nil)
           (first (romacs-mail-request "status" nil (lambda (r e) (push (list 'status r e) answers))))
           (second (romacs-mail-request "sync" nil (lambda (r e) (push (list 'sync r e) answers)))))
      (should (romacs-mail-contract--wait (lambda () (assoc "sync" fake-requests))))
      (cl-flet ((answer (id value)
                  (romacs-agent-rpc-send fake-peer (romacs-agent-rpc-result id value))))
        (answer (+ second 100) "unknown")
        (answer second "two")
        (answer second "duplicate")
        (answer first "one"))
      (should (romacs-mail-contract--wait (lambda () (assq 'status answers))))
      (should (equal (reverse answers) '((sync "two" nil) (status "one" nil)))))))

(ert-deftest romacs-mail-contract-drop-distinguishes-written-and-queued ()
  (dolist (written '(nil t))
    (romacs-mail-contract--with-daemon
      (when written (romacs-mail-contract--ready fake-peer (greet)))
      (let* ((kind (if written "disconnected" "unavailable"))
             (answers nil)
             (record (lambda (answer) (push answer answers))))
        (romacs-mail-contract--ask "status" record)
        (romacs-mail-contract--ask "sync" record)
        (when written (should (romacs-mail-contract--wait (lambda () (assoc "sync" fake-requests)))))
        (should-not answers)
        (romacs-mail-contract--drop fake-peer)
        (should (= (length answers) 2))
        (should (member (list "status" nil kind) answers))
        (should (member (list "sync" nil kind) answers))))))

(provide 'romacs-mail-contract-tests)
;;; romacs-mail-contract-tests.el ends here
