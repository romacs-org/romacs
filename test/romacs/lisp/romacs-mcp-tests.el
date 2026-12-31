;;; romacs-mcp-tests.el --- Native MCP regressions -*- lexical-binding: t; -*-
(require 'ert)
(require 'romacs-test-socket)
(require 'cl-lib)
(require 'romacs-mcp)
(require 'romacs-mcp-companion)
(require 'romacs-agent-tools)

(ert-deftest romacs-mcp-bundled-entrypoints ()
  (should (fboundp 'romacs-mcp-start))
  (should (fboundp 'romacs-mcp-stop))
  (should (fboundp 'romacs-mcp-register-tool)))

(ert-deftest romacs-mcp-owner-fence-before-effect ()
  (let ((romacs-mcp-test-effect nil))
    (should-error
     (romacs-mcp--eval
      (romacs-mcp--object "instance" "wrong" "code"
                           "(setq romacs-mcp-test-effect t)")))
    (should-not romacs-mcp-test-effect)))

(ert-deftest romacs-mcp-eval-all-forms-and-unicode ()
  (should (equal "\"Ελληνικά\\n42\""
                 (romacs-mcp--eval
                  (romacs-mcp--object
                   "instance" (gethash "instance" (romacs-mcp-identity))
                   "code" "(setq romacs-mcp-test-value 42) (format \"Ελληνικά\\n%s\" romacs-mcp-test-value)")))))

(ert-deftest romacs-mcp-reads-a-client-with-no-buffers-shorthands ()
  "A client's Lisp runs in the user's buffer, whose source's symbol
shorthands are not the client's."
  (with-temp-buffer
    (setq-local read-symbol-shorthands '(("lis" . "no-lis")))
    (should (equal (romacs-mcp-eval-string "(list 1 (length read-symbol-shorthands))") "(1 1)"))
    (should (eq (romacs-agent-tools--option-value
                 #s(hash-table test equal data ("value" "listed")))
                (intern "listed")))))

(ert-deftest romacs-mcp-registry-validation ()
  (should-error (romacs-mcp-register-tool "" "Bad" nil #'ignore))
  (should-error (romacs-mcp-register-tool "bad" "Bad" (romacs-mcp--object "type" "object") nil)))

(ert-deftest romacs-mcp-instance-tool-checks-the-instance-first ()
  (let ((romacs-mcp-tools nil) (ran nil)
        (choice (romacs-mcp--object "type" "string" "enum" ["a" "b"])))
    (cl-letf (((symbol-function 'romacs-mcp--tools-changed) #'ignore))
      (romacs-mcp-register-instance-tool "t" "T" `(("n" . "integer") ("choice" . ,choice)) '("n")
                                         (lambda (arguments) (setq ran (gethash "n" arguments)))
                                         (romacs-mcp--object "readOnlyHint" t)))
    (let* ((tool (cdr (assoc "t" romacs-mcp-tools))) (schema (plist-get tool :schema))
           (properties (gethash "properties" schema)))
      (should (equal (sort (hash-table-keys properties) #'string<) '("choice" "instance" "n")))
      (should (eq (gethash "choice" properties) choice))
      (should (equal (gethash "type" (gethash "n" properties)) "integer"))
      (should (equal (gethash "required" schema) ["n"]))
      (should (gethash "readOnlyHint" (plist-get tool :annotations)))
      (should-error (funcall (plist-get tool :handler) (romacs-mcp--object "instance" "another" "n" 1)) :type 'user-error)
      (should-not ran)
      (funcall (plist-get tool :handler) (romacs-mcp--object "n" 2))
      (should (eql ran 2)))))

(ert-deftest romacs-mcp-invalid-schema-arguments ()
  (let ((schema (romacs-mcp--schema '(("code" . "string")) '("code"))))
    (should-error (romacs-mcp--arguments schema (romacs-mcp--object "code" 7)))
    (should-error (romacs-mcp--arguments schema (romacs-mcp--object)))
    (should-error (romacs-mcp--arguments schema (romacs-mcp--object "code" "ok" "extra" 1)))))

(ert-deftest romacs-mcp-unknown-arguments-suggest-only-a-close-unique-field ()
  (let* ((schema (romacs-mcp--schema '(("mode" . "string") ("more" . "string")) nil))
         (refusal (lambda (key)
                    (nth 2 (should-error (romacs-mcp--arguments schema (romacs-mcp--object key "ok"))
                                         :type 'romacs-mcp-protocol-error)))))
    (dolist (key '("zzzzzzzzzzzzzz" "mole" "mo"))
      (let ((message (funcall refusal key)))
        (should-not (string-search "Did you mean" message))
        (should (string-search "mode" message))
        (should (string-search "more" message))))
    (should (string-search "Did you mean mode?" (funcall refusal "modex")))))

(ert-deftest romacs-mcp-unknown-arguments-name-the-running-server ()
  ;; romacs#238: a client whose tool list is another build's sends a field
  ;; this server lacks.  It is still refused, never dropped, and the
  ;; refusal names this server and says to reconnect the client.
  (let* ((schema (romacs-mcp--schema '(("instance" . "string") ("code" . "string")) '("code")))
         (refusal (lambda (schema key)
                    (nth 2 (should-error (romacs-mcp--arguments schema (romacs-mcp--object "code" "1" key 10))
                                         :type 'romacs-mcp-protocol-error))))
         (message (funcall refusal schema "budgetMs"))
         (instance (gethash "instance" (romacs-mcp-identity))))
    (should (string-prefix-p "Unknown argument: budgetMs. Accepted fields: code, instance." message))
    (should (string-search "If your tool list shows budgetMs, it is not this server's" message))
    (should (string-search (format "this Romacs (instance %s, build at " instance) message))
    (should (string-search "Reconnect the client to reload them." message))
    ;; A tool of no arguments says so, and the same.
    (let ((none (nth 2 (should-error (romacs-mcp--arguments (romacs-mcp--schema nil nil) (romacs-mcp--object "x" 1))
                                     :type 'romacs-mcp-protocol-error))))
      (should (string-prefix-p "Unknown argument: x. This tool takes no arguments. If your tool list" none)))
    ;; A near field is a typo: only the suggestion.
    (should (equal (funcall refusal schema "cod") "Unknown argument: cod. Did you mean code?"))))

(ert-deftest romacs-mcp-companion-preserves-study ()
  (romacs-mcp-enable-companion-tools)
  (let* ((study (current-buffer))
         (point (point))
         (identity (gethash "instance" (romacs-mcp-identity)))
         (claim (romacs-mcp--companion-claim (romacs-mcp--object "instance" identity)))
         (args (romacs-mcp--object "instance" identity
                                    "handle" (gethash "handle" claim)
                                    "operationId" "ert-edit" "tick" (gethash "tick" claim)
                                    "start" 1 "end" 1 "text" "study\nΕλλάδα")))
    (unwind-protect
        (progn
          (should (equal "succeeded" (gethash "status" (romacs-mcp--companion-edit args))))
          (should (equal "succeeded" (gethash "status" (romacs-mcp--companion-edit args))))
          (should (eq study (current-buffer)))
          (should (= point (point))))
      (kill-buffer (gethash "buffer" claim)))))

(ert-deftest romacs-mcp-nested-json-unicode ()
  (let ((romacs-mcp-tools nil))
    (romacs-mcp-register-tool
     "unicode" "Fixture" (romacs-mcp--schema nil nil)
     (lambda (_) (romacs-mcp--object "text" "Ελλάδα\n")))
    (let* ((result (romacs-mcp--call (romacs-mcp--object "name" "unicode") t))
           (wire (json-serialize result :false-object :false)))
      (should (equal "Ελλάδα\n"
                     (gethash "text" (json-parse-string
                                      (gethash "text" (aref (gethash "content" result) 0))))))
      (should (stringp wire)))))

(ert-deftest romacs-mcp-stable-boot-and-owned-socket ()
  (let* ((root (romacs-test-socket-directory "romacs-mcp-ert-"))
         (socket (expand-file-name "mcp" root))
         (boot (gethash "instance" (romacs-mcp-identity))))
    (unwind-protect
        (progn
          (romacs-mcp-start socket)
          (should (file-exists-p socket))
          (should-error (romacs-mcp-start socket))
          (romacs-mcp-stop)
          (should-not (file-exists-p socket))
          (romacs-mcp-start socket)
          (should (equal boot (gethash "instance" (romacs-mcp-identity))))
          (delete-file socket)
          (with-temp-file socket (insert "successor"))
          (romacs-mcp-stop)
          (should (file-exists-p socket)))
      (romacs-mcp-stop)
      (delete-directory root t))))

(ert-deftest romacs-mcp-refuse-existing-node-and-symlink ()
  (let* ((root (romacs-test-socket-directory "romacs-mcp-node-"))
         (socket (expand-file-name "mcp" root)))
    (unwind-protect
        (progn
          (with-temp-file socket (insert "not a socket"))
          (should-error (romacs-mcp-start socket))
          (delete-file socket)
          (make-symbolic-link (expand-file-name "absent" root) socket)
          (should-error (romacs-mcp-start socket)))
      (delete-directory root t))))

(ert-deftest romacs-mcp-reclaim-stale-socket-only ()
  "A socket left by a dead listener is reclaimed; a live one is refused.
Like GNU `server-start', which deletes a leftover socket unless
`server-running-p' can connect to it."
  (let* ((root (romacs-test-socket-directory "romacs-mcp-stale-"))
         (socket (expand-file-name "mcp" root))
         live)
    (unwind-protect
        (progn
          ;; A crashed editor leaves its socket node behind with no listener.
          (delete-process (make-network-process
                           :name "romacs-mcp-ert-dead" :family 'local
                           :service socket :server t :noquery t))
          (should (file-exists-p socket))
          (romacs-mcp-start socket)
          (should (process-live-p romacs-mcp--listener))
          (should (equal (romacs-mcp--socket-id socket) romacs-mcp--socket-identity))
          (romacs-mcp-stop)
          (should-not (file-exists-p socket))
          ;; Another live listener keeps its socket.
          (setq live (make-network-process
                      :name "romacs-mcp-ert-live" :family 'local
                      :service socket :server t :noquery t))
          (let ((identity (romacs-mcp--socket-id socket)))
            (should-error (romacs-mcp-start socket))
            (should-not romacs-mcp--listener)
            (should (process-live-p live))
            (should (equal identity (romacs-mcp--socket-id socket)))))
      (when live (delete-process live))
      (romacs-mcp-stop)
      (delete-directory root t))))

(ert-deftest romacs-mcp-start-stopped-before-publishing-leaves-nothing ()
  "A start quit after binding, before it publishes the listener, leaves no
listener or socket behind, and the next start at that path succeeds."
  (let* ((root (romacs-test-socket-directory "romacs-mcp-unwind-"))
         (socket (expand-file-name "mcp" root)))
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'romacs-mcp--socket-id) (lambda (_) (signal 'quit nil))))
            (should (eq 'quit (condition-case nil (romacs-mcp-start socket) (quit 'quit)))))
          (should-not (or romacs-mcp--listener romacs-mcp--socket romacs-mcp--starting))
          (should-not (file-exists-p socket))
          (romacs-mcp-start socket)
          (should (process-live-p romacs-mcp--listener))
          (should (equal (romacs-mcp--socket-id socket) romacs-mcp--socket-identity)))
      (romacs-mcp-stop)
      (delete-directory root t))))

(ert-deftest romacs-mcp-start-cleanup-never-deletes-a-successor ()
  "A start quit before publishing keeps a socket another editor bound after
its cleanup probed the one it left."
  (let* ((root (romacs-test-socket-directory "romacs-mcp-unwind-"))
         (socket (expand-file-name "mcp" root))
         successor)
    (cl-flet ((replace-after-probe (stale)
                (when stale
                  (delete-file socket)
                  (setq successor (make-network-process
                                   :name "romacs-mcp-ert-successor" :family 'local
                                   :service socket :server t :noquery t)))
                stale))
      (unwind-protect
          (progn
            (advice-add 'romacs-mcp--stale-socket-id :filter-return #'replace-after-probe)
            (cl-letf (((symbol-function 'romacs-mcp--socket-id) (lambda (_) (signal 'quit nil))))
              (should (eq 'quit (condition-case nil (romacs-mcp-start socket) (quit 'quit)))))
            (should-not romacs-mcp--listener)
            (should (process-live-p successor))
            (delete-process (make-network-process :name "romacs-mcp-ert-probe" :family 'local
                                                  :service socket :noquery t)))
        (advice-remove 'romacs-mcp--stale-socket-id #'replace-after-probe)
        (when successor (delete-process successor))
        (romacs-mcp-stop)
        (delete-directory root t)))))

(ert-deftest romacs-mcp-reclaim-refuses-unconfirmed-stale-socket ()
  "Only a refused connection proves a socket stale.
A live listener whose socket cannot be connected to (permission denied)
keeps its node."
  (let* ((root (romacs-test-socket-directory "romacs-mcp-stale-"))
         (socket (expand-file-name "mcp" root))
         (live (make-network-process
                :name "romacs-mcp-ert-live" :family 'local
                :service socket :server t :noquery t))
         (identity (romacs-mcp--socket-id socket)))
    (unwind-protect
        (progn
          (set-file-modes socket 0)
          (should-error (romacs-mcp-start socket))
          (should-not romacs-mcp--listener)
          (should (process-live-p live))
          (should (equal identity (romacs-mcp--socket-id socket))))
      (delete-process live)
      (romacs-mcp-stop)
      (delete-directory root t))))

(ert-deftest romacs-mcp-reclaim-reads-only-the-failure-reason ()
  "A socket path containing \"refused\" does not make a denial look stale."
  (let* ((root (romacs-test-socket-directory "romacs-mcp-stale-"))
         (socket (expand-file-name "refused" root))
         (live (make-network-process
                :name "romacs-mcp-ert-live" :family 'local
                :service socket :server t :noquery t))
         (identity (romacs-mcp--socket-id socket)))
    (unwind-protect
        (progn
          (set-file-modes socket 0)
          (should-not (romacs-mcp--stale-socket-id socket))
          (should-error (romacs-mcp-start socket))
          (should (process-live-p live))
          (should (equal identity (romacs-mcp--socket-id socket))))
      (delete-process live)
      (romacs-mcp-stop)
      (delete-directory root t))))

(ert-deftest romacs-mcp-reclaim-deletes-only-the-node-it-checked ()
  "A node replaced right after its type check is not deleted.
The replacement, a regular file, also refuses connections, so only
checking type, owner and deletion identity on one stat keeps it."
  (let* ((root (romacs-test-socket-directory "romacs-mcp-stale-"))
         (socket (expand-file-name "mcp" root))
         (file-attributes-fn (symbol-function 'file-attributes))
         replaced)
    (unwind-protect
        (progn
          (delete-process (make-network-process
                           :name "romacs-mcp-ert-dead" :family 'local
                           :service socket :server t :noquery t))
          (cl-letf (((symbol-function 'file-attributes)
                     (lambda (name &optional id-format)
                       (prog1 (funcall file-attributes-fn name id-format)
                         (when (and (equal name socket) (not replaced))
                           (setq replaced t)
                           (delete-file socket)
                           (with-temp-file socket (insert "successor")))))))
            (should-error (romacs-mcp-start socket)))
          (should replaced)
          (should-not romacs-mcp--listener)
          (should (equal "successor"
                         (with-temp-buffer
                           (insert-file-contents socket)
                           (buffer-string)))))
      (romacs-mcp-stop)
      (delete-directory root t))))

(ert-deftest romacs-mcp-reclaim-never-deletes-a-successor ()
  "A socket that another editor replaced after the probe is not deleted."
  (let* ((root (romacs-test-socket-directory "romacs-mcp-stale-"))
         (socket (expand-file-name "mcp" root))
         successor identity)
    (cl-flet ((replace-after-probe (stale)
                ;; Another editor reclaims the same stale node first.
                (when stale
                  (delete-file socket)
                  (setq successor (make-network-process
                                   :name "romacs-mcp-ert-successor"
                                   :family 'local :service socket
                                   :server t :noquery t)
                        identity (romacs-mcp--socket-id socket)))
                stale))
      (unwind-protect
          (progn
            (delete-process (make-network-process
                             :name "romacs-mcp-ert-dead" :family 'local
                             :service socket :server t :noquery t))
            (advice-add 'romacs-mcp--stale-socket-id
                        :filter-return #'replace-after-probe)
            (should-error (romacs-mcp-start socket))
            (should-not romacs-mcp--listener)
            (should (process-live-p successor))
            (should (equal identity (romacs-mcp--socket-id socket))))
        (advice-remove 'romacs-mcp--stale-socket-id #'replace-after-probe)
        (when successor (delete-process successor))
        (romacs-mcp-stop)
        (delete-directory root t)))))

(defun romacs-mcp-test--pump (predicate)
  "Accept process output until PREDICATE returns non-nil."
  (with-timeout (10 (ert-fail "Condition not reached within 10 seconds"))
    (while (not (funcall predicate))
      (accept-process-output nil 0.05))))

(ert-deftest romacs-mcp-connections-leave-no-buffers ()
  "Accepted, rejected and stopped connections leave no buffer behind.
Like GNU `server-start', the listener has a filter, so
`server_accept_connection' gives accepted connections none."
  (let* ((root (romacs-test-socket-directory "romacs-mcp-buffers-"))
         (socket (expand-file-name "mcp" root))
         (line (concat (json-serialize
                        (romacs-mcp--object
                         "jsonrpc" "2.0" "id" 1 "method" "initialize" "params"
                         (romacs-mcp--object
                          "protocolVersion" "2025-06-18"
                          "capabilities" (romacs-mcp--object)
                          "clientInfo" (romacs-mcp--object))))
                       "\n"))
         (replies 0)
         (before (buffer-list))
         clients)
    (cl-flet ((connect ()
                (let ((client (make-network-process
                               :name "romacs-mcp-ert-client" :family 'local
                               :service socket :coding 'utf-8 :noquery t
                               :filter (lambda (_ chunk)
                                         (cl-incf replies (cl-count ?\n chunk))))))
                  (push client clients)
                  (process-send-string client line)
                  client))
              (new-buffers ()
                ;; GNU creates internal buffers such as
                ;; " *code-conversion-work*" lazily; they are not per-connection.
                (cl-remove-if (lambda (buffer)
                                (or (memq buffer before)
                                    (string-prefix-p " " (buffer-name buffer))))
                              (buffer-list))))
      (unwind-protect
          (progn
            (romacs-mcp-start socket)
            (dotimes (i 3)
              (let ((client (connect)))
                (romacs-mcp-test--pump (lambda () (= replies (1+ i))))
                (should (= 1 (length romacs-mcp--peers)))
                (delete-process client)
                (romacs-mcp-test--pump (lambda () (null romacs-mcp--peers)))
                (should-not (new-buffers))))
            ;; Fill the quota, then one more connection is rejected.  Wait
            ;; for each accept: a connect beyond the listen backlog blocks.
            (setq replies 0 clients nil)
            (dotimes (i (1+ romacs-mcp--peer-limit))
              (connect)
              (romacs-mcp-test--pump
               (lambda () (or (= (length romacs-mcp--peers) (1+ i))
                              (cl-some (lambda (c) (not (process-live-p c))) clients)))))
            (romacs-mcp-test--pump
             (lambda () (and (= replies romacs-mcp--peer-limit)
                             (= 1 (cl-count-if-not #'process-live-p clients)))))
            (should (= romacs-mcp--peer-limit (length romacs-mcp--peers)))
            (should-not (cl-some #'process-buffer romacs-mcp--peers))
            (should-not (new-buffers))
            (mapc #'delete-process clients)
            (romacs-mcp-test--pump (lambda () (null romacs-mcp--peers)))
            (should-not (new-buffers))
            ;; Stopping with connections still open leaves none either.
            (setq replies 0 clients nil)
            (dotimes (_ 2) (connect))
            (romacs-mcp-test--pump (lambda () (= replies 2)))
            (romacs-mcp-stop)
            (should-not romacs-mcp--peers)
            (should-not (new-buffers)))
        (mapc #'delete-process clients)
        (romacs-mcp-stop)
        (delete-directory root t)))))

(ert-deftest romacs-mcp-close-keeps-adopted-user-buffers ()
  "Closing a connection never kills a buffer it merely adopted.
A connection accepted by an earlier version of this library, whose
listener had no filter, adopted any existing buffer named like the
listener, as `server_accept_connection' uses `get-buffer-create'.
Like `delete-process', retiring it must leave that buffer alone."
  (let* ((root (romacs-test-socket-directory "romacs-mcp-adopt-"))
         (socket (expand-file-name "mcp" root))
         (buffers (list (generate-new-buffer "romacs-mcp <1>")
                        (generate-new-buffer "romacs-mcp <2>")))
         clients)
    (dolist (buffer buffers)
      (with-current-buffer buffer (insert "User draft: preserve me.\n")))
    (unwind-protect
        (progn
          (romacs-mcp-start socket)
          (dotimes (i 2)
            (push (make-network-process
                   :name "romacs-mcp-ert-client" :family 'local
                   :service socket :noquery t :filter #'ignore)
                  clients)
            (romacs-mcp-test--pump (lambda () (= (length romacs-mcp--peers) (1+ i))))
            (set-process-buffer (cl-find-if-not #'process-buffer romacs-mcp--peers)
                                (nth i buffers)))
          ;; One peer disconnects; the other is retired by stop.
          (delete-process (cadr clients))
          (romacs-mcp-test--pump (lambda () (= 1 (length romacs-mcp--peers))))
          (romacs-mcp-stop)
          (should-not romacs-mcp--peers)
          (dolist (buffer buffers)
            (should (buffer-live-p buffer))
            (should (buffer-modified-p buffer))
            (should (equal "User draft: preserve me.\n"
                           (with-current-buffer buffer (buffer-string))))))
      (mapc #'delete-process clients)
      (romacs-mcp-stop)
      (mapc #'kill-buffer buffers)
      (delete-directory root t))))

(ert-deftest romacs-mcp-filter-never-evaluates ()
  (let ((calls nil))
    (cl-letf (((symbol-function 'romacs-mcp--enqueue)
               (lambda (_peer message &optional failure) (push (or failure message) calls)))
              ((symbol-function 'romacs-mcp--dispatch)
               (lambda (&rest _) (ert-fail "Filter executed tool"))))
      (romacs-mcp--frame nil (encode-coding-string
                              "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/list\"}" 'utf-8))
      (romacs-mcp--frame nil "{bad}")
      (should (= 2 (length calls)))
      (should (= -32700 (car (car calls)))))))

(ert-deftest romacs-mcp-tool-notification-does-not-mutate ()
  (let ((calls nil))
    (cl-letf (((symbol-function 'romacs-mcp--enqueue)
               (lambda (&rest _) (setq calls t))))
      (romacs-mcp--frame nil "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"params\":{}}")
      (should-not calls))))

(ert-deftest romacs-mcp-peer-queue-quota ()
  (dolist (global '(nil t))
    (let* ((peer (make-pipe-process :name "burst" :noquery t))
           (romacs-mcp--peers (list peer))
           (romacs-mcp--queued (make-hash-table :test #'equal))
           (romacs-mcp--queue (and global (make-list 64 (list :peer 'other))))
           (romacs-mcp-admission-paused t)
           (frames (cl-loop for id from 1 to 20 collect
                            (format "{\"jsonrpc\":\"2.0\",\"id\":%d,\"method\":\"tools/call\"}" id)))
           replies)
      (unwind-protect
          (cl-letf (((symbol-function 'romacs-mcp--send)
                     (lambda (_ response) (push response replies))))
            (process-put peer 'generation romacs-mcp--generation)
            (romacs-mcp--filter peer frames)
            (should (process-live-p peer))
            (should (= (length romacs-mcp--queue) (if global 64 16)))
            (should (equal (mapcar (lambda (r) (gethash "id" r)) replies)
                           (number-sequence 20 (if global 1 17) -1)))
            (dolist (reply replies)
              (should (string-match-p "not executed" (gethash "message" (gethash "error" reply)))))
            (romacs-mcp--filter peer '("{\"jsonrpc\":\"2.0\",\"id\":21,\"method\":\"tools/call\",\"params\":{\"name\":\"romacs_call_outcome\"}}"))
            (should (gethash "error" (car replies)))
            (should-not (gethash "result" (car replies))))
        (when (process-live-p peer) (delete-process peer))))))

(ert-deftest romacs-mcp-reconnects-share-reserved-handshake-room ()
  (dolist (method '("romacs/hello" "initialize" "notifications/initialized"))
    (let* ((a (make-pipe-process :name "first" :noquery t))
           (b (make-pipe-process :name "second" :noquery t))
           (romacs-mcp--peers (list a b))
           (romacs-mcp--queued (make-hash-table :test #'equal))
           (romacs-mcp--queue (make-list 64 (list :peer 'other)))
           (romacs-mcp-admission-paused t)
           (notification (equal method "notifications/initialized"))
           replies)
      (unwind-protect
          (cl-letf (((symbol-function 'romacs-mcp--send)
                     (lambda (_ response) (push response replies))))
            (dolist (peer (list a b)) (process-put peer 'generation romacs-mcp--generation))
            (dotimes (id 3)
              (romacs-mcp--filter
               a (list (format "{\"jsonrpc\":\"2.0\",\"method\":\"%s\"%s}" method
                               (if notification "" (format ",\"id\":%d" id))))))
            (romacs-mcp--filter b '("{\"jsonrpc\":\"2.0\",\"method\":\"romacs/hello\",\"id\":0}"))
            (should (and (process-live-p a) (process-live-p b)))
            (should (equal (mapcar (lambda (r) (plist-get r :peer)) (nthcdr 64 romacs-mcp--queue))
                           (list a b)))
            (should (equal (mapcar (lambda (r) (gethash "id" r)) replies)
                           (unless notification '(2 1)))))
        (dolist (peer (list a b)) (when (process-live-p peer) (delete-process peer)))))))

(ert-deftest romacs-mcp-malformed-code-not-silently-truncated ()
  (let ((romacs-mcp-test-effect nil))
    (should-error
     (romacs-mcp--eval
      (romacs-mcp--object
       "instance" (gethash "instance" (romacs-mcp-identity))
       "code" ") (setq romacs-mcp-test-effect t)")))
    (should-not romacs-mcp-test-effect)))

(ert-deftest romacs-mcp-legacy-metadata-preserves-era ()
  (cl-letf (((symbol-function 'process-get) (lambda (_peer _key) 'ready)))
    (dolist (meta (list (romacs-mcp--object)
                        (romacs-mcp--object "progressToken" "ert-progress")
                        (romacs-mcp--object "example.com/context" "fixture")))
      (should (= 0 (hash-table-count
                    (romacs-mcp--dispatch
                     'peer (romacs-mcp--object "method" "ping" "params"
                                               (romacs-mcp--object "_meta" meta)))))))))

(ert-deftest romacs-mcp-dual-era-explicit-modern-validation ()
  (cl-letf (((symbol-function 'process-get) (lambda (_peer _key) 'ready)))
    (dolist (key '("io.modelcontextprotocol/protocolVersion"
                   "io.modelcontextprotocol/clientCapabilities"
                   "io.modelcontextprotocol/clientInfo"))
      (should-error
       (romacs-mcp--dispatch
        'peer (romacs-mcp--object "method" "ping" "params"
                                  (romacs-mcp--object "_meta"
                                                       (romacs-mcp--object key :null))))
       :type 'romacs-mcp-protocol-error))))

(ert-deftest romacs-mcp-unsupported-version-exact-data ()
  (let* ((failure
          (should-error
           (romacs-mcp--modern-p
            (romacs-mcp--object
             "_meta" (romacs-mcp--object
                      "io.modelcontextprotocol/protocolVersion" "1900-01-01"
                      "io.modelcontextprotocol/clientCapabilities" (romacs-mcp--object))))
           :type 'romacs-mcp-protocol-error))
         (data (nth 3 failure)))
    (should (= -32022 (nth 1 failure)))
    (should (equal "1900-01-01" (gethash "requested" data)))
    (should (equal ["2026-07-28" "2025-11-25" "2025-06-18"] (gethash "supported" data)))
    (should (= 2 (hash-table-count data)))))

(ert-deftest romacs-mcp-modern-ping-complete ()
  (cl-letf (((symbol-function 'process-get) (lambda (_peer _key) 'ready)))
    (let ((result
           (romacs-mcp--dispatch
            'peer (romacs-mcp--object
                   "method" "ping" "params"
                   (romacs-mcp--object
                    "_meta" (romacs-mcp--object
                             "io.modelcontextprotocol/protocolVersion" romacs-mcp--modern
                             "io.modelcontextprotocol/clientCapabilities" (romacs-mcp--object)))))))
      (should (equal "complete" (gethash "resultType" result))))))

;; Callers read state and then write it here, so a wait in between loses
;; another turn's change.  These are the file calls a turn may wait in.
(ert-deftest romacs-mcp-write-private-calls-nothing-that-waits ()
  (let* ((directory (make-temp-file "mcp-write-" t)) (file (expand-file-name "state" directory))
         (waits (lambda (&rest _) (error "Another turn could run here"))))
    (unwind-protect
        (progn
          (with-temp-file file (insert "old"))
          (cl-letf (((symbol-function 'make-temp-file) waits)
                    ((symbol-function 'file-attributes) waits)
                    ((symbol-function 'directory-files) waits))
            (romacs-mcp-write-private file (lambda () (insert "new"))))
          (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string)) "new"))
          (should (= (file-modes file) #o600))
          (should (equal (directory-files directory nil directory-files-no-dot-files-regexp) '("state"))))
      (delete-directory directory t))))

;;; Sends to a peer that does not read

(defun romacs-mcp-test--with-blocked-peer (function)
  "Call FUNCTION with a peer whose socket is full, its reader and a timer.
The reader is stopped and keeps what it reads in its `read' property.  The
timer ends a peer still blocked after 5 seconds and marks it `rescued'.
Nothing else of the session's endpoint or timers is seen."
  (let* ((timer-list nil) (timer-idle-list nil) (undo-auto-current-boundary-timer nil)
         (romacs-mcp--peers nil) (romacs-mcp--closing nil) (romacs-mcp--active nil)
         (romacs-mcp--queue nil) (romacs-mcp--queued (make-hash-table :test #'equal))
         (romacs-mcp--subscriptions nil) (romacs-mcp--deferred nil)
         (romacs-mcp--deferred-index (make-hash-table :test #'equal))
         (romacs-mcp--deferred-timer nil) (romacs-mcp--deferred-alarm nil)
         (romacs-mcp-peer-close-functions nil)
         (admit (lambda (_ peer _) (push peer romacs-mcp--peers)))
         root server reader peer safety)
    (unwind-protect
        (let ((socket (expand-file-name "mcp" (setq root (romacs-test-socket-directory "romacs-mcp-blocked-")))))
          (setq server (make-network-process
                        :name "romacs-mcp-ert-server" :server t :family 'local :service socket :noquery t
                        :coding 'no-conversion :filter #'ignore :log admit)
                reader (make-network-process
                        :name "romacs-mcp-ert-reader" :family 'local :service socket :noquery t :coding 'no-conversion
                        :filter (lambda (reader chunk) (process-put reader 'read (concat (process-get reader 'read) chunk)))))
          (romacs-mcp-test--pump (lambda () romacs-mcp--peers))
          (setq peer (car romacs-mcp--peers)
                safety (run-at-time 5 nil (lambda () (process-put peer 'rescued t) (delete-process peer))))
          (stop-process reader)
          (should-not (romacs-process-send-nowait peer (concat (make-string 1000000 ?x) "\n")))
          (funcall function peer reader safety))
      (when safety (cancel-timer safety))
      ;; One the server took can be there before `peer' is set.
      (dolist (process (cl-list* server reader peer romacs-mcp--peers))
        (when (process-live-p process) (delete-process process)))
      (when root (delete-directory root t)))))

(ert-deftest romacs-mcp-blocked-send-closes-and-unindexes-its-peer ()
  "A peer that reads no reply is closed in time, with what it asked for."
  (romacs-mcp-test--with-blocked-peer
   (lambda (peer _reader safety)
     (let ((romacs-mcp-send-timeout 0.05)
           (queued (mapcar (lambda (peer) (list :peer peer :message (romacs-mcp--object "id" 2))) (list peer 'other))))
       (setq romacs-mcp--queue (copy-sequence queued))
       (dolist (request queued) (puthash (cons (plist-get request :peer) 2) request romacs-mcp--queued))
       (should-not (romacs-mcp--send (list :peer peer :generation romacs-mcp--generation)
                                     (romacs-agent-rpc-result 1 "unread")))
       (should-not (process-get peer 'rescued))
       (should-not (process-live-p peer))
       (should-not romacs-mcp--peers)
       (should (equal romacs-mcp--queue (cdr queued)))
       (should (equal (hash-table-keys romacs-mcp--queued) '((other . 2))))
       (should-not (process-get peer 'send-timer))
       (should (equal timer-list (list safety)))))))

(ert-deftest romacs-mcp-nested-sends-keep-their-order-and-no-timer ()
  "A reply sent while another waits for the peer goes out whole after it.
Neither leaves the timer that would close the peer later."
  (romacs-mcp-test--with-blocked-peer
   (lambda (peer reader safety)
     (let* ((romacs-mcp-send-timeout 60)
            (request (list :peer peer :generation romacs-mcp--generation))
            (replies (mapcar (lambda (id) (romacs-agent-rpc-result id "read")) '(1 2)))
            outer inner)
       (run-at-time 0 nil (lambda ()
                            (setq outer (process-get peer 'send-timer))
                            ;; The peer reads once both wait.
                            (run-at-time 0.02 nil #'continue-process reader)
                            (setq inner (romacs-mcp--send request (cadr replies)))))
       (should (romacs-mcp--send request (car replies)))
       (should-not (process-get peer 'rescued))
       (should outer)
       (should inner)
       (should-not (process-get peer 'send-timer))
       (should (equal timer-list (list safety)))
       (romacs-mcp-test--pump (lambda () (= 3 (cl-count ?\n (process-get reader 'read)))))
       (should (equal (cdr (split-string (process-get reader 'read) "\n" t))
                      (mapcar (lambda (reply) (string-trim-right (romacs-mcp--wire reply))) replies)))))))

;; Keep the established public ERT entry point inclusive of optional reads.
(require 'romacs-mcp-responsive-tests)
(require 'romacs-mcp-negotiation-tests)
(require 'romacs-mcp-reply-tests)

(provide 'romacs-mcp-tests)
;;; romacs-mcp-tests.el ends here
