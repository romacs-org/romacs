;;; romacs-agent-browser-call-tests.el --- Browser calls and their replies  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-test-state)
  (require 'romacs-mcp-deferred-tests))
(require 'romacs-test-cef)
(require 'romacs-agent-browser)
(require 'romacs-browser-read)
(require 'romacs-browser-dialogs)

(defun romacs-agent-browser-call-tests--run (handler &rest pairs)
  "Drive HANDLER with PAIRS until the reply or its error."
  (let ((job (funcall handler (apply #'romacs-mcp--object pairs))))
    (if (not (eq (car-safe job) 'romacs-mcp--deferred))
        job
      (let ((end (+ (float-time) 35)) reply)
        (unwind-protect
            (while (not (setq reply (funcall (nth 1 job))))
              (when (> (float-time) end) (error "Missing browser reply"))
              (romacs--browser-dispatch)
              (sleep-for 0.02))
          (when (nth 3 job) (funcall (nth 3 job))))
        (car reply)))))

(ert-deftest romacs-agent-browser-question-before-send ()
  "A page already asking interrupts both tools without automatic replay."
  (let ((calls 0))
    (cl-letf (((symbol-function 'romacs-browser-page-buffer) (lambda (_) (current-buffer)))
              ((symbol-function 'romacs-browser-page-state) (lambda (_) '(:title "a")))
              ((symbol-function 'romacs-browser-send) (lambda (&rest _) (cl-incf calls)))
              ((symbol-function 'romacs-browser-take-reply)
               (lambda (_) (signal 'romacs-browser-asking '(7 not-sent))))
              ((symbol-function 'romacs-browser-cancel) #'ignore))
      (dolist (handler '(romacs-agent-browser--eval romacs-agent-browser--cdp))
        ;; A refused ticket has no subsequent wake.  The first poll must answer.
        (let ((job (funcall handler (romacs-mcp--object "page" 7 "expression" "1" "method" "Page.reload"))))
          (unwind-protect
              (let ((err (should-error (funcall (nth 1 job)) :type 'user-error)))
                (should (string-match-p "Check for effects before retrying" (cadr err))))
            (funcall (nth 3 job)))))
      (should (= calls 2)))))

(ert-deftest romacs-agent-browser-eval-keeps-primitives ()
  "Do not replace a false, null, empty or non-JSON throw with generic text."
  (pcase-dolist (`(,field ,value ,text) '(("value" :false "false") ("value" :null "null")
                                          ("value" 0 "0") ("value" "" "") ("unserializableValue" "NaN" "NaN")))
    (let* ((exception (romacs-mcp--object field value))
           (details (romacs-mcp--object "exception" exception "text" "Uncaught"))
           (json (romacs-browser-json (romacs-mcp--object "exceptionDetails" details))))
      (cl-letf (((symbol-function 'romacs-browser-page-buffer) (lambda (_) (current-buffer)))
                ((symbol-function 'romacs-browser-page-state) (lambda (_) '(:title "a")))
                ((symbol-function 'romacs-browser-send) (lambda (&rest _) 4))
                ((symbol-function 'romacs-browser-take-reply) (lambda (_) json)))
        (let ((err (should-error (romacs-agent-browser-call-tests--run
                                  #'romacs-agent-browser--eval "page" 7 "expression" "throw 0") :type 'user-error)))
          (should (equal (cadr err) (concat "The script threw: " text))))))))

(ert-deftest romacs-agent-browser-ticket-retry-keeps-reply ()
  "An unwound finisher must not lose or reissue the operation."
  (let ((sends 0) (takes 0) (tries 0) retired)
    (cl-letf (((symbol-function 'romacs-browser-send) (lambda (&rest _) (cl-incf sends)))
              ((symbol-function 'romacs-browser-take-reply)
               (lambda (_) (cl-incf takes) "{\"ok\":true}"))
              ((symbol-function 'romacs-browser-cancel) (lambda (id) (push id retired))))
      (let* ((job (romacs-agent-browser--call
                   5 "Page.reload" nil 10
                   (lambda (reply) (if (= (cl-incf tries) 1) (throw 'escape 'left) (gethash "ok" reply)))))
             (poll (nth 1 job))
             (romacs-mcp--polling (list nil 1 poll t (+ (float-time) 10))))
        (should (eq (catch 'escape (funcall poll)) 'left))
        (should (<= (nth 4 romacs-mcp--polling) (float-time)))
        (should (equal (funcall poll) '(t)))
        (funcall (nth 3 job))
        (should (equal (list sends takes tries retired) '(1 1 2 nil)))))))

(ert-deftest romacs-agent-browser-ticket-cancel-and-expiry ()
  "Withdraw before first poll, during a call, or on its original deadline."
  (let ((now 50.0) (sends 0) (retired nil) alarm)
    (cl-letf (((symbol-function 'romacs-browser-page-buffer) (lambda (_) (current-buffer)))
              ((symbol-function 'romacs-browser-page-state) (lambda (_) '(:title "a")))
              ((symbol-function 'float-time) (lambda (&rest _) now))
              ((symbol-function 'romacs-browser-send) (lambda (&rest _) (cl-incf sends)))
              ((symbol-function 'romacs-browser-take-reply) #'ignore)
              ((symbol-function 'romacs-browser-cancel) (lambda (id) (push id retired)))
              ((symbol-function 'romacs-mcp-deferred-retime) (lambda (at) (setq alarm at))))
      (let ((job (romacs-agent-browser--call 7 "Page.reload" nil 1)))
        (funcall (nth 3 job))
        (should (zerop sends)))
      (dolist (expiry '(nil t))
        (let ((job (if expiry (romacs-agent-browser--call 7 "Page.reload" nil 0.125)
                     (romacs-agent-browser--eval (romacs-mcp--object "page" 7 "expression" "1")))))
          (should-not (funcall (nth 1 job)))
          (should (= alarm (if expiry 50.125 60.0)))
          (when expiry
            (setq now 50.125)
            (should (string-match-p "Timed out" (cadr (should-error (funcall (nth 1 job)))))))
          (funcall (nth 3 job))))
      (should (equal (list sends retired) '(2 (2 1))))))
  ;; A quit after sending must leave the ticket available to cleanup.
  (let ((quit-flag nil) cancelled)
    (cl-letf (((symbol-function 'romacs-browser-send)
               (lambda (&rest _) (setq quit-flag t) (romacs--maybe-quit) 7))
              ((symbol-function 'romacs-browser-take-reply) #'ignore)
              ((symbol-function 'romacs-browser-cancel) (lambda (id) (setq cancelled id))))
      (let ((job (romacs-agent-browser--call 7 "Page.reload" nil 10)))
        (condition-case nil (let ((inhibit-quit nil)) (funcall (nth 1 job)))
          ((quit user-error) nil))
        (funcall (nth 3 job))
        (should (eq cancelled 7))))))

(ert-deftest romacs-agent-browser-ready-before-parked-page-handler ()
  "A page handler can park indefinitely, even in a batch with a reply."
  (let* ((romacs-browser--events nil) (romacs-browser--dispatching nil)
         (romacs-browser-dispatched-hook nil) (trace nil)
         (romacs-browser-replies-ready-hook (list (lambda () (push 'wake trace))))
         (romacs-browser-event-handlers
          (list (cons 'prompt (lambda (_page _fields) (push 'prompt trace) (throw 'parked t))))))
    (cl-letf (((symbol-function 'romacs-browser--take-events)
               (lambda () '((0 reply-ready) (4 prompt) (5 state)))))
      (should (catch 'parked (romacs-browser--deliver-batch)))
      (should (equal trace '(prompt wake)))
      (should (equal romacs-browser--events '((5 state)))))))

(defun romacs-agent-browser-call-tests--question (page handler)
  "Interrupt HANDLER on PAGE. Its effects and dismissal occur just once."
  (let* ((js "window.count=(window.count||0)+1;confirm('plum')")
         (evalp (eq handler 'romacs-agent-browser--eval))
         (args (if evalp (list "expression" js)
                 (list "method" "Runtime.evaluate" "params" (romacs-mcp--object "expression" js))))
         (err (should-error (apply #'romacs-agent-browser-call-tests--run handler "page" page args)
                            :type 'user-error)))
    (should (string-match-p "No result is available. Check for effects" (cadr err)))
    (romacs--browser-dispatch)
    (should (= (if evalp 1 2) (gethash "value" (romacs-agent-browser-call-tests--run
                                               #'romacs-agent-browser--eval "page" page "expression" "count"))))
    (let ((snapshot (lambda () (gethash "earlier" (romacs-agent-browser-call-tests--run
                                                   #'romacs-agent-browser--snapshot "page" page)))))
      (let ((line (funcall snapshot)))
        (should (string-match-p "confirm: plum (dismissed)" line))
        (should-not (string-match-p "\n" line)))
      (should-not (funcall snapshot)))))

(defun romacs-agent-browser-call-tests--wake (page)
  "Send a delayed eval on PAGE and await only scheduled wakes."
  (romacs-mcp-deferred-tests--with
   (lambda (peer)
     (let* ((job (romacs-agent-browser--eval
                  (romacs-mcp--object "page" page "expression" "new Promise(r=>setTimeout(()=>r(42),80))")))
            (start (float-time)) sent)
       (cl-letf (((symbol-function 'process-send-string) (lambda (_ wire) (setq sent wire))))
         (romacs-mcp-deferred-tests--defer peer 1 (nth 1 job) (nth 2 job) (nth 3 job))
         (unwind-protect
             (progn
               (romacs-mcp-deferred-tests--fire romacs-mcp--deferred-alarm)
               (should-not sent)
               (while (and (not sent) (< (- (float-time) start) 2))
                 (sleep-for 0.01)
                 (romacs--browser-dispatch)
                 (mapc #'romacs-mcp-deferred-tests--fire (romacs-mcp-deferred-tests--wakes)))
               (should (and sent (string-match-p "42" sent)))
               (should (< (- (float-time) start) 2)))
           (when romacs-mcp--deferred (romacs-mcp--withdraw peer 9 1))))))))

(defun romacs-agent-browser-call-tests--park (page)
  "A later reply wakes its peer while PAGE's event handler still owns the batch."
  (let* ((romacs-browser--events (list (list page 'park) (list page 'later)))
         (trace nil)
         (romacs-browser-page-functions
          (list (lambda (_ type _fields)
                  (pcase type
                    ('park (push 'entered trace)
                           (romacs-agent-browser-call-tests--wake page)
                           (push 'returned trace))
                    ('later (push 'later trace)))))))
    (romacs--browser-dispatch)
    (should (equal trace '(later returned entered)))))

(defun romacs-agent-browser-call-tests--journey (page)
  "Exercise the actual page PAGE through all three DevTools consumers."
  (let ((run (lambda (js) (gethash "value" (romacs-agent-browser-call-tests--run
                                            #'romacs-agent-browser--eval "page" page "expression" js)))))
    (pcase-dolist (`(,script . ,reason) '(("throw 'persimmon'" . "persimmon")
                                         ("Promise.reject('citrus')" . "citrus")
                                         ("throw new Error('lime')" . "Error: lime.*\n.*at ")))
      (let ((err (should-error (funcall run script) :type 'user-error)))
        (should (string-match-p (concat "The script threw: " reason) (cadr err)))))
    (should (equal "NaN" (funcall run "Promise.resolve(NaN)")))
    (should (equal [0 :false :null ""] (funcall run "[0,false,null,'']"))))
  (let* ((params (romacs-mcp--object "expression" "6*7"))
         (reply (romacs-agent-browser-call-tests--run #'romacs-agent-browser--cdp "page" page
                                                      "method" "Runtime.evaluate" "params" params)))
    (should (= 42 (gethash "value" (gethash "result" reply)))))
  (let ((file (gethash "path" (romacs-agent-browser-call-tests--run #'romacs-agent-browser--screenshot "page" page))))
    (unwind-protect
        (with-temp-buffer
          (set-buffer-multibyte nil)
          (insert-file-contents-literally file nil 0 8)
          (should (equal (buffer-string) (unibyte-string 137 80 78 71 13 10 26 10))))
      (delete-file file)))
  (dolist (handler '(romacs-agent-browser--eval romacs-agent-browser--cdp))
    (romacs-agent-browser-call-tests--question page handler)))

(ert-deftest romacs-agent-browser-calls-on-cef ()
  "Loopback only. Check promise, exception, CDP, PNG and question semantics."
  (let* ((romacs-browser-helper-program (romacs-test-cef-required))
         (romacs-browser-cef-path (list (romacs-test-cef-directory)))
         (server (make-network-process
                  :name "browser-call-test" :server t :noquery t :family 'ipv4 :host "127.0.0.1" :service t
                  :filter (lambda (peer _)
                            (process-send-string peer (concat "HTTP/1.0 200 OK\r\nContent-Type: text/html\r\n"
                                                              "Content-Length: 17\r\n\r\n<title>OK</title>"))
                            (process-send-eof peer))))
         (url (format "http://127.0.0.1:%s/" (process-contact server :service))) page)
    (unwind-protect
        (progn
          (setq page (gethash "page" (romacs-agent-browser-call-tests--run #'romacs-agent-browser--open "url" url)))
          (romacs-agent-browser-call-tests--wake page)
          (romacs-agent-browser-call-tests--park page)
          (romacs-agent-browser-call-tests--journey page))
      (delete-process server)
      (when-let* ((buffer (and page (romacs-agent-browser--buffer page)))) (kill-buffer buffer))
      (romacs-browser-shutdown)
      (romacs--browser-dispatch))))

(ert-deftest romacs-agent-browser-screenshot-waits-for-valid-bytes ()
  "No file for a withdrawn call or a base64 string containing non-PNG bytes."
  (let (files cancelled reply)
    (cl-letf (((symbol-function 'romacs-browser-page-buffer) (lambda (_) (current-buffer)))
              ((symbol-function 'romacs-browser-page-state) (lambda (_) '(:title "a")))
              ((symbol-function 'romacs-browser-send) (lambda (&rest _) 7))
              ((symbol-function 'romacs-browser-take-reply) (lambda (_) reply))
              ((symbol-function 'romacs-browser-cancel) (lambda (id) (push id cancelled)))
              ((symbol-function 'make-temp-file) (lambda (&rest _) (push t files) (error "Unexpected file"))))
      (let ((job (romacs-agent-browser--screenshot (romacs-mcp--object "page" 4))))
        (should-not (funcall (nth 1 job)))
        (funcall (nth 3 job))
        (should (equal cancelled '(7))))
      (setq reply "{\"data\":\"YWJj\"}")
      (should (string-match-p "PNG" (cadr (should-error (romacs-agent-browser-call-tests--run
                                                          #'romacs-agent-browser--screenshot "page" 4)))))
      (should-not files))))

(ert-deftest romacs-agent-browser-screenshot-quit-removes-partial ()
  "A quit during the write ends the poll and does not leave a partial PNG."
  (let (partial)
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-browser-page-buffer) (lambda (_) (current-buffer)))
                  ((symbol-function 'romacs-browser-page-state) (lambda (_) '(:title "a")))
                  ((symbol-function 'romacs-browser-send) (lambda (&rest _) 7))
                  ((symbol-function 'romacs-browser-take-reply) (lambda (_) "{\"data\":\"iVBORw0KGgo=\"}"))
                  ((symbol-function 'write-region)
                   (lambda (_ _end file &rest _) (setq partial file) (signal 'quit nil))))
          (should-error (romacs-agent-browser-call-tests--run #'romacs-agent-browser--screenshot "page" 4) :type 'user-error)
          (should partial)
          (should-not (file-exists-p partial)))
      (when (and partial (file-exists-p partial)) (delete-file partial)))))

(ert-deftest romacs-agent-browser-withdrawn-snapshot-preserves-earlier ()
  "Withdrawal while reading leaves late events for a subsequent answer."
  (dolist (ms '(0 9000))
    (let ((wanted t) (reads 0) (romacs-agent-browser--late (make-hash-table)))
      (puthash 4 '("confirm dismissed") romacs-agent-browser--late)
      (cl-letf (((symbol-function 'romacs-browser-page-buffer) (lambda (_) (current-buffer)))
                ((symbol-function 'romacs-browser-page-state) (lambda (_) '(:title "a")))
                ((symbol-function 'romacs-mcp-call-wanted-function) (lambda () (lambda () wanted)))
                ((symbol-function 'romacs-browser-read)
                 (lambda (&rest _) (cl-incf reads) (setq wanted nil) '(:matchCount 1))))
        (let ((job (romacs-agent-browser--snapshot (romacs-mcp--object "page" 4 "find" "a" "waitMs" ms))))
          (should (zerop reads))
          (funcall (nth 1 job))
          (should (= reads 1))
          (should (equal (romacs-agent-browser--take-late 4) '("confirm dismissed"))))))))

(ert-deftest romacs-agent-browser-quit-ends-snapshot ()
  "A quit during either read must not look like a poll still pending."
  (dolist (ms '(0 9000))
    (cl-letf (((symbol-function 'romacs-browser-page-buffer) (lambda (_) (current-buffer)))
              ((symbol-function 'romacs-browser-page-state) (lambda (_) '(:title "a")))
              ((symbol-function 'romacs-browser-read) (lambda (&rest _) (signal 'quit nil))))
      (let ((job (romacs-agent-browser--snapshot (romacs-mcp--object "page" 4 "find" "a" "waitMs" ms))))
        (should-error (with-local-quit (funcall (nth 1 job))) :type 'user-error)))))

(defun romacs-agent-browser-call-tests--refusal (check)
  "Run CHECK with a preview, its URL and a refused URL on the loopback interface."
  (unless noninteractive (ert-skip "A live session"))
  (let* ((romacs-browser-helper-program (romacs-test-cef-required))
         (romacs-browser-cef-path (list (romacs-test-cef-directory)))
         (closed (make-network-process :name "refused" :server t :noquery t :family 'ipv4 :host "127.0.0.1" :service t))
         (bad (format "http://127.0.0.1:%s/refused" (process-contact closed :service)))
         (html (format "<title>Good</title><a href='%s'>Go</a>" bad))
         (server (make-network-process
                  :name "preview" :server t :noquery t :family 'ipv4 :host "127.0.0.1" :service t
                  :filter (lambda (peer _)
                            (process-send-string peer (concat "HTTP/1.0 200 OK\r\nContent-Type: text/html\r\n\r\n" html))
                            (process-send-eof peer))))
         (good (format "http://127.0.0.1:%s/" (process-contact server :service)))
         (open (lambda (url) (romacs-agent-browser-call-tests--run
                              #'romacs-agent-browser--open "url" url "preview" "refusal" "include" "elements"))) page)
    (delete-process closed)
    (unwind-protect
        (progn
          (setq page (gethash "page" (funcall open good)))
          (funcall check page good bad open))
      (delete-process server)
      (when-let* ((buffer (and page (romacs-agent-browser--buffer page)))) (kill-buffer buffer))
      (romacs-browser-shutdown)
      (romacs--browser-dispatch))))

(ert-deftest romacs-agent-browser-preview-recovers-after-a-refusal ()
  (romacs-agent-browser-call-tests--refusal
   (lambda (page good bad open)
     (should (string-match-p "net error" (gethash "note" (funcall open bad))))
     ;; Chromium tries the failed URL again after about one second.
     (let* ((n (plist-get (romacs-browser-page-state page) :navigations))
            (end (+ (float-time) 8)))
       (while (and (< (float-time) end)
                   (let ((state (romacs-browser-page-state page)))
                     (or (= n (plist-get state :navigations)) (plist-get state :loading))))
         (romacs--browser-dispatch)
         (sleep-for 0.05))
       (should (> (plist-get (romacs-browser-page-state page) :navigations) n)))
     (let ((back (funcall open good)))
       (should (equal (gethash "page" back) page))
       (should (equal (gethash "title" back) "Good"))
       (should-not (gethash "note" back))))))

(ert-deftest romacs-agent-browser-link-refusal-names-the-destination ()
  (romacs-agent-browser-call-tests--refusal
   (lambda (page good bad _open)
     (let ((answer (romacs-agent-browser-call-tests--run
                    #'romacs-agent-browser--act "page" page "action" "click" "ref" 0)))
       (should (equal (gethash "url" answer) bad))
       (should (string-match-p "net error" (gethash "note" answer)))
       (let ((snapshot (romacs-agent-browser-call-tests--run #'romacs-agent-browser--snapshot "page" page)))
         (should (equal (gethash "url" snapshot) bad))
         (should (string-match-p "net error" (gethash "note" snapshot))))
       (should (equal (plist-get (romacs-browser-page-state page) :url) good))
       (should (equal (gethash "url" (romacs-agent-browser-call-tests--run
                                      #'romacs-agent-browser--navigate "page" page "go" "reload")) bad))))))

(ert-deftest romacs-agent-browser-navigate-past-an-open-question ()
  "A question from the page being left cannot end the new load."
  (romacs-agent-browser-call-tests--refusal
   (lambda (page good _bad _open)
     (let ((romacs-browser-dialogs--asking t) (romacs-browser-dialogs--queue nil)
           (target (concat good "next")))
       (romacs-agent-browser--set-hidden page nil)
       (romacs-agent-browser-call-tests--run #'romacs-agent-browser--eval "page" page
                                             "expression" "setTimeout(()=>confirm('Pay now?'),50);1")
       (let ((end (+ (float-time) 4)))
         (while (and (not (assq page romacs-browser-dialogs--queue)) (< (float-time) end))
           (romacs--browser-dispatch)
           (sleep-for 0.02)))
       (should (assq page romacs-browser-dialogs--queue))
       (let ((reply (romacs-agent-browser-call-tests--run #'romacs-agent-browser--navigate "page" page "url" target)))
         (should (equal (gethash "url" reply) target))
         (should-not (gethash "note" reply)))))))

(provide 'romacs-agent-browser-call-tests)
;;; romacs-agent-browser-call-tests.el ends here
