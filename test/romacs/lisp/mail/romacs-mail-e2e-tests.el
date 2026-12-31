;;; romacs-mail-e2e-tests.el --- End-to-end Lisp + daemon tests for romacs-mail -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Requires romacs-mail beside the host or named by ROMACS_MAIL_PROGRAM.

;;; Code:

(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-daemon-test-support))

(defvar desktop-buffer-major-mode)

(ert-deftest romacs-mail-e2e-index-wait-ends-without-a-reply ()
  "A silent daemon must not extend the HTML test's five-second limit."
  (romacs-mail-test-buffers--excursion
    (let ((now 0.0) (requests 0))
      (cl-letf (((symbol-function 'float-time) (lambda () now))
                ((symbol-function 'accept-process-output)
                 (lambda (_process seconds) (cl-incf now seconds)))
                ((symbol-function 'romacs-mail-request)
                 (lambda (&rest _) (cl-incf requests))))
        (should-not (romacs-mail-e2e--wait-indexed 1 5.0))
        (should (> requests 1))
        (should (= now 5.0))))))

(ert-deftest romacs-mail-e2e-index-wait-accepts-a-late-first-reply ()
  "The first status arrives while the second request is still unanswered."
  (romacs-mail-test-buffers--excursion
    (let ((now 0.0) (first nil) (retried nil) (answered nil)
          (status (romacs-agent-rpc-object
                   "index" (romacs-agent-rpc-object "messages" 1 "indexing" :null))))
      (cl-letf (((symbol-function 'float-time) (lambda () now))
                ((symbol-function 'romacs-mail-request)
                 (lambda (_method _params callback)
                   (if first (setq retried t) (setq first callback))))
                ((symbol-function 'accept-process-output)
                 (lambda (_process seconds)
                   (cl-incf now seconds)
                   (when retried
                     (should-not answered)
                     (setq answered t)
                     (funcall first status nil)))))
        (should (romacs-mail-e2e--wait-indexed 1))))))

(ert-deftest romacs-mail-e2e-search-show-archive-fts-count ()
  (romacs-mail-test-buffers--excursion
    (let ((mail-root (make-temp-file "rmail-e2e-root-" t)))
      (unwind-protect
          (progn
            (romacs-mail-e2e--seed-maildir mail-root)
            (romacs-mail-e2e--with-daemon mail-root "allowed@example.org"
              (save-window-excursion
                ;; 1. Connect + hello + configure indexes the scratch Maildir.
                (romacs-mail-connect)
                (should (romacs-mail-e2e--wait #'romacs-mail-connected-p 5.0))
                (should (romacs-mail-e2e--wait-indexed 3))

                ;; 2. Search tag:inbox pages rows via romacs-rows-sql in newest DESC, id ASC order.
                (romacs-mail-search "tag:inbox")
                (let ((search-buf (get-buffer "*romacs-mail-search: tag:inbox*")))
                  (should search-buf)
                  (should (romacs-mail-e2e--wait
                           (lambda ()
                             (with-current-buffer search-buf
                               (and romacs-mail-search--source
                                    (= (length (romacs-list-shown-rows)) 2))))
                           5.0))
                  (with-current-buffer search-buf
                    (let ((rows (romacs-list-shown-rows)))
                      ;; Beta Thread (Dec 4) comes before Alpha Thread (Dec 3).
                      (should (string-match-p "Beta Thread" (aref (plist-get (nth 0 rows) :cells) 4)))
                      (should (string-match-p "Alpha Thread" (aref (plist-get (nth 1 rows) :cells) 4))))

                    ;; 3. Show Alpha Thread (2 messages, oldest first).
                    (let ((alpha-id "e2e-root-1@example.org"))
                      (let ((romacs-mail-thread-view 'flat))
                        (romacs-mail-show alpha-id))
                      (let ((show-buf (get-buffer (format "*romacs-mail-thread: %s*" alpha-id))))
                        (should show-buf)
                        (should (romacs-mail-e2e--wait
                                 (lambda ()
                                   (with-current-buffer show-buf
                                     (= (length romacs-mail-show--messages) 2)))
                                 5.0))
                        (with-current-buffer show-buf
                          (should (string-match-p "unique_e2e_token" (buffer-string)))
                          (should (string-match-p "Reply in Alpha Thread" (buffer-string)))))
                      ;; 3b. The same thread as a tree: reply under its parent, RET opens one message.
                      (let ((tree-buf (romacs-mail-show alpha-id)))
                        (should (romacs-mail-e2e--wait
                                 (lambda ()
                                   (with-current-buffer tree-buf
                                     (= (length romacs-mail-tree--visible) 2)))
                                 5.0))
                        (should-not (get-buffer (format "*romacs-mail-message: %s*" alpha-id)))
                        (with-current-buffer tree-buf
                          (should (equal (mapcar #'romacs-mail-tree-place-parent romacs-mail-tree--places)
                                         '(nil 0)))
                          ;; Snippets follow the rows; the list draws again when idle.
                          (should (romacs-mail-e2e--wait
                                   (lambda ()
                                     (romacs-list-rows-redraw)
                                     (string-match-p "Reply in Alpha Thread" (buffer-string)))
                                   5.0)))
                        (with-current-buffer tree-buf
                          (romacs-mail-tree-show-message))
                        (should (romacs-mail-e2e--wait
                                 (lambda ()
                                   (when-let* ((v (buffer-local-value 'romacs-mail-tree--viewer tree-buf)))
                                     (with-current-buffer v
                                       (= (length romacs-mail-show--messages) 1))))
                                 5.0))
                        (romacs-mail-show-quit)
                        (should (eq (current-buffer) tree-buf))
                        (quit-window)))

                    ;; 4. Archive Beta Thread (at point) and verify `changed` event schedules redraw.
                    (pop-to-buffer-same-window search-buf)
                    (goto-char (romacs-list-rows--from))
                    (setq e2e-changed-events nil)
                    (call-interactively #'romacs-mail-archive)
                    (should (romacs-mail-e2e--wait (lambda () e2e-changed-events) 5.0))
                    (should romacs-list-rows--due)
                    (should romacs-list-rows--timer)
                    ;; In batch mode idle timers do not run automatically; fire the scheduled timer.
                    (timer-event-handler romacs-list-rows--timer)
                    (should (= (length (romacs-list-shown-rows)) 1))
                    (should (string-match-p "Alpha Thread" (buffer-string)))
                    (should-not (string-match-p "Beta Thread" (buffer-string)))))

                ;; 5. Free-text search via FTS5 -> search_result_rows -> romacs-rows-sql.
                (romacs-mail-search "unique_e2e_token")
                (let ((fts-buf (get-buffer "*romacs-mail-search: unique_e2e_token*")))
                  (should fts-buf)
                  (should (romacs-mail-e2e--wait
                           (lambda ()
                             (with-current-buffer fts-buf
                               (and romacs-mail-search--source
                                    (= (length (romacs-list-shown-rows)) 1))))
                           5.0))
                  (with-current-buffer fts-buf
                    (should (string-match-p "Alpha Thread" (buffer-string)))))

                ;; 6. Count RPC.
                (let ((inbox-count nil)
                      (archived-count nil)
                      (fts-count nil))
                  (romacs-mail-request
                   "count" (romacs-agent-rpc-object "query" "tag:inbox")
                   (lambda (res _err) (setq inbox-count (gethash "count" res))))
                  (romacs-mail-request
                   "count" (romacs-agent-rpc-object "query" "tag:archived")
                   (lambda (res _err) (setq archived-count (gethash "count" res))))
                  (romacs-mail-request
                   "count" (romacs-agent-rpc-object "query" "unique_e2e_token")
                   (lambda (res _err) (setq fts-count (gethash "count" res))))
                  (should (romacs-mail-e2e--wait
                           (lambda () (and inbox-count archived-count fts-count))
                           5.0))
                  (should (eql inbox-count 1))
                  (should (eql archived-count 1))
                  (should (eql fts-count 1))))))
        (delete-directory mail-root t)))))

(defun romacs-mail-e2e--draft-p (buffer)
  "Whether BUFFER is a message this test writes."
  (and (romacs-mail-test-buffers--ours-p buffer) (with-current-buffer buffer (derived-mode-p 'message-mode))))

(defun romacs-mail-e2e--answer-to (command)
  "The headers of the mail COMMAND writes, once it is there."
  (dolist (b (buffer-list))
    (when (romacs-mail-e2e--draft-p b)
      (let ((kill-buffer-query-functions nil)) (with-current-buffer b (set-buffer-modified-p nil)) (kill-buffer b))))
  (call-interactively command)
  (let (draft)
    (should (romacs-mail-e2e--wait
             (lambda () (setq draft (seq-find #'romacs-mail-e2e--draft-p (buffer-list))))))
    (with-current-buffer draft
      (save-restriction
        (message-narrow-to-headers)
        (list (message-fetch-field "To") (message-fetch-field "References"))))))

(defun romacs-mail-e2e--open (way)
  "Open the first mail of the search shown and go to where its keys are.
WAY is `flat', `tree' for one mail opened from a tree, `row' for its row there."
  (goto-char (romacs-list-rows--from))
  (if (eq way 'flat)
      (call-interactively #'romacs-mail-search-show-thread)
    (call-interactively #'romacs-mail-search-tree)
    (should (romacs-mail-e2e--wait #'romacs-list-shown-rows))
    (goto-char (romacs-list-rows--from))
    (save-window-excursion (call-interactively #'romacs-mail-tree-show-message)))
  (let (view)
    (should (romacs-mail-e2e--wait
             (lambda () (setq view (seq-find (lambda (b) (and (romacs-mail-test-buffers--ours-p b)
                                                             (buffer-local-value 'romacs-mail-show--messages b)))
                                              (buffer-list))))))
    (unless (eq way 'row) (switch-to-buffer view))))

(ert-deftest romacs-mail-e2e-a-reply-to-mail-just-opened-has-its-headers ()
  "Opening unread mail renames its file before the view hears of it."
  (romacs-mail-test-buffers--excursion
    (pcase-dolist (`(,way ,command) '((flat romacs-mail-show-reply) (flat romacs-mail-show-reply-all)
                                      (tree romacs-mail-show-reply) (tree romacs-mail-show-reply-all)
                                      (row romacs-mail-tree-reply) (row romacs-mail-tree-reply-sender)))
      (let* ((mail-root (make-temp-file "rmail-e2e-reply-" t))
             (renamed (expand-file-name "Work/Inbox/cur/1.1:2,S" mail-root)))
        (unwind-protect
            (progn
              (romacs-mail-e2e--write-msg
               mail-root "Work/Inbox/cur" "1.1:2,"
               (concat "Message-ID: <list-1@example.org>\r\nReferences: <list-0@example.org>\r\n"
                       "From: Ann <ann@example.org>\r\nReply-To: List <list@example.org>\r\n"
                       "To: Me <me@example.org>\r\nSubject: Hello\r\n\r\nText.\r\n"))
              (romacs-mail-e2e--with-daemon mail-root "allowed@example.org"
                (save-window-excursion
                  (romacs-mail-connect)
                  (should (romacs-mail-e2e--wait #'romacs-mail-connected-p))
                  (should (romacs-mail-e2e--wait-indexed 1))
                  (romacs-mail-search "tag:unread")
                  (should (romacs-mail-e2e--wait (lambda () (and romacs-mail-search--source (romacs-list-shown-rows)))))
                  (setq e2e-changed-events nil)
                  ;; The key comes before the view takes up the new name.
                  (cl-letf (((symbol-function 'romacs-mail-show--on-changed) #'ignore))
                    (romacs-mail-e2e--open way)
                    (should (romacs-mail-e2e--wait (lambda () (and e2e-changed-events (file-exists-p renamed)))))
                    (ert-info ((format "%s %s" way command))
                      (save-window-excursion
                        (pcase-let ((`(,to ,references) (romacs-mail-e2e--answer-to command)))
                          (should (string-match-p "list@example\\.org" to))
                          (should-not (string-match-p "ann@example\\.org" to))
                          (should (string-match-p "list-0@example\\.org.*list-1@example\\.org" references))))
                      (call-interactively #'romacs-mail-view-raw)
                      (should (romacs-mail-e2e--wait (lambda () (get-file-buffer renamed))))
                      (kill-buffer (get-file-buffer renamed)))))))
          (delete-directory mail-root t))))))

(ert-deftest romacs-mail-e2e-refused-send-does-not-connect ()
  (romacs-mail-test-buffers--excursion
    (let ((mail-root (make-temp-file "rmail-e2e-refuse-" t)) (smtp nil) (connection nil))
      (unwind-protect
          (romacs-mail-e2e--with-daemon mail-root "allowed@example.org"
            (save-window-excursion
              (setq smtp (make-network-process
                          :name "mail-e2e-smtp" :server t :family 'ipv4 :host "127.0.0.1" :service t
                          :noquery t :filter #'ignore
                          :log (lambda (_server peer event)
                                 (setq connection event)
                                 (when peer (delete-process peer)))))
              (setf (plist-get (cdar romacs-mail-accounts) :smtp)
                    (format "127.0.0.1:%d" (process-contact smtp :service)))
              (romacs-mail-connect)
              (should (romacs-mail-e2e--wait #'romacs-mail-connected-p 5.0))
              (romacs-mail-compose "blocked@example.invalid" "Refused E2E Test")
              (message-goto-body)
              (insert "This send must be refused before connecting.")
              (should (eq message-send-mail-function #'romacs-mail-send-it))
              (let ((message-confirm-send nil) (message-bogus-addresses nil))
                (message-send-and-exit))
              (should (cl-some (lambda (x) (equal (car x) "Sending...")) e2e-toasts))
              (should (romacs-mail-e2e--wait
                       (lambda ()
                         (should-not connection)
                         (and (cl-some (lambda (x)
                                         (and (eq (cdr x) 'error)
                                              (equal (car x) "Send failed · draft kept")))
                                       e2e-toasts)
                              (when-let* ((draft (plist-get romacs-mail-send--last-failed :buffer)))
                                (and (string-prefix-p "*romacs-mail-failed-draft*" (buffer-name draft))
                                     (string-match-p "refused" (or (buffer-local-value 'header-line-format draft) ""))))))
                       5.0))))
        (when smtp (delete-process smtp))
        (delete-directory mail-root t)))))

(ert-deftest romacs-mail-e2e-html-open-and-toggle ()
  "End-to-end HTML extraction via real `romacs-mail' daemon and Lisp viewer."
  (romacs-mail-test-buffers--excursion
    (let ((mail-root (make-temp-file "rmail-e2e-html-" t)))
      (unwind-protect
          (progn
            (romacs-mail-e2e--write-msg
             mail-root "Work/Inbox/cur" "1010.1:2,S"
             (concat "Message-ID: <e2e-html@example.org>\r\n"
                     "From: Shop <shop@example.org>\r\n"
                     "To: Me <me@example.org>\r\n"
                     "Subject: Order Receipt\r\n"
                     "Date: Fri, 04 Dec 2026 12:00:00 +0000\r\n"
                     "MIME-Version: 1.0\r\n"
                     "Content-Type: multipart/related; boundary=\"rel\"\r\n\r\n"
                     "--rel\r\nContent-Type: text/html; charset=utf-8\r\n\r\n"
                     "<html><head><meta http-equiv=\"refresh\" content=\"0;url=https://evil.test\">"
                     "<script>alert(1)</script></head>"
                     "<body><p>Receipt</p><img src=\"cid:logo@shop\">"
                     "<img src=\"https://track.example/p.gif\"></body></html>\r\n"
                     "--rel\r\nContent-Type: image/png\r\nContent-ID: <logo@shop>\r\n"
                     "Content-Disposition: inline\r\nContent-Transfer-Encoding: base64\r\n\r\n"
                     "iVBORw0KGgo=\r\n--rel--\r\n"))
            (romacs-mail-e2e--with-daemon mail-root "allowed@example.org"
              (save-window-excursion
                (romacs-mail-connect)
                (should (romacs-mail-e2e--wait #'romacs-mail-connected-p 5.0))
                (should (romacs-mail-e2e--wait-indexed 1 5.0))
                (romacs-mail-search "tag:inbox")
                (let ((search-buf (get-buffer "*romacs-mail-search: tag:inbox*")))
                  (should (romacs-mail-e2e--wait
                           (lambda ()
                             (with-current-buffer search-buf
                               (and romacs-mail-search--source
                                    (= (length (romacs-list-shown-rows)) 1))))
                           5.0))
                  (let* ((tid "e2e-html@example.org")
                         (romacs-mail-thread-view 'flat)
                         (romacs-mail-html-display 'on-demand)
                         (romacs-mail-html-allow-scripts nil)
                         (romacs-mail-html-allow-remote-media nil)
                         (romacs-mail-html-block-forms t)
                         (opened-urls nil)
                         (fake-browser-buf nil))
                    (romacs-mail-show tid)
                    (let ((show-buf (get-buffer (format "*romacs-mail-thread: %s*" tid))))
                      (should (romacs-mail-e2e--wait
                               (lambda ()
                                 (with-current-buffer show-buf
                                   (= (length romacs-mail-show--messages) 1)))
                               5.0))
                      (with-current-buffer show-buf
                        (should (eq (gethash "has_html" (car romacs-mail-show--messages)) t))
                        (should (string-match-p "HTML view" (buffer-string)))
                        (cl-letf (((symbol-function 'romacs-browser-cef-runtime) (lambda () "/usr/lib/cef"))
                                  ((symbol-function 'romacs-browser-open-url)
                                   (lambda (url &optional new-buffer)
                                     (push url opened-urls)
                                     (if new-buffer
                                         (setq fake-browser-buf (generate-new-buffer "*web*"))
                                       fake-browser-buf))))
                          (romacs-mail-html-open)
                          (should (romacs-mail-e2e--wait (lambda () (= (length opened-urls) 1)) 5.0))
                          (let ((path1 (buffer-local-value 'romacs-mail-html--temp-file fake-browser-buf)))
                            (should (file-exists-p path1))
                            (should (eql (logand (file-modes path1) #o777) #o600))
                            (let ((html1 (with-temp-buffer (insert-file-contents path1) (buffer-string))))
                              (should (string-match-p "data:image/png;base64,iVBORw0KGgo=" html1))
                              (should (string-match-p "img-src data:;" html1))
                              (should (string-match-p "script-src 'none'" html1))
                              (should (string-match-p "form-action 'none'" html1))
                              (should-not (string-match-p "alert(1)" html1))
                              (should-not (string-match-p "refresh" html1)))
                            (with-current-buffer fake-browser-buf
                              (romacs-mail-html-toggle-remote-media))
                            (should (romacs-mail-e2e--wait (lambda () (= (length opened-urls) 2)) 5.0))
                            (let ((path2 (buffer-local-value 'romacs-mail-html--temp-file fake-browser-buf)))
                              (should (file-exists-p path2))
                              (should-not (file-exists-p path1))
                              (let ((html2 (with-temp-buffer (insert-file-contents path2) (buffer-string))))
                                (should (string-match-p "img-src data: https: http:" html2))
                                (should (string-match-p "script-src 'none'" html2)))
                              (kill-buffer fake-browser-buf)
                              (should-not (file-exists-p path2))))))))))))
        (delete-directory mail-root t)))))

;;; Across a restart

(defun romacs-mail-e2e--thread (query)
  "The thread holding the message QUERY finds."
  (let ((id nil))
    (romacs-mail-search query)
    (should (romacs-mail-e2e--wait
             (lambda () (setq id (plist-get (car (romacs-list-shown-rows)) :id)))))
    id))

(defun romacs-mail-e2e--restored (saved)
  "A tree or message view restored from SAVED, (NAME MODE . RECIPE), and shown."
  (let* ((desktop-buffer-major-mode (nth 1 saved))
         (buffer (romacs-desktop-view-restore nil (nth 0 saved) (nthcdr 2 saved))))
    (set-window-buffer (selected-window) buffer)
    (set-buffer buffer)
    (romacs--run-window-change-functions)
    buffer))

(ert-deftest romacs-mail-e2e-restored-mail-is-found-by-its-message-id ()
  "A new index numbers other mail as the saved: that is never shown."
  (romacs-mail-test-buffers--excursion
    (let ((root (make-temp-file "rmail-e2e-root-" t)) (other (make-temp-file "rmail-e2e-other-" t)) (saved nil) (thread nil))
      (unwind-protect
          (save-window-excursion
            (romacs-mail-e2e--seed-maildir root)
            (dotimes (i 3)
              (romacs-mail-e2e--write-msg
               other "Work/Inbox/cur" (format "%d.1:2,S" i)
               (format "Message-ID: <else-%d@example.org>\r\nFrom: Eve <eve@example.org>\r\nTo: Me <me@example.org>\r\nSubject: Private %d\r\nDate: Fri, 04 Dec 2026 12:00:00 +0000\r\n\r\nNot yours.\r\n" i i)))
            (romacs-mail-e2e--with-daemon root "allowed@example.org"
              (romacs-mail-e2e--indexed 3)
              (setq thread (romacs-mail-e2e--thread "from:alice"))
              (dolist (open (list (lambda () (romacs-mail-tree "e2e-root-1@example.org"))
                                  (lambda () (romacs-mail-show-flat "e2e-root-1@example.org" t))))
                (funcall open)
                (set-buffer (window-buffer))
                (should (romacs-mail-e2e--wait (lambda () (romacs-desktop-view-save nil))))
                (push `(,(buffer-name) ,major-mode . ,(romacs-desktop-view-save nil)) saved)
                (kill-buffer)))
            (romacs-mail-e2e--with-daemon other "allowed@example.org"
              (romacs-mail-e2e--indexed 3)
              ;; The number is some other thread's now.
              (should (memql thread (mapcar (lambda (n) (romacs-mail-e2e--thread (format "subject:%d" n))) '(0 1 2))))
              (dolist (view saved)
                (with-current-buffer (romacs-mail-e2e--restored view)
                  (should (romacs-mail-e2e--wait (lambda () (string-search "not found" (buffer-string)))))
                  (should-not (string-search "Private" (concat (buffer-name) (buffer-string))))
                  (kill-buffer))))
            (romacs-mail-e2e--with-daemon root "allowed@example.org"
              (romacs-mail-e2e--indexed 3)
              (dolist (view saved)
                (with-current-buffer (romacs-mail-e2e--restored view)
                  (should (romacs-mail-e2e--wait (lambda () (string-search "Alice" (buffer-string)))))
                  (should-not (romacs-desktop-view-recipe))
                  (kill-buffer)))
              ;; Read or restored, the unread message is still unread.
              (let ((unread nil))
                (romacs-mail-request "count" (romacs-agent-rpc-object "query" "tag:unread" "utc_offset" 0)
                                     (lambda (res _err) (setq unread (gethash "count" res))))
                (should (romacs-mail-e2e--wait (lambda () unread)))
                (should (= unread 1)))))
        (delete-directory root t)
        (delete-directory other t)))))

(defun romacs-mail-e2e--hold-filter-refresh ()
  "Refresh this tree and return a function delivering its filter reply or an error."
  (let ((request (symbol-function 'romacs-mail-request)) reply)
    (cl-letf (((symbol-function 'romacs-mail-request)
               (lambda (method params &optional callback admit)
                 (if (equal method "filter")
                     (funcall request method params
                              (lambda (result err)
                                (setq reply (lambda (&optional failure)
                                              (funcall callback (unless failure result) (or failure err)))))
                              admit)
                   (funcall request method params callback admit)))))
      (romacs-mail-tree-refresh)
      (should (romacs-mail-e2e--wait (lambda () reply)))
      reply)))

(ert-deftest romacs-mail-e2e-tree-filter-finds-new-replies ()
  "A refreshed tree keeps the selected match and can step to a new one."
  (romacs-mail-e2e--with-seeded-tree root
    (romacs-mail-tree-filter "reply")
    (should (romacs-mail-e2e--wait #'romacs-mail-tree--filter-ready-p))
    (let ((stale (romacs-mail-e2e--hold-filter-refresh)))
      (romacs-mail-point-seen)
      (should-error (romacs-mail-tag-all '(("pending"))) :type 'user-error)
      (romacs-mail-e2e--message root "34" "later" "Re: Alpha Thread reply"
                                "In-Reply-To: <e2e-root-1@example.org>")
      (romacs-mail-request "configure" (romacs-mail--configure-params))
      (should (romacs-mail-e2e--wait-indexed 4))
      (romacs-mail-tree-refresh)
      (should (romacs-mail-e2e--wait
               (lambda () (and (= 3 (length romacs-mail-tree--rows))
                               (not (romacs-mail-view-asked-p "tree"))
                               (romacs-mail-tree--filter-ready-p)))))
      (should (equal "e2e-reply-1@example.org" (romacs-mail-message-id (romacs-mail-tree--id-at-point))))
      (funcall stale)
      (romacs-mail-tree-next-matching)
      (should (equal "later@example.org" (romacs-mail-message-id (romacs-mail-tree--id-at-point)))))))

(ert-deftest romacs-mail-e2e-tree-filter-retries-after-failure ()
  "A failed refresh guards bulk actions and the next refresh restores the filter."
  (romacs-mail-e2e--with-seeded-tree root
    (romacs-mail-tree-filter "alice")
    (should (romacs-mail-e2e--wait #'romacs-mail-tree--filter-ready-p))
    (should (= 1 (length romacs-mail-tree--visible)))
    (funcall (romacs-mail-e2e--hold-filter-refresh) (romacs-mail--error "unavailable" "Disconnected"))
    (should (= 2 (length romacs-mail-tree--visible)))
    (romacs-mail-point-seen)
    (should-error (romacs-mail-tag-all '(("failed"))) :type 'user-error)
    (romacs-mail-tree-refresh)
    (should (romacs-mail-e2e--wait
             (lambda () (not (or (romacs-mail-view-asked-p "tree")
                                 (romacs-mail-view-asked-p "filter"))))))
    (should (romacs-mail-tree--filter-ready-p))
    (should (= 1 (length romacs-mail-tree--visible)))))

(ert-deftest romacs-mail-e2e-tree-failed-read-stays-unread ()
  "Opening the first message fails to mark it read.  Back from its reply finds it."
  (romacs-mail-e2e--with-seeded-tree root
    (make-directory (expand-file-name "Work/Inbox/cur/1000.1:2,S" root))
    (romacs-mail-point-seen)
    (save-window-excursion (romacs-mail-tree-show-message))
    (romacs-mail-tree-next-matching)
    (should (romacs-mail-e2e--wait (lambda () (and (rassq 'error e2e-toasts)
                                                   (not (romacs-mail-view-asked-p "tree"))))))
    (should (equal "e2e-reply-1@example.org" (romacs-mail-message-id (romacs-mail-tree--id-at-point))))
    (romacs-mail-tree-previous-unread)
    (should (equal "e2e-root-1@example.org" (romacs-mail-message-id (romacs-mail-tree--id-at-point))))))

(ert-deftest romacs-mail-e2e-tree-navigation-after-last-unread ()
  "Reading the last unread message removes search dimming and frees navigation."
  (romacs-mail-test-buffers--excursion
    (let ((root (make-temp-file "rmail-e2e-root-" t)))
      (unwind-protect
          (save-window-excursion
            (romacs-mail-e2e--seed-maildir root)
            (romacs-mail-e2e--with-daemon root "allowed@example.org"
              (romacs-mail-e2e--indexed 3)
              (set-buffer (romacs-mail-tree "e2e-root-1@example.org" "tag:unread"))
              (should (romacs-mail-e2e--wait (lambda () romacs-mail-tree--query-matches)))
              (romacs-mail-point-seen)
              (save-window-excursion (romacs-mail-tree-show-message))
              (should (romacs-mail-e2e--wait (lambda () (not romacs-mail-tree--query-matches))))
              (romacs-mail-tree-next-matching)
              (should (equal "e2e-reply-1@example.org" (romacs-mail-message-id (romacs-mail-tree--id-at-point))))))
        (delete-directory root t)))))

(defun romacs-mail-e2e--opened-reply ()
  "The reply's own buffer, opened from its thread's tree, with its message."
  (set-buffer (romacs-mail-tree "start@example.org"))
  (should (romacs-mail-e2e--wait (lambda () romacs-mail-tree--rows)))
  (romacs-mail-tree--goto (seq-find (lambda (name) (equal "reply@example.org" (romacs-mail-message-id name)))
                                    (hash-table-keys romacs-mail-tree--by-id)))
  (romacs-mail-point-seen)
  (romacs-mail-tree-show-message)
  (set-buffer (window-buffer))
  (should (romacs-mail-e2e--wait (lambda () romacs-mail-show--messages)))
  (current-buffer))

(defmacro romacs-mail-e2e--tagged (&rest body)
  "Run BODY, its `tag' requests kept from the daemon; return their queries."
  (declare (indent 0) (debug t))
  `(let ((queries nil) (ask (symbol-function 'romacs-mail-request)))
     (cl-letf (((symbol-function 'romacs-mail-request)
                (lambda (method params &rest rest)
                  (if (equal method "tag") (push (or (gethash "change" params) (gethash "query" params)) queries)
                    (apply ask method params rest)))))
       ,@body)
     queries))

(ert-deftest romacs-mail-e2e-restored-message-acts-on-the-thread-it-is-in-now ()
  "In a new index the thread's old number is another thread's.  All it
shows is the message: its thread is not archived unseen."
  (romacs-mail-test-buffers--excursion
    (let ((root (make-temp-file "rmail-e2e-root-" t)) (other (make-temp-file "rmail-e2e-other-" t))
          (saved nil) (was nil))
      (unwind-protect
          (save-window-excursion
            (romacs-mail-e2e--message root "1.1" "start" "Plans")
            (romacs-mail-e2e--message root "2.2" "reply" "Re: Plans" "In-Reply-To: <start@example.org>")
            (romacs-mail-e2e--message other "1.1" "else" "Private")
            (romacs-mail-e2e--with-daemon root "allowed@example.org"
              (romacs-mail-e2e--indexed 2)
              (setq was (romacs-mail-e2e--thread "subject:plans"))
              (with-current-buffer (romacs-mail-e2e--opened-reply)
                (setq saved `(,(buffer-name) ,major-mode . ,(romacs-desktop-view-save nil)))
                (kill-buffer)))
            (romacs-mail-e2e--with-daemon other "allowed@example.org"
              (romacs-mail-e2e--indexed 1)
              (romacs-mail-e2e--message other "2.2" "reply" "Re: Plans" "In-Reply-To: <start@example.org>")
              (romacs-mail-request "configure" (romacs-mail--configure-params))
              (romacs-mail-e2e--indexed 2)
              (let* ((now (romacs-mail-e2e--thread "subject:plans")) (name nil) (query nil))
                (should-not (eql now was))
                (should (eql was (romacs-mail-e2e--thread "subject:private")))
                (with-current-buffer (romacs-mail-e2e--restored saved)
                  (should (romacs-mail-e2e--wait (lambda () romacs-mail-show--messages)))
                  (setq name (gethash "mail" (elt romacs-mail-show--messages 0)) query (romacs-mail-term 'thread name))
                  (should (equal "reply@example.org" (romacs-mail-message-id name)))
                  (should (equal (romacs-mail-e2e--tagged (romacs-mail-tag-all '(("x")))) (list (romacs-mail-term 'id name))))
                  (dolist (command (list #'romacs-mail-show-archive-thread
                                         (lambda () (cl-letf (((symbol-function 'romacs-mail-show-quit) #'ignore))
                                                      (romacs-mail-show-archive-thread-then-exit)))))
                    (should-not
                     (romacs-mail-e2e--tagged
                      (should (string-search "press T to see its thread" (cadr (should-error (funcall command) :type 'user-error)))))))
                  (should (equal (plist-get (plist-get (romacs-mail--target) :stash) :query) query))
                  (romacs-mail-show-toggle-view))
                (with-current-buffer (window-buffer)
                  (should (derived-mode-p 'romacs-mail-tree-mode))
                  (should (romacs-mail-e2e--wait (lambda () romacs-mail-tree--rows)))
                  (should (eql romacs-mail-tree--number now))
                  (should (equal (mapcar (lambda (r) (romacs-mail-message-id (gethash "mail" r))) romacs-mail-tree--rows)
                                 '("reply@example.org")))))))
        (delete-directory root t)
        (delete-directory other t)))))

;;; Where the daemon is found

(ert-deftest romacs-mail-e2e-helper-path ()
  (romacs-mail-test-buffers--excursion
    (ert-with-temp-directory default-directory :suffix "-rmail"
      (let* ((cwd (file-truename "romacs-mail")) (invocation-directory (expand-file-name "host/"))
             (process-environment (list "ROMACS_MAIL_PROGRAM" (concat "PATH=" invocation-directory))))
        (make-directory invocation-directory)
        (write-region "#!/bin/sh\necho serve\n" nil cwd)
        (set-file-modes cwd #o700)
        (should-error (romacs-mail-e2e--program))
        (let ((romacs-mail-program cwd)) (should-error (romacs-mail-e2e--program)))
        (setenv "ROMACS_MAIL_PROGRAM" "./romacs-mail")
        (should (equal cwd (romacs-mail-e2e--program)))
        (setenv "ROMACS_MAIL_PROGRAM" "")
        (let ((invocation-directory (file-name-directory cwd))) (should (equal cwd (romacs-mail-e2e--program))))))))

(ert-deftest romacs-mail-a-directory-not-checked-gets-no-daemon ()
  "A quit ends the check before a daemon starts, and before one is stopped."
  (romacs-mail-test-buffers--excursion
    (let ((process-environment (cons "XDG_RUNTIME_DIR" process-environment)) (romacs-mail--conn nil))
      (cl-letf (((symbol-function 'romacs-service-ensure-private-dir) (lambda (_) (signal 'quit nil)))
                ((symbol-function 'romacs-mail--program) (lambda () "/bin/false"))
                ((symbol-function 'y-or-n-p) #'always)
                ((symbol-function 'make-process) (lambda (&rest _) (ert-fail "Ran the daemon's program")))
                ((symbol-function 'call-process) (lambda (&rest _) (ert-fail "Ran the daemon's program"))))
        (should-not (romacs-mail--spawn-daemon))
        (should (eq 'quit (condition-case nil (romacs-mail-restart-daemon) (quit 'quit))))))))

(ert-deftest romacs-mail-a-link-in-place-of-its-directory-is-refused ()
  "Without a login's directory: mail would be written where it leads."
  (romacs-mail-test-buffers--excursion
    (let* ((tmp (file-truename (make-temp-file "rmail-link-" t))) (own (expand-file-name "own" tmp))
           (process-environment (cons "XDG_RUNTIME_DIR" process-environment)))
      (unwind-protect
          (cl-letf (((symbol-function 'romacs-service-core-private-ancestors)
                     (lambda (&rest _) (list own (expand-file-name "services" own)))))
            (should (= #o700 (file-modes (romacs-mail-make-runtime-dir "outbox"))))
            (make-symbolic-link tmp (expand-file-name "mail/tmp" own))
            (should-error (romacs-mail-make-runtime-dir "tmp"))
            (delete-directory (expand-file-name "mail" own) t)
            (make-symbolic-link tmp (expand-file-name "mail" own))
            (should-error (romacs-mail-make-runtime-dir "outbox"))
            (should-not (file-exists-p (expand-file-name "outbox" tmp))))
        (delete-directory tmp t)))))

(ert-deftest romacs-mail-e2e-the-daemon-is-found-without-a-runtime-directory ()
  "As over some ssh logins and on macOS, or with the variable set empty.
The daemon Lisp starts, and the next after a restart, are where Lisp looks."
  (romacs-mail-test-buffers--excursion
    (dolist (unset '("XDG_RUNTIME_DIR" "XDG_RUNTIME_DIR="))
      (let* ((prog (romacs-mail-e2e--program))
             (tmp (file-truename (make-temp-file "rmail-run-" t)))
             (ancestors (symbol-function 'romacs-service-core-private-ancestors))
             (process-environment (append (list unset (concat "HOME=" tmp) (concat "TMPDIR=" tmp)
                                                (concat "XDG_DATA_HOME=" (expand-file-name "data" tmp)))
                                          process-environment))
             (default-directory (file-name-as-directory tmp)) (temporary-file-directory default-directory)
             (romacs-mail-program prog) (romacs-mail-root (expand-file-name "Mail" tmp)) (romacs-mail-accounts nil)
             (romacs-mail--autostart-timer nil) (romacs-mail--reconnect-timer nil)
             (romacs-mail--conn nil) (romacs-mail--was-connected nil) (romacs-mail--reconnect-delay 0.25))
        ;; What would be in /tmp is in TMP.
        (cl-letf (((symbol-function 'romacs-service-core-private-ancestors)
                   (lambda (runtime uid) (funcall ancestors (or runtime tmp) uid)))
                  ((symbol-function 'romacs-layer-notify) #'ignore))
          (unwind-protect
              (progn
                (make-directory romacs-mail-root)
                (romacs-mail-connect)
                (should (romacs-mail-e2e--wait #'romacs-mail-connected-p))
                (should (= #o700 (file-modes (file-name-directory (romacs-mail-socket-path)))))
                (let ((first romacs-mail--conn))
                  (romacs-mail-restart-daemon)
                  (should (romacs-mail-e2e--wait (lambda () (and (romacs-mail-connected-p)
                                                                 (not (eq first romacs-mail--conn))))))))
            (romacs-mail-disconnect)
            (call-process prog nil nil nil "stop" "--socket" (romacs-mail-socket-path))
            (delete-directory tmp t)))))))

(ert-deftest romacs-mail-another-user-s-socket-directory-is-refused ()
  "In /tmp it could be made first by someone who would read the mail."
  (romacs-mail-test-buffers--excursion
    (let ((process-environment (cons "XDG_RUNTIME_DIR" process-environment))
          (romacs-mail--conn nil) (romacs-mail--was-connected nil) (error nil) (toasts nil))
      (skip-unless (not (eql (user-uid) (file-attribute-user-id (file-attributes "/usr")))))
      (cl-letf (((symbol-function 'romacs-service-core-private-ancestors) (lambda (&rest _) '("/usr" "/usr/services")))
                ((symbol-function 'romacs-layer-notify) (lambda (text &rest _) (push text toasts)))
                ((symbol-function 'make-network-process) (lambda (&rest _) (ert-fail "Connected")))
                ((symbol-function 'romacs-mail--spawn-daemon) (lambda () (ert-fail "Started a daemon"))))
        (romacs-mail-request "status" nil (lambda (_ err) (setq error err)))
        (should error)
        (should (string-search "not owned" (car toasts)))
        (should-not romacs-mail--conn)
        (should-error (romacs-mail-send--spool-path))))))

(provide 'romacs-mail-e2e-tests)
;;; romacs-mail-e2e-tests.el ends here
