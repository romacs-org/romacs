;;; romacs-mail-restart-tests.el --- Unsent drafts across warm restart -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'ert-x)
(require 'romacs-mail-send)
(require 'warm-restart)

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

;;; romacs-mail-restart-tests.el ends here
