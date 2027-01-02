;;; romacs-agent-remote-tests.el --- Remote session mirrors  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-test-state))
(require 'romacs-agent-remote)

(ert-deftest romacs-agent-remote-board-keeps-each-machines-clock ()
  (let* ((romacs-agent--sessions (make-hash-table :test #'equal))
         (romacs-agent--summaries (make-hash-table :test #'equal))
         (client (romacs-agent-client--make :revision 1))
         (a (romacs-agent-remote--make :client client))
         (b (romacs-agent-remote--make :client (romacs-agent-client--make)))
         (romacs-agent-remote--sources (make-hash-table :test #'equal))
         (row '(:id "same")))
    (cl-labels ((wire (time)
                  (romacs-agent-rpc-object "id" "same" "key" "working"
                                           "harness" "codex" "last_time" time))
                (fresh (source)
                  (let ((romacs-agent-board-source source))
                    (plist-get (romacs-agent-board--fresh row) :summary)))
                (clock (source) (romacs-agent-summary-last-time (fresh source))))
      (puthash "a" a romacs-agent-remote--sources)
      (puthash "same" (romacs-agent--make :id "same" :harness 'claude :last-time 5)
               romacs-agent--sessions)
      (puthash "same" (wire 110) (romacs-agent-client-rows client))
      (puthash "same" (wire 9000) (romacs-agent-client-rows (romacs-agent-remote-client b)))
      (dolist (source (list romacs-agent-log-local a b)) (romacs-agent-summary "same" source))
      (should (= 110 (clock a)))
      (should (= 5 (clock romacs-agent-log-local)))
      (romacs-agent-client--changed client (romacs-agent-rpc-object "revision" 2 "rows" (vector (wire 120))))
      (should (= 120 (clock a)))
      (romacs-agent-client--changed client (romacs-agent-rpc-object "revision" 3 "removed" ["same"]))
      (should-not (fresh a))
      (should (= 9000 (clock b))))))

(ert-deftest romacs-agent-remote-filter-reuses-list-until-disconnect ()
  (let* ((client (romacs-agent-client--make :rpc (romacs-agent-rpc-make nil)))
         (source (romacs-agent-remote--make :name "far" :client client))
         (romacs-agent-remote--sources (make-hash-table :test #'equal))
         (romacs-agent-board-source source)
         (romacs-agent-board--words nil)
         (romacs-agent-board--listing nil))
    (puthash "far" source romacs-agent-remote--sources)
    (puthash "one" (romacs-agent-rpc-object "id" "one" "title" "Αθήνα" "key" "working" "cwd" "/foo/")
             (romacs-agent-client-rows client))
    (let ((listing (romacs-agent-board--listing source)))
      (setq romacs-agent-board--words '("Α"))
      (should (eq listing (romacs-agent-board--listing source)))
      (setq romacs-agent-board--words '("parent:one"))
      (should-not (eq listing (romacs-agent-board--listing source))))
    (with-temp-buffer
      (setq-local romacs-agent-log--source source)
      (should (romacs-agent-summary-kept "one" source))
      (romacs-agent-remote-disconnect source)
      (should-not (romacs-agent-summary-kept "one" source))
      (should-not (romacs-agent-summary "one" source)))))

(ert-deftest romacs-agent-remote-validates-question-answers ()
  (require 'romacs-agent-service-commands)
  (dolist (case '(("Claude" (:options ("A" "B") :multi t) ("A" "B" "Other"))
                  ("Codex" (:options ("A" "B")) ("Other"))
                  ("Agy" (:options ("A" "B") :no-other t) ("B"))))
    (pcase-let* ((`(,question ,props ,picks) case)
                 (event (list :questions (list (cons question props))))
                 (chosen (list (cons question picks)))
                 (valid (romacs-agent-remote--answers event chosen)))
      (should (equal (romacs-agent-service--chosen event valid) chosen))
      (should-error (romacs-agent-service--chosen event nil) :type 'user-error)
      (puthash "q2" (gethash "q1" valid) valid)
      (should-error (romacs-agent-service--chosen event valid) :type 'user-error)
      (dolist (invalid (append '((["o9"]) (["o1x"]) (["o1" "o1"]) ([]) ([] " ") ("o1") ([] 4))
                               (unless (plist-get props :multi) '((["o1" "o2"]) (["o1"] "Other")))
                               (when (plist-get props :no-other) '(([] "Other")))))
        (let ((given (romacs-agent-rpc-object "options" (car invalid) "text" (or (cadr invalid) :null))))
          (should-error (romacs-agent-service--chosen event (romacs-agent-rpc-object "q1" given))
                        :type 'user-error))))))

(ert-deftest romacs-agent-remote-reports-setup-failures ()
  (require 'romacs-agent-board)
  (let* ((romacs-agent-remote--sources (make-hash-table :test #'equal))
         (source (romacs-agent-remote--host-source "far" "/unused"))
         (client (romacs-agent-client-connect '("sleep" "10")))
         (fault (romacs-agent-rpc-object "served" [2 0]))
         (server (romacs-agent-rpc-object "init_failure" "broken init"))
         said)
    (unwind-protect
        (cl-letf (((symbol-function 'message)
                   (lambda (fmt &rest args) (when fmt (push (apply #'format fmt args) said)))))
          (setf (romacs-agent-remote-client source) client)
          (romacs-agent-client--receive client (romacs-agent-rpc-error 1 -32013 "unsupported" "Another major version" fault))
          (should-not (romacs-agent-remote-retry source))
          (should (string-search "Another major version" (car said)))
          (should (string-search "[2 0]" (car said)))
          (let ((romacs-agent-board--drawn-source source) opened)
            (cl-letf (((symbol-function 'romacs-agent-remote--hosts) (lambda () '(("other" . "/unused2") ("far" . "/unused"))))
                      ((symbol-function 'romacs-agent--read-ordered) (lambda (&rest _) "far"))
                      ((symbol-function 'romacs-agent-remote--open) (lambda (target) (setq opened target))))
              (should (eq (romacs-agent-board--read-machine) source))
              (should (eq opened source))))
          (setq client (romacs-agent-client--make :server (romacs-agent-rpc-object "server" server)))
          (setf (romacs-agent-remote-client source) client)
          (dolist (generation '("a" "a" "b"))
            (puthash "generation" generation server)
            (romacs-agent-remote--rows-changed client nil nil))
          (should (= (cl-count-if (lambda (text) (string-search "broken init" text)) said) 2)))
      (romacs-agent-remote--cancel-retry source)
      (when (romacs-agent-client-rpc client) (romacs-agent-client-close client)))))

(ert-deftest romacs-agent-remote-queue-reports-place ()
  (dolist (harness '(claude codex agy))
    (let* ((client (romacs-agent-client--make :server (romacs-agent-rpc-object "version" [1 1])))
           (source (romacs-agent-remote--make :client client))
           said)
      (cl-letf (((symbol-function 'romacs-agent-client-live-p) #'always)
                ((symbol-function 'romacs-agent-client-command)
                 (lambda (_ method params reply)
                   (should (equal method "agents/send"))
                   (should (equal "next" (gethash "mode" params)))
                   (funcall reply (romacs-agent-rpc-object "state" "queued" "queued" 3) nil)))
                ((symbol-function 'message)
                 (lambda (fmt &rest args) (when fmt (push (apply #'format fmt args) said)))))
        (with-temp-buffer
          (romacs-agent-log-mode)
          (setq romacs-agent-log--source source
                romacs-agent-log--session (romacs-agent--make :id "far" :harness harness :state 'running)
                romacs-agent-log--end (copy-marker (point-min) t)
                romacs-agent-log--input (point-min-marker))
          (romacs-agent-log--separator t)
          (goto-char (point-max))
          (insert "later")
          (romacs-agent-log-queue)
          (let ((until (+ (float-time) 3)))
            (while (and romacs-agent-log--sending (< (float-time) until))
              (accept-process-output nil 0.01)))
          (should (equal (romacs-agent-log--draft) ""))
          (should (member "Queued, number 3" said)))))))

(ert-deftest romacs-agent-remote-quit-releases-only-the-interrupted-dial ()
  (let* ((romacs-agent-remote--sources (make-hash-table :test #'equal))
         (source (romacs-agent-remote--host-source "far" '(:url "unused")))
         (replacement (list "other"))
         (attempts 0))
    (cl-letf (((symbol-function 'romacs-agent-remote--hosts) (lambda () '(("far" :url "unused"))))
              ((symbol-function 'romacs-agent-service-directory)
               (lambda (_)
                 (when (= (cl-incf attempts) 2) (setf (romacs-agent-remote-dial source) replacement))
                 (signal 'quit nil))))
      (dotimes (_ 2)
        (should (eq (condition-case nil (romacs-agent-remote-source "far") (quit 'quit)) 'quit)))
      (should (eq (romacs-agent-remote-dial source) replacement))
      (should-not (romacs-agent-remote-retry source)))))

(ert-deftest romacs-agent-remote-disconnect-during-directory-check ()
  (let* ((source (romacs-agent-remote--make :place '(:url "unused") :name "far"))
         (romacs-agent-remote--sources (make-hash-table :test #'equal))
         started)
    (puthash "far" source romacs-agent-remote--sources)
    (cl-letf (((symbol-function 'romacs-agent-service-directory)
               (lambda (_) (romacs-agent-remote-disconnect source) "/unused"))
              ((symbol-function 'romacs-agent-remote--relay) (lambda (&rest _) (setq started t))))
      (romacs-agent-remote--open source)
      (should-not started)
      (should-not (romacs-agent-remote-retry source)))))

(ert-deftest romacs-agent-remote-private-fallback ()
  (require 'romacs-agent-service)
  (let* ((process-environment (cons "XDG_RUNTIME_DIR" process-environment))
         (temporary (make-temp-file "agents" t))
         (base (expand-file-name (format "romacs%d" (user-uid)) temporary))
         (middle (expand-file-name "romacs" base))
         (root (expand-file-name "agents/" middle)))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent--runtime-root) (lambda () root)))
          (make-directory base)
          (set-file-modes base #o755)
          (should (equal (romacs-agent-service-socket) (expand-file-name "service/service.sock" root)))
          (dolist (dir (list base middle root)) (should (equal (file-modes dir) #o700)))
          (delete-directory root t)
          (make-symbolic-link temporary (directory-file-name root))
          (should-error (romacs-agent-service-socket))
          (should-error (romacs-agent-remote--socket "box"))
          (should-error (romacs-agent-remote--control-dir)))
      (delete-directory temporary t))))

(ert-deftest romacs-agent-remote-url-waits-for-whole-pages-but-not-indefinitely ()
  (let* ((process (make-pipe-process :name "relay" :noquery t))
         (client (romacs-agent-client--make :revision 1 :rpc (romacs-agent-rpc-make process)))
         (source (romacs-agent-remote--make :client client :place '(:url "unused")))
         (cursor (romacs-agent-rpc-object "seq" 3))
         (draws nil)
         (romacs-agent-client-follow-functions
          (list (lambda (_client _id notice) (when (eq (car notice) 'drawn) (push notice draws)))))
         timer)
    (unwind-protect
        (cl-letf (((symbol-function 'run-at-time)
                   (lambda (seconds _ callback &rest _)
                     (when (equal seconds romacs-agent-remote--answer-within) (setq timer callback))))
                  ((symbol-function 'romacs-agent-rpc-send) #'ignore))
          (romacs-agent-client-follow client "chat" 3 10)
          (romacs-agent-client--receive client (romacs-agent-rpc-result 1 (romacs-agent-rpc-object "cursor" cursor)))
          (romacs-agent-remote--check client source nil)
          (funcall timer) ; The ping queues behind history.
          (dotimes (_ 2) (funcall timer) (should (process-live-p process)))
          (should (= (romacs-agent-client-next client) 3))
          (romacs-agent-client--receive client (romacs-agent-rpc-result 2 (romacs-agent-rpc-object
                                                                           "cursor" cursor "units" [1 2 3])))
          (romacs-agent-client--receive client (romacs-agent-rpc-error 3 -32601 "unknown" "Unknown method"))
          (funcall timer) ; A fresh ping gets its own deadline.
          (should (equal draws '((drawn (1 2 3) nil))))
          (dotimes (_ 2) (funcall timer) (should (process-live-p process)))
          (funcall timer)
          (should-not (process-live-p process)))
      (when (process-live-p process) (delete-process process)))))

(ert-deftest romacs-agent-remote-waits-for-partial-lines-but-not-a-stall ()
  (let* ((process (make-process :name "slow" :command '("cat") :connection-type 'pipe
                                :noquery t :coding 'no-conversion :filter #'ignore))
         (client (romacs-agent-client--make :revision 1 :rpc (romacs-agent-rpc-make process)))
         (source (romacs-agent-remote--make :client client :place '(:ssh "unused")))
         (sent 0) timer closed)
    (unwind-protect
        (cl-letf (((symbol-function 'run-at-time)
                   (lambda (seconds _ callback &rest _)
                     (when (equal seconds romacs-agent-remote--answer-within) (setq timer callback))))
                  ((symbol-function 'romacs-agent-client-close) (lambda (connection) (setq closed connection)))
                  ((symbol-function 'romacs-agent-rpc-send) (lambda (_ _) (cl-incf sent))))
          (romacs-agent-remote--check client source nil)
          (funcall timer)
          (should (= sent 1))
          (dotimes (i 2)
            (process-send-string process "x")
            (let ((until (+ (float-time) 3)))
              (while (and (<= (romacs--proc-get process 'nbytes-read) i) (< (float-time) until))
                (accept-process-output process 0.02)))
            (should (> (romacs--proc-get process 'nbytes-read) i))
            (funcall timer)
            (should-not closed)
            (should (= sent 1)))
          (funcall timer)
          (should (eq closed client)))
      (when (process-live-p process) (delete-process process)))))

(ert-deftest romacs-agent-remote-incomplete-approval ()
  (require 'romacs-agent-service)
  (dolist (harness '(claude codex agy))
    (let* ((session (romacs-agent--make :id "far" :harness harness))
           (input (romacs-agent-rpc-object "command" (make-string 70000 ?x)))
           (event (list :type 'approval :request-id "r" :tool "Bash" :input input))
           (request (romacs-agent-wire-request event))
           (missing (romacs-agent-rpc-object "kind" "question" "handle" (gethash "handle" request) "oversize" t))
           (question (romacs-agent-wire--asked missing)))
      (should (eq input (plist-get (romacs-agent-wire--asked request) :input)))
      (dolist (ask (list (romacs-agent-wire--asked (romacs-agent-service--bounded-request request))
                         (romacs-agent-wire-decode (aref (romacs-agent-service--bounded (list event)) 0))
                         question))
        (with-temp-buffer
          (romacs-agent-log-mode)
          (setq romacs-agent-log--end (copy-marker (point-min) t))
          (romacs-agent-log--ask-block ask)
          (goto-char (point-min))
          (should (search-forward "Incomplete" nil t))
          (should (string-search "Incomplete" (romacs-agent-log--json
                                               (car (get-text-property (point) 'romacs-agent-log-full)))))))
      (cl-letf (((symbol-function 'romacs-agent-remote--command) (lambda (_ _ params) (gethash "decision" params))))
        (should-error (romacs-agent-remote--answer nil session question t nil) :type 'user-error)
        (should (equal "deny" (romacs-agent-remote--answer nil session question nil nil)))))))


(defun romacs-agent-remote-tests--failed-dial (state)
  "Check for a retry and return the message with the relay buffer in STATE."
  (with-temp-buffer
    (insert "  connection refused\n")
    (let* ((relay (make-pipe-process :name "test-relay" :buffer (current-buffer)
                                     :noquery t :sentinel #'ignore))
           (dial (list 'dial))
           (source (romacs-agent-remote--make :name "far" :relay relay :dial dial))
           report)
      (unwind-protect
          (progn
            (pcase state
              ('detached (set-process-buffer relay nil))
              ('killed (kill-buffer (current-buffer))))
            (cl-letf (((symbol-function 'romacs-agent-client-connect) #'ignore)
                      ((symbol-function 'message)
                       (lambda (&rest args) (setq report (apply #'format args)))))
              (romacs-agent-remote--dial source dial 0))
            (should (memq (romacs-agent-remote-retry source) timer-list))
            report)
        (romacs-agent-remote--cancel-retry source)
        (when (process-live-p relay) (delete-process relay))))))

(ert-deftest romacs-agent-remote-retries-with-detached-relay-buffer ()
  (should (equal (romacs-agent-remote-tests--failed-dial 'detached) "No relay to far")))

(ert-deftest romacs-agent-remote-retries-with-killed-relay-buffer ()
  (should (equal (romacs-agent-remote-tests--failed-dial 'killed) "No relay to far")))

(ert-deftest romacs-agent-remote-reports-relay-output-on-retry ()
  (should (equal (romacs-agent-remote-tests--failed-dial 'live) "No relay to far: connection refused")))

(defun romacs-agent-remote-tests--compact-after-switch (from to)
  "Return the chat's progress for /compact after switching FROM to TO."
  (let* ((client (romacs-agent-client--make))
         (source (romacs-agent-remote--make :client client))
         (romacs-agent-remote--source source))
    (cl-flet ((row (harness)
                (romacs-agent-rpc-object "id" "far" "harness" harness "state" "running" "title" "Far"))
              (input (seq text)
                (let* ((events (romacs-agent-wire-unit (list (list :type 'input :text text :seq seq))))
                       (unit (romacs-agent-rpc-object "seq" seq "events" events)))
                  (romacs-agent-remote--followed client "far" (list 'more (list unit))))))
      (with-temp-buffer
        (romacs-agent-log-mode)
        (setq romacs-agent-log--source source
              romacs-agent-log--session (romacs-agent-remote--mirror source (row from))
              romacs-agent-log--end (copy-marker (point-min) t)
              romacs-agent-log--input (point-min-marker))
        (puthash "far" (current-buffer) (romacs-agent-remote-chats source))
        (romacs-agent-log--separator t)
        (input 1 "Hello")
        (romacs-agent-remote--followed client "far" (list 'row (row to)))
        (input 2 "/compact")
        (romacs-agent-composer-slash-doing (current-buffer))))))

(ert-deftest romacs-agent-remote-compact-after-switch-to-claude ()
  (should (equal (romacs-agent-remote-tests--compact-after-switch "codex" "claude")
                 '(working . "compacting context…"))))

(ert-deftest romacs-agent-remote-compact-after-switch-to-codex ()
  (should-not (romacs-agent-remote-tests--compact-after-switch "claude" "codex")))

(ert-deftest romacs-agent-remote-keeps-driver-for-same-harness ()
  (let* ((source (romacs-agent-remote--make))
         (row (romacs-agent-rpc-object "id" "far" "harness" "codex"))
         (session (romacs-agent-remote--mirror source row))
         (driver (romacs-agent--driver session))
         (renamed (romacs-agent-rpc-object "id" "far" "harness" "codex" "title" "Renamed")))
    (should (eq (romacs-agent-remote--mirror source renamed) session))
    (should (eq (romacs-agent-driver session) driver))))

(ert-deftest romacs-agents-remote-switches-open-drawer-back-home ()
  (require 'romacs-agent-board)
  (let ((romacs-agent-board-source romacs-agent-log-local)
        (romacs-agent-remote--source nil)
        (romacs-agent-remote-hosts '(("far" . "/socket")))
        (remote (romacs-agent-remote--make :name "far"))
        (choice "far") shown)
    (cl-letf (((symbol-function 'romacs-agent-machine-here) (lambda () '("here")))
              ((symbol-function 'romacs-agent-remote--hosts) (lambda () romacs-agent-remote-hosts))
              ((symbol-function 'romacs-agent--read-ordered)
               (lambda (_ names &rest _)
                 (should (member "here" names)) (should (member "far" names)) choice))
              ((symbol-function 'romacs-agent-remote-source) (lambda (name) (should (equal name "far")) remote))
              ((symbol-function 'romacs-popup-drawer-p) #'always)
              ((symbol-function 'romacs-popup-dismiss) (lambda (_) (ert-fail "Closed the drawer")))
              ((symbol-function 'romacs-agent-board--show) (lambda () (push romacs-agent-board-source shown))))
      (call-interactively #'romacs-agents-remote)
      (should (eq romacs-agent-remote--source remote))
      (setq choice "here")
      (call-interactively #'romacs-agents-remote)
      (should-not romacs-agent-remote--source)
      (romacs-agents-remote "far")
      (should (equal shown (list remote romacs-agent-log-local remote))))))

(ert-deftest romacs-agent-board-chooses-between-remote-workers-without-approval ()
  (let* ((client (romacs-agent-client--make))
         (source (romacs-agent-remote--make :client client :name "far"))
         (romacs-agent-board-source source)
         (romacs-agent-glyphs nil)
         opened)
    (pcase-dolist (`(,id ,driver ,key ,parent)
                     '(("root" "agy" "working" nil) ("one" "claude" "question" "root")
                       ("two" "codex" "approval" "root")))
      (puthash id (romacs-agent-rpc-object "id" id "harness" driver "key" key "title" id
                                           "cwd" "/work/" "parent" parent "state" "running")
               (romacs-agent-client-rows client)))
    (with-temp-buffer
      (romacs-agent-board-mode)
      (romacs-agent-board--redraw t)
      (should (string-match-p "Needs you[^z-a]*worker: " (buffer-string)))
      (should-error (romacs-agent-board-approve) :type 'user-error)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_ choices &rest _)
                   (should (= (length choices) 2))
                   (car (rassoc "one" choices))))
                ((symbol-function 'romacs-agent-show)
                 (lambda (session _action from) (setq opened (cons (romacs-agent-id session) from)))))
        (call-interactively (key-binding "w"))
        (should (equal (car opened) "one"))
        (should (eq (cdr opened) source))))))

;;; Connections made, lost and made again

(defun romacs-agent-remote-tests--alone (function)
  "Call FUNCTION with no machine, board, hook or timer of the session's.
What it starts goes in timer lists dropped with these bindings, the undo
timer an edit starts too.  No connection that ends is made again."
  (let ((timer-list nil) (timer-idle-list nil)
        (undo-auto-current-boundary-timer nil) (undo-auto--undoably-changed-buffers nil)
        (romacs-agent-ui--children-timer nil) (romacs-agent-ui--children-changed (make-hash-table :test #'eq))
        (romacs-agent-log-mode-hook nil)
        (romacs-agent-remote--sources (make-hash-table :test #'equal))
        (romacs-agent-remote--source nil)
        (romacs-agent-board-source romacs-agent-log-local)
        (romacs-agent--summaries (make-hash-table :test #'equal))
        (romacs-agent-summary--remote (make-hash-table :test #'eq))
        (romacs-agent-client-instance "tests")
        (romacs-agent-client-rows-functions (list #'romacs-agent-remote--rows-changed))
        (romacs-agent-client-session-functions (list #'romacs-agent-client--followed))
        (romacs-agent-client-follow-functions (list #'romacs-agent-remote--followed))
        (romacs-agent-client-ended-functions nil))
    ;; SMELL(test-stub): the session's own board would be drawn, by a timer
    ;; dropped here.
    (cl-letf (((symbol-function 'romacs-agent-board--refresh) #'ignore))
      (funcall function))))

(defun romacs-agent-remote-tests--with-pipes (function)
  "Call FUNCTION with a function that connects a client over a pipe.
Nothing reads what a client sends.  The pipes end with FUNCTION."
  (let ((pipes nil))
    (unwind-protect
        ;; SMELL(test-stub): a pipe is a service that is slow, silent or gone at
        ;; the moment the test says, which no real one can be made to be.
        (cl-letf (((symbol-function 'romacs-agent-client--process)
                   (lambda (&rest _)
                     (car (push (make-pipe-process :name "remote-tests" :buffer nil :noquery t
                                                   :sentinel #'romacs-agent-client--sentinel)
                                pipes))))
                  ((symbol-function 'romacs-agent-rpc-send) #'ignore))
          (funcall function (lambda () (romacs-agent-client-connect "unused"))))
      (dolist (pipe pipes) (when (process-live-p pipe) (delete-process pipe))))))

(defun romacs-agent-remote-tests--chat (source harness)
  "Make the current buffer the chat of SOURCE's HARNESS session \"far\"."
  (romacs-agent-log-mode)
  (setq romacs-agent-log--source source
        romacs-agent-log--session (romacs-agent-remote--mirror
                                   source (romacs-agent-rpc-object "id" "far" "harness" harness "state" "running"))
        romacs-agent-log--end (copy-marker (point-min) t)
        romacs-agent-log--input (point-min-marker))
  (puthash "far" (current-buffer) (romacs-agent-remote-chats source))
  (romacs-agent-log--separator t))

(ert-deftest romacs-agent-remote-outage-is-noted-once ()
  "A chat says once that its machine is gone, however often it is tried.
Drawn again, it says the next loss.  A service that refuses this version
is quoted."
  (dolist (harness '("claude" "codex" "agy"))
    (romacs-agent-remote-tests--alone
     (lambda ()
       (romacs-agent-remote-tests--with-pipes
        (lambda (connect)
          (let ((source (romacs-agent-remote--host-source "far" "/unused")))
            (cl-flet ((dial () (let ((client (funcall connect))) (romacs-agent-remote--connected source client) client))
                      (said (text) (how-many (regexp-quote text) (point-min) (point-max))))
              (with-temp-buffer
                (romacs-agent-remote-tests--chat source harness)
                (ert-info (harness)
                  ;; Each ends before its service answers.
                  (dotimes (_ 3) (romacs-agent-client-close (dial)))
                  (should (= (said "connection ended") 1))
                  (let ((client (dial)))
                    (romacs-agent-remote--followed client "far" '(drawn nil nil))
                    (should (= (said "connection ended") 0))
                    (romacs-agent-client-close client))
                  (should (= (said "connection ended") 1))
                  (dotimes (_ 2)
                    (romacs-agent-client--receive
                     (dial) (romacs-agent-rpc-error 1 -32013 "unsupported" "Another major version")))
                  (should (= (said "Another major version") 1))
                  (should (= (said "connection ended") 1))))))))))))

;; A removed worktree's buffer may be current when a retry comes due.

(defun romacs-agent-remote-tests--from-a-deleted-directory (place function)
  "Open a machine at PLACE while the current directory is deleted.
Call FUNCTION with its source.  The relay and ssh are programs that wait,
so nothing listens on the relay's socket."
  (let* ((root (make-temp-file "remote-tests-" t)) (gone (expand-file-name "gone/" root))
         (waits (expand-file-name "waits" root)) (name (file-name-nondirectory root))
         (source (romacs-agent-remote--make :name name :place place))
         (romacs-agent-remote-ssh waits) (romacs-agent-remote-relay waits))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent-service-directory) (lambda (_) root)))
          (with-temp-file waits (insert "#!/bin/sh\nexec sleep 30\n"))
          (set-file-modes waits #o700)
          (make-directory gone)
          (with-temp-buffer
            (setq default-directory gone)
            (delete-directory gone)
            (romacs-agent-remote--open source)
            (ert-info ((format "%S" place)) (funcall function source))))
      (romacs-agent-remote-disconnect source)
      ;; Each ends the process that writes to it.
      (dolist (format '(" *romacs-agent ssh %s*" " *romacs-relay %s*"))
        (when-let* ((buffer (get-buffer (format format name)))) (kill-buffer buffer)))
      (delete-directory root t))))

(ert-deftest romacs-agent-remote-connects-from-a-deleted-directory ()
  "Neither ssh nor a relay needs the current buffer's directory."
  (romacs-agent-remote-tests--alone
   (lambda ()
     (romacs-agent-remote-tests--from-a-deleted-directory
      '(:ssh "box")
      (lambda (source)
        (should-not (romacs-agent-remote-retry source))
        (should (romacs-agent-client-live-p (romacs-agent-remote-client source)))
        (should-not (romacs-agent-remote-dial source))))
     (setq timer-list nil)
     (romacs-agent-remote-tests--from-a-deleted-directory
      '(:url "wss://box/agents")
      (lambda (source)
        (should-not (romacs-agent-remote-retry source))
        (should (process-live-p (romacs-agent-remote-relay source)))
        ;; Its attempt outlives the call, tried again until the relay listens.
        (let ((dial (romacs-agent-remote-dial source)))
          (should (equal (file-name-extension (car dial)) "sock"))
          (dotimes (_ 2)
            (should (equal (mapcar #'timer--function timer-list) '(romacs-agent-remote--dial)))
            (let ((timer (car timer-list)))
              (should (eq (cadr (timer--args timer)) dial))
              (cancel-timer timer)
              (apply (timer--function timer) (timer--args timer)))
            (should (eq (romacs-agent-remote-dial source) dial)))
          (should-not (romacs-agent-remote-retry source))))))))

;; Which connection is current, and when the next is made.

(ert-deftest romacs-agent-remote-a-new-place-ends-the-old-connection ()
  "A machine named at another place leaves no client, relay, attempt or
retry of the old one, and the old client's end starts none."
  (romacs-agent-remote-tests--alone
   (lambda ()
     (romacs-agent-remote-tests--with-pipes
      (lambda (connect)
        (let* ((romacs-agent-client-ended-functions (list #'romacs-agent-remote--ended))
               (old (romacs-agent-remote--host-source "far" "/old"))
               (client (funcall connect))
               (relay (make-pipe-process :name "remote-tests relay" :buffer nil :noquery t)))
          (unwind-protect
              (progn
                (setf (romacs-agent-remote-relay old) relay (romacs-agent-remote-dial old) (list nil))
                (romacs-agent-remote--connected old client)
                (romacs-agent-remote--again old)
                (should (memq (romacs-agent-remote-retry old) timer-list))
                (should (eq (romacs-agent-remote--host-source "far" "/old") old))
                (should (romacs-agent-client-live-p client))
                (let ((new (romacs-agent-remote--host-source "far" "/new")))
                  (should (equal (hash-table-values romacs-agent-remote--sources) (list new)))
                  (should (equal (romacs-agent-remote-place new) "/new")))
                (should-not (romacs-agent-client-live-p client))
                (should-not (process-live-p relay))
                (should-not (romacs-agent-remote-dial old))
                (should-not (memq (romacs-agent-remote-retry old) timer-list)))
            (when (process-live-p relay) (delete-process relay)))))))))

(defun romacs-agent-remote-tests--list (client whole)
  "Welcome CLIENT and answer its watch with part of a list, or with it WHOLE."
  (romacs-agent-client--receive
   client (romacs-agent-rpc-result 1 (romacs-agent-rpc-object "server" (romacs-agent-rpc-object "generation" "g"))))
  (let ((watch (romacs-agent-client-next client)) (row (romacs-agent-rpc-object "id" "far")))
    (romacs-agent-client--receive
     client (romacs-agent-rpc-result watch (romacs-agent-rpc-object "rows" (vector row) "more" "rest")))
    (when whole
      (romacs-agent-client--receive
       client (romacs-agent-rpc-result (1+ watch) (romacs-agent-rpc-object "rows" [] "revision" 1))))
    (should (romacs-agent-client-answered-p client))
    (should (eq whole (and (romacs-agent-client-revision client) t)))))

(ert-deftest romacs-agent-remote-retries-wait-longer-until-a-whole-list ()
  "Each connection lost doubles the wait for the next, up to a bound.
Only one that gave its whole list has the next made soon again."
  (romacs-agent-remote-tests--alone
   (lambda ()
     (romacs-agent-remote-tests--with-pipes
      (lambda (connect)
        (let ((source (romacs-agent-remote--host-source "far" "/unused"))
              (romacs-agent-client-ended-functions (list #'romacs-agent-remote--ended))
              (delays nil))
          (cl-flet ((lose (&optional answer)
                      (let ((client (funcall connect)))
                        (romacs-agent-remote--connected source client)
                        (when answer (romacs-agent-remote-tests--list client (eq answer 'whole)))
                        (romacs-agent-client-close client))))
            (cl-letf (((symbol-function 'run-at-time)
                       (lambda (seconds &rest _)
                         (unless (eql seconds romacs-agent-remote--answer-within) (push (float seconds) delays))
                         (timer-create))))
              (dotimes (_ 9) (lose))
              (should (equal (reverse delays) '(0.25 0.5 1.0 2.0 4.0 8.0 16.0 30.0 30.0)))
              (setq delays nil)
              (mapc #'lose '(part whole nil part nil))
              (should (equal (reverse delays) '(30.0 0.25 0.5 1.0 2.0)))))))))))

(ert-deftest romacs-agent-remote-a-stale-attempt-closes-its-client ()
  "An attempt another replaced while it connected leaves the machine to it.
Both reach the relay's one socket, so their tokens are alike, not the same."
  (romacs-agent-remote-tests--alone
   (lambda ()
     (romacs-agent-remote-tests--with-pipes
      (lambda (_)
        (let ((source (romacs-agent-remote--host-source "far" '(:url "wss://far/agents")))
              (relay (make-pipe-process :name "remote-tests relay" :buffer nil :noquery t))
              (connect (symbol-function 'romacs-agent-client--process))
              (calls 0) stale current)
          (setf (romacs-agent-remote-relay source) relay)
          (unwind-protect
              (cl-letf (((symbol-function 'romacs-agent-service-directory) (lambda (_) "/unused/"))
                        ;; SMELL(test-stub): only a connection that waits lets another
                        ;; attempt in, and a local socket's does not wait on demand.
                        ((symbol-function 'romacs-agent-client--process)
                         (lambda (&rest _)
                           (pcase (cl-incf calls)
                             (1 (romacs-agent-remote--open source)
                                (setq current (romacs-agent-remote-dial source)
                                      stale (funcall connect)))
                             (2 (signal 'file-error '("Not listening yet")))
                             (_ (funcall connect))))))
                (romacs-agent-remote--open source)
                (should (= calls 2))
                (should-not (process-live-p stale))
                (should-not (romacs-agent-remote-client source))
                (should current)
                (should (eq (romacs-agent-remote-dial source) current))
                ;; The current one's next try, the only timer, connects.
                (should (equal (mapcar #'timer--function timer-list) '(romacs-agent-remote--dial)))
                (apply #'romacs-agent-remote--dial (timer--args (car timer-list)))
                (should (romacs-agent-client-live-p (romacs-agent-remote-client source)))
                (should-not (romacs-agent-remote-dial source)))
            (when (process-live-p relay) (delete-process relay)))))))))

(ert-deftest romacs-agent-remote-summary-direct-parity-and-lazy-mirror ()
  "Remote summaries match mirror-derived summaries field-for-field without
eagerly allocating a `romacs-agent' mirror on the board/summary path."
  (romacs-agent-remote-tests--alone
   (lambda ()
     (let* ((client (romacs-agent-client--make :revision 1))
            (source (romacs-agent-remote--make :name "far" :client client))
            (other (romacs-agent-remote--make :name "ref" :client client))
            (cases
             (list
              (romacs-agent-rpc-object
               "id" "r-claude" "title" "Build feature" "cwd" "/work/app"
               "project" "/work/app" "parent" "lead-1" "harness" "claude"
               "provider" "claude-work" "model" "claude-opus-4-6" "effort" "high"
               "state" "running" "key" "working" "pending" 0 "queued" 2
               "activity" "Edit" "objective" "Ship W3B-1" "reply" "Working on it."
               "turn_start" 100.5 "input_seq" 4 "done_seq" 3 "seen_seq" 3
               "settled_seq" :null "failed" :false "last_time" 120.25
               "cost" 0.42 "context_used" 12000 "context_window" 200000
               "workers" :null "children" 0)
              (romacs-agent-rpc-object
               "id" "r-codex" "title" "Failed run" "cwd" "/work/api"
               "project" "/work/api" "parent" :null "harness" "codex"
               "provider" "codex" "model" "gpt-5" "effort" "medium"
               "state" "idle" "key" "failed" "pending" 0 "queued" 0
               "activity" :null "objective" :null "reply" "Exited with error"
               "turn_start" :null "input_seq" 2 "done_seq" 2 "seen_seq" 1
               "settled_seq" :null "failed" t "last_time" 99.0
               "cost" 0.15 "context_used" 4000 "context_window" 128000
               "workers" :null "children" 0)
              (romacs-agent-rpc-object
               "id" "r-agy" "title" "Ask user" "cwd" "/work/ui"
               "project" "/work/ui" "parent" :null "harness" "agy"
               "provider" "agy" "model" "gemini-3" "effort" :null
               "state" "waiting-approval" "key" "question" "pending" 1 "queued" 0
               "activity" :null "objective" "Confirm plan" "reply" :null
               "turn_start" 50.0 "input_seq" 1 "done_seq" 0 "seen_seq" :null
               "settled_seq" :null "failed" :false "last_time" 55.0
               "cost" :null "context_used" :null "context_window" :null
               "workers" :null "children" 0))))
       (dolist (row cases)
         (puthash (gethash "id" row) row (romacs-agent-client-rows client)))
       ;; Listing all summaries must not allocate any mirror in SOURCE.
       (let ((listed (romacs-agent-summary nil source)))
         (should (= (length listed) 3))
         (should (= (hash-table-count (romacs-agent-remote-sessions source)) 0)))
       ;; Exact field-for-field parity with mirror-derived summary for each row.
       (dolist (row cases)
         (let* ((id (gethash "id" row))
                (direct (romacs-agent-summary id source))
                (mirror (romacs-agent-remote--mirror other row))
                (via-mirror (romacs-agent-summary--of other mirror nil)))
           (should (equal direct via-mirror))))
       (should (= (hash-table-count (romacs-agent-remote-sessions source)) 0))
       ;; Lazy mirror creation + pending approvals keep parity under both policies.
       (let* ((row (nth 2 cases))
              (id (gethash "id" row))
              (mirror (romacs-agent-board-source-live source id))
              (reqs (make-hash-table :test #'equal)))
         (should (eq mirror (gethash id (romacs-agent-remote-sessions source))))
         (puthash "h1" (romacs-agent-rpc-object "handle" "h1" "kind" "approval" "tool" "Bash") reqs)
         (romacs-agent-remote--waits source id reqs)
         (dolist (policy '(ask allow))
           (let ((romacs-agent-approval-policy policy))
             (let ((direct (romacs-agent-summary id source))
                   (via-mirror (romacs-agent-summary--of source mirror nil)))
               (should (equal direct via-mirror))
               (should (= (romacs-agent-summary-waiting-count direct) 1))
               (should (= (romacs-agent-summary-user-wait-count direct)
                          (if (eq policy 'allow) 0 1))))))
         ;; Pre-flush subagents on an existing mirror fall back to mirror summary.
         (let* ((sub-row (romacs-agent-rpc-object
                          "id" "r-sub" "title" "With subagent" "cwd" "/work/sub"
                          "parent" "lead-1" "harness" "claude" "provider" "claude-work"
                          "model" "claude-opus-4-6" "state" "idle" "key" "waiting"
                          "reply" "Waiting on worker" "done_seq" 1 "last_time" (float-time)))
                (_ (puthash "r-sub" sub-row (romacs-agent-client-rows client)))
                (sub-mirror (romacs-agent-board-source-live source "r-sub"))
                (subagents (make-hash-table :test #'equal)))
           (puthash "t1" (list :tool "t1" :state "running" :subagent t :task t :time (float-time)) subagents)
           (setf (romacs-agent-subagents sub-mirror) subagents)
           (romacs-agent-summary-forget-ids source '("r-sub"))
           (let ((got (romacs-agent-summary "r-sub" source))
                 (via-mirror (romacs-agent-summary--of source sub-mirror nil)))
             (should-not (romacs-agent-crew sub-mirror))
             (should-not (romacs-agent-children-summary sub-mirror))
             (should (equal got via-mirror))
             (should (eq (romacs-agent-summary-state got) 'running))
             (should-not (romacs-agent-summary-reply got)))))))))

;;; romacs-agent-remote-tests.el ends here
