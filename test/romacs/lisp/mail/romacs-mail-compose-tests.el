;;; romacs-mail-compose-tests.el --- Received mail in drafts -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'ert-x)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-daemon-test-support))
(require 'romacs-mail-show)
(require 'romacs-mail-send)
(require 'romacs-agent-mail-compose)

(defun romacs-mail-compose-tests--original (dir name body)
  "Make a message in DIR from NAME with BODY."
  (let ((file (expand-file-name "original.eml" dir)))
    (with-temp-file file
      (insert "From: \"" name "\" <ann@example.org>\nTo: me@example.org\n"
              "Subject: Plans\nMessage-ID: <plans@example.org>\n"
              "Date: Sun, 27 Dec 2026 10:00:00 +0200\n"
              "\n" body))
    (romacs-agent-rpc-object "mail" "plans@example.org" "path" file "body" body)))

(defun romacs-mail-compose-tests--encode (draft)
  "Return the outgoing body of DRAFT without contacting a transport."
  (let ((text (with-current-buffer draft (buffer-string))))
    (with-temp-buffer
      (insert text)
      (message-mode)
      (message-encode-message-body)
      (buffer-substring-no-properties (message-goto-body) (point-max)))))

(ert-deftest romacs-mail-received-tags-are-text ()
  "Citations, forwards, reopened drafts and agent text keep literal tags; user attachments work."
  (romacs-mail-test-buffers--excursion
    (ert-with-temp-directory dir :suffix "-compose"
      (let* ((default-directory (file-name-as-directory dir))
             (file (expand-file-name "local.bin" dir))
             (chosen (expand-file-name "chosen.txt" dir))
             (tag "<#part filename=local.bin><#/part>")
             (msg (romacs-mail-compose-tests--original dir (concat "Ann " tag) "Notes <#!part> <#part>\n"))
             (romacs-mail-accounts '(("me" :address "me@example.org" :name "Me"))))
        (with-temp-file file (insert "local contents"))
        (with-temp-file chosen (insert "chosen contents"))
        (dolist (kind '(reply all forward agent))
          (ert-info ((format "kind=%s" kind))
            (let* ((message-citation-line-function
                    (if (eq kind 'all) #'message-insert-formatted-citation-line
                      #'message-insert-citation-line))
                   (message-citation-line-format "%f wrote:\n")
                   (draft (pcase kind
                            ('agent (romacs-agent-mail--build-compose
                                     "reply" (romacs-agent-rpc-object "body" (concat "Thanks " tag)) msg))
                            ('forward (romacs-mail-forward msg) (current-buffer))
                            (_ (romacs-mail-reply msg (eq kind 'all)) (current-buffer)))))
              (unwind-protect
                  (with-current-buffer draft
                    (should (equal (romacs-agent-mail--compose-attachments draft) []))
                    (goto-char (point-max))
                    (mml-attach-file chosen "text/plain" nil "attachment")
                    (should (equal (romacs-agent-mail--compose-attachments draft) (vector chosen)))
                    (let ((wire (romacs-mail-compose-tests--encode draft)))
                      (should-not (string-search "application/octet-stream" wire))
                      (should-not (string-search (base64-encode-string "local contents" t) wire))
                      (should (string-search tag wire))
                      (should (string-search "Notes <#!part> <#part>" wire))
                      (when (eq kind 'agent)
                        (should (string-search (concat "Thanks " tag) wire)))
                      (should (string-search "chosen contents" wire))))
                (let ((kill-buffer-query-functions nil)) (kill-buffer draft))))))
        ;; Reopening a spooled wire message re-quotes literal tags in its body.
        (let ((spool (expand-file-name "failed.eml" dir)))
          (with-temp-file spool
            (insert "From: me@example.org\nTo: ann@example.org\nSubject: Re: Plans\n\n" tag "\n"))
          (let ((reopened (romacs-mail-send--reopen-draft nil spool)))
            (unwind-protect
                (let ((wire (romacs-mail-compose-tests--encode reopened)))
                  (should-not (string-search (base64-encode-string "local contents" t) wire))
                  (should (string-search tag wire)))
              (let ((kill-buffer-query-functions nil)) (kill-buffer reopened)))))))))

(defun romacs-mail-compose-tests--part-bytes (wire filename)
  "Decode the base64 body of the MIME part for FILENAME in WIRE directly."
  (with-temp-buffer
    (insert wire)
    (goto-char (point-min))
    (should (search-forward (concat "filename=" filename) nil t))
    (should (search-forward "\n\n" nil t))
    (let ((beg (point)))
      (should (re-search-forward "^--" nil t))
      (base64-decode-string
       (string-trim (buffer-substring-no-properties beg (match-beginning 0)))))))

(ert-deftest romacs-mail-forward-keeps-files ()
  "Forwarding keeps attachments visible, byte-exact, safe and removable."
  (romacs-mail-test-buffers--excursion
    (ert-with-temp-directory root :suffix "-forward"
      (romacs-mail-e2e--with-daemon root "me@example.org"
        (let ((default-directory (file-name-as-directory root))
              (local-file (expand-file-name "local.bin" root))
              (lf-script "#!/bin/sh\necho hi\n")
              (crlf-text "a\r\nb\r\n"))
          (with-temp-file local-file (insert "local contents"))
          (romacs-mail-e2e--write-msg
           root "Work/Inbox/cur" "100:2,S"
           (concat "From: Ann <ann@example.org>\nTo: me@example.org\nSubject: Plans\n"
                   "Message-ID: <plans@example.org>\nDate: Sun, 27 Dec 2026 10:00:00 +0200\n"
                   "MIME-Version: 1.0\nContent-Type: multipart/mixed; boundary=B\n\n"
                   "--B\nContent-Type: text/plain\n\nNotes\n"
                   "--B\nContent-Type: application/pdf\n"
                   "Content-Disposition: attachment; filename=\"report.pdf\"\n"
                   "Content-Transfer-Encoding: base64\n\nJVBERi0xLjQK\n"
                   "--B\nContent-Type: text/x-shellscript\n"
                   "Content-Disposition: attachment; filename=\"run.sh\"\n"
                   "Content-Transfer-Encoding: base64\n\n" (base64-encode-string lf-script t) "\n"
                   "--B\nContent-Type: text/plain\n"
                   "Content-Disposition: attachment; filename=\"crlf.txt\"\n"
                   "Content-Transfer-Encoding: base64\n\n" (base64-encode-string crlf-text t) "\n"
                   "--B\nContent-Type: text/plain\n"
                   "Content-Disposition: attachment; filename=\"a <#part filename=local.bin>.txt\"\n"
                   "Content-Transfer-Encoding: base64\n\nSGVsbG8K\n--B--\n"))
          (romacs-mail-e2e--indexed 1)
          (romacs-mail-show-flat "plans@example.org")
          (set-buffer (window-buffer))
          (should (romacs-mail-e2e--wait (lambda () romacs-mail-show--messages)))
          (execute-kbd-macro (kbd "f"))
          (should (romacs-mail-e2e--wait
                   (lambda () (eq (buffer-local-value 'major-mode (window-buffer)) 'message-mode))))
          (with-current-buffer (window-buffer)
            (unwind-protect
                (progn
                  (message-goto-body)
                  (should (search-forward "report.pdf" nil t))
                  (let ((wire (romacs-mail-compose-tests--encode (current-buffer))))
                    (should (string-search "report.pdf" wire))
                    (should (string-search "JVBERi0xLjQK" wire))
                    (should (equal (romacs-mail-compose-tests--part-bytes wire "run.sh") lf-script))
                    (should (equal (romacs-mail-compose-tests--part-bytes wire "crlf.txt") crlf-text))
                    (should (equal (romacs-mail-compose-tests--part-bytes
                                    wire "\"a <#part filename=local.bin>.txt\"")
                                   "Hello\n"))
                    (should-not (string-search (base64-encode-string "local contents" t) wire)))
                  (message-goto-body)
                  (search-forward "report.pdf")
                  (delete-region (search-backward "<#part") (search-forward "<#/part>"))
                  (let ((wire (romacs-mail-compose-tests--encode (current-buffer))))
                    (should-not (string-search "report.pdf" wire))
                    (should (equal (romacs-mail-compose-tests--part-bytes wire "run.sh") lf-script))))
              (let ((kill-buffer-query-functions nil)) (kill-buffer)))))))))

(ert-deftest romacs-mail-show-literal-percent ()
  "Percent signs in a shown message subject render literally in the header line."
  (romacs-mail-test-buffers--excursion
    (with-temp-buffer
      (romacs-mail-show-mode)
      (setq romacs-mail-show--expanded (make-hash-table :test #'equal))
      (let ((subject "Save 50%-70% off"))
        (setq romacs-mail-show--messages
              (list (romacs-agent-rpc-object "mail" "a@example.org" "subject" subject
                                             "from" "Ann" "date" 1000)))
        (romacs-mail-show--render)
        (let ((noninteractive nil))
          (should (string-search subject
                                 (format-mode-line header-line-format nil
                                                   (get-buffer-window (current-buffer))
                                                   (current-buffer)))))))))

(ert-deftest romacs-mail-first-draft-auto-saves ()
  "The first mail draft in an empty home creates the auto-save directory and saves."
  (romacs-mail-test-buffers--excursion
    (require 'romacs-defaults)
    (ert-with-temp-directory home :suffix "-mail-home"
      (let* ((process-environment (cons (concat "HOME=" home) process-environment))
             (user-emacs-directory (expand-file-name ".romacs/" home))
             (directory (expand-file-name "auto-save/" user-emacs-directory))
             (message-auto-save-directory (expand-file-name "Mail/drafts/" home))
             (romacs-mail-accounts '(("me" :address "me@example.org" :name "Me")))
             (was romacs-defaults-mode))
        (unwind-protect
            (progn
              (when was (romacs-defaults-mode -1))
              (mapc #'custom-reevaluate-setting romacs-defaults--session-options)
              (romacs-defaults-mode 1)
              (should-not (file-exists-p directory))
              (save-window-excursion
                (romacs-mail-compose "ann@example.org" "Plans")
                (unwind-protect
                    (let ((file buffer-auto-save-file-name))
                      (should (string-prefix-p directory file))
                      (message-goto-body)
                      (insert "Keep this draft")
                      (do-auto-save t t)
                      (should (file-readable-p file))
                      (with-temp-buffer
                        (insert-file-contents file)
                        (should (search-forward "Keep this draft" nil t))))
                  (let ((kill-buffer-query-functions nil)) (kill-buffer)))))
          (romacs-defaults-mode -1)
          (when was (romacs-defaults-mode 1)))))))

(ert-deftest romacs-mail-direct-cite-quotes-tags ()
  "Calling `message-cite-original' directly quotes MML tags in body and attribution."
  (romacs-mail-test-buffers--excursion
    (ert-with-temp-directory dir :suffix "-cite"
      (let* ((default-directory (file-name-as-directory dir))
             (file (expand-file-name "local.bin" dir))
             (tag "<#part filename=local.bin><#/part>"))
        (with-temp-file file (insert "local contents"))
        (with-temp-buffer
          (let ((message-auto-save-directory nil))
            (message-mode)
            (insert "To: ann@example.org\nSubject: Re: Plans\n" mail-header-separator "\n")
            (let ((start (point)))
              (insert "From: \"Ann " tag "\" <ann@example.org>\n"
                      "Subject: Plans\n\nBody " tag "\n")
              (push-mark (point) t t)
              (goto-char start)
              (let ((message-citation-line-function #'message-insert-citation-line))
                (message-cite-original)))
            (let ((wire (romacs-mail-compose-tests--encode (current-buffer))))
              (should-not (string-search (base64-encode-string "local contents" t) wire))
              (should (string-search (concat "\"Ann " tag "\"") wire))
              (should (string-search (concat "> Body " tag) wire)))))))))

(ert-deftest romacs-mail-agent-compose-flattens-headers ()
  "Agent compose flattens header newlines before opening the draft."
  (romacs-mail-test-buffers--excursion
    (ert-with-temp-directory dir :suffix "-agent-hdr"
      (let* ((default-directory (file-name-as-directory dir))
             (file (expand-file-name "local.bin" dir))
             (tag "<#part filename=local.bin><#/part>")
             (romacs-mail-accounts '(("me" :address "me@example.org" :name "Me")))
             (args (romacs-agent-rpc-object
                    "to" "ann@example.org"
                    "subject" (concat "Hi\nBcc: evil@example.org\n"
                                      mail-header-separator "\n" tag)
                    "body" "Hello")))
        (with-temp-file file (insert "local contents"))
        (let ((draft (romacs-agent-mail--build-compose "compose" args)))
          (unwind-protect
              (with-current-buffer draft
                (should-not (romacs-agent-mail--header-field "bcc"))
                (should (equal (romacs-agent-mail--compose-attachments draft) []))
                (let ((wire (romacs-mail-compose-tests--encode draft)))
                  (should-not (string-search (base64-encode-string "local contents" t) wire))
                  (should (string-search "Hello" wire))))
            (let ((kill-buffer-query-functions nil)) (kill-buffer draft))))))))

(ert-deftest romacs-mail-received-html-keeps-local-images-out ()
  "Resending HTML and forwarding decoded HTML as MML never attach local img files."
  (romacs-mail-test-buffers--excursion
    (ert-with-temp-directory dir :suffix "-html-img"
      (let* ((default-directory (file-name-as-directory dir))
             (img (expand-file-name "secret.png" dir))
             (raw (concat "From: Ann <ann@example.org>\nTo: me@example.org\n"
                          "Subject: Offer\nContent-Type: text/html\n\n"
                          "<p>Hi</p><img src=\"" img "\">\n")))
        (with-temp-file img (insert "PNG-SECRET-BYTES"))
        ;; 1. message-resend on non-MIME text/html mail
        (with-temp-buffer
          (insert raw)
          (let* ((sent nil)
                 (message-mail-user-agent nil)
                 (message-send-mail-function (lambda () (setq sent (buffer-string)) t))
                (message-confirm-send nil)
                (user-mail-address "me@example.org")
                (message-auto-save-directory nil))
            (message-resend "other@example.org")
            (should-not (string-search (base64-encode-string "PNG-SECRET-BYTES" t) sent))
            (should-not (string-search "multipart/related" sent))))
        ;; 2. message-forward with as-mime + show-mml + decoded-p
        (with-temp-buffer
          (insert raw)
          (let ((src (current-buffer)))
            (with-temp-buffer
              (let ((message-auto-save-directory nil)
                    (message-forward-as-mime t)
                    (message-forward-show-mml t)
                    (message-forward-decoded-p t))
                (message-mode)
                (insert "To: other@example.org\nSubject: Fwd: Offer\n" mail-header-separator "\n")
                (message-forward-make-body src)
                (let ((wire (romacs-mail-compose-tests--encode (current-buffer))))
                  (should-not (string-search (base64-encode-string "PNG-SECRET-BYTES" t) wire))
                  (should-not (string-search "multipart/related" wire)))))))))))

(ert-deftest romacs-mail-agent-forward-errors-and-cancel-with-attachment ()
  "Agent forward reports compose errors and creates no draft after cancel when attachments exist."
  (romacs-mail-test-buffers--excursion
    (require 'romacs-agent-mail-ops)
    (ert-with-temp-directory root :suffix "-agent-fwd-err"
      (romacs-mail-e2e--with-daemon root "me@example.org"
        (romacs-mail-e2e--write-msg
         root "Work/Inbox/cur" "100:2,S"
         (concat "From: Ann <ann@example.org>\nTo: me@example.org\nSubject: Plans\n"
                 "Message-ID: <plans@example.org>\nDate: Sun, 27 Dec 2026 10:00:00 +0200\n"
                 "MIME-Version: 1.0\nContent-Type: multipart/mixed; boundary=B\n\n"
                 "--B\nContent-Type: text/plain\n\nNotes\n"
                 "--B\nContent-Type: application/pdf\n"
                 "Content-Disposition: attachment; filename=\"report.pdf\"\n"
                 "Content-Transfer-Encoding: base64\n\nJVBERi0xLjQK\n--B--\n"))
        (romacs-mail-e2e--indexed 1)
        ;; 1. Error in compose after async attachment fetch rejects immediately instead of hanging.
        (let* ((deferred (romacs-agent-mail--draft
                          (romacs-agent-rpc-object
                           "action" "create" "mode" "forward"
                           "message" "plans@example.org"
                           "from" "nobody@invalid.example"
                           "show" :false)))
               (poll (nth 1 deferred))
               (cleanup (nth 3 deferred))
               (err-msg nil)
               (deadline (+ (float-time) 2.0)))
          (unwind-protect
              (while (and (null err-msg) (< (float-time) deadline))
                (condition-case err
                    (when (funcall poll) (ert-fail "Expected compose error"))
                  ((error quit) (setq err-msg (error-message-string err))))
                (unless err-msg
                  (accept-process-output nil 0.02)
                  (sleep-for 0.01)))
            (when (functionp cleanup) (funcall cleanup)))
          (should (and (stringp err-msg) (string-search "Unknown sender" err-msg))))
        ;; 2. Retiring the deferred call before part extraction finishes creates no draft.
        (let* ((before (buffer-list))
               (wanted t)
               (deferred (cl-letf (((symbol-function 'romacs-mcp-call-wanted-function)
                                    (lambda () (lambda () wanted))))
                           (romacs-agent-mail--draft
                            (romacs-agent-rpc-object
                             "action" "create" "mode" "forward"
                             "message" "plans@example.org"
                             "show" :false))))
               (cleanup (nth 3 deferred)))
          (setq wanted nil)
          (when (functionp cleanup) (funcall cleanup))
          (let ((deadline (+ (float-time) 0.4)))
            (while (< (float-time) deadline)
              (accept-process-output nil 0.02)))
          (should-not (seq-find (lambda (b)
                                  (and (not (memq b before))
                                       (eq (buffer-local-value 'major-mode b) 'message-mode)))
                                (buffer-list))))))))

(provide 'romacs-mail-compose-tests)
;;; romacs-mail-compose-tests.el ends here
