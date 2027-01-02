;;; romacs-mcp-deferred-tests.el --- The states of a deferred MCP request  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The table and a search of every order of events drive the core with
;; plain values.  The last tests run romacs-mcp-peer.el over a real peer
;; and real timers.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-mcp-deferred)
(require 'romacs-mcp)

;;;; The table

(ert-deftest romacs-mcp-deferred-every-phase-and-event ()
  "Each event in each phase, those that change nothing too."
  (let ((moves '((poll    (idle :running poll))
                 (wake    (:running :again))
                 (empty   (:running idle) (:again :running poll))
                 (answer  (:running :retired cleanup send) (:again :retired cleanup send))
                 (leave   (:running idle) (:again idle))
                 (retire  (idle :retired cleanup) (:running :retired cleanup) (:again :retired cleanup)))))
    (pcase-dolist (`(,event . ,rows) moves)
      (dolist (phase '(idle :running :again :retired))
        (ert-info ((format "%s in %s" event phase))
          (should (equal (romacs-mcp-deferred--next phase event) (cdr (assq phase rows)))))))))

(ert-deftest romacs-mcp-deferred-times-only-idle-requests ()
  "A request in its poll or retired needs no clock and no alarm."
  (cl-flet ((entry (slot deadline) (list nil 1 slot nil deadline nil)))
    (pcase-dolist (`(,entries ,timing)
                   `((() (nil))
                     ((,(entry #'ignore nil)) (t))
                     ;; A call admitted without DEADLINE and CLEANUP.
                     (((nil 1 ignore nil)) (t))
                     ((,(entry #'ignore 130) ,(entry #'ignore 107) ,(entry #'ignore 120)) (nil . 7))
                     ((,(entry #'ignore 40)) (nil . 0))
                     ((,(entry #'ignore nil) ,(entry #'ignore 107)) (t . 7))
                     (,(cl-loop for phase in '(:running :again :retired)
                                collect (entry phase nil) collect (entry phase 101))
                      (nil))))
      (should (equal (romacs-mcp-deferred--timing entries 100) timing)))))

(ert-deftest romacs-mcp-deferred-each-pass-asks-its-own-requests ()
  "The clock asks those without a deadline, a wake those with one."
  (pcase-dolist (`(,which ,clocked ,woken) '((clock t nil) (woken nil t) (nil t t)))
    (should (eq clocked (romacs-mcp-deferred--due-p which nil)))
    (should (eq woken (romacs-mcp-deferred--due-p which 107)))))

;;;; Every order of events

;; A state is two requests, one clocked and one with a deadline, each
;; (PHASE DEADLINE OWED SENT CLEANED): OWED is whether a wake that came in
;; its poll has yet to be answered by another.  A turn is in the poll of a
;; request while its phase is :running or :again.

(defconst romacs-mcp-deferred-tests--start '((idle nil nil 0 0) (idle 107 nil 0 0)))

(defun romacs-mcp-deferred-tests--step (request event)
  "Return REQUEST after EVENT, or nil when that breaks a promise."
  (pcase-let* ((`(,phase ,deadline ,owed ,sent ,cleaned) request)
               (`(,next . ,effects) (romacs-mcp-deferred--next phase event))
               (next (or next phase))
               (sent (+ sent (cl-count 'send effects)))
               (cleaned (+ cleaned (cl-count 'cleanup effects)))
               (polls (memq 'poll effects)))
    (and (<= sent 1)
         ;; Retired and released are one thing, and no answer goes before it.
         (= cleaned (if (eq next :retired) 1 0))
         (<= sent cleaned)
         ;; Retired is for good, and never asked again.
         (or (not (eq phase :retired)) (and (eq next :retired) (null effects)))
         ;; An empty poll is asked again exactly when a wake came in it.
         (or (not (eq event 'empty)) (eq phase :retired) (eq (and polls t) owed))
         (list next deadline
               (and (not polls) (memq next '(:running :again)) (or owed (eq event 'wake)))
               sent cleaned))))

(defun romacs-mcp-deferred-tests--events (request)
  "The events that can meet REQUEST: a pass, its poll's end or a withdrawal."
  (pcase-let ((`(,phase ,deadline . ,_) request))
    (append '(retire)
            (pcase phase
              ('idle '(poll leave))
              ;; A poll outlives the withdrawal of its request.
              (:retired '(empty answer leave wake))
              (_ (append '(empty answer leave) (and deadline '(wake))))))))

(defun romacs-mcp-deferred-tests--timed-p (state)
  "Whether STATE's timing serves each idle request and nothing else."
  (pcase-let* ((`((,clocked . ,_) (,woken ,deadline . ,_)) state)
               (entries (cl-loop for (phase at) in state
                                 collect (list nil 1 (if (eq phase 'idle) #'ignore phase) nil at nil))))
    (equal (romacs-mcp-deferred--timing entries 100)
           (cons (eq clocked 'idle) (and (eq woken 'idle) (- deadline 100))))))

(defun romacs-mcp-deferred-tests--successors (state)
  "Each (EVENT INDEX STATE) one event on one request of STATE leads to."
  (cl-loop for request in state for index from 0 nconc
           (cl-loop for event in (romacs-mcp-deferred-tests--events request)
                    for next = (romacs-mcp-deferred-tests--step request event)
                    collect (list event index
                                  (and next (cl-loop for other in state for i from 0
                                                     collect (if (= i index) next other)))))))

(ert-deftest romacs-mcp-deferred-no-order-of-events-breaks-a-promise ()
  "Search each state that polls, wakes, answers and withdrawals can reach."
  (let ((seen (make-hash-table :test #'equal))
        (frontier (list (list romacs-mcp-deferred-tests--start))))
    (puthash romacs-mcp-deferred-tests--start t seen)
    (while frontier
      (pcase-let ((`(,state . ,path) (pop frontier)))
        (ert-info ((format "after %S: %S" (reverse path) state))
          (should (romacs-mcp-deferred-tests--timed-p state))
          (pcase-dolist (`(,event ,index ,next) (romacs-mcp-deferred-tests--successors state))
            (ert-info ((format "then %s on request %d" event index))
              (should next)
              (unless (gethash next seen)
                (puthash next t seen)
                (should (< (hash-table-count seen) 500))
                (push (cons next (cons (list event index) path)) frontier)))))))
    ;; The search went everywhere: each request answered, withdrawn and asked again.
    (dolist (phase '(idle :running :again :retired))
      (should (cl-loop for state being the hash-keys of seen thereis (eq phase (car (nth 1 state))))))
    (should (cl-loop for state being the hash-keys of seen
                     thereis (equal (mapcar (lambda (request) (nth 3 request)) state) '(1 1))))))

;;;; The peer's side

(defun romacs-mcp-deferred-tests--with (function)
  "Call FUNCTION with a live peer and no other deferred request or timer.
What it starts goes in timer lists of its own, dropped with its bindings:
nothing in it waits, so no timer of the session comes due meanwhile.
The peer has no buffer: its end would be written there, an edit that
starts the session's undo timer in those lists."
  (let* ((timer-list nil) (timer-idle-list nil)
         (peer (make-pipe-process :name "deferred" :buffer nil :noquery t))
         (romacs-mcp--peers (list peer)) (romacs-mcp--active nil) (romacs-mcp--queue nil)
         (romacs-mcp--subscriptions nil) (romacs-mcp-peer-close-functions nil)
         (romacs-mcp--queued (make-hash-table :test #'equal))
         (romacs-mcp--deferred nil) (romacs-mcp--deferred-index (make-hash-table :test #'equal))
         (romacs-mcp--deferred-timer nil) (romacs-mcp--deferred-alarm nil)
         (romacs-mcp--deferred-woken nil) (romacs-mcp--polling nil))
    (unwind-protect (funcall function peer)
      (when (process-live-p peer) (delete-process peer)))))

(defun romacs-mcp-deferred-tests--defer (peer id poll deadline &optional cleanup)
  "Defer PEER's request ID with POLL, DEADLINE and CLEANUP."
  (romacs-mcp--defer-request (list :peer peer :generation romacs-mcp--generation :cancelled nil
                                   :message (romacs-mcp--object "id" id))
                             id poll nil deadline cleanup))

(defun romacs-mcp-deferred-tests--wakes ()
  "The timers of the passes due at once."
  (cl-remove romacs-mcp--deferred-alarm
             (cl-remove 'romacs-mcp--poll-woken timer-list :key #'timer--function :test-not #'eq)))

(defun romacs-mcp-deferred-tests--fire (timer)
  "Run TIMER as the command loop does, off its list first."
  (cancel-timer timer)
  (apply (timer--function timer) (timer--args timer)))

(defun romacs-mcp-deferred-tests--session ()
  "What these tests could disturb in the session that runs them."
  (list (copy-sequence timer-list) (copy-sequence timer-idle-list)
        romacs-mcp--deferred-timer romacs-mcp--deferred-alarm undo-auto-current-boundary-timer
        (process-list) (buffer-list)
        (when-let* ((buffer (get-buffer "deferred")))
          (with-current-buffer buffer
            (list (buffer-string) (buffer-modified-p) (buffer-modified-tick))))))

(defun romacs-mcp-deferred-tests--session-buffer (modified)
  "Return a new buffer with undo, named as the peer, MODIFIED or not."
  (with-current-buffer (generate-new-buffer "deferred")
    ;; This edit is not to start the undo timer.
    (buffer-disable-undo)
    (insert "notes")
    (buffer-enable-undo)
    (set-buffer-modified-p modified)
    (current-buffer)))

(defun romacs-mcp-deferred-tests--use-fixture ()
  "Defer, wake and poll in the fixture, and leave requests and a wake in it."
  (romacs-mcp-deferred-tests--with
   (lambda (peer)
     (romacs-mcp-deferred-tests--defer peer 1 #'ignore nil)
     (romacs-mcp-deferred-tests--defer peer 2 #'ignore (+ (float-time) 600))
     (romacs-mcp-deferred-wake)
     (mapc #'romacs-mcp-deferred-tests--fire (romacs-mcp-deferred-tests--wakes))
     (romacs-mcp-deferred-wake))))

(ert-deftest romacs-mcp-deferred-tests-leave-the-session-its-timers ()
  "In a session with deferred requests of its own, the fixture changes no
timer and no buffer, whether an undo boundary is due there or not."
  (pcase-dolist (`(,buffer ,undo-due) '((nil nil) (nil t) (saved nil) (saved t) (edited nil) (edited t)))
    (let* ((noninteractive nil)
           (clock (run-at-time 600 600 #'romacs-mcp--poll-clocked))
           (alarm (run-at-time 600 nil #'romacs-mcp--poll-woken))
           (idle (run-with-idle-timer 600 nil #'romacs-mcp--poll-woken))
           (undo (and undo-due (run-at-time 600 nil #'ignore)))
           (romacs-mcp--deferred-timer clock) (romacs-mcp--deferred-alarm alarm)
           (undo-auto-current-boundary-timer undo)
           (own (and buffer (romacs-mcp-deferred-tests--session-buffer (eq buffer 'edited))))
           (before (romacs-mcp-deferred-tests--session)))
      (unwind-protect
          (ert-info ((format "buffer %s, undo timer %s" buffer undo-due))
            (romacs-mcp-deferred-tests--use-fixture)
            (should (equal before (romacs-mcp-deferred-tests--session))))
        (mapc #'cancel-timer (delq nil (list clock alarm idle undo)))
        (when own (kill-buffer own))))))

(ert-deftest romacs-mcp-deferred-a-wake-in-a-woken-pass-gets-its-own ()
  "A poll that wakes the others is not lost to the pass it runs in: a
request that pass already asked is asked again."
  (romacs-mcp-deferred-tests--with
   (lambda (peer)
     (let ((later (+ (float-time) 600)) (asked nil) (ready nil))
       ;; The earlier poll needs the wake sent by the later one.
       (romacs-mcp-deferred-tests--defer peer 2 (lambda () (push 2 asked) (and ready '("done"))) later)
       (romacs-mcp-deferred-tests--defer
        peer 1 (lambda () (push 1 asked)
                 (unless ready (setq ready t) (romacs-mcp-deferred-wake) (romacs-mcp-deferred-wake)) nil)
        later)
       (cl-letf (((symbol-function 'process-send-string) #'ignore))
         (romacs-mcp-deferred-wake)
         (should (= 1 (length (romacs-mcp-deferred-tests--wakes))))
         (romacs-mcp-deferred-tests--fire (car (romacs-mcp-deferred-tests--wakes)))
         (should (equal asked '(1 2)))
         (should (= 1 (length (romacs-mcp-deferred-tests--wakes))))
         (romacs-mcp-deferred-tests--fire (car (romacs-mcp-deferred-tests--wakes)))
         (should (equal asked '(1 2 1 2)))
         (should-not (romacs-mcp-deferred-tests--wakes))
         (should (equal (mapcar #'cadr romacs-mcp--deferred) '(1))))))))

(ert-deftest romacs-mcp-deferred-existing-entries-keep-their-reply-format ()
  "Wake a poll admitted before reload, then cancel it or read its reply."
  (dolist (mode '(legacy modern cancel))
    (romacs-mcp-deferred-tests--with
     (lambda (peer)
       (let* ((request (list :peer peer :generation romacs-mcp--generation :cancelled nil
                             :message (romacs-mcp--object "id" 7)))
              (later (+ (float-time) 600))
              (polls 0) cleaned sent entry
              (poll (lambda ()
                      (if (= (cl-incf polls) 1)
                          (progn (romacs-mcp-deferred-retime later)
                                 (romacs-mcp--poll-woken)
                                 nil)
                        (when (eq mode 'cancel) (romacs-mcp--cancel peer 7))
                        '("done")))))
         ;; Keep the old list and observe it through cleanup, before the sweep.
         (setq entry (list request 7 poll (eq mode 'modern) nil
                           (lambda () (push (copy-sequence entry) cleaned))))
         (push entry romacs-mcp--deferred)
         (puthash (cons peer 7) entry romacs-mcp--deferred-index)
         (cl-letf (((symbol-function 'process-send-string) (lambda (_ wire) (push wire sent))))
           (romacs-mcp--poll-clocked))
         (should (= polls 2))
         (should (equal cleaned (list (list request 7 :retired (eq mode 'modern) later nil))))
         (should-not romacs-mcp--deferred)
         (should-not (gethash (cons peer 7) romacs-mcp--deferred-index))
         (if (eq mode 'cancel)
             (progn (should (plist-get request :cancelled)) (should-not sent))
           (should (= 1 (length sent)))
           (let* ((reply (json-parse-string (car sent)))
                  (result (gethash "result" reply)))
             (should (= 7 (gethash "id" reply)))
             (should (equal "done" (gethash "text" (aref (gethash "content" result) 0))))
             (should (equal (gethash "resultType" result) (and (eq mode 'modern) "complete"))))))))))

(ert-deftest romacs-mcp-deferred-withdrawn-and-closed-cleans-up-once ()
  "A request withdrawn in its poll, whose peer then closes, is released
once and never answered, whatever its poll returns."
  (dolist (deadline (list nil (+ (float-time) 600)))
    (romacs-mcp-deferred-tests--with
     (lambda (peer)
       (let ((cleaned 0) (polls 0) (withdrawn nil) (finished nil) (sent nil))
         (cl-letf (((symbol-function 'process-send-string) (lambda (_ wire) (push wire sent))))
           (romacs-mcp-deferred-tests--defer
            peer 1 (lambda ()
                     (cl-incf polls)
                     (setq romacs-mcp-deferred-finish-function (lambda (ok) (push ok finished)))
                     (romacs-mcp--withdraw peer 9 1)
                     ;; An error here would only be the poll's answer.
                     (push cleaned withdrawn)
                     (romacs-mcp--close peer)
                     '("late"))
            deadline (lambda () (cl-incf cleaned) (romacs-mcp--close peer)))
           (romacs-mcp--poll-deferred)
           (romacs-mcp--poll-deferred))
         (should (equal (list cleaned polls withdrawn finished) '(1 1 (1) (nil))))
         (should-not (cl-some (lambda (wire) (string-search "late" wire)) sent))
         (should-not (or romacs-mcp--deferred romacs-mcp--deferred-timer romacs-mcp--deferred-alarm))
         (should (= 0 (hash-table-count romacs-mcp--deferred-index))))))))

(ert-deftest romacs-mcp-deferred-a-pass-leaves-a-parked-poll-to-its-turn ()
  "A pass that meets a clocked request in its poll neither asks it again
nor releases it, even when its peer is gone; the next pass does."
  (romacs-mcp-deferred-tests--with
   (lambda (peer)
     (let ((cleaned 0) (polls 0) (during nil))
       (romacs-mcp-deferred-tests--defer
        peer 1 (lambda ()
                 (when (= 1 (cl-incf polls))
                   (delete-process peer)
                   ;; Another turn has no binding of this one.
                   (let ((romacs-mcp--polling nil)) (romacs-mcp--poll-deferred))
                   (setq during (list polls cleaned)))
                 nil)
        nil (lambda () (cl-incf cleaned)))
       (romacs-mcp--poll-clocked)
       (should (equal during '(1 0)))
       (should (= polls 1))
       (romacs-mcp--poll-clocked)
       (should (equal (list polls cleaned romacs-mcp--deferred) '(1 1 nil)))))))

(ert-deftest romacs-mcp-deferred-a-thrown-poll-is-asked-again ()
  "A poll left by a throw (`abort-recursive-edit') goes back to its
request, which is then released, answered and finished in that order."
  (romacs-mcp-deferred-tests--with
   (lambda (peer)
     (let ((trace nil))
       (cl-letf (((symbol-function 'process-send-string) (lambda (&rest _) (push 'send trace))))
         (romacs-mcp-deferred-tests--defer
          peer 1 (lambda ()
                   (setq romacs-mcp-deferred-finish-function (lambda (ok) (push (list 'finish ok) trace)))
                   (if trace '("done") (throw 'left nil)))
          nil (lambda () (push 'cleanup trace)))
         (catch 'left (romacs-mcp--poll-clocked))
         (should (equal trace '((finish nil))))
         (romacs-mcp--poll-clocked)
         (should (equal (reverse trace) '((finish nil) cleanup send (finish t)))))))))

(ert-deftest romacs-mcp-deferred-a-thrown-poll-rearms-the-alarm ()
  "A throw out of a one-shot alarm leaves a live alarm for both requests."
  (romacs-mcp-deferred-tests--with
   (lambda (peer)
     (let ((later (+ (float-time) 600)) (asked nil))
       (romacs-mcp-deferred-tests--defer
        peer 2 (lambda () (push 2 asked) (when (null (cdr asked)) (throw 'left t)) nil) later)
       (romacs-mcp-deferred-tests--defer peer 1 (lambda () (push 1 asked) nil) later)
       (should (catch 'left (romacs-mcp-deferred-tests--fire romacs-mcp--deferred-alarm)))
       (should (equal asked '(2)))
       (should (memq romacs-mcp--deferred-alarm timer-list))
       (romacs-mcp-deferred-tests--fire romacs-mcp--deferred-alarm)
       (should (equal (reverse asked) '(2 2 1)))))))

(ert-deftest romacs-mcp-deferred-a-reused-id-withdraws-the-newer ()
  "Answering the older of two requests with one ID leaves the newer
withdrawable."
  (romacs-mcp-deferred-tests--with
   (lambda (peer)
     (let ((cleaned nil))
       (cl-letf (((symbol-function 'process-send-string) #'ignore))
         (romacs-mcp-deferred-tests--defer peer 1 (lambda () '("done")) nil (lambda () (push 'older cleaned)))
         (romacs-mcp-deferred-tests--defer peer 1 #'ignore nil (lambda () (push 'newer cleaned)))
         (romacs-mcp--poll-clocked)
         (should (equal cleaned '(older)))
         (romacs-mcp--withdraw peer 9 1)
         (should (equal cleaned '(newer older))))))))

(ert-deftest romacs-mcp-deferred-parked-poll-leaves-an-alarm ()
  "A fired one-shot must not strand an older settling request during a read."
  (romacs-mcp-deferred-tests--with
   (lambda (peer)
     (let (during asked)
       (romacs-mcp-deferred-tests--defer peer 1 (lambda () (push 1 asked) nil) (+ (float-time) 0.1))
       (romacs-mcp-deferred-tests--defer
        peer 2 (lambda ()
                 (push 2 asked)
                 (when (memq romacs-mcp--deferred-alarm timer-list)
                   (romacs-mcp-deferred-tests--fire romacs-mcp--deferred-alarm)
                   (setq during (copy-sequence asked)))
                 '("done"))
        (float-time))
       (cl-letf (((symbol-function 'process-send-string) #'ignore))
         (romacs-mcp-deferred-tests--fire romacs-mcp--deferred-alarm))
       (should (equal during '(1 2 1)))))))

;;;; Deferred callback and process combinators

(ert-deftest romacs-mcp-defer-callback-settles-once-and-wakes ()
  "First resolve or reject wins, wakes a deadline request, and runs cleanup once."
  (romacs-mcp-deferred-tests--with
   (lambda (peer)
     (let ((cleaned 0) (sent nil) resolve reject)
       (pcase-let ((`(,_ ,poll ,deadline ,cleanup)
                    (romacs-mcp-defer-callback
                     60 (lambda (ok err) (setq resolve ok reject err))
                     (lambda () (cl-incf cleaned)))))
         (romacs-mcp-deferred-tests--defer peer 1 poll deadline cleanup)
         (should-not (romacs-mcp-deferred-tests--wakes))
         (funcall resolve "first")
         (funcall resolve "second")
         (funcall reject "late-error")
         (should (= 1 (length (romacs-mcp-deferred-tests--wakes))))
         (cl-letf (((symbol-function 'process-send-string) (lambda (_ wire) (push wire sent))))
           (romacs-mcp-deferred-tests--fire (car (romacs-mcp-deferred-tests--wakes))))
         (should (= cleaned 1))
         (should (= 1 (length sent)))
         (let* ((reply (json-parse-string (car sent)))
                (content (gethash "content" (gethash "result" reply))))
           (should (equal "first" (gethash "text" (aref content 0))))))))))

(ert-deftest romacs-mcp-defer-callback-cancel-timeout-and-start-error ()
  "Cancel, timeout and start failure each run cleanup once and drop late callbacks."
  ;; Cancel while pending.
  (romacs-mcp-deferred-tests--with
   (lambda (peer)
     (let ((cleaned 0) resolve)
       (pcase-let ((`(,_ ,poll ,deadline ,cleanup)
                    (romacs-mcp-defer-callback
                     60 (lambda (ok _err) (setq resolve ok))
                     (lambda () (cl-incf cleaned)))))
         (romacs-mcp-deferred-tests--defer peer 1 poll deadline cleanup)
         (romacs-mcp--cancel peer 1)
         (should (= cleaned 1))
         (funcall resolve "too-late")
         (should-not (romacs-mcp-deferred-tests--wakes))
         (should (= cleaned 1))))))
  ;; Timeout expires before callback.
  (romacs-mcp-deferred-tests--with
   (lambda (peer)
     (let ((cleaned 0) (sent nil) resolve)
       (pcase-let ((`(,_ ,poll ,deadline ,cleanup)
                    (romacs-mcp-defer-callback
                     0 (lambda (ok _err) (setq resolve ok))
                     (lambda () (cl-incf cleaned)))))
         (romacs-mcp-deferred-tests--defer peer 2 poll deadline cleanup)
         (cl-letf (((symbol-function 'process-send-string) (lambda (_ wire) (push wire sent))))
           (romacs-mcp-deferred-tests--fire romacs-mcp--deferred-alarm))
         (should (= cleaned 1))
         (funcall resolve "after-timeout")
         (should (= cleaned 1))
         (let* ((reply (json-parse-string (car sent)))
                (result (gethash "result" reply)))
           (should (eq t (gethash "isError" result)))
           (should (string-match-p "Timed out" (gethash "text" (aref (gethash "content" result) 0)))))))))
  ;; Start failure runs cleanup and re-signals.
  (let ((cleaned 0))
    (should-error
     (romacs-mcp-defer-callback nil (lambda (_ _) (user-error "boom"))
                                (lambda () (cl-incf cleaned)))
     :type 'user-error)
    (should (= cleaned 1))))

(ert-deftest romacs-mcp-defer-process-kills-on-cancel-and-silences-sentinel ()
  "Cancelling a deferred subprocess kills it without invoking its sentinel."
  (romacs-mcp-deferred-tests--with
   (lambda (peer)
     (let ((cleaned 0) (sentinel-ran nil) proc)
       (pcase-let ((`(,_ ,poll ,deadline ,cleanup)
                    (romacs-mcp-defer-process
                     60
                     (lambda (resolve _reject)
                       (setq proc (make-process
                                   :name "defer-cancel-test" :buffer nil
                                   :command '("sleep" "30")
                                   :connection-type 'pipe :noquery t
                                   :sentinel (lambda (p _e)
                                               (unless (process-live-p p)
                                                 (setq sentinel-ran t)
                                                 (funcall resolve "unexpected"))))))
                     (lambda () (cl-incf cleaned)))))
         (should (process-live-p proc))
         (romacs-mcp-deferred-tests--defer peer 1 poll deadline cleanup)
         (romacs-mcp--cancel peer 1)
         (should-not (process-live-p proc))
         (should-not sentinel-ran)
         (should (= cleaned 1)))))))

(ert-deftest romacs-mcp-defer-callback-synchronous-settle-wakes-immediately ()
  "Settling synchronously inside START schedules an immediate alarm, not TIMEOUT."
  (dolist (mode '(resolve reject))
    (romacs-mcp-deferred-tests--with
     (lambda (peer)
       (let ((cleaned 0) (sent nil))
         (pcase-let ((`(,_ ,poll ,deadline ,cleanup)
                      (romacs-mcp-defer-callback
                       60
                       (lambda (ok err)
                         (if (eq mode 'resolve) (funcall ok "sync-ok") (funcall err "sync-err")))
                       (lambda () (cl-incf cleaned)))))
           (should (eql deadline 0))
           (romacs-mcp-deferred-tests--defer peer 1 poll deadline cleanup)
           (should romacs-mcp--deferred-alarm)
           (should (< (- (float-time (timer--time romacs-mcp--deferred-alarm)) (float-time)) 1.0))
           (cl-letf (((symbol-function 'process-send-string) (lambda (_ wire) (push wire sent))))
             (romacs-mcp-deferred-tests--fire romacs-mcp--deferred-alarm))
           (should (= cleaned 1))
           (should-not romacs-mcp--deferred)
           (should (= 1 (length sent)))
           (let* ((result (gethash "result" (json-parse-string (car sent))))
                  (text (gethash "text" (aref (gethash "content" result) 0))))
             (should (eq (gethash "isError" result) (if (eq mode 'resolve) :false t)))
             (should (equal text (if (eq mode 'resolve) "sync-ok" "sync-err"))))))))))

(ert-deftest romacs-mcp-defer-callback-reject-quit-and-non-error-cons ()
  "Rejecting with `(quit)' or a non-error cons settles under `inhibit-quit' without looping."
  (dolist (payload (list '(quit) '(:code 500)))
    (romacs-mcp-deferred-tests--with
     (lambda (peer)
       (let ((cleaned 0) (sent nil) reject)
         (pcase-let ((`(,_ ,poll ,deadline ,cleanup)
                      (romacs-mcp-defer-callback
                       60 (lambda (_ok err) (setq reject err))
                       (lambda () (cl-incf cleaned)))))
           (romacs-mcp-deferred-tests--defer peer 1 poll deadline cleanup)
           (funcall reject payload)
           (let ((inhibit-quit t) (quit-flag nil))
             (cl-letf (((symbol-function 'process-send-string) (lambda (_ wire) (push wire sent))))
               (romacs-mcp-deferred-tests--fire (car (romacs-mcp-deferred-tests--wakes))))
             (should-not quit-flag))
           (should (= cleaned 1))
           (should-not romacs-mcp--deferred)
           (should (= 1 (length sent)))
           (let ((result (gethash "result" (json-parse-string (car sent)))))
             (should (eq t (gethash "isError" result))))))))))

(ert-deftest romacs-mcp-defer-callback-respects-deadline-on-settlement ()
  "Ignore settlement arriving at or after DEADLINE, but keep pre-deadline results."
  (let ((now 100.0) resolve cleaned)
    (cl-letf (((symbol-function 'float-time) (lambda (&rest _) now)))
      (pcase-let ((`(,_ ,poll ,_deadline ,_cleanup)
                   (romacs-mcp-defer-callback
                    0 (lambda (ok _err) (setq resolve ok))
                    (lambda () (setq cleaned t)))))
        (funcall resolve "late")
        (should-error (funcall poll) :type 'user-error)
        (should cleaned)))
    (setq now 100.0 resolve nil cleaned nil)
    (cl-letf (((symbol-function 'float-time) (lambda (&rest _) now)))
      (pcase-let ((`(,_ ,poll ,_deadline ,_cleanup)
                   (romacs-mcp-defer-callback
                    5 (lambda (ok _err) (setq resolve ok))
                    (lambda () (setq cleaned t)))))
        (setq now 102.0)
        (funcall resolve "early")
        (setq now 106.0)
        (should (equal (funcall poll) '("early")))
        (should-not cleaned)))))

(provide 'romacs-mcp-deferred-tests)
;;; romacs-mcp-deferred-tests.el ends here
