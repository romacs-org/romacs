;;; romacs-mail-restart-tests.el --- Mail across warm restart -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'ert-x)
(require 'romacs-mail-send)
(require 'warm-restart)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-buffer-test-support))

(ert-deftest romacs-mail-quit-asks-once-for-queued-or-unanswered-sends ()
  (romacs-mail-test-buffers--excursion
    (let* ((romacs-mail--conn (romacs-mail--conn-make))
           (romacs-mail--was-connected nil)
           (romacs-mail--reconnect-delay 0.25)
           (noninteractive t) (questions 0) answer)
      (cl-letf (((symbol-function 'romacs-mail--socket-live-p) #'always)
                ((symbol-function 'romacs-agent-rpc-send) #'ignore)
                ((symbol-function 'yes-or-no-p) (lambda (_) (cl-incf questions) (if (eq answer 'quit) (signal 'quit nil) answer))))
        (cl-flet ((quit-p () (run-hook-with-args-until-failure 'kill-emacs-query-functions)))
          (romacs-mail-request "send" nil #'ignore)
          (romacs-mail-request "send" nil #'ignore)
          (should (quit-p))
          (should (zerop questions))
          (let ((noninteractive nil))
            (should-not (quit-p))
            (should (= questions 1))
            (romacs-mail--ready romacs-mail--conn)
            (romacs-mail--receive romacs-mail--conn (romacs-agent-rpc-object "id" 2))
            (setq answer 'quit)
            (should (condition-case nil (progn (quit-p) nil) (quit t)))
            (setq answer t)
            (should (quit-p))
            (should (= questions 3))
            (romacs-mail--receive romacs-mail--conn (romacs-agent-rpc-object "id" 3))
            (romacs-mail-request "search" nil #'ignore)
            (romacs-mail-request "send" nil #'ignore #'ignore)
            (should (quit-p))
            (should (= questions 3))
            (romacs-mail-request "send" nil #'ignore)
            (cl-letf (((symbol-function 'romacs-mail--schedule-reconnect) #'ignore))
              (romacs-mail--drop romacs-mail--conn))
            (should (quit-p))
            (setq romacs-mail--conn (romacs-mail--conn-make))
            (romacs-mail-request "send" nil #'ignore)
            (romacs-mail--refuse romacs-mail--conn "outdated" "Cannot send")
            (romacs-mail-request "send" nil #'ignore)
            (should (quit-p))
            (should (= questions 3))))))))

(ert-deftest romacs-mail-restart-waits-for-a-cold-index ()
  (romacs-mail-test-buffers--excursion
    (let ((romacs-mail--conn nil) (romacs-mail--was-connected nil) (romacs-mail--reconnect-delay 0.25)
          (starts 0) timer sent failed ready)
      (cl-letf (((symbol-function 'romacs-mail--spawn-daemon)
                 (lambda () (cl-incf starts)))
                ((symbol-function 'romacs-mail--try-socket) (lambda (_) ready))
                ((symbol-function 'romacs-mail--notify) #'ignore)
                ((symbol-function 'run-at-time)
                 (lambda (delay _repeat fn &rest args)
                   (setq timer (list delay fn args))))
                ((symbol-function 'romacs-mail--dispatch-request)
                 (lambda (_ method &rest _) (push method sent))))
        (romacs-mail-request "search" nil (lambda (_ err) (setq failed err)))
        ;; Advance past the initial ten seconds without sleeping.
        (dotimes (_ 201)
          (apply (cadr timer) (caddr timer)))
        (should-not failed)
        (should (>= (car timer) 1))
        (romacs-mail-request "sync" nil)
        (should (= starts 1))
        (dotimes (_ 140)
          (apply (cadr timer) (caddr timer)))
        (should-not failed)
        (setq ready t)
        (apply (cadr timer) (caddr timer))
        (romacs-mail--ready romacs-mail--conn) ; Its hello, answered.
        (should (equal (nreverse sent) '("configure" "search" "sync")))))))

(ert-deftest romacs-mail-restart-launch-error-keeps-the-short-timeout ()
  (romacs-mail-test-buffers--excursion
    (let ((romacs-mail--conn nil) (romacs-mail--was-connected nil)
          failed)
      (cl-letf (((symbol-function 'romacs-mail--program) (lambda () "missing"))
                ((symbol-function 'executable-find) #'ignore)
                ((symbol-function 'call-process) (lambda (&rest _) (error "No daemon")))
                ((symbol-function 'romacs-mail--try-socket) #'ignore)
                ((symbol-function 'romacs-mail--notify) #'ignore)
                ((symbol-function 'run-at-time) (lambda (&rest _) t)))
        (romacs-mail-request "search" nil (lambda (_ err) (setq failed err)))
        (dotimes (_ 201) (romacs-mail--retry-connect))
        (should (equal (gethash "kind" (gethash "data" failed)) "unavailable"))
        (should-not romacs-mail--conn)))))

(ert-deftest romacs-mail-restart-cancels-startup-on-disconnect ()
  (romacs-mail-test-buffers--excursion
    (let ((romacs-mail--conn nil) (romacs-mail--was-connected nil)
          (romacs-mail--autostart-timer nil) (romacs-mail--reconnect-timer nil) (romacs-mail--reconnect-delay 0.25)
          failed)
      (cl-letf (((symbol-function 'romacs-mail--spawn-daemon) (lambda () t))
                ((symbol-function 'romacs-mail--try-socket) #'ignore))
        (romacs-mail-request "search" nil (lambda (_ err) (setq failed err)))
        (let ((conn romacs-mail--conn))
          (romacs-mail-disconnect)
          (should failed)
          (should-not (romacs-mail--conn-retry-timer conn))
          (should-not romacs-mail--conn))))))

;; A full listener makes the connect wait, and other turns run then.
(ert-deftest romacs-mail-restart-connect-that-waits-stays-the-one ()
  (romacs-mail-test-buffers--excursion
    (dolist (attempt '(first retry))
      (dolist (meanwhile '(request disconnect quit))
        (ert-info ((format "%s attempt, %s" attempt meanwhile))
          (let ((romacs-mail--conn nil) (romacs-mail--was-connected nil)
                (romacs-mail--autostart-timer nil) (romacs-mail--reconnect-timer nil) (romacs-mail--reconnect-delay 0.25)
                (refuse (eq attempt 'retry)) (connects 0) (failed 0) proc conn)
            (cl-letf (((symbol-function 'romacs-mail--spawn-daemon) (lambda () t))
                      ((symbol-function 'run-at-time) (lambda (&rest _) (timer-create)))
                      ((symbol-function 'make-network-process)
                       (lambda (&rest _)
                         (when refuse (error "No listener"))
                         (cl-incf connects)
                         (setq conn romacs-mail--conn)
                         (if (eq meanwhile 'disconnect) (romacs-mail-disconnect)
                           (romacs-mail-request "sync" nil))
                         (when (eq meanwhile 'quit) (signal 'quit nil))
                         (setq proc (make-pipe-process :name "mail-test" :buffer nil :noquery t)))))
              (unwind-protect
                  (progn
                    (romacs-mail-request "search" nil (lambda (_ err) (when err (cl-incf failed))))
                    (when refuse
                      (setq refuse nil)
                      (romacs-mail--retry-connect))
                    (should (= connects 1))
                    (should (eq (not (romacs-mail--conn-retry-timer conn)) (not (eq meanwhile 'quit))))
                    (if (eq meanwhile 'disconnect)
                        (progn (should-not romacs-mail--conn)
                               (should-not (process-live-p proc))
                               (should (= failed 1)))
                      (should (eq conn romacs-mail--conn))
                      (should (eq (not (romacs-mail--socket-live-p conn)) (eq meanwhile 'quit)))
                      (should (= failed 0))
                      (should (equal (sort (mapcar #'car (romacs-mail--conn-queued conn)) #'string<)
                                     '("search" "sync")))))
                (when proc (delete-process proc))))))))))

;; A daemon that retires leaves its queue to the next, which can be given up.
(ert-deftest romacs-mail-restart-queue-of-a-retired-daemon-is-answered ()
  (romacs-mail-test-buffers--excursion
    (dolist (given-up '(nil t))
      (ert-info ((format "Given up: %s" given-up))
        (let* ((conn (romacs-mail--conn-make :retiring t)) (romacs-mail--conn conn)
               (romacs-mail--was-connected nil) (romacs-mail--autostart-timer nil)
               (romacs-mail--reconnect-timer nil) (romacs-mail--reconnect-delay 0.25) (failed nil))
          (cl-letf (((symbol-function 'romacs-mail--try-socket)
                     (lambda (_) (when given-up (romacs-mail-disconnect)) t)))
            (dolist (method '("tag" "search"))
              (push (list method nil (lambda (_ _err) (push method failed)) nil) (romacs-mail--conn-queued conn)))
            (romacs-mail--drop conn)
            (if given-up
                (should (equal failed '("search" "tag")))
              (should-not failed)
              (should (equal (mapcar #'car (romacs-mail--take-queued romacs-mail--conn)) '("tag" "search"))))))))))

(defvar gnus-message-archive-group)

(defun romacs-mail-restart-tests--write-draft (draft dir)
  (let* ((entry (seq-find (lambda (item) (eq (plist-get item :buffer) draft))
                          (plist-get (warm-restart-plan) :buffers)))
         (image (expand-file-name "draft.image" dir)))
    (should (eq (plist-get entry :strategy) 'file))
    (warm-restart-write (list :buffers (list entry)) image)))

(defun romacs-mail-restart-tests--roundtrip (compose check)
  (romacs-mail-test-buffers--with-drafts
    (let ((user-mail-address "sender@example.invalid") (user-full-name "Sender")
          (headers '(("From" . "sender@example.invalid")))
          (buffers (make-hash-table :test #'equal)))
      (funcall compose "reader@example.invalid" "Example" headers)
      (goto-char (point-max))
      (insert "unsent body")
      (let* ((draft (current-buffer))
             (text (buffer-string))
             (file buffer-file-name)
             (data (warm-restart--read (romacs-mail-restart-tests--write-draft draft dir)))
             (record (car (plist-get (car data) :buffers))))
        (should (kill-buffer draft))
        (should-not (warm-restart--restore-one record (cdr data) buffers))
        (with-current-buffer (gethash (plist-get record :id) buffers)
          (should (eq major-mode 'message-mode))
          (should (equal file buffer-file-name))
          (should (buffer-modified-p))
          (should (equal text (buffer-string)))
          (funcall check))))))

(ert-deftest romacs-mail-restart-restores-draft-transport-and-capture ()
  (romacs-mail-restart-tests--roundtrip
   (lambda (&rest args)
     (apply #'romacs-mail-compose args)
     (message-replace-header "Fcc" "added-after-compose"))
   (lambda ()
     (should romacs-mail-compose-minor-mode)
     (should (eq message-send-mail-function #'romacs-mail-send-it))
     (should (eq message-fcc-handler-function #'ignore))
     (should-not gnus-message-archive-group)
     (run-hooks 'message-send-hook)
     (should (equal message-romacs-mail-pending-draft (cons (current-buffer) (buffer-string)))))))

(ert-deftest romacs-mail-restart-transport-without-compose-keys ()
  (romacs-mail-restart-tests--roundtrip
   (lambda (&rest args)
     (apply #'romacs-mail-compose args)
     (romacs-mail-compose-minor-mode -1))
   (lambda ()
     (should-not romacs-mail-compose-minor-mode)
     (should (eq message-send-mail-function #'romacs-mail-send-it))
     (should (memq #'romacs-mail-send--capture-draft message-send-hook))
     (should (eq message-fcc-handler-function #'ignore))
     (should-not gnus-message-archive-group))))

(defun romacs-mail-restart-tests--intercept-reply ()
  (should (eq message-send-mail-function #'romacs-mail-send-it))
  (let ((draft (buffer-string))
        dispatched)
    (cl-letf (((default-value 'message-send-mail-function)
               (lambda () (ert-fail "Send buffer lost the Romacs transport")))
              ((symbol-function 'romacs-mail-send--spool-path) #'ignore)
              ((symbol-function 'romacs-mail-send--write-spool) #'ignore)
              ((symbol-function 'romacs-mail-send--dispatch-spool)
               (lambda (_path _from text target &rest _)
                 (setq dispatched (list text target)))))
      (run-hooks 'message-send-hook)
      (message-send-mail))
    (should (equal (car dispatched) draft))
    (should (equal (cadr dispatched) "original@example.invalid"))))

(ert-deftest romacs-mail-restart-keeps-reply-target ()
  (romacs-mail-restart-tests--roundtrip
   (lambda (&rest _)
     (ert-with-temp-file original :suffix "-romacs-mail"
       :text "Message-ID: <original@example.invalid>\nFrom: reader@example.invalid\nSubject: Example\n\n"
       (romacs-mail-reply
        (romacs-agent-rpc-object "mail" "original@example.invalid" "path" original
                                "body" "Original text"))))
   (lambda ()
     (let ((context (romacs-mail-send-context)))
       (should (equal (plist-get context :mode) "reply"))
       (should (equal (plist-get context :replied-id) "original@example.invalid")))
     (romacs-mail-restart-tests--intercept-reply))))

(ert-deftest romacs-mail-restart-respects-draft-transport-override ()
  (romacs-mail-restart-tests--roundtrip
   (lambda (&rest args)
     (apply #'romacs-mail-compose args)
     (setq-local message-send-mail-function #'ignore))
   (lambda ()
     (should (eq message-send-mail-function #'ignore))
     (should-not (memq #'romacs-mail-send--capture-draft message-send-hook)))))

(ert-deftest romacs-mail-restart-compose-keys-alone-do-not-select-transport ()
  (romacs-mail-restart-tests--roundtrip
   (lambda (&rest args)
     (apply #'message-mail args)
     (romacs-mail-compose-minor-mode 1))
   (lambda ()
     ;; Turned on by hand, not by the package's compose: not the draft's data.
     (should-not romacs-mail-compose-minor-mode)
     (should (eq message-send-mail-function (default-value 'message-send-mail-function)))
     (should-not (memq #'romacs-mail-send--capture-draft message-send-hook)))))

(defun romacs-mail-restart-tests--send ()
  "Send the current message to an outbox that takes it and says nothing."
  (let ((message-interactive nil) (message-confirm-send nil))
    (cl-letf (((symbol-function 'romacs-mail-send--spool-path) #'ignore)
              ((symbol-function 'romacs-mail-send--write-spool) #'ignore)
              ((symbol-function 'romacs-mail-send--dispatch-spool) #'ignore))
      (message-send))))

(defun romacs-mail-restart-tests--restart (dir)
  "Go from the current buffer to its copy after a restart, its image in DIR.
Return the restore's problems."
  (let* ((buffers (make-hash-table :test #'equal))
         (data (warm-restart--read (romacs-mail-restart-tests--write-draft (current-buffer) dir)))
         (record (car (warm-restart--prepare (car data)))))
    (should (kill-buffer))
    (prog1 (warm-restart--restore-one record (cdr data) buffers)
      (set-buffer (gethash (plist-get record :id) buffers)))))

(defun romacs-mail-restart-tests--compose (to)
  "Start a message to TO, and return its buffer."
  (romacs-mail-compose to "Example" '(("From" . "sender@example.org")))
  (goto-char (point-max))
  (insert "body")
  (current-buffer))

(defun romacs-mail-restart-tests--sent (&optional saved)
  "Send a message, its draft first saved when SAVED, and restart twice.
Each time it is back as it was left: unmodified, under its name, sent."
  (romacs-mail-test-buffers--with-drafts
    (romacs-mail-restart-tests--compose "reader@example.org")
    (when saved (save-buffer))
    (romacs-mail-restart-tests--send)
    (let ((name (buffer-name)) (file buffer-file-name) asked)
      (dotimes (_ 2)
        (should-not (buffer-modified-p))
        ;; A draft on disk is reopened, without the undo of the headers added.
        (let ((problems (romacs-mail-restart-tests--restart dir)))
          (unless saved (should-not problems)))
        (should (equal (list name file) (list (buffer-name) buffer-file-name)))
        (should (derived-mode-p 'message-mode)))
      (should-not (buffer-modified-p))
      (should (string-suffix-p "body\n" (buffer-string)))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (prompt) (setq asked prompt) nil)))
        (should-error (romacs-mail-restart-tests--send)))
      (should (string-match-p "Already sent" asked)))))

;; Its string is made as the draft is dressed, before the text a restart brings back.
(ert-deftest romacs-mail-restart-a-draft-s-header-line-has-its-subject-or-failure ()
  "One that may have gone says so after each restart, until the answer that it went."
  (romacs-mail-test-buffers--with-drafts
    (cl-letf (((symbol-function 'romacs-mail--notify) #'ignore)
              (romacs-mail-send--last-failed nil) (inhibit-message t))
      (romacs-mail-send--failed (list :draft (concat "Subject: Hi\n" mail-header-separator "\nbody"))
                                (romacs-mail--error "unconfirmed" "No answer 50%"))
      (set-buffer (plist-get romacs-mail-send--last-failed :buffer)))
    (dotimes (_ 2)
      (should-not (romacs-mail-restart-tests--restart dir))
      (let ((at (string-search "Maybe sent" header-line-format)))
        (should at)
        (should (string-search "No answer 50%" (get-text-property at 'help-echo header-line-format)))))
    (romacs-mail-send-draft-went (current-buffer))
    (should (string-search "Compose" header-line-format))
    (set-buffer-modified-p nil)
    (kill-buffer)
    (romacs-mail-restart-tests--compose "reader@example.org")
    (message-replace-header "Subject" "Save 50% now")
    (should (string-search "Save 50%% now" header-line-format))
    (romacs-mail-restart-tests--restart dir)
    (should (string-search "Save 50%% now" header-line-format))))

(ert-deftest romacs-mail-restart-keeps-a-draft-in-doubt-when-a-retry-is-refused ()
  (romacs-mail-test-buffers--with-drafts
    (cl-letf (((symbol-function 'romacs-mail--notify) #'ignore)
              ((symbol-function 'romacs-mail-send--spool-path) #'ignore)
              ((symbol-function 'romacs-mail-send--write-spool) #'ignore)
              ((symbol-function 'romacs-mail-request)
               (lambda (_method _params callback) (funcall callback nil (romacs-mail--error "unavailable" "gone"))))
              ((symbol-function 'y-or-n-p) #'always)
              (message-interactive nil) (message-confirm-send nil)
              (romacs-mail-send--last-failed nil) (inhibit-message t))
      (romacs-mail-restart-tests--compose "reader@example.org")
      (romacs-mail-send--failed (list :draft (buffer-string)) (romacs-mail--error "unconfirmed" "No answer"))
      (set-buffer (plist-get romacs-mail-send--last-failed :buffer))
      (should-not (romacs-mail-restart-tests--restart dir))
      (setq romacs-mail-send--last-failed nil)
      (message-send)
      (set-buffer (plist-get romacs-mail-send--last-failed :buffer))
      (should (string-search "Maybe sent" header-line-format))
      (should (memq 'mail message-sent-message-via)))))

(ert-deftest romacs-mail-draft-header-line-names-the-keys-bound-now ()
  "Also where it says that the draft was not sent, which no edit takes away."
  (romacs-mail-test-buffers--with-drafts
    (dolist (failed '(nil "Send failed: refused"))
      (with-current-buffer
          (if failed (romacs-mail-send--reopen-draft (concat "Subject: Hi\n" mail-header-separator "\nbody") nil failed)
            (romacs-mail-restart-tests--compose "reader@example.org"))
        (should (string-search "C-c C-c" header-line-format))
        (let ((map (copy-keymap romacs-mail-compose-minor-mode-map)))
          (keymap-set map "C-c C-c" #'ignore)
          (keymap-set map "C-c C-z" #'message-send-and-exit)
          (setq-local minor-mode-overriding-map-alist `((romacs-mail-compose-minor-mode . ,map))))
        (run-hook-with-args 'pre-redisplay-functions (selected-window))
        (should (string-search "C-c C-z" header-line-format))
        (should-not (string-search "C-c C-c" header-line-format))
        (message-replace-header "Subject" "Other")
        (should (string-search (or failed "Other") header-line-format))
        (set-buffer-modified-p nil)
        (kill-buffer)))))

(ert-deftest romacs-mail-draft-header-line-leaves-a-command-its-match ()
  "A command that edits a draft by what it matched goes on with that match."
  (romacs-mail-test-buffers--with-drafts
    (romacs-mail-restart-tests--compose "reader@example.org")
    (message-replace-header "Subject" "=?ISO-8859-1?Q?Caf=E9?=")
    (goto-char (point-max))
    (insert "\n=?ISO-8859-1?Q?Th=E9?=")
    (dolist (place '("^Subject: " "^body\n"))
      (goto-char (point-min))
      (re-search-forward place)
      (mail-unquote-printable-region (point) (line-end-position) t))
    (should (string-search "Subject: Café\n" (buffer-string)))
    (should (string-suffix-p "\nThé" (buffer-string)))
    (should (string-search "Café" header-line-format))))

(ert-deftest romacs-mail-restart-sent-mail-is-no-unsaved-draft ()
  "A message sent from a draft never saved comes back sent, not unsaved."
  (romacs-mail-restart-tests--sent))

(ert-deftest romacs-mail-restart-sent-mail-keeps-its-saved-draft ()
  "A message sent from a draft saved on disk comes back sent, visiting it."
  (romacs-mail-restart-tests--sent t))

(ert-deftest romacs-mail-restart-text-written-after-sending-is-unsaved ()
  "Text added to a sent message and saved is unsaved once its file is gone."
  (romacs-mail-test-buffers--with-drafts
    (romacs-mail-restart-tests--compose "reader@example.org")
    (romacs-mail-restart-tests--send)
    (goto-char (point-max))
    (insert "more")
    (save-buffer)
    (delete-file buffer-file-name)
    ;; As Dired does when it renames the directory of a file.
    (clear-visited-file-modtime)
    (romacs-mail-restart-tests--restart dir)
    (should (string-search "more" (buffer-string)))
    (should (buffer-modified-p))))

(ert-deftest romacs-mail-restart-messages-of-one-second-are-kept-apart ()
  "Messages started at once have drafts of their own, on disk and here."
  (romacs-mail-test-buffers--with-drafts
    (let* ((second (format-time-string "%Y%m%d-%H%M%S")) (stamp (symbol-function 'format-time-string))
           (messages (cl-letf (((symbol-function 'format-time-string)
                                (lambda (format &rest args)
                                  (apply stamp (string-replace "%Y%m%d-%H%M%S" second format) args))))
                       (write-region "" nil (expand-file-name (concat "*message*-" second) dir) nil 'silent)
                       (list (romacs-mail-restart-tests--compose "one@example.org")
                             (romacs-mail-restart-tests--compose "two@example.org")))))
      (cl-loop for message in messages for to in '("one@example.org" "two@example.org") for suffix in '("-2" "-3")
               do (with-current-buffer message
                    (romacs-mail-restart-tests--send)
                    (should-not (romacs-mail-restart-tests--restart dir))
                    (should (derived-mode-p 'message-mode))
                    (should (string-suffix-p (concat second suffix) buffer-file-name))
                    (should (string-search (concat "To: " to) (buffer-string))))))))

(ert-deftest romacs-mail-drains-send-reply-before-quit ()
  (romacs-mail-test-buffers--excursion
    (let* ((process (make-pipe-process :name "mail-replies" :buffer nil :noquery t))
           (conn (romacs-mail--conn-make))
           (pending (romacs-mail--conn-pending conn))
           sent)
      (unwind-protect
          (progn
            (process-put process 'romacs-mail-conn conn)
            (puthash 1 (cons "show" (lambda (&rest _) (signal 'minibuffer-quit nil))) pending)
            (puthash 2 (cons "send" (lambda (result _err) (setq sent result))) pending)
            (should (condition-case nil
                        (romacs-mail--filter process '("{\"id\":1}" "{\"id\":2,\"result\":2}"))
                      (minibuffer-quit t)))
            (should (equal sent 2))
            (should (zerop (hash-table-count pending))))
        (delete-process process)))))

(ert-deftest romacs-mail-continued-draft-stays-modified ()
  (romacs-mail-test-buffers--with-drafts
    (let ((draft (romacs-mail-restart-tests--compose "reader@example.org")))
      (should (buffer-modified-p))
      (romacs-mail-compose nil nil nil t)
      (should (eq (current-buffer) draft))
      (should (buffer-modified-p)))))

(ert-deftest romacs-mail-reopened-draft-shows-intervening-bcc ()
  (romacs-mail-test-buffers--excursion
    (let* ((text (concat "In-Reply-To: <a@example.org>\nBcc: b@example.org\n"
                         "References: <a@example.org>\n" mail-header-separator "\nbody"))
           (draft (romacs-mail-send--reopen-draft text nil)))
      (unwind-protect
          (with-current-buffer draft
            (goto-char (point-min))
            (search-forward "b@example.org")
            (should-not (get-char-property (1- (point)) 'display)))
        (with-current-buffer draft (set-buffer-modified-p nil))
        (kill-buffer draft)))))

(ert-deftest romacs-mail-spawn-keeps-the-send-queued-during-connect ()
  (romacs-mail-test-buffers--excursion
    (let* ((romacs-mail--conn nil)
           (process-environment (copy-sequence process-environment))
           (dir (file-truename (make-temp-file "mail-runtime-" t)))
           (attrs (symbol-function 'file-attributes))
           queued checked)
      (setenv "XDG_RUNTIME_DIR" nil)
      (unwind-protect
          (cl-letf (((symbol-function 'romacs-mail-runtime--dirs)
                     (lambda () (list dir (expand-file-name "services" dir))))
                    ((symbol-function 'romacs-mail--program) (lambda () "fixture"))
                    ((symbol-function 'romacs-mail--open-socket)
                     (lambda (_)
                       (unless queued
                         (setq queued t)
                         (romacs-mail-request "send" nil))
                       (error "No socket yet")))
                    ((symbol-function 'file-attributes)
                     (lambda (path &rest args)
                       (when (and queued (not checked) (equal path dir))
                         (setq checked t)
                         (romacs-mail-request "status" nil))
                       (apply attrs path args)))
                    ((symbol-function 'run-at-time) (lambda (&rest _) (timer-create)))
                    ((symbol-function 'executable-find) #'ignore)
                    ((symbol-function 'call-process) #'ignore))
            (romacs-mail-connect)
            (should checked)
            (should (equal (mapcar #'car (romacs-mail--take-queued romacs-mail--conn))
                           '("send" "status"))))
        (delete-directory dir t)))))

(ert-deftest romacs-mail-wide-reply-quotes-list-name ()
  (romacs-mail-restart-tests--roundtrip
   (lambda (&rest _)
     (ert-with-temp-file original
       :suffix ".eml"
       :text "Message-ID: <list@example.invalid>\nFrom: 'foo@example.org' via List <list@example.org>\nTo: bar@example.net <bar@example.net>\nSubject: Example\n\n"
       (romacs-mail-reply
        (romacs-agent-rpc-object "mail" "list@example.invalid" "path" original
                                 "body" "Original text") t)))
   (lambda ()
     (should (equal (message-fetch-field "to") "\"'foo@example.org' via List\" <list@example.org>"))
     (should (string-match-p "bar@example\\.net" (message-fetch-field "cc"))))))

;; Red when an error meets a toast that cannot show: a script ends, or its callbacks never run.
(ert-deftest romacs-mail-a-refusal-in-batch-is-printed-and-answered ()
  (romacs-mail-test-buffers--excursion
    (let ((process-environment (cons "XDG_RUNTIME_DIR" process-environment))
          (romacs-mail--conn nil) (romacs-mail--was-connected nil) (errors nil) (printed nil))
      (skip-unless (not (eql (user-uid) (file-attribute-user-id (file-attributes "/usr")))))
      (cl-letf (((symbol-function 'romacs-service-core-private-ancestors) (lambda (&rest _) '("/usr" "/usr/services")))
                ((symbol-function 'romacs-layer-notify) (lambda (&rest _) (error "Unknown terminal type")))
                ((symbol-function 'message) (lambda (format &rest args) (unless inhibit-message (push (apply #'format format args) printed)))))
        (romacs-mail-request "status" nil (lambda (_ err) (push err errors)))
        (should (length= errors 1))
        (should (string-search "not owned" (romacs-mail-error-text (car errors))))
        (should (seq-some (lambda (text) (string-search "not owned" text)) printed))
        (let ((conn (setq romacs-mail--conn (romacs-mail--conn-make))))
          (push (list "status" nil (lambda (_ err) (push err errors)) nil) (romacs-mail--conn-queued conn))
          (romacs-mail--give-up conn "No answer")
          (should (equal (romacs-mail-error-text (car errors)) "No answer")))))))

;;; romacs-mail-restart-tests.el ends here
