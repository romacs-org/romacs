;;; romacs-mcp-peer.el --- Peers, replies and deferred calls  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A reply belongs to the connection that requested it.  Keep the peer
;; and request ID together while a tool waits for its result.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'romacs-rpc)
(require 'romacs-mcp-deferred)

(declare-function isolate-poll "isolate-delivery" ())

(defvar server-name)                    ; server.el

(defgroup romacs-mcp nil
  "Native owner-controlled MCP endpoint."
  :group 'external)

(defcustom romacs-mcp-send-timeout 0.25
  "Seconds before closing an owned peer whose response send has not returned."
  :type 'number :group 'romacs-mcp)

(defconst romacs-mcp--output-limit 131072
  "Maximum bytes of one response line, including its newline.")

(defvar romacs-mcp--boot nil)
(defvar romacs-mcp--generation 0)
(defvar romacs-mcp--peers nil)
(defvar romacs-mcp--queue nil)
(defvar romacs-mcp--queued (make-hash-table :test #'equal)
  "Each queued request with an id, by (PEER . ID): a relay withdraws one
without a scan.")
(defvar romacs-mcp--active nil)

(defvar romacs-mcp--subscriptions nil
  "The held subscriptions/listen requests that asked for toolsListChanged.")

(defvar romacs-mcp--deferred nil
  "Admitted `romacs-mcp--entry' lists, newest first.
A nil deadline means the clock polls the request.")
(defvar romacs-mcp--deferred-timer nil
  "The clock polling deferred requests, while one needs it.")
(defvar romacs-mcp--deferred-alarm nil
  "A one-shot timer at the earliest deadline of the woken deferred requests.")
(defvar romacs-mcp--deferred-woken nil
  "Non-nil while a wake's pass of the deferred requests is due.")
(defvar romacs-mcp--polling nil
  "The deferred request whose poll runs now (`romacs-mcp-deferred-retime').")
(defvar romacs-mcp--deferred-index (make-hash-table :test #'equal)
  "(PEER . ID) of each deferred request to its entry, for withdrawal.")

(defun romacs-mcp--unqueue (request)
  "Remove REQUEST from the queue index and return it."
  (when-let* ((message (plist-get request :message))
              ((hash-table-p message))
              (id (gethash "id" message nil)))
    (remhash (cons (plist-get request :peer) id) romacs-mcp--queued))
  request)

(defvar romacs-mcp-peer-close-functions nil
  "Functions called with a peer whose connection is retired.")
(defvar romacs-mcp-failure-functions nil
  "Functions called when a tool call fails: with the peer, the tool's name,
its arguments (a table), the error's message, and whether it was refused
\(an unknown tool, arguments its schema does not take, a `user-error')
rather than broken.  Errors in them are dropped: the call's answer stands.")

(defun romacs-mcp--failed (peer name arguments message refused)
  "Tell `romacs-mcp-failure-functions' that PEER's call of tool NAME failed."
  (dolist (function romacs-mcp-failure-functions)
    (with-demoted-errors "romacs-mcp-failure-functions: %S"
      (funcall function peer name arguments message refused))))

(defalias 'romacs-mcp--object #'romacs-rpc-object)

(defun romacs-mcp-identity ()
  "Return the stable process identity, independent of endpoint restarts."
  (require 'server)
  (unless romacs-mcp--boot
    (setq romacs-mcp--boot
          (format "%s:%s:%s" (emacs-pid) (float-time) (random))))
  (romacs-mcp--object "instance" romacs-mcp--boot "pid" (emacs-pid)
                       "runtime" emacs-version "serverName" server-name
                       "endpointGeneration" romacs-mcp--generation))

(defun romacs-mcp-check-instance (arguments)
  "Refuse when ARGUMENTS name another process incarnation.  A call that
names none runs on the Romacs it reaches; naming one (romacs_identity)
refuses a call meant for a Romacs that has since restarted."
  (let ((given (gethash "instance" arguments :absent)))
    (unless (or (eq given :absent) (equal given (gethash "instance" (romacs-mcp-identity))))
      (user-error "Romacs instance mismatch. Call romacs_identity to check the current instance."))))

(defun romacs-mcp--live-p (peer generation)
  "Return non-nil if PEER still belongs to endpoint GENERATION."
  (and (= generation romacs-mcp--generation)
       (memq peer romacs-mcp--peers) (process-live-p peer)))

(defun romacs-mcp--subscribe (listen)
  "Keep LISTEN, a held request, to be told when the tools change."
  (push listen romacs-mcp--subscriptions))

(defun romacs-mcp--live-subscriptions ()
  "The subscriptions still listened to; forget those that ended."
  (setq romacs-mcp--subscriptions
        (cl-remove-if-not (lambda (listen) (and (not (plist-get listen :cancelled))
                                                (romacs-mcp--live-p (plist-get listen :peer)
                                                                    (plist-get listen :generation))))
                          romacs-mcp--subscriptions)))

(defvar romacs-mcp--closing nil
  "Peers whose close functions are running: a function that closes its
peer again does not run them twice.")

(defun romacs-mcp--close (peer)
  "Retire only PEER, its queue entries, subscriptions and owned send timer."
  (dolist (request romacs-mcp--queue)
    (when (eq peer (plist-get request :peer)) (romacs-mcp--unqueue request)))
  (setq romacs-mcp--peers (delq peer romacs-mcp--peers)
        romacs-mcp--queue
        (cl-remove peer romacs-mcp--queue :key (lambda (request) (plist-get request :peer)))
        ;; A new list: a send to each of them may be what closes PEER.
        romacs-mcp--subscriptions
        (cl-remove peer romacs-mcp--subscriptions :key (lambda (listen) (plist-get listen :peer))))
  (when-let* ((timer (process-get peer 'send-timer)))
    (cancel-timer timer) (process-put peer 'send-timer nil))
  (when (and romacs-mcp--active (eq peer (plist-get romacs-mcp--active :peer)))
    (setf (plist-get romacs-mcp--active :cancelled) t))
  (dolist (entry (copy-sequence romacs-mcp--deferred))
    (when (eq peer (plist-get (romacs-mcp--entry-request entry) :peer))
      (romacs-mcp--retire-deferred entry t)))
  (unless (memq peer romacs-mcp--closing)
    (let ((romacs-mcp--closing (cons peer romacs-mcp--closing)))
      (run-hook-with-args 'romacs-mcp-peer-close-functions peer)))
  ;; Like `delete-process', never kill PEER's buffer: the listener's
  ;; filter gives connections none, so any buffer is not ours.
  (when (process-live-p peer) (delete-process peer)))

(defun romacs-mcp--sentinel (peer _event)
  "Retire PEER when its native transport closes; ignore EVENT."
  (unless (process-live-p peer) (romacs-mcp--close peer)))

;;; Reply encoding and delivery

(defun romacs-mcp--valid-char-p (char)
  "Whether CHAR is a Unicode scalar value (JSON can carry it)."
  (and (<= char #x10FFFF) (not (<= #xD800 char #xDFFF))))

(defun romacs-mcp--unicode (text)
  "TEXT as JSON can carry it: TEXT itself when it serializes (a native
check), else with each raw byte, surrogate or character past Unicode
replaced by U+FFFD, one for one, so a buffer's coordinates in a tool's
result stay true.  A unibyte TEXT is bytes, one character each, as its
buffer counts them: a byte past ASCII is a raw byte."
  (let ((text (if (multibyte-string-p text) text (string-to-multibyte text))))
    (if (ignore-errors (json-serialize text) t)
        text
      (concat (mapcar (lambda (char) (if (romacs-mcp--valid-char-p char) char #xFFFD)) text)))))

(defun romacs-mcp--unicode-tree (value &optional depth)
  "VALUE with every string in it, a key too, as `romacs-mcp--unicode'
makes it: hash tables, vectors, alists and plists.  A circular list, or
nesting deeper than JSON's limit, is left as it is: serializing it is
refused as before."
  (let ((depth (or depth 0)))
    (cond ((> depth 10000) value)
          ((stringp value) (romacs-mcp--unicode value))
          ((vectorp value) (vconcat (mapcar (lambda (item) (romacs-mcp--unicode-tree item (1+ depth))) value)))
          ((hash-table-p value)
           (let ((copy (make-hash-table :test (hash-table-test value) :size (hash-table-count value))))
             (maphash (lambda (key item)
                        (puthash (romacs-mcp--unicode-tree key (1+ depth))
                                 (romacs-mcp--unicode-tree item (1+ depth)) copy))
                      value)
             copy))
          ((and (consp value) (condition-case nil (progn (length value) nil) (circular-list t) (error nil)))
           value)
          ((consp value)
           (let ((items nil) (tail value))
             (while (consp tail)
               (push (romacs-mcp--unicode-tree (car tail) (1+ depth)) items)
               (setq tail (cdr tail)))
             (nconc (nreverse items) (romacs-mcp--unicode-tree tail (1+ depth)))))
          (t value))))

(defun romacs-mcp--json-text (value)
  "VALUE, a JSON value, as the text of its JSON; when it does not
serialize, with its strings made Unicode (`romacs-mcp--unicode-tree')."
  (cl-flet ((bytes (value) (json-serialize value :false-object :false :null-object :null)))
    (decode-coding-string (condition-case nil (bytes value)
                            (error (bytes (romacs-mcp--unicode-tree value))))
                          'utf-8)))

(defun romacs-mcp--result (value failed modern)
  "Return the MODERN or legacy tool envelope for VALUE, an error if FAILED.
Its text is Unicode: a raw byte in VALUE becomes U+FFFD, not a refusal."
  (let* ((text (if (stringp value) (romacs-mcp--unicode value) (romacs-mcp--json-text value)))
         (result (romacs-mcp--object
                  "content" (vector (romacs-mcp--object "type" "text" "text" text))
                  "isError" (if failed t :false))))
    (when modern (puthash "resultType" "complete" result))
    result))

(defun romacs-mcp--encode (response)
  "Return RESPONSE encoded as JSON, or nil if it cannot be encoded."
  (condition-case nil
      (json-serialize response :false-object :false :null-object :null)
    (error nil)))

(defun romacs-mcp--wire (response &optional report)
  "Encode RESPONSE as a line, substituting an error if too big or invalid.
With REPORT return (LINE . ORIGINAL-P) instead."
  (let* ((json (romacs-mcp--encode response))
         (message (cond ((null json) "Response cannot be encoded as JSON")
                        ((>= (string-bytes json) romacs-mcp--output-limit)
                         (format "Response exceeds the output limit (%d bytes, maximum %d). Check for effects before retrying."
                                 (string-bytes json) (1- romacs-mcp--output-limit))))))
    (when message
      (setq json (romacs-mcp--encode
                  (romacs-mcp--object
                   "jsonrpc" "2.0" "id" (gethash "id" response :null)
                   "error" (romacs-mcp--object "code" -32603 "message" message))))
      (unless (and json (< (string-bytes json) romacs-mcp--output-limit))
        (setq json (json-serialize
                    (romacs-mcp--object
                     "jsonrpc" "2.0" "id" :null
                     "error" (romacs-mcp--object "code" -32603 "message" message))))))
    (let ((line (concat json "\n"))) (if report (cons line (not message)) line))))

(defun romacs-mcp--send (request response)
  "Send RESPONSE while REQUEST lives.  Return true for the original only.
A successful send does not acknowledge receipt.  Close an unread peer."
  (let* ((peer (plist-get request :peer))
         (generation (plist-get request :generation))
         (wire (romacs-mcp--wire response t)))
    (when (and (not (plist-get request :cancelled)) (romacs-mcp--live-p peer generation))
      (let ((timer (run-at-time
                    romacs-mcp-send-timeout nil
                    (lambda ()
                      (when (romacs-mcp--live-p peer generation)
                        (romacs-mcp--close peer))))))
        (process-put peer 'send-timer timer)
        (unwind-protect
            (condition-case nil
                (progn (process-send-string peer (car wire))
                       (and (cdr wire) (not (plist-get request :cancelled)) (romacs-mcp--live-p peer generation)))
              (error (romacs-mcp--close peer) nil))
          (cancel-timer timer)
          (when (eq timer (process-get peer 'send-timer))
            (process-put peer 'send-timer nil)))))))

(defun romacs-mcp-hold ()
  "From a method handler: answer this request later, and return its handle.
The handler's value is then ignored; `romacs-mcp-reply' answers it.  A
handle whose peer has gone answers nothing."
  (unless romacs-mcp--active (error "No request is being admitted"))
  (setf (plist-get romacs-mcp--active :held) t)
  romacs-mcp--active)

(defun romacs-mcp-reply (handle result &optional error-message)
  "Answer the held request HANDLE with RESULT, or with ERROR-MESSAGE."
  (let ((id (gethash "id" (plist-get handle :message) :null)))
    (romacs-mcp--send
     handle
     (if error-message
         (romacs-mcp--object "jsonrpc" "2.0" "id" id
                             "error" (romacs-mcp--object "code" -32000 "message" error-message))
       (romacs-rpc-result id result)))))

;;; Deferred calls

(defvar romacs-mcp-deferred-expected-error nil
  "A poll's intended user-error message, when that error is its result.")

(defvar romacs-mcp-deferred-finish-function nil
  "Set by a poll to receive whether its original result went to a live peer.
Called once as that poll unwinds, even on cancellation or error.")

;;;###autoload
(defun romacs-mcp-defer (poll &optional deadline cleanup)
  "Answer later with the car of POLL's first non-nil result or its error.
Call POLL with no arguments every 0.05 seconds, or with a DEADLINE
(a `float-time'), at that time and on `romacs-mcp-deferred-wake'.
Closing or cancelling stops polling.  Call CLEANUP with no arguments
when the request retires."
  (unless (functionp poll) (error "Invalid deferred MCP poll"))
  (list 'romacs-mcp--deferred poll deadline cleanup))

(defun romacs-mcp--signal-deferred (err)
  "Signal ERR from a deferred callback, as `user-error' unless already an error."
  (cond ((and (consp err) (symbolp (car err))
              (memq 'error (get (car err) 'error-conditions)))
         (signal (car err) (cdr err)))
        ((eq (car-safe err) 'quit)
         (user-error "%s" (error-message-string err)))
        (t (user-error "%s" err))))

(defun romacs-mcp-defer-callback (timeout start &optional cleanup check)
  "Defer an MCP reply until START calls RESOLVE or REJECT.
Call START with (RESOLVE REJECT); only the first call settles the reply.
With non-nil TIMEOUT, signal a `user-error' after TIMEOUT seconds.
Run CLEANUP once on retirement, timeout, or if START fails.
If CHECK is non-nil, call it on each poll before delivering."
  (let* ((deadline (and timeout (+ (float-time) timeout)))
         state value cleaned
         (finish (lambda ()
                   (unless cleaned
                     (setq cleaned t)
                     (unless state (setq state 'cancelled))
                     (when cleanup (funcall cleanup)))))
         (settle (lambda (kind result)
                   (when (and (null state)
                              (or (null deadline) (< (float-time) deadline)))
                     (setq state kind value result)
                     (romacs-mcp-deferred-wake)))))
    (condition-case err
        (funcall start (lambda (v) (funcall settle 'ok v))
                 (lambda (e) (funcall settle 'err e)))
      ((error quit) (funcall finish) (signal (car err) (cdr err))))
    (romacs-mcp-defer
     (lambda ()
       (when (and noninteractive (not state) (fboundp 'isolate-poll)) (isolate-poll))
       (when check (funcall check))
       (cond ((eq state 'ok) (list value))
             ((eq state 'err) (romacs-mcp--signal-deferred value))
             ((and deadline (>= (float-time) deadline))
              (setq state 'timeout) (funcall finish) (user-error "Timed out"))))
     (if state 0 deadline) finish)))

(defun romacs-mcp-defer-process (timeout start &optional cleanup)
  "Defer an MCP reply for a subprocess started by START.
Call START with (RESOLVE REJECT) as in `romacs-mcp-defer-callback';
creating the process must be START's last step, returning it (or nil).
On cancel, timeout or failure, stop the live process without invoking
its sentinel, then run CLEANUP."
  (let (process)
    (romacs-mcp-defer-callback
     timeout
     (lambda (resolve reject)
       (setq process (funcall start resolve reject)))
     (lambda ()
       (when (and (processp process) (process-live-p process))
         (set-process-sentinel process #'ignore)
         (delete-process process))
       (when cleanup (funcall cleanup))))))

(defun romacs-mcp-deferred-wake ()
  "Something a woken deferred request waits on changed: ask them again at
the next turn of the command loop.  Cheap to call often: one pass a turn."
  (when (and (not romacs-mcp--deferred-woken)
             (cl-some #'romacs-mcp--entry-deadline romacs-mcp--deferred))
    (setq romacs-mcp--deferred-woken t)
    (run-at-time 0 nil #'romacs-mcp--poll-woken)))

(defun romacs-mcp-deferred-retime (deadline)
  "From inside a deferred poll: its request waits from now on as
`romacs-mcp-defer' with DEADLINE says (a chained deferral takes the
inner one's).  Outside a poll, nothing."
  (when romacs-mcp--polling
    (setf (romacs-mcp--entry-deadline romacs-mcp--polling) deadline)))

(defun romacs-mcp--release-deferred (entry)
  "Unindex ENTRY and run its cleanup once."
  (let ((key (cons (plist-get (romacs-mcp--entry-request entry) :peer) (romacs-mcp--entry-id entry))))
    (when (eq (gethash key romacs-mcp--deferred-index) entry) (remhash key romacs-mcp--deferred-index)))
  (when-let* ((cleanup (romacs-mcp--entry-cleanup entry)))
    (setf (romacs-mcp--entry-cleanup entry) nil)
    (condition-case err (funcall cleanup)
      ((error quit) (message "MCP deferred cleanup: %s" (error-message-string err))))))

(defun romacs-mcp--deferred-step (entry event &optional poll)
  "Move ENTRY on EVENT, release it if that retires it, and return the effects.
POLL goes back in its slot when it is idle again.  See
`romacs-mcp-deferred--next'; the effects `poll' and `send' are the caller's."
  (pcase-let* ((slot (romacs-mcp--entry-slot entry))
               (`(,phase . ,effects) (romacs-mcp-deferred--next (romacs-mcp-deferred--phase slot) event)))
    (when phase (setf (romacs-mcp--entry-slot entry) (if (eq phase 'idle) poll phase)))
    (when (memq 'cleanup effects) (romacs-mcp--release-deferred entry))
    effects))

(defun romacs-mcp--retire-deferred (entry &optional drop)
  "Unindex ENTRY, run its cleanup once, and when DROP remove and reschedule."
  (romacs-mcp--deferred-step entry 'retire)
  (when (and drop (not romacs-mcp--polling)) (romacs-mcp--schedule-deferred)))

(defun romacs-mcp--poll-clocked ()
  "The clock's pass: the deferred requests with no deadline."
  (romacs-mcp--poll-deferred 'clock))

(defun romacs-mcp--poll-woken (&optional alarm)
  "Poll requests with a deadline.  ALARM means the one-shot fired."
  (when alarm (setq romacs-mcp--deferred-alarm nil))
  (romacs-mcp--poll-deferred 'woken))

(defun romacs-mcp--poll-answer (request poll)
  "Call POLL for REQUEST.  Return (ANSWER . FAILURE).
ANSWER is a list of the result, or of the message when POLL signalled
FAILURE, else nil."
  (condition-case failure (list (with-local-quit (funcall poll)))
    ((error quit)
     (let ((text (error-message-string failure))
           (params (gethash "params" (plist-get request :message))))
       (when (hash-table-p params)
         (romacs-mcp--failed (plist-get request :peer) (gethash "name" params)
                             (gethash "arguments" params) text (eq (car failure) 'user-error)))
       (cons (list text) failure)))))

(defun romacs-mcp--finish-poll (sent failure)
  "Tell the poll's finish function whether its intended result was SENT.
FAILURE is what the poll signalled, or nil."
  (when romacs-mcp-deferred-finish-function
    (condition-case err
        (funcall romacs-mcp-deferred-finish-function
                 (and sent (if romacs-mcp-deferred-expected-error
                               (equal failure (list 'user-error romacs-mcp-deferred-expected-error))
                             (not failure))))
      ((error quit) (message "MCP deferred finish: %s" (error-message-string err))))))

(defun romacs-mcp--poll-one (entry)
  "Own ENTRY across waits.  Coalesce wakes until its poll returns."
  (let ((request (romacs-mcp--entry-request entry))
        (id (romacs-mcp--entry-id entry))
        (poll (romacs-mcp--entry-slot entry))
        (modern (romacs-mcp--entry-modern entry))
        (romacs-mcp--polling entry) (romacs-mcp-deferred-finish-function nil)
        (romacs-mcp-deferred-expected-error nil) answer failure sent)
    (unwind-protect
        (let ((effects (romacs-mcp--deferred-step entry 'poll)))
          ;; A one-shot alarm may have brought us here.  Before parking,
          ;; leave the other idle requests a timer of their own.
          (when (and (romacs-mcp--entry-deadline entry) (cdr romacs-mcp--deferred)
                     (not romacs-mcp--deferred-alarm))
            (romacs-mcp--schedule-deferred))
          (while (memq 'poll effects)
            (pcase-setq `(,answer . ,failure) (romacs-mcp--poll-answer request poll))
            (setq effects (romacs-mcp--deferred-step entry (if answer 'answer 'empty) poll)))
          (when (memq 'send effects)
            (let ((result (romacs-mcp--result (car answer) (and failure t) modern)))
              (setq sent (romacs-mcp--send request (romacs-rpc-result id result))))))
      (romacs-mcp--deferred-step entry 'leave poll)
      (romacs-mcp--finish-poll sent failure))))

(defun romacs-mcp--poll-deferred (&optional which)
  "Poll clocked requests for WHICH `clock', deadlines for `woken', all for nil."
  (unless (eq which 'clock) (setq romacs-mcp--deferred-woken nil))
  (unwind-protect
      ;; Admission pushes in constant time.  One linear snapshot per pass
      ;; preserves send order even when several first polls are due.
      (dolist (entry (reverse romacs-mcp--deferred))
        (let ((request (romacs-mcp--entry-request entry))
              (slot (romacs-mcp--entry-slot entry))
              (deadline (romacs-mcp--entry-deadline entry)))
          (when (romacs-mcp-deferred--due-p which deadline)
            (cond ((not (eq (romacs-mcp-deferred--phase slot) 'idle))
                   (when deadline (romacs-mcp--deferred-step entry 'wake)))
                  ((or (plist-get request :cancelled)
                       (not (romacs-mcp--live-p (plist-get request :peer) (plist-get request :generation))))
                   (romacs-mcp--retire-deferred entry))
                  (t (romacs-mcp--poll-one entry))))))
    (romacs-mcp--schedule-deferred)))

(defun romacs-mcp--schedule-deferred ()
  "Sweep retired entries once per pass.  Time only polls without an owner."
  (setq romacs-mcp--deferred (cl-remove :retired romacs-mcp--deferred :key #'romacs-mcp--entry-slot))
  (pcase-let ((`(,clocked . ,delay) (romacs-mcp-deferred--timing romacs-mcp--deferred (float-time))))
    (if clocked
        (unless romacs-mcp--deferred-timer
          (setq romacs-mcp--deferred-timer (run-at-time 0.05 0.05 #'romacs-mcp--poll-clocked)))
      (when romacs-mcp--deferred-timer
        (cancel-timer romacs-mcp--deferred-timer)
        (setq romacs-mcp--deferred-timer nil)))
    (when romacs-mcp--deferred-alarm (cancel-timer romacs-mcp--deferred-alarm))
    (setq romacs-mcp--deferred-alarm (and delay (run-at-time delay nil #'romacs-mcp--poll-woken t)))))

(defun romacs-mcp--defer-request (request id poll modern deadline &optional cleanup)
  "Keep REQUEST with ID until POLL yields its MODERN or legacy result.
Use DEADLINE and CLEANUP as in `romacs-mcp-defer'."
  (let* ((peer (plist-get request :peer))
         (entry (romacs-mcp--make-entry :request request :id id :slot poll :modern modern
                                        :deadline deadline :cleanup cleanup)))
    (if (and cleanup (or (plist-get request :cancelled)
                         (not (romacs-mcp--live-p peer (plist-get request :generation)))))
        (romacs-mcp--retire-deferred entry)
      (push entry romacs-mcp--deferred)
      (puthash (cons peer id) entry romacs-mcp--deferred-index)
      (when (or deadline (not romacs-mcp--deferred-timer)) (romacs-mcp--schedule-deferred)))))

(provide 'romacs-mcp-peer)
;;; romacs-mcp-peer.el ends here
