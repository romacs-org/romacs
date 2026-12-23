;;; romacs-mail-restart-tests.el --- Mail across warm restart -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'ert-x)
(require 'romacs-mail-send)
(require 'warm-restart)

(ert-deftest romacs-mail-restart-waits-for-a-cold-index ()
  (let ((romacs-mail--conn nil) (romacs-mail--was-connected nil)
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
      (romacs-mail--handle-hello romacs-mail--conn (romacs-agent-rpc-object))
      (should (equal (nreverse sent) '("configure" "search" "sync"))))))

(ert-deftest romacs-mail-restart-launch-error-keeps-the-short-timeout ()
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
      (should-not romacs-mail--conn))))

(ert-deftest romacs-mail-restart-cancels-startup-on-disconnect ()
  (let ((romacs-mail--conn nil) (romacs-mail--was-connected nil)
        (romacs-mail--autostart-timer nil) (romacs-mail--reconnect-timer nil)
        failed)
    (cl-letf (((symbol-function 'romacs-mail--spawn-daemon) (lambda () t))
              ((symbol-function 'romacs-mail--try-socket) #'ignore))
      (romacs-mail-request "search" nil (lambda (_ err) (setq failed err)))
      (let ((conn romacs-mail--conn))
        (romacs-mail-disconnect)
        (should failed)
        (should-not (romacs-mail--conn-retry-timer conn))
        (should-not romacs-mail--conn)))))

(defvar gnus-message-archive-group)

(defun romacs-mail-restart-tests--write-draft (draft dir)
  (let* ((entry (seq-find (lambda (item) (eq (plist-get item :buffer) draft))
                          (plist-get (warm-restart-plan) :buffers)))
         (image (expand-file-name "draft.image" dir)))
    (should (eq (plist-get entry :strategy) 'file))
    (warm-restart-write (list :buffers (list entry)) image)))

(defun romacs-mail-restart-tests--roundtrip (compose check)
  (let* ((dir (make-temp-file "mail-restart-" t))
         (message-auto-save-directory dir)
         (user-mail-address "sender@example.invalid")
         (user-full-name "Sender")
         (headers '(("From" . "sender@example.invalid")))
         (buffers (make-hash-table :test #'equal))
         (kill-buffer-query-functions nil)
         draft)
    (unwind-protect
        (save-window-excursion
          (funcall compose "reader@example.invalid" "Example" headers)
          (setq draft (current-buffer))
          (goto-char (point-max))
          (insert "unsent body")
          (let* ((text (buffer-string))
                 (file buffer-file-name)
                 (data (warm-restart--read (romacs-mail-restart-tests--write-draft draft dir)))
                 (record (car (plist-get (car data) :buffers))))
            (should (kill-buffer draft))
            (should-not (warm-restart--restore-one record (cdr data) buffers))
            (setq draft (gethash (plist-get record :id) buffers))
            (with-current-buffer draft
              (should (eq major-mode 'message-mode))
              (should (equal file buffer-file-name))
              (should (buffer-modified-p))
              (should (equal text (buffer-string)))
              (funcall check))))
      (when (buffer-live-p draft) (kill-buffer draft))
      (delete-directory dir t))))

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
     (let ((romacs-mail-send--pending-draft nil))
       (run-hooks 'message-send-hook)
       (should (equal romacs-mail-send--pending-draft (buffer-string)))))))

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
  (let ((romacs-mail-send--pending-draft nil)
        (draft (buffer-string))
        dispatched)
    (cl-letf (((default-value 'message-send-mail-function)
               (lambda () (ert-fail "Send buffer lost the Romacs transport")))
              ((symbol-function 'romacs-mail-send--spool-path) #'ignore)
              ((symbol-function 'romacs-mail-send--write-spool) #'ignore)
              ((symbol-function 'romacs-mail-send--dispatch-spool)
               (lambda (_path _from text target)
                 (setq dispatched (list text target)))))
      (run-hooks 'message-send-hook)
      (message-send-mail))
    (should (equal (car dispatched) draft))
    (should (equal (cadr dispatched) "original@example.invalid"))))

(ert-deftest romacs-mail-restart-keeps-reply-target ()
  (romacs-mail-restart-tests--roundtrip
   (lambda (&rest _)
     (ert-with-temp-file original
       :text "Message-ID: <original@example.invalid>\nFrom: reader@example.invalid\nSubject: Example\n\n"
       (romacs-mail-reply
        (romacs-agent-rpc-object "message_id" "original@example.invalid" "path" original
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

(defmacro romacs-mail-restart-tests--with-drafts (&rest body)
  "Run BODY with a drafts directory `dir', then let its messages go."
  (declare (indent 0))
  `(let* ((dir (make-temp-file "mail-restart-" t))
          (message-auto-save-directory dir)
          (user-mail-address "sender@example.org")
          (kill-buffer-query-functions nil))
     (unwind-protect (save-window-excursion ,@body)
       (dolist (buffer (buffer-list))
         (when (string-prefix-p dir (or (buffer-file-name buffer) ""))
           (with-current-buffer buffer (set-buffer-modified-p nil))
           (kill-buffer buffer)))
       (delete-directory dir t))))

(defun romacs-mail-restart-tests--compose (to)
  "Start a message to TO, and return its buffer."
  (romacs-mail-compose to "Example" '(("From" . "sender@example.org")))
  (goto-char (point-max))
  (insert "body")
  (current-buffer))

(defun romacs-mail-restart-tests--sent (&optional saved)
  "Send a message, its draft first saved when SAVED, and restart twice.
Each time it is back as it was left: unmodified, under its name, sent."
  (romacs-mail-restart-tests--with-drafts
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

(ert-deftest romacs-mail-restart-sent-mail-is-no-unsaved-draft ()
  "A message sent from a draft never saved comes back sent, not unsaved."
  (romacs-mail-restart-tests--sent))

(ert-deftest romacs-mail-restart-sent-mail-keeps-its-saved-draft ()
  "A message sent from a draft saved on disk comes back sent, visiting it."
  (romacs-mail-restart-tests--sent t))

(ert-deftest romacs-mail-restart-text-written-after-sending-is-unsaved ()
  "Text added to a sent message and saved is unsaved once its file is gone."
  (romacs-mail-restart-tests--with-drafts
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
  (romacs-mail-restart-tests--with-drafts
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

;;; romacs-mail-restart-tests.el ends here
