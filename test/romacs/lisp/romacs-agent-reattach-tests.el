;;; romacs-agent-reattach-tests.el --- A session whose attachment ended while its supervisor runs -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'cl-lib)
(require 'romacs-mcp)

;; Loading romacs-agent installs romacs-agent-tools: the endpoint's
;; registrations are left as they were.
(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent)
  (require 'romacs-agent-claude))

(defmacro romacs-agent-reattach-tests--with (&rest body)
  "BODY with `session', detached, its supervisor's socket a file under
`root'; `scheduled' collects each reattach's delay, `attached' each
attach."
  (declare (indent 0))
  `(let* ((root (make-temp-file "romacs-reattach-" t))
          (romacs-agent--sessions (make-hash-table :test #'equal))
          (session (romacs-agent--make :id "aaaaaaaa-0000-4000-8000-000000000000" :harness 'claude :title "lane"
                                       :state 'detached :dir (expand-file-name "s" root)
                                       :host-socket (expand-file-name "host.sock" root)))
          (scheduled nil) (attached nil))
     (make-directory (romacs-agent-dir session))
     (write-region "" nil (romacs-agent-host-socket session))
     (puthash (romacs-agent-id session) session romacs-agent--sessions)
     (cl-letf (((symbol-function 'run-at-time)
                (lambda (delay _repeat function &rest args)
                  (when (eq function #'romacs-agent--reattach) (push delay scheduled))))
               ((symbol-function 'romacs-agent--attach) (lambda (s &rest _) (push s attached) nil)))
       (unwind-protect (progn ,@body) (delete-directory root t)))))

(ert-deftest romacs-agent-reattach-when-the-attachment-ends ()
  (romacs-agent-reattach-tests--with
    (let ((process (make-process :name "romacs-reattach-fixture" :command '("cat") :noquery t)))
      (process-put process 'romacs-agent session)
      (setf (romacs-agent-state session) 'idle (romacs-agent-connection session) process)
      (delete-process process)
      (romacs-agent--sentinel process "deleted")
      (should (eq (romacs-agent-state session) 'detached))
      (should (equal scheduled '(1)))
      ;; Its time come: attached again.
      (romacs-agent--reattach session)
      (should (equal attached (list session))))))

(ert-deftest romacs-agent-reattach-is-no-longer-detached ()
  (romacs-agent-reattach-tests--with
    (let* ((process (make-process :name "romacs-reattach-fixture" :command '("cat") :noquery t))
           (caught-up nil)
           (romacs-agent-caught-up-functions
            (list (lambda (s)
                    (when (and (eq s session) (romacs-agent-caught-up s))
                      (push (romacs-agent-state s) caught-up))))))
      (unwind-protect
          (progn
            (process-put process 'romacs-agent session)
            (setf (romacs-agent-connection session) process)
            (puthash session 3 romacs-agent--reattaching)
            (cl-letf (((symbol-function 'romacs-agent--kept) #'ignore)
                      ((symbol-function 'romacs-agent--allow-tool-calls) #'ignore)
                      ((symbol-function 'romacs-agent--step) #'ignore))
              (romacs-agent--filter process '("{\"attached\":2}"))
              (should (eq (romacs-agent-state session) 'idle))
              (should (= (gethash session romacs-agent--reattaching 0) 0))
              ;; Its last prompt's turn not done: running.
              (setf (romacs-agent-state session) 'detached (romacs-agent-input-seq session) 9)
              (romacs-agent--filter process '("{\"attached\":3}"))
              (should (eq (romacs-agent-state session) 'running))
              ;; A question it asked still waits for the user.
              (puthash "q1" t (romacs-agent-approvals session))
              (setf (romacs-agent-state session) 'detached)
              (let ((events nil))
                (let ((romacs-agent-event-functions (list (lambda (_s e) (push (plist-get e :text) events)))))
                  (romacs-agent--filter process '("{\"attached\":4}")))
                (should (eq (romacs-agent-state session) 'waiting-approval))
                ;; Its views and its parent's rows are told.
                (should (member "attached" events))
                (should (equal caught-up '(waiting-approval running idle))))))
        (delete-process process)))))

(ert-deftest romacs-agent-reattach-backs-off-and-stops ()
  (romacs-agent-reattach-tests--with
    (dotimes (_ (1+ (length romacs-agent--reattach-delays)))
      (romacs-agent--reattach-later session))
    (should (equal (reverse scheduled) romacs-agent--reattach-delays))
    ;; Cancelled once its look was scheduled: no attach when it comes.
    (setf (romacs-agent-cancelled session) t)
    (romacs-agent--reattach session)
    (should-not attached)
    (setf (romacs-agent-cancelled session) nil)
    ;; Nothing to look for: no socket, its journal ended, or cancelled.
    (setq scheduled nil)
    (remhash session romacs-agent--reattaching)
    (setf (romacs-agent-state session) 'ended)
    (romacs-agent--reattach-later session)
    (setf (romacs-agent-state session) 'detached (romacs-agent-cancelled session) t)
    (romacs-agent--reattach-later session)
    (setf (romacs-agent-cancelled session) nil)
    (delete-file (romacs-agent-host-socket session))
    (romacs-agent--reattach-later session)
    (should-not scheduled)))

(ert-deftest romacs-agent-reattach-a-record-of-an-earlier-definition ()
  ;; A record an earlier definition made (a live load since), shorter than
  ;; this one's: looking for its supervisor again reads nothing past it.
  (romacs-agent-reattach-tests--with
    (let* ((fields (cl-subseq (vconcat (cl-loop for i below (length session) collect (aref session i))) 0
                              (- (length session) 2)))
           (short (apply #'record (append fields nil))))
      (romacs-agent--reattach-later short)
      (should (= (gethash short romacs-agent--reattaching 0) 1))
      (should (equal scheduled (list (car romacs-agent--reattach-delays)))))))

(ert-deftest romacs-agent-reattach-on-restore ()
  (romacs-agent-reattach-tests--with
    (let ((process-environment (cons (concat "XDG_STATE_HOME=" root "/state") process-environment)))
      (cl-letf (((symbol-function 'romacs-agent--endpoint) #'ignore)
                ((symbol-function 'romacs-agent--sweep) #'ignore))
        (puthash session 5 romacs-agent--reattaching)
        (romacs-agent-restore)
        (should (equal attached (list session)))
        (should (= (gethash session romacs-agent--reattaching 0) 0))))))

(ert-deftest romacs-agent-reattach-never-a-second-attachment ()
  (let* ((root (make-temp-file "romacs-attach-" t))
         (session (romacs-agent--make :id "bbbbbbbb-0000-4000-8000-000000000000" :harness 'claude :state 'idle
                                      :dir root :host-socket (expand-file-name "host.sock" root)))
         (first (make-process :name "romacs-attach-first" :command '("cat") :noquery t :connection-type 'pipe))
         (connected 0))
    (unwind-protect
        (cl-letf (((symbol-function 'make-network-process)
                   (lambda (&rest _) (cl-incf connected)
                     (make-process :name "romacs-attach-second" :command '("cat") :noquery t :connection-type 'pipe))))
          (setf (romacs-agent-connection session) first)
          ;; Attached already: the same attachment, no second one to orphan it.
          (should (eq (romacs-agent--attach session 0) first))
          (should (= connected 0))
          ;; Taken over: the first is let go.
          (let ((second (romacs-agent--attach session 0 t)))
            (should (= connected 1))
            (should (eq (romacs-agent-connection session) second))
            (should-not (process-live-p first))
            (delete-process second)))
      (when (process-live-p first) (delete-process first))
      (delete-directory root t))))

(ert-deftest romacs-agent-reattach-a-relay-brings-its-session-back ()
  (romacs-agent-reattach-tests--with
    (let ((peer (make-process :name "romacs-relay-fixture" :command '("cat") :noquery t :connection-type 'pipe))
          (romacs-mcp--peers nil))
      (unwind-protect
          (progn
            (push peer romacs-mcp--peers)
            (funcall (gethash "romacs/hello" romacs-mcp-methods) peer
                     (romacs-mcp--object "session" (romacs-agent-id session) "relay" "r1"))
            ;; The session's own peer, and its session attached for its next try.
            (should (process-get peer 'romacs-mcp-owned))
            (should (equal attached (list session))))
        (delete-process peer)))))

(ert-deftest romacs-agent-reattach-a-relay-with-no-supervisor-stays ()
  (romacs-agent-reattach-tests--with
    (let ((peer (make-process :name "romacs-relay-fixture" :command '("cat") :noquery t :connection-type 'pipe))
          (romacs-mcp--peers nil) (closing 0))
      (unwind-protect
          (cl-letf (((symbol-function 'run-at-time) (lambda (&rest _) (cl-incf closing))))
            (push peer romacs-mcp--peers)
            ;; No supervisor listens: nothing to attach, and no other editor
            ;; can; the relay is kept, not sent to come back for ever.
            (delete-file (romacs-agent-host-socket session))
            (funcall (gethash "romacs/hello" romacs-mcp-methods) peer
                     (romacs-mcp--object "session" (romacs-agent-id session) "relay" "r1"))
            (should (= closing 0))
            (should-not attached)
            ;; One listens (attach returns its connection): turned away until attached here.
            (write-region "" nil (romacs-agent-host-socket session))
            (cl-letf (((symbol-function 'romacs-agent--attach) (lambda (s &rest _) (push s attached) peer)))
              (funcall (gethash "romacs/hello" romacs-mcp-methods) peer
                       (romacs-mcp--object "session" (romacs-agent-id session) "relay" "r2")))
            (should (= closing 1)))
        (delete-process peer)))))

(ert-deftest romacs-agent-reattach-relays-do-not-fill-the-endpoint ()
  (let* ((romacs-mcp--listener 'listener) (romacs-mcp--peers nil) (closed nil) (fixtures nil))
    (cl-letf (((symbol-function 'romacs-mcp--close) (lambda (p) (push p closed))))
      (unwind-protect
          (progn
            (dotimes (_ romacs-mcp--peer-limit)
              (let ((p (make-process :name "romacs-owned" :command '("cat") :noquery t :connection-type 'pipe)))
                (push p fixtures) (romacs-mcp-own-peer p) (push p romacs-mcp--peers)))
            ;; As many relays as the limit: an anonymous client still gets in.
            (let ((client (make-process :name "romacs-client" :command '("cat") :noquery t :connection-type 'pipe)))
              (push client fixtures)
              (romacs-mcp--accept 'listener client nil)
              (should (memq client romacs-mcp--peers))
              (should-not closed))
            ;; Anonymous peers alone are bounded.
            (dotimes (_ (1- romacs-mcp--peer-limit))
              (let ((p (make-process :name "romacs-anon" :command '("cat") :noquery t :connection-type 'pipe)))
                (push p fixtures) (push p romacs-mcp--peers)))
            (let ((one-more (make-process :name "romacs-anon" :command '("cat") :noquery t :connection-type 'pipe)))
              (push one-more fixtures)
              (romacs-mcp--accept 'listener one-more nil)
              (should (equal closed (list one-more)))))
        (mapc #'delete-process fixtures)))))

(provide 'romacs-agent-reattach-tests)
;; 2026-11-21: a restart's replays, hundreds of megabytes, were handled
;; in one go each, inside whatever read their output: 81 s without a key.
(ert-deftest romacs-agent-reattach-a-replay-is-handled-a-turn-at-a-time ()
  ;; A supervisor's records are handled `romacs-agent--drain-turn' seconds
  ;; at a time, the rest from a timer, in the order sent, lines come in
  ;; between after them; the attachment's end waits for them all.
  (let* ((clock 0.0) (handled nil) (due nil)
         (romacs-agent--sessions (make-hash-table :test #'equal))
         (session (romacs-agent--make :id "bbbbbbbb-0000-4000-8000-000000000000" :harness 'claude
                                      :state 'running :dir "/nonexistent/b" :host-socket "/nonexistent/b.sock"))
         (process (make-pipe-process :name "romacs-drain-fixture" :noquery t))
         (lines (lambda (from to) (mapcar (lambda (seq) (format "{\"seq\":%d}" seq)) (number-sequence from to)))))
    (process-put process 'romacs-agent session)
    (setf (romacs-agent-connection session) process)
    (unwind-protect
        (cl-letf (((symbol-function 'float-time) (lambda (&optional _) clock))
                  ((symbol-function 'run-at-time)
                   (lambda (_time _repeat function &rest args) (setq due (append due (list (cons function args)))) 'timer))
                  ((symbol-function 'romacs-agent--record)
                   (lambda (_session record)
                     ;; Each record costs a hundredth of a second.
                     (setq clock (+ clock 0.01))
                     (push (cons (gethash "seq" record) (romacs-agent-state session)) handled)))
                  ((symbol-function 'romacs-agent--raise) #'ignore)
                  ((symbol-function 'romacs-agent--drop-relays) #'ignore))
          (romacs-agent--filter process (funcall lines 1 10))
          (should (= (length handled) 3))
          (should (= (length due) 1))
          ;; Its turn's slice taken: what comes waits for the timer.
          (romacs-agent--filter process (funcall lines 11 12))
          (should (= (length handled) 3))
          (should (= (length due) 1))
          (delete-process process)
          (romacs-agent--sentinel process "deleted\n")
          (should (eq (romacs-agent-connection session) process))
          (while due (let ((timer (pop due))) (apply (car timer) (cdr timer))))
          (should (equal (mapcar #'car (reverse handled)) (number-sequence 1 12)))
          (should-not (memq 'detached (mapcar #'cdr handled)))
          (should-not (romacs-agent-connection session))
          (should (eq (romacs-agent-state session) 'detached)))
      (delete-process process))))

;; 2026-11-21: a 16 MB record's line end was found in 57 ms, past the
;; turn's 25 ms: each slice ended before its first line, and the drain set
;; itself again, for ever.
(ert-deftest romacs-agent-reattach-a-slice-handles-a-line-however-late ()
  ;; Each slice's clock is past its turn before its first line; the slice
  ;; still handles one, so the replay goes on.
  (let* ((clock 0.0) (handled nil) (due nil) (turns 0)
         (romacs-agent--sessions (make-hash-table :test #'equal))
         (session (romacs-agent--make :id "cccccccc-0000-4000-8000-000000000000" :harness 'claude
                                      :state 'running :dir "/nonexistent/c" :host-socket "/nonexistent/c.sock"))
         (process (make-pipe-process :name "romacs-drain-slow-search" :noquery t))
         (late (lambda (&optional _) (setq clock (+ clock (* 2 romacs-agent--drain-turn))))))
    (process-put process 'romacs-agent session)
    (process-put process 'romacs-agent-kept t)
    (setf (romacs-agent-connection session) process)
    (unwind-protect
        (cl-letf (((symbol-function 'float-time) late)
                  ((symbol-function 'run-at-time)
                   (lambda (_time _repeat function &rest args) (setq due (append due (list (cons function args)))) 'timer))
                  ((symbol-function 'romacs-agent--record)
                   (lambda (_session record) (push (gethash "seq" record) handled)))
                  ((symbol-function 'romacs-agent--raise) #'ignore))
          (romacs-agent--filter process '("{\"seq\":1}" "{\"seq\":2}"))
          (should (equal handled '(1)))
          (while (and due (< (cl-incf turns) 10))
            (let ((timer (pop due))) (apply (car timer) (cdr timer))))
          (should (equal (reverse handled) '(1 2))))
      (delete-process process))))

(ert-deftest romacs-agent-reattach-a-quit-in-a-record-leaves-the-rest-going ()
  ;; A handler that exits nonlocally (a quit) ends its slice: the records
  ;; after it go on from the timer, in order.
  (let* ((handled nil) (due nil) (quit t)
         (romacs-agent--sessions (make-hash-table :test #'equal))
         (session (romacs-agent--make :id "cccccccc-0000-4000-8000-000000000000" :harness 'claude
                                      :state 'running :dir "/nonexistent/c" :host-socket "/nonexistent/c.sock"))
         (process (make-pipe-process :name "romacs-drain-quit" :noquery t)))
    (process-put process 'romacs-agent session)
    (setf (romacs-agent-connection session) process)
    (unwind-protect
        (cl-letf (((symbol-function 'run-at-time)
                   (lambda (_time _repeat function &rest args) (setq due (append due (list (cons function args)))) 'timer))
                  ((symbol-function 'romacs-agent--record)
                   (lambda (_session record)
                     (push (gethash "seq" record) handled)
                     (when (and quit (= (gethash "seq" record) 2)) (setq quit nil) (throw 'quit nil)))))
          (catch 'quit (romacs-agent--filter process '("{\"seq\":1}" "{\"seq\":2}" "{\"seq\":3}")))
          (should (equal handled '(2 1)))
          (should (= (length due) 1))
          (while due (let ((timer (pop due))) (apply (car timer) (cdr timer))))
          (should (equal (reverse handled) '(1 2 3))))
      (delete-process process))))

(require 'romacs-agent-test-attached)
(require 'romacs-agent-test-stored)

(ert-deftest romacs-agent-reattach-write-during-catch-up-is-new ()
  (dolist (harness '(claude codex agy))
    (let* ((s (romacs-agent-test-attach (romacs-agent--make :id (romacs-agent--uuid) :state 'idle :harness harness) t))
           (host (romacs-agent-connection s)) sent)
      (unwind-protect
          (progn
            (process-put host 'host-run "same")
            (process-put host 'ring-host t)
            (process-put host 'last-request 0)
            (cl-letf (((symbol-function 'process-send-string)
                       (lambda (_ line) (push (json-parse-string (gethash "journal" (json-parse-string line))) sent))))
              (romacs-agent-send s "from a catch-up hook")
              (romacs-agent--advance s 'attached)
              (should (= (length sent) 1))
              (should-not (romacs-agent-queue s))
              (should (gethash s romacs-agent--unconfirmed))
              (romacs-agent--confirm-input s (car sent))
              (should-not (gethash s romacs-agent--unconfirmed))))
        (delete-process host)))))

(ert-deftest romacs-agent-queue-awaits-host-echo ()
  (dolist (harness '(claude codex agy))
    (dolist (outcome '(lost replay uncertain journal-lost journal-damaged))
      (romacs-agent-test-with-store
        (let* ((id (romacs-agent--uuid))
               (dir (expand-file-name id (romacs-agent--state-root)))
               (s (romacs-agent-test-attach (romacs-agent--make :id id :dir dir :state 'idle :harness harness) t))
               (old (romacs-agent-connection s))
               (journal (memq outcome '(journal-lost journal-damaged)))
               (sent nil) (warnings nil)
               (romacs-agent-event-functions (list (lambda (_ event) (when (plist-get event :unsure) (push event warnings))))))
          (make-directory dir t)
          (process-put old 'romacs-agent s)
          (if journal
              (write-region (if (eq outcome 'journal-damaged) "torn\n" "") nil
                            (expand-file-name "journal.jsonl" dir) nil 'silent)
            (process-put old 'ring-host t))
          (process-put old 'host-run "same")
          (setf (romacs-agent-brief s) "Carry this over")
          (cl-letf (((symbol-function 'romacs-agent--read-status) (lambda (_) (romacs-mcp--object "hostRun" "same")))
                    ((symbol-function 'romacs-agent--kept) #'ignore)
                    ((symbol-function 'romacs-agent--fold-now) #'ignore)
                    ((symbol-function 'process-send-string)
                     (lambda (_ line)
                       (when-let* ((input (gethash "journal" (json-parse-string line))))
                         (push (json-parse-string input) sent)))))
            (romacs-agent-send s "stay" nil nil nil nil t)
            (should (= (length sent) 1))
            (should (equal (mapcar #'car (romacs-agent-store-queued id)) '("stay")))
            (romacs-agent-test-attach s t)
            (setf (romacs-agent-caught-up s) nil (romacs-agent-state s) 'detached)
            (let ((new (romacs-agent-connection s)))
              (process-put new 'romacs-agent s)
              (when (eq outcome 'replay)
                (romacs-agent--record s (romacs-mcp--object "seq" 1 "in" (car sent))))
              (romacs-agent--supervisor-attached
               s new (if journal (romacs-mcp--object "attached" 1)
                       (romacs-mcp--object "ring" t "seq" (if (eq outcome 'lost) 0 1)
                                           "state" "idle" "lastRequest" (if (eq outcome 'lost) 0 1))))
              (should (= (length sent) (if (memq outcome '(lost journal-lost)) 2 1)))
              (should (eq (gethash "romacsBrief" (car sent)) t))
              (should (eq (and warnings t) (and (memq outcome '(uncertain journal-damaged)) t)))
              (if warnings (should (romacs-agent-store-queued id))
                (romacs-agent--record s (romacs-mcp--object "seq" 2 "in" (car sent)))
                (should-not (romacs-agent-store-queued id)))
              (delete-process new))
            (delete-process old)))))))

(ert-deftest romacs-agent-queue-group-echo-once ()
  (dolist (fast '(nil t))
    (let* ((s (romacs-agent-test-attach (romacs-agent--make :id (romacs-agent--uuid) :state 'running :harness 'claude) t))
           (delivered nil) (echo nil))
      (process-put (romacs-agent-connection s) 'romacs-agent s)
      (dolist (id '("a" "b"))
        (romacs-agent--admit s (romacs-agent-item id :kind 'next :messages (list (romacs-agent-make-message id "parent" '(:session "p")))
                                                   :delivered (lambda () (push id delivered)))))
      (setf (romacs-agent-state s) 'idle)
      (cl-letf (((symbol-function 'process-send-string)
                 (lambda (_ line)
                   (setq echo (romacs-mcp--object "seq" 1 "in" (json-parse-string (gethash "journal" (json-parse-string line)))))
                   (when fast (romacs-agent--record s echo))))
                ((symbol-function 'romacs-agent--fold-now) #'ignore))
        (romacs-agent--dispatch s)
        (unless fast (should-not delivered))
        (should (= 1 (length (gethash "romacsJoined" (gethash "in" echo)))))
        (dotimes (_ 2) (romacs-agent--record s echo))
        (should (equal delivered '("b" "a"))))
      (delete-process (romacs-agent-connection s)))))

(ert-deftest romacs-agent-reattach-retries-only-an-owed-hook ()
  (dolist (outcome '(failed lost echoed))
    (romacs-agent-reattach-tests--with
      (romacs-agent-test-attach session t)
      (setf (romacs-agent-state session) 'running
            (romacs-agent-driver-state session)
            (list :initialized t :ready t :owed (list (list :hook "h" (romacs-mcp--object)))))
      (let ((writes nil))
        (cl-letf (((symbol-function 'romacs-agent--line)
                   (lambda (_ object &optional _journal)
                     (should (equal "h" (romacs-agent-startup-pending session)))
                     (if (eq outcome 'failed) (error "closed") (push object writes)))))
          (if (eq outcome 'failed)
              (progn (should-error (romacs-agent--step session))
                     (should-not (romacs-agent-startup-pending session)))
            (romacs-agent--step session)
            (setf (romacs-agent-caught-up session) nil)
            (when (eq outcome 'echoed)
              (romacs-agent--record session (romacs-mcp--object "seq" 1 "in" (car writes))))
            (setf (romacs-agent-caught-up session) t)
            (romacs-agent--advance session 'attached)
            (should (= (length writes) (if (eq outcome 'lost) 2 1)))))
        (delete-process (romacs-agent-connection session))))))

(ert-deftest romacs-agent-reattach-releases-lost-answers ()
  (dolist (harness '(claude codex agy))
    (dolist (policy '(ask allow))
      (romacs-agent-reattach-tests--with
        (romacs-agent-test-attach session t)
        (setf (romacs-agent-harness session) harness (romacs-agent-state session) 'waiting-approval)
        (let ((romacs-agent-approval-policy policy)
              (old (romacs-agent-connection session))
              (answers nil))
          (puthash "a" (pcase harness
                         ('claude (romacs-mcp--object))
                         ('codex (list "a" "item/commandExecution/requestApproval" (romacs-mcp--object)))
                         ('agy (list "a" "session/request_permission" (romacs-mcp--object))))
                   (romacs-agent-approvals session))
          (cl-letf (((symbol-function 'romacs-agent--note) #'ignore)
                    ((symbol-function 'romacs-agent--kept) #'ignore)
                    ((symbol-function 'romacs-agent--line) (lambda (_ object &rest _) (push object answers)))
                    (romacs-agent--advance-function nil))
            (romacs-agent-respond session "a" t nil 'user)
            (should-error (romacs-agent-respond session "a" t) :type 'user-error)
            (romacs-agent-test-attach session t)
            (setf (romacs-agent-caught-up session) nil)
            (romacs-agent--supervisor-attached session (romacs-agent-connection session)
                                               (romacs-mcp--object "ring" t "state" "ask" "seq" 0))
            (when (eq policy 'ask) (romacs-agent-respond session "a" t nil 'user))
            (should (= (length answers) 2))
            (should-error (romacs-agent-respond session "a" t) :type 'user-error))
          (delete-process old)
          (delete-process (romacs-agent-connection session)))))))
(ert-deftest romacs-agent-reattach-preserves-confirmed-or-unproven-answers ()
  (dolist (outcome '(echo gap concurrent))
    (romacs-agent-reattach-tests--with
      (romacs-agent-test-attach session t)
      (let ((romacs-agent-approval-policy 'allow)
            (old (romacs-agent-connection session))
            (romacs-agent--advance-function nil) (answers nil))
        (puthash "a" (romacs-mcp--object) (romacs-agent-approvals session))
        (cl-letf (((symbol-function 'romacs-agent--kept) #'ignore)
                  ((symbol-function 'romacs-agent--note) #'ignore)
                  ((symbol-function 'romacs-agent--line) (lambda (_ object &rest _) (push object answers))))
          (unless (eq outcome 'concurrent) (romacs-agent-respond session "a" t))
          (romacs-agent-test-attach session t)
          (setf (romacs-agent-caught-up session) nil)
          (when (eq outcome 'concurrent) (romacs-agent-respond session "a" t))
          (when (eq outcome 'echo)
            (romacs-agent--record session (romacs-mcp--object "seq" 1 "in" (car answers)))
            (should-not (gethash "a" (romacs-agent-approvals session))))
          (romacs-agent--supervisor-attached session (romacs-agent-connection session)
                                            (romacs-mcp--object "ring" t "state" "ask"
                                                                "seq" (if (eq outcome 'concurrent) 0 1)))
          (should (= (length answers) 1)))
        (delete-process old)
        (delete-process (romacs-agent-connection session))))))

(ert-deftest romacs-agent-reattach-reports-storage-controls ()
  (dolist (harness '(claude codex agy))
    (dolist (notes '(nil t))
      (romacs-agent-reattach-tests--with
        (setf (romacs-agent-harness session) harness)
        (let ((process (make-pipe-process :name "storage-control" :noquery t))
              (seen nil))
          (process-put process 'notes-only notes)
          (unwind-protect
              (let ((romacs-agent-event-functions (list (lambda (_ event) (push event seen)))))
                (dolist (kind '("gap" "failing"))
                  (romacs-agent--apply-attachment-record session process (romacs-mcp--object "storage" kind))
                  (should (eq (plist-get (car seen) :type) 'error))
                  (should (string-search (romacs-agent-dir session) (plist-get (pop seen) :text)))
                  (should-not (process-get process 'romacs-agent-kept))
                  (should-not (romacs-agent-caught-up session))
                  (should (zerop (romacs-agent-seq session)))))
            (delete-process process)))))))

(ert-deftest romacs-agent-reattach-damaged-journal-allows-explicit-resolution ()
  (dolist (action '(resend discard))
    (romacs-agent-test-with-store
      (let* ((id (romacs-agent--uuid))
             (dir (expand-file-name id (romacs-agent--state-root)))
             (s (romacs-agent--make :id id :dir dir :state 'ended :harness 'agy))
             (text "missing\nsecond line"))
        (make-directory dir t)
        (write-region "torn\n{\"seq\":3,\"in\":{\"romacsQueued\":\"sent\"}}\n"
                      nil (expand-file-name "journal.jsonl" dir) nil 'silent)
        (romacs-agent-store-queued-put id (romacs-agent-item "already" :id "sent" :position 1))
        (romacs-agent-store-queued-put id (romacs-agent-item text :id "missing" :position 2))
        (romacs-agent--restore-queue s nil)
        (should-not (romacs-agent-queue s))
        (should (equal (mapcar #'car (romacs-agent-store-queued id)) (list text)))
        (should (equal (mapcar #'car (romacs-agent-unconfirmed-messages s)) (list text)))
        (romacs-agent-resolve-queued s "missing" action)
        (should (equal (mapcar #'car (romacs-agent-queue s)) (and (eq action 'resend) (list text))))
        (should-not (romacs-agent-unconfirmed-messages s))
        (should-error (romacs-agent-resolve-queued s "missing" action) :type 'user-error)))))

(ert-deftest romacs-agent-reattach-resolves-only-proven-ring-deliveries ()
  (dolist (harness '(claude codex agy))
    (dolist (action '(resend discard))
      (romacs-agent-test-with-store
        (let* ((id (romacs-agent--uuid))
               (dir (expand-file-name id (romacs-agent--state-root)))
               (s (romacs-agent--make :id id :dir dir :state 'ended :harness harness))
               (text "maybe\nkeep all of this"))
          (make-directory dir t)
          (write-region "{\"seq\":3,\"in\":{\"romacsQueued\":\"sent\"}}\n"
                        nil (expand-file-name "journal.jsonl" dir) nil 'silent)
          (romacs-agent-store-queued-put id (romacs-agent-item "already" :id "sent" :position 1 :held 'sending))
          (romacs-agent-store-queued-put id (romacs-agent-item text :id "maybe" :position 2 :held 'sending))
          (romacs-agent--restore-queue s nil)
          (should-not (romacs-agent-queue s))
          (should (equal (mapcar #'car (romacs-agent-store-queued id)) (list text)))
          (should (equal (mapcar #'car (romacs-agent-unconfirmed-messages s)) (list text)))
          (romacs-agent-resolve-queued s "maybe" action)
          (should (equal (mapcar #'car (romacs-agent-queue s)) (and (eq action 'resend) (list text))))
          (should-not (romacs-agent-unconfirmed-messages s))
          (should-error (romacs-agent-resolve-queued s "maybe" action) :type 'user-error))))))

(ert-deftest romacs-agent-reattach-starting-interrupt-goes-first ()
  (dolist (harness '(claude codex agy))
    (romacs-agent-test-with-store
      (let* ((id (romacs-agent--uuid))
             (dir (expand-file-name id (romacs-agent--state-root)))
             (s (romacs-agent--make :id id :dir dir :state 'starting :harness harness
                                    :host-socket (expand-file-name "host.sock" dir))))
        (make-directory dir t)
        (romacs-agent--enqueue s (romacs-agent-item "waiting" :kind 'next))
        (should-not (romacs-agent--submit-run s '(:kind interrupt :text "first") (romacs-agent--uuid)))
        (should (equal (mapcar #'car (romacs-agent-queue s)) '("first" "waiting")))
        (should (eq (romacs-agent-item-kind (car (romacs-agent-queue s))) 'next))
        (should (romacs-agent-item-front (car (romacs-agent-queue s))))))))

;;; romacs-agent-reattach-tests.el ends here
