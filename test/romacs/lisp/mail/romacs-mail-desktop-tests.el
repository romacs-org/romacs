;;; romacs-mail-desktop-tests.el --- Mail views across a restart  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Against the fake daemon of romacs-mail-test-support.el: no mail but the
;; fixtures' is read.

;;; Code:

(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-desktop-test-support))

;;; Unseen

(ert-deftest romacs-mail-desktop-unseen-views-ask-the-daemon-nothing ()
  (romacs-mail-desktop-tests--with
    (romacs-mail)
    (let* ((views (list (get-buffer romacs-mail-home-buffer-name)
                        (romacs-mail-desktop-tests--search "tag:inbox")
                        (romacs-mail-desktop-tests--tree)
                        (romacs-mail-desktop-tests--thread)))
           (restored nil))
      (accept-process-output nil 0.05)
      (romacs-mail-disconnect)
      (setq fake-requests nil)
      (dolist (view views) (push (romacs-mail-desktop-tests--restart view) restored))
      (should-not romacs-mail--conn)
      (let ((texts (mapcar (lambda (b) (with-current-buffer b (buffer-string))) restored)))
        (romacs-mail-desktop-tests--events '(1 7))
        (accept-process-output nil 0.05)
        ;; Reading the tag list again is no view's: nothing asked for it.
        (should-not romacs-mail--conn)
        (should-not fake-requests)
        (should (equal texts (mapcar (lambda (b) (with-current-buffer b (buffer-string))) restored)))))))

(ert-deftest romacs-mail-desktop-one-saved-with-message-ids-comes-back ()
  "As builds from before names saved it: point, what was open, and one message."
  (dolist (open (list #'romacs-mail-desktop-tests--tree #'romacs-mail-desktop-tests--thread #'romacs-mail-desktop-tests--viewer))
    (romacs-mail-desktop-tests--with
      (funcall open)
      (let* ((show (derived-mode-p 'romacs-mail-show-mode))
             (id-here (lambda () (if show (get-text-property (point) 'romacs-mail-message-id) (romacs-mail-tree--id-at-point))))
             (view (current-buffer)))
        (goto-char (point-max))
        (while (not (funcall id-here)) (forward-line -1))
        (romacs-mail-point-seen)
        (when (and show (= 3 (length romacs-mail-show--messages))) (romacs-mail-show-toggle))
        (let ((id (funcall id-here)) (shown (buffer-string)) (restored (romacs-mail-desktop-tests--restart view)))
          (dolist (mail (append romacs-mail-desktop-tests--messages romacs-mail-desktop-tests--rows nil))
            (puthash "mail" (concat (gethash "mail" mail) "~0123456789abcdef0123456789abcdef") mail))
          (romacs-mail-desktop-tests--show restored)
          (romacs-mail-desktop-tests--settled restored)
          (should (equal (concat id "~0123456789abcdef0123456789abcdef") (funcall id-here)))
          (should (equal shown (buffer-string))))))))

;;; One read at a time

(ert-deftest romacs-mail-desktop-reverting-while-it-is-read-asks-again-and-keeps-its-place ()
  (romacs-mail-desktop-tests--with
    (pcase-dolist (`(,method . ,view) (romacs-mail-desktop-tests--views))
      (with-current-buffer view
        (goto-char (point-min))
        (forward-line 1)
        (romacs-desktop-view-goto (pos-bol)))
      (let ((line (with-current-buffer view (buffer-substring-no-properties (pos-bol) (pos-eol))))
            (buffer (romacs-mail-desktop-tests--restart view)))
        (romacs-mail-desktop-tests--asks 0 nil
          (with-current-buffer buffer (revert-buffer nil t)))
        (romacs-mail-desktop-tests--asks 2 method
          (romacs-mail-desktop-tests--show buffer)
          (revert-buffer nil t)
          (set-window-buffer (split-window) buffer)
          (romacs--run-window-change-functions)
          (romacs-mail-desktop-tests--settled buffer))
        (delete-other-windows)
        (unless (equal method "status")
          (should (equal (list method (buffer-substring-no-properties (pos-bol) (pos-eol))) (list method line))))
        ;; Read, it is read again when asked.
        (romacs-mail-desktop-tests--asks 1 method
          (with-current-buffer buffer (revert-buffer nil t))
          (should (romacs-mail-tests--wait (lambda () (assoc method fake-requests)))))))))

(ert-deftest romacs-mail-desktop-a-view-opened-anew-drops-the-restored-ones-reply ()
  (romacs-mail-desktop-tests--with
    (pcase-dolist (`(,method . ,view) (cdr (romacs-mail-desktop-tests--views)))
      (let ((buffer (romacs-mail-desktop-tests--restart view)))
        (romacs-mail-desktop-tests--holding
          (romacs-mail-desktop-tests--show buffer)
          (let ((stale (cdr (assoc method held))))
            (pcase method
              ("search" (romacs-mail-search "tag:inbox"))
              ("tree" (romacs-mail-tree "m1@example.org"))
              ("show" (romacs-mail-show-flat "m1@example.org")))
            (should (eq (window-buffer) buffer))
            (should (= 2 (cl-count method held :key #'car :test #'equal)))
            (setq held nil)
            (funcall stale (romacs-agent-rpc-object
                            "rows" romacs-mail-desktop-tests--rows
                            "messages" (vconcat romacs-mail-desktop-tests--messages)
                            "from" "threads" "mail" romacs-mail-tests--name-column "mails" romacs-mail-tests--names-column "seen" "1.0000000000000001" "thread" romacs-mail-tests--thread-of "where" "" "args" [] "total" 3)
                     nil)
            (with-current-buffer buffer
              (should-not (or romacs-mail-tree--rows romacs-mail-show--messages romacs-mail-search--source))
              (should-not held))))))))

;;; Replies

(ert-deftest romacs-mail-desktop-a-reply-after-the-mode-changed-leaves-the-text ()
  (romacs-mail-desktop-tests--with
    (dolist (view (mapcar #'cdr (romacs-mail-desktop-tests--views)))
      (with-current-buffer view
        (romacs-mail-desktop-tests--holding
          (revert-buffer nil t)
          (should held)
          (let ((inhibit-read-only t))
            (text-mode)
            (setq buffer-read-only nil)
            (erase-buffer)
            (insert "my own words"))
          (pcase-dolist (`(,_ . ,callback) held)
            (when callback
              (funcall callback (romacs-agent-rpc-object
                                 "rows" romacs-mail-desktop-tests--rows
                                 "messages" (vconcat romacs-mail-desktop-tests--messages)
                                 "from" "threads" "mail" romacs-mail-tests--name-column "mails" romacs-mail-tests--names-column "seen" "1.0000000000000001" "thread" romacs-mail-tests--thread-of "where" "" "args" [] "total" 3 "count" 4 "tags" [] "folders" [])
                       nil)))
          (should (equal (buffer-string) "my own words"))
          (should (derived-mode-p 'text-mode)))))))

(ert-deftest romacs-mail-desktop-a-reply-that-cannot-be-shown-is-asked-for-by-the-key ()
  "However taking the reply ends, the view keeps its recipe and its key."
  (romacs-mail-desktop-tests--with
    (dolist (condition '((error "Broken") (quit)))
      (pcase-dolist (`(,method . ,view) (cdr (romacs-mail-desktop-tests--views)))
        (let ((buffer (romacs-mail-desktop-tests--restart view)))
          (romacs-mail-desktop-tests--holding
            (romacs-mail-desktop-tests--show buffer)
            (cl-letf (((symbol-function (pcase method
                                          ("search" 'romacs-list-rows-show) ("tree" 'romacs-mail-tree--apply)
                                          ("show" 'romacs-mail-show--render)))
                       (lambda (&rest _) (signal (car condition) (cdr condition)))))
              (should (equal condition
                             (condition-case err
                                 (progn (funcall (cdr (assoc method held))
                                                 (romacs-agent-rpc-object
                                                  "rows" romacs-mail-desktop-tests--rows
                                                  "messages" (vconcat romacs-mail-desktop-tests--messages)
                                                  "from" "threads" "mail" romacs-mail-tests--name-column "mails" romacs-mail-tests--names-column "seen" "1.0000000000000001" "thread" romacs-mail-tests--thread-of "where" "" "args" [] "total" 3)
                                                 nil)
                                        nil)
                               ((error quit) err))))))
          (should (romacs-desktop-view-recipe))
          (romacs-mail-desktop-tests--asks 1 method
            (call-interactively (key-binding "g"))
            (romacs-mail-desktop-tests--settled buffer))
          (kill-buffer buffer))))))

;;; Another connection

(defun romacs-mail-desktop-tests--tag-thread () "Tag the thread shown." (romacs-mail-tag-all '(("x"))))

(defun romacs-mail-desktop-tests--tagged (requests)
  "The queries of the tag requests among REQUESTS."
  (mapcar (lambda (r) (or (gethash "change" (nth 1 r)) (gethash "query" (nth 1 r)))) (seq-filter (lambda (r) (equal (car r) "tag")) requests)))

(defun romacs-mail-desktop-tests--thread-terms (buffer)
  "The query a change of the thread BUFFER shows has: its messages.
Nil for one message without its tree, which says nothing of the others."
  (with-current-buffer buffer
    (pcase major-mode
      ('romacs-mail-search-mode "id:\"<m1@example.org>\"")
      ((or 'romacs-mail-tree-mode (guard (and romacs-mail-show--message-id (romacs-mail-show--tree-op :thread))))
       (romacs-mail-names-terms (mapcar (lambda (n) (format "m%d@example.org" n)) '(1 2 4 3 5))))
      ((guard romacs-mail-show--message-id) nil)
      (_ (romacs-mail-names-terms (mapcar (lambda (n) (format "m%d@example.org" n)) '(1 2 3)))))))

(ert-deftest romacs-mail-desktop-an-open-view-never-takes-the-mail-its-number-has-now ()
  (dolist (open '(romacs-mail-desktop-tests--thread romacs-mail-desktop-tests--viewer romacs-mail-desktop-tests--tree))
    (romacs-mail-desktop-tests--with
      (let ((buffer (funcall open)) (rows romacs-mail-desktop-tests--rows) (messages romacs-mail-desktop-tests--messages))
        (romacs-mail-desktop-tests--dropped (romacs-mail-desktop-tests--index-anew))
        (set-buffer buffer)
        (romacs-mail-desktop-tests--explained buffer "not found")
        (should-not (string-search "other@example.org" (buffer-string)))
        (romacs-mail-desktop-tests--refuses
         (append (list #'romacs-mail-delete #'romacs-mail-archive #'romacs-mail-desktop-tests--tag-thread)
                 (if (derived-mode-p 'romacs-mail-tree-mode)
                     (list #'romacs-mail-tree-archive-thread #'romacs-mail-tree-toggle-view)
                   (list #'romacs-mail-show-archive-thread #'romacs-mail-show-toggle-view))))
        ;; Its own mail is there again: its key reads it.
        (setq romacs-mail-desktop-tests--rows rows romacs-mail-desktop-tests--messages messages)
        (call-interactively (key-binding "g"))
        (romacs-mail-desktop-tests--settled buffer)
        (setq fake-requests nil)
        (let ((terms (romacs-mail-desktop-tests--thread-terms buffer))
              (archive (if (derived-mode-p 'romacs-mail-tree-mode) #'romacs-mail-tree-archive-thread #'romacs-mail-show-archive-thread)))
          (if terms (romacs-mail-desktop-tests--asks 1 "tag" (funcall archive)) (should-error (funcall archive) :type 'user-error))
          (should (equal (romacs-mail-desktop-tests--tagged fake-requests) (ensure-list terms))))))))

(ert-deftest romacs-mail-desktop-a-thread-is-changed-by-its-messages-while-away ()
  "Its number is another thread's by the time the command goes out."
  (dolist (open '(romacs-mail-desktop-tests--thread romacs-mail-desktop-tests--viewer romacs-mail-desktop-tests--tree
                  (lambda () (romacs-mail-desktop-tests--search "*"))))
    (romacs-mail-desktop-tests--with
      (let* ((buffer (funcall open)) (terms (romacs-mail-desktop-tests--thread-terms buffer)))
        (romacs-mail-desktop-tests--dropped
          (romacs-mail-desktop-tests--index-anew)
          (setq fake-requests nil)
          (with-current-buffer buffer
            (pcase major-mode
              ('romacs-mail-show-mode (romacs-mail-show-archive-thread))
              ('romacs-mail-tree-mode (romacs-mail-tree-archive-thread))
              (_ (romacs-mail-archive)))))
        (should (equal (romacs-mail-desktop-tests--tagged fake-requests)
                       (list terms)))))))

(ert-deftest romacs-mail-desktop-a-message-is-changed-by-its-message-id-while-away ()
  (romacs-mail-desktop-tests--with
    (let ((buffers (list (romacs-mail-desktop-tests--viewer) (romacs-mail-desktop-tests--tree))))
      (romacs-mail-tree--goto "m1@example.org")
      (romacs-mail-point-seen)
      (romacs-mail-desktop-tests--dropped
        (romacs-mail-desktop-tests--index-anew)
        (setq fake-requests nil)
        (dolist (buffer buffers) (with-current-buffer buffer (romacs-mail-delete))))
      (should (equal (romacs-mail-desktop-tests--tagged fake-requests)
                     (make-list 2 "id:\"<m1@example.org>\""))))))

(ert-deftest romacs-mail-desktop-an-attachment-is-of-the-message-it-was-chosen-on ()
  "The index is built again while the file is chosen: the part asked for is
the shown file's, by Message-ID and digest."
  (romacs-mail-desktop-tests--with
    (let ((message (car romacs-mail-desktop-tests--messages)))
      (puthash "digest" "d1" message)
      (puthash "path" (locate-library "romacs-mail") message)
      (puthash "attachments" (vector (romacs-agent-rpc-object "name" "a.txt" "part" 2)) message))
    (romacs-mail-desktop-tests--viewer)
    (cl-letf (((symbol-function 'read-file-name)
               (lambda (&rest _)
                 (romacs-mail-desktop-tests--dropped (romacs-mail-desktop-tests--index-anew))
                 (setq fake-requests nil)
                 "/nonexistent/a.txt")))
      (romacs-mail-save-attachment)
      (should (romacs-mail-tests--wait (lambda () (assoc "part" fake-requests))))
      (let ((params (nth 1 (assoc "part" fake-requests))))
        (should (equal (mapcar (lambda (key) (gethash key params)) '("message" "digest" "part"))
                       '("m1@example.org" "d1" 2)))))))

(ert-deftest romacs-mail-desktop-an-open-thread-outlives-its-first-message ()
  "Point is on the message that goes; the others say it is the same thread."
  (dolist (open '(romacs-mail-desktop-tests--thread romacs-mail-desktop-tests--tree))
    (romacs-mail-desktop-tests--with
      (let ((buffer (funcall open)))
        (romacs-desktop-view-goto (point-min))
        (setq romacs-mail-desktop-tests--messages (cdr romacs-mail-desktop-tests--messages)
              romacs-mail-desktop-tests--rows (seq-subseq romacs-mail-desktop-tests--rows 1))
        (romacs-mail-desktop-tests--asks 1 nil
          (with-current-buffer buffer (revert-buffer nil t))
          (should (romacs-mail-tests--wait (lambda () fake-requests))))
        (with-current-buffer buffer
          (should-not (string-search "not found" (buffer-string)))
          (should-not (romacs-desktop-view-recipe)))))))

(ert-deftest romacs-mail-desktop-a-search-keeps-its-place-in-a-new-slot ()
  "The daemon numbers what a search found: another connection's number differs."
  (romacs-mail-desktop-tests--with
    (let ((slot 1) (answer (symbol-function 'romacs-mail-tests--default-handler)))
      (cl-letf (((symbol-function 'romacs-mail-tests--default-handler)
                 (lambda (method params id)
                   (if (not (equal method "search")) (funcall answer method params id)
                     (romacs-agent-rpc-result
                      id (romacs-agent-rpc-object "from" "threads" "mail" romacs-mail-tests--name-column "mails" romacs-mail-tests--names-column "seen" "1.0000000000000001" "thread" romacs-mail-tests--thread-of "where" "? > 0" "args" (vector slot)
                                                  "total" 3 "search" slot))))))
        (let ((buffer (romacs-mail-desktop-tests--search "*")))
          (romacs-desktop-view-goto (romacs-list-goto 3))
          (romacs-mail-point-seen)
          (romacs-mail-desktop-tests--dropped (setq slot 2))
          (set-buffer buffer)
          (should (romacs-mail-tests--wait (lambda () romacs-mail-search--source)))
          (should (eql (get-text-property (pos-bol) 'romacs-list-id) 3)))))))

(ert-deftest romacs-mail-desktop-mail-numbered-anew-shows-its-own-text ()
  "The thread is the one shown, with its messages' numbers dealt out anew."
  (romacs-mail-desktop-tests--with
    (let ((buffer (romacs-mail-desktop-tests--thread)))
      (goto-char (romacs-mail-desktop-start "m3@example.org"))
      (romacs-desktop-view-goto (point))
      (romacs-mail-point-seen)
      (romacs-mail-desktop-tests--dropped
        (setq romacs-mail-desktop-tests--messages
              (cl-loop for (id name . tags) in '((3 "m1@example.org" "inbox") (1 "m2@example.org" "inbox" "unread")
                                                 (2 "m3@example.org" "inbox"))
                       collect (apply #'romacs-mail-desktop-tests--message id name tags))))
      (set-buffer buffer)
      (should (equal (gethash "mail" (romacs-mail-show--current-message)) "m3@example.org"))
      (dolist (message romacs-mail-show--messages)
        (goto-char (romacs-mail-desktop-start (gethash "mail" message)))
        (romacs-mail-point-seen)
        (unless (gethash (gethash "mail" message) romacs-mail-show--expanded) (romacs-mail-show-toggle))
        (should (search-forward (format "body of %s" (gethash "mail" message)) nil t))
        (should (equal (gethash "mail" (romacs-mail-show--current-message)) (gethash "mail" message)))))))

(ert-deftest romacs-mail-desktop-a-reply-with-another-message-replaces-none ()
  (romacs-mail-desktop-tests--with
    (let ((buffer (romacs-mail-desktop-tests--viewer)))
      (romacs-mail-desktop-tests--index-anew)
      (call-interactively (key-binding "g"))
      (romacs-mail-desktop-tests--explained buffer "not found")
      (should-not (string-search "other@example.org" (buffer-string)))
      (romacs-mail-desktop-tests--refuses (list #'romacs-mail-delete #'romacs-mail-show-archive-thread)))))

(ert-deftest romacs-mail-desktop-a-view-not-read-yet-is-asked-for-again-by-name ()
  (pcase-dolist (`(,open . ,shown) '((romacs-mail-show-flat . romacs-mail-show--messages) (romacs-mail-tree . romacs-mail-tree--rows)))
    (romacs-mail-desktop-tests--with
      (romacs-mail-connect)
      (should (romacs-mail-tests--wait #'romacs-mail-connected-p))
      (let ((romacs-mail-desktop-tests--deaf t))
        (funcall open "m1@example.org")
        (should (romacs-mail-tests--wait (lambda () (or (assoc "show" fake-requests) (assoc "tree" fake-requests)))))
        (romacs-mail-desktop-tests--dropped (setq romacs-mail-desktop-tests--deaf nil))
        (should (romacs-mail-tests--wait (lambda () (buffer-local-value shown (window-buffer)))))
        (should-not (romacs-desktop-view-recipe))))))

(ert-deftest romacs-mail-desktop-a-search-reads-the-index-that-is-there-now ()
  (romacs-mail-desktop-tests--with
    (let ((buffer (romacs-mail-desktop-tests--search "*")))
      (romacs-desktop-view-goto (romacs-list-goto 3))
      (romacs-mail-point-seen)
      (romacs-mail-desktop-tests--dropped
        (mapc (lambda (suffix) (ignore-errors (delete-file (concat fake-db suffix)))) '("" "-wal" "-shm"))
        (romacs-mail-tests--make-db fake-db)
        (let ((db (sqlite-open fake-db)))
          (sqlite-execute db "update threads set id = 30 where id = 3")
          (sqlite-execute db "insert into threads values (3, 1764900400, 'Private', 'Eve', 1, 0, 'inbox', 0)")
          (sqlite-close db)))
      (set-buffer buffer)
      (should (romacs-mail-tests--wait (lambda () (eql (get-text-property (pos-bol) 'romacs-list-id) 30))))
      (romacs-list-rows-show romacs-mail-search--source)
      (should (string-search "Private" (buffer-substring-no-properties (pos-bol) (pos-eol)))))))

;;; Home

(ert-deftest romacs-mail-desktop-home-comes-back-on-its-item ()
  "Also on one of the tags, which come late, that a saved search asks for too."
  (romacs-mail-desktop-tests--with
    (dolist (name '((saved (:name "All" :query "*")) (tags "tag:travel") (tags "tag:inbox") (saved (:name "Inbox" :query "tag:inbox"))))
      (should (romacs-mail-desktop-tests--home-on name))
      (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))))
        (setq romacs-mail--tag-counts nil)
        (romacs-mail-desktop-tests--asks 1 "status"
          (romacs-mail-desktop-tests--show buffer)
          (romacs-mail-desktop-tests--settled buffer))
        (should (equal (romacs-page-selected-name) name))
        (should (= (window-point) (point)))
        (should (equal (buffer-name) romacs-mail-home-buffer-name))
        (accept-process-output nil 0.05)))))

(ert-deftest romacs-mail-desktop-home-puts-each-window-on-a-late-tag ()
  "With nothing else to select meanwhile, too.  One that was moved stays."
  (dolist (moves '(nil t))
    (romacs-mail-desktop-tests--with
      (unless moves (setq romacs-mail-saved-searches nil))
      (should (romacs-mail-desktop-tests--home-on '(tags "tag:travel")))
      (delete-other-windows)
      (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))) (there (split-window)))
        (setq romacs-mail--tag-counts nil)
        (set-window-buffer there buffer)
        (romacs-mail-desktop-tests--show buffer)
        (should-not (romacs-page--find '(tags "tag:travel")))
        (when moves (romacs-page-down 1))
        (let ((here (if moves (romacs-page-selected-name) '(tags "tag:travel"))))
          (romacs-mail-desktop-tests--settled buffer)
          (should (equal (romacs-page-selected-name there) '(tags "tag:travel")))
          (should (equal (romacs-page-selected-name) here)))))))

;; Red when the item is lost that was selected before the field was reached, or, for
;; a page read while a query is typed over it, once that is quit.
(ert-deftest romacs-mail-desktop-home-is-saved-and-not-what-is-typed-over-it ()
  "Over the page, over what is found, over nothing: its window shows it again."
  (romacs-mail-test-buffers--excursion
    (let ((answer (symbol-function 'romacs-mail-desktop-tests--answer)) (romacs-mail-find-live-delay 0) (saved nil))
      (cl-letf (((symbol-function 'romacs-mail-desktop-tests--answer)
                 (lambda (method params id)
                   (let ((reply (funcall answer method params id)))
                     (when (equal method "search") (puthash "total" 3 (gethash "result" reply)))
                     reply))))
        (romacs-mail-desktop-tests--with
          (should (romacs-mail-desktop-tests--home-on '(tags "tag:travel")))
          (cl-flet ((save () (interactive)
                      (romacs-mail-tests--wait #'ignore 0.2)
                      (push (list (buffer-name (window-buffer (minibuffer-selected-window)))
                                  (mapcar #'romacs-mail-desktop-tests--record
                                          (seq-filter #'romacs-mail-test-buffers--ours-p (buffer-list)))
                                  (plist-get (car (warm-restart--frames)) :state))
                            saved)))
            (minibuffer-with-setup-hook (lambda () (local-set-key [f5] #'save))
              (condition-case nil (execute-kbd-macro (kbd "s <f5> a <f5> C-a C-k <f5> C-g")) (quit nil))))
          (should (equal (mapcar #'car saved) '("*romacs-mail*" "*romacs-mail-search*" "*romacs-mail*")))
          (pcase-dolist (`(,_ ,records ,state) saved)
            (let ((buffers (make-hash-table :test #'equal)))
              (romacs-mail-desktop-tests--away)
              (kill-buffer romacs-mail-home-buffer-name)
              (setq romacs-mail--tag-counts nil)
              (dolist (record records) (warm-restart--restore-one record nil buffers))
              (warm-restart--put-frame (selected-frame)
                                       (cons (car state) (warm-restart--live-tree (cdr state) (warm-restart--names records buffers))))
              (should-not (warm-restart--activate))
              (should-not (get-buffer "*romacs-mail-search*"))
              (should (equal (buffer-name (window-buffer)) romacs-mail-home-buffer-name))
              (set-buffer (window-buffer))
              (romacs--run-window-change-functions)
              ;; Its tags come while the next one is typed.
              (minibuffer-with-setup-hook (lambda () (local-set-key [f5] (lambda () (interactive) (romacs-mail-tests--wait #'ignore 0.2))))
                (condition-case nil (execute-kbd-macro (kbd "s <f5> a <f5> C-g")) (quit nil)))
              (romacs-mail-desktop-tests--settled (current-buffer))
              (should (equal (romacs-page-selected-name (selected-window)) '(tags "tag:travel"))))))))))

(ert-deftest romacs-mail-desktop-home-that-was-stopped-waits-for-a-retry ()
  "Repeated quits stop it as it is drawn, and as that is undone: what is said
of it then stays, whatever is heard, until it is asked for again."
  (romacs-mail-desktop-tests--with
    (should (romacs-mail-desktop-tests--home-on '(tags "tag:travel")))
    (let* ((buffer (romacs-mail-desktop-tests--restart (current-buffer))) (writes 0) (undo (symbol-function 'primitive-undo))
           (stops (lambda (&rest _) (when (= (cl-incf writes) 4) (signal 'quit nil)))))
      (with-current-buffer buffer (add-hook 'after-change-functions stops nil t))
      (cl-letf (((symbol-function 'primitive-undo) (lambda (n list) (funcall undo n (take 1 list)) (signal 'quit nil))))
        (condition-case nil (romacs-mail-desktop-tests--show buffer) (quit nil)))
      (remove-hook 'after-change-functions stops t)
      (let ((said (buffer-string)))
        (should (string-prefix-p "Reading was stopped.\n" said))
        (romacs-mail--take-status (romacs-agent-rpc-object "accounts" [] "index" (romacs-agent-rpc-object "messages" 6 "threads" 3 "indexing" :null)))
        (run-hooks 'romacs-chrome-faces-functions)
        (should (equal-including-properties (buffer-string) said)))
      (call-interactively (key-binding "g"))
      (romacs-mail-desktop-tests--settled buffer)
      (should (equal (romacs-page-selected-name) '(tags "tag:travel")))
      (should (equal (mapcar #'car (romacs-page-items)) '(search search saved saved tags tags tags accounts))))))

(ert-deftest romacs-mail-desktop-home-stopped-as-it-is-read-again-comes-back ()
  "Its tags are still to come from the time before, and do."
  (romacs-mail-desktop-tests--with
    (should (romacs-mail-desktop-tests--home-on '(tags "tag:travel")))
    (let* ((buffer (romacs-mail-desktop-tests--restart (current-buffer))) (writes 0)
           (stops (lambda (&rest _) (when (= (cl-incf writes) 1) (signal 'quit nil)))))
      (setq romacs-mail--tag-counts nil)
      (romacs-mail-desktop-tests--show buffer)
      (should (romacs-mail-awaiting-p "tags"))
      ;; So that there is something to write.
      (setq romacs-mail--tag-counts '(("inbox" . 4)))
      (add-hook 'after-change-functions stops nil t)
      (should (eq 'quit (condition-case nil (call-interactively (key-binding "g")) (quit 'quit))))
      (remove-hook 'after-change-functions stops t)
      (should (romacs-mail-tests--wait (lambda () (not (romacs-mail-awaiting-p "tags")))))
      (should (string-prefix-p "Reading was stopped.\n" (buffer-string)))
      (call-interactively (key-binding "g"))
      (should (assq 'saved (romacs-page-items)))
      (romacs-mail-desktop-tests--settled buffer)
      (should (equal (romacs-page-selected-name) '(tags "tag:travel"))))))

(ert-deftest romacs-mail-desktop-home-is-read-when-asked-for-if-nobody-said-it-shows ()
  "A quit in what runs as windows change leaves out the rest of it."
  (romacs-mail-desktop-tests--with
    (should (romacs-mail-desktop-tests--home-on '(tags "tag:travel")))
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))))
      (set-window-buffer (selected-window) buffer)
      (set-buffer buffer)
      (call-interactively (key-binding "g"))
      (should (assq 'saved (romacs-page-items)))
      (romacs-mail-desktop-tests--settled buffer))))

(ert-deftest romacs-mail-desktop-opening-an-unseen-home-asks-once ()
  (romacs-mail-desktop-tests--with
    (romacs-mail)
    (accept-process-output nil 0.05)
    (romacs-mail-desktop-tests--restart (get-buffer romacs-mail-home-buffer-name))
    (romacs-mail-desktop-tests--asks 1 "status"
      (romacs-mail)
      (romacs--run-window-change-functions))))

(ert-deftest romacs-mail-desktop-home-says-why-it-has-no-status ()
  (romacs-mail-desktop-tests--with
    (setq romacs-mail-desktop-tests--error "the index is missing")
    (romacs-mail)
    (set-buffer romacs-mail-home-buffer-name)
    (should (romacs-mail-tests--wait (lambda () (string-search "the index is missing" (buffer-string)))))))

;;; Search

(ert-deftest romacs-mail-desktop-search-keeps-its-filter-and-row ()
  (romacs-mail-desktop-tests--with
    (romacs-mail-desktop-tests--search "*")
    (romacs-mail-search-filter "tag:any")
    (should (romacs-mail-tests--wait (lambda () (equal (romacs-mail-search--filter) "tag:any"))))
    (romacs-desktop-view-goto (romacs-list-goto 3))
    (romacs-mail-point-seen)
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))))
      (romacs-mail-desktop-tests--asks 1 "search"
        (romacs-mail-desktop-tests--show buffer)
        (romacs-mail-desktop-tests--settled buffer))
      (should (equal (gethash "query" (nth 1 (assoc "search" fake-requests))) "tag:any"))
      (should (equal (list (romacs-mail-search-state-base romacs-mail-search--state) (romacs-mail-search--filter)) '("*" "tag:any")))
      (should (= (get-text-property (pos-bol) 'romacs-list-id) 3))
      (should (= (window-point) (point)))
      ;; Settled, it is saved as it stands now.
      (romacs-desktop-view-goto (romacs-list-goto 2))
      (romacs-mail-point-seen)
      (should (equal (car (plist-get (cdr (romacs-desktop-view-save nil)) :spot)) 2)))))

(ert-deftest romacs-mail-desktop-search-row-gone-lands-beside-it ()
  (romacs-mail-desktop-tests--with
    (romacs-mail-desktop-tests--search "*")
    (romacs-desktop-view-goto (romacs-list-goto 2))
    (romacs-mail-point-seen)
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))) (db (sqlite-open fake-db)))
      (sqlite-execute db "delete from threads where id = 2")
      (sqlite-close db)
      (romacs-mail-desktop-tests--show buffer)
      (romacs-mail-desktop-tests--settled buffer)
      (should (= (get-text-property (pos-bol) 'romacs-list-id) 3)))))

(ert-deftest romacs-mail-desktop-search-explains-a-missing-index-and-retries ()
  (romacs-mail-desktop-tests--with
    (romacs-mail-desktop-tests--search "tag:inbox")
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))) (away (concat fake-db ".away")))
      (romacs-mail-disconnect)
      (rename-file fake-db away)
      (romacs-mail-desktop-tests--show buffer)
      (romacs-mail-desktop-tests--explained buffer "index")
      (should (equal (car (romacs-desktop-view-save nil)) "tag:inbox"))
      (rename-file away fake-db)
      (call-interactively (key-binding "g"))
      (romacs-mail-desktop-tests--settled buffer)
      (should (= (length (romacs-list-shown-rows)) 2)))))

(ert-deftest romacs-mail-desktop-search-explains-a-refused-query ()
  (romacs-mail-desktop-tests--with
    (romacs-mail-desktop-tests--search "*")
    (romacs-mail-search-filter "tag:any")
    (should (romacs-mail-tests--wait (lambda () (equal (romacs-mail-search--filter) "tag:any"))))
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))))
      (setq romacs-mail-desktop-tests--error "no such field")
      (romacs-mail-desktop-tests--asks 1 "search"
        (romacs-mail-desktop-tests--show buffer)
        (romacs-mail-desktop-tests--explained buffer "no such field"))
      (should (equal (plist-get (cdr (romacs-desktop-view-save nil)) :filter) "tag:any"))
      ;; The user drops the filter: the saved one is not put back.
      (romacs-mail-desktop-tests--asks 1 "search"
        (romacs-mail-search-clear-filter)
        (should (romacs-mail-tests--wait (lambda () fake-requests))))
      (romacs-mail-desktop-tests--explained buffer "no such field")
      (pcase-let ((`(,query :filter ,filter :spot ,spot . ,_) (romacs-desktop-view-save nil)))
        (should (equal (list query filter (car spot)) '("*" nil 1))))
      (setq romacs-mail-desktop-tests--error nil)
      (call-interactively (key-binding "g"))
      (romacs-mail-desktop-tests--settled buffer)
      (should (equal (list (romacs-mail-search--query) (romacs-mail-search--filter)) '("*" nil))))))

(ert-deftest romacs-mail-desktop-search-never-takes-another-thread-for-its-row ()
  (romacs-mail-desktop-tests--with
    (romacs-mail-desktop-tests--search "*")
    (romacs-desktop-view-goto (romacs-list-goto 3))
    (romacs-mail-point-seen)
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))) (db (sqlite-open fake-db)))
      ;; The index was built again: 3 is another thread now.
      (sqlite-execute db "update threads set id = 30 where id = 3")
      (sqlite-execute db "insert into threads values (3, 1764900400, 'Private', 'Eve', 1, 0, 'inbox', 0)")
      (sqlite-close db)
      (romacs-mail-desktop-tests--show buffer)
      (romacs-mail-desktop-tests--settled buffer)
      (should (= (get-text-property (pos-bol) 'romacs-list-id) 30))
      (should (= (window-point) (point))))))

(ert-deftest romacs-mail-desktop-a-preview-is-not-saved ()
  (romacs-mail-test-buffers--excursion
    (with-temp-buffer
      (romacs-mail-search-mode)
      (should-not (romacs-desktop-view-save nil)))))

;;; Tree

(ert-deftest romacs-mail-desktop-tree-keeps-its-row-and-filter ()
  (romacs-mail-desktop-tests--with
    (romacs-mail-desktop-tests--tree)
    (romacs-mail-tree-filter "tag:unread")
    (romacs-mail-tree--goto "m3@example.org")
    (romacs-mail-point-seen)
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))))
      (should (string-prefix-p "*Mail: Topic" (buffer-name buffer)))
      (romacs-mail-desktop-tests--asks 1 "tree"
        (romacs-mail-desktop-tests--show buffer)
        (romacs-mail-desktop-tests--settled buffer))
      (should (equal (list romacs-mail-tree--thread-id romacs-mail-tree--number) '("m1@example.org" 7)))
      (should (equal (romacs-mail-tree--filter) "tag:unread"))
      (should (equal (romacs-mail-tree--id-at-point) "m3@example.org"))
      (should (= (window-point) (point))))))

(ert-deftest romacs-mail-desktop-tree-finds-its-row-under-a-new-id ()
  (romacs-mail-desktop-tests--with
    (romacs-mail-desktop-tests--tree)
    (romacs-mail-tree--goto "m5@example.org")
    (romacs-mail-point-seen)
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))))
      (seq-doseq (row romacs-mail-desktop-tests--rows)
        (puthash "id" (+ 10 (gethash "id" row)) row)
        (when (integerp (gethash "parent" row)) (puthash "parent" (+ 10 (gethash "parent" row)) row)))
      (romacs-mail-desktop-tests--show buffer)
      (romacs-mail-desktop-tests--settled buffer)
      (should (equal (romacs-mail-tree--id-at-point) "m5@example.org")))))

(ert-deftest romacs-mail-desktop-tree-of-another-thread-is-never-shown ()
  (romacs-mail-desktop-tests--with
    (romacs-mail-desktop-tests--tree)
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer)))
          (own romacs-mail-desktop-tests--rows))
      (setq romacs-mail-desktop-tests--rows
            (vector (romacs-mail-tests--tree-row 90 nil 0 "Eve <eve@example.org>" '("inbox") "Else." "Private" t)))
      (romacs-mail-desktop-tests--show buffer)
      (romacs-mail-desktop-tests--explained buffer "not found")
      (should-not (string-search "Private" (concat (buffer-name) (buffer-string))))
      (should-not romacs-mail-tree--number)
      ;; New mail or a new connection may have its own: it is asked for, by name.
      (romacs-mail-desktop-tests--asks 1 "tree" (romacs-mail-desktop-tests--events '(7)))
      (romacs-mail-desktop-tests--explained buffer "not found")
      (should-not romacs-mail-tree--number)
      (setq romacs-mail-desktop-tests--rows own)
      (romacs-mail-desktop-tests--asks 1 "tree"
        (dotimes (_ 3)
          (run-hook-with-args 'romacs-mail-changed-functions (romacs-agent-rpc-object "threads" [90])))
        (romacs-mail-desktop-tests--settled buffer))
      (should (= (length (romacs-list-shown-rows)) 5)))))

(ert-deftest romacs-mail-desktop-tree-not-read-yet-acts-on-no-thread ()
  (romacs-mail-desktop-tests--with
    (romacs-mail-desktop-tests--tree)
    (romacs-mail-tree-filter "tag:unread")
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))))
      (setq romacs-mail-desktop-tests--rows
            (vector (romacs-mail-tests--tree-row 90 nil 0 "Eve <eve@example.org>" '("inbox") "Else." "Private" t)))
      (romacs-mail-desktop-tests--show buffer)
      (romacs-mail-desktop-tests--explained buffer "not found")
      (romacs-mail-desktop-tests--asks 0 nil
        (dolist (command (list #'romacs-mail-tree-archive-thread #'romacs-mail-tree-archive-thread-then-exit
                               #'romacs-mail-tree-toggle-view #'romacs-mail-tree-show-message
                               (lambda () (romacs-mail-tree-filter "ann")) #'romacs-mail-tree-clear-filter
                               (lambda () (romacs-mail-tag-all '(("x"))))))
          (should (string-match-p "not been read\\|No message" (cadr (should-error (funcall command) :type 'user-error))))
          (should (eq (window-buffer) buffer)))))))

(ert-deftest romacs-mail-desktop-opening-an-unseen-tree-uses-its-buffer ()
  (romacs-mail-desktop-tests--with
    (romacs-mail-desktop-tests--tree)
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer))))
      (romacs-mail-desktop-tests--asks 1 "tree"
        (should (eq (romacs-mail-tree "m1@example.org") buffer))
        (romacs--run-window-change-functions)
        (should (romacs-mail-tests--wait (lambda () (buffer-local-value 'romacs-mail-tree--rows buffer))))))))

;;; Messages

(ert-deftest romacs-mail-desktop-thread-keeps-its-place-and-stays-unread ()
  (romacs-mail-desktop-tests--with
    (let ((auto-opened nil))
      (cl-letf (((symbol-function 'romacs-mail-html-maybe-auto-open) (lambda (&rest _) (setq auto-opened t))))
        (romacs-mail-desktop-tests--thread '("body"))
        ;; The first message opened, the unread one closed, point two lines into the third.
        (goto-char (romacs-mail-desktop-start "m1@example.org"))
        (romacs-mail-point-seen)
        (romacs-mail-show-toggle)
        (goto-char (romacs-mail-desktop-start "m2@example.org"))
        (romacs-mail-point-seen)
        (romacs-mail-show-toggle)
        (romacs-desktop-view-goto (romacs-mail-desktop-start "m3@example.org"))
        (forward-line 2)
        (romacs-desktop-view-goto (point))
        (romacs-mail-point-seen)
        (let* ((line (buffer-substring-no-properties (pos-bol) (pos-eol)))
               (text (buffer-substring-no-properties (point-min) (point-max)))
               (buffer (romacs-mail-desktop-tests--restart (current-buffer))))
          (romacs-mail-desktop-tests--asks 1 "show"
            (romacs-mail-desktop-tests--show buffer)
            (romacs-mail-desktop-tests--settled buffer))
          (should-not (string-empty-p line))
          (should (equal text (buffer-substring-no-properties (point-min) (point-max))))
          (should (equal line (buffer-substring-no-properties (pos-bol) (pos-eol))))
          (should (= (window-point) (point)))
          (should (equal romacs-mail-show-terms '("body")))
          (should-not auto-opened)
          (should-not (seq-intersection '("tag" "send" "sync" "html" "part")
                                        (romacs-mail-desktop-tests--methods fake-requests))))))))

;; Red when a thread's buffer is looked for by the name it had before its mail
;; came: each T makes another, all of one name but for a number.
(ert-deftest romacs-mail-desktop-a-flat-thread-has-one-buffer-named-for-it ()
  (romacs-mail-desktop-tests--with
    (cl-flet ((flat (thread)
                (romacs-mail-show-flat thread t)
                (should (romacs-mail-tests--wait
                         (lambda () (buffer-local-value 'romacs-mail-show--messages (window-buffer)))))
                (window-buffer)))
      (let ((buffer (flat "m1@example.org")) (one (get-buffer-create "*romacs-mail-message: m2@example.org*")))
        (should (string-prefix-p "*Thread: Topic 1 · " (buffer-name buffer)))
        ;; Any of its mails names it, not a buffer that shows one of them alone.
        (set-window-buffer (selected-window) one)
        (romacs-mail-show-message-in one "m2@example.org" nil)
        (should (romacs-mail-tests--wait (lambda () (string-prefix-p "*Message: " (buffer-name one)))))
        (should (eq (flat "m2@example.org") buffer))
        ;; Restored, or asked for and not answered yet, it knows them still.
        (let ((restored (romacs-mail-desktop-tests--restart buffer)))
          (should (eq (flat "m3@example.org") restored))
          (let ((romacs-mail-desktop-tests--deaf t))
            (romacs-mail-show-flat "m1@example.org" t)
            (romacs-mail-show-flat "m2@example.org" t)
            (should (eq (window-buffer) restored))))))))

(ert-deftest romacs-mail-desktop-a-restored-tree-is-found-by-any-of-its-mails ()
  (romacs-mail-desktop-tests--with
    (let ((restored (romacs-mail-desktop-tests--restart (romacs-mail-desktop-tests--tree))))
      (should (eq (romacs-mail-tree "m3@example.org") restored)))))

(ert-deftest romacs-mail-desktop-no-view-is-lost-to-anothers-reply ()
  "Two views of one thread, opened before either was read, each go on."
  (romacs-mail-desktop-tests--with
    (cl-flet ((read-p () (and romacs-mail-tree--rows (not (romacs-mail-view-asked-p "tree")))))
      (let ((first (romacs-mail-tree "m1@example.org"))
            (second (progn (select-window (split-window-right)) (romacs-mail-tree "m3@example.org"))))
        (should-not (eq first second))
        (dolist (tree (list first second))
          (should (romacs-mail-tests--wait (lambda () (with-current-buffer tree (read-p))))))
        (other-window 1)
        (execute-kbd-macro (kbd "RET"))
        (should (romacs-mail-tests--wait
                 (lambda () (buffer-local-value 'romacs-mail-show--messages (window-buffer)))))
        (should-not (get-buffer-window first))
        (let ((opened (buffer-local-value 'romacs-mail-show--message-id (window-buffer))))
          (with-current-buffer second
            (romacs-mail-tree-refresh)
            (should (romacs-mail-tests--wait #'read-p)))
          (should (buffer-live-p first))
          (execute-kbd-macro (kbd "n"))
          (should-not (equal opened (buffer-local-value 'romacs-mail-show--message-id (window-buffer)))))))))

(ert-deftest romacs-mail-desktop-one-message-is-verified-by-its-message-id ()
  (romacs-mail-desktop-tests--with
    (let ((buffer (get-buffer-create "*romacs-mail-message: m1@example.org*")))
      (set-window-buffer (selected-window) buffer)
      (romacs-mail-show-message-in buffer "m2@example.org" nil)
      (should (romacs-mail-tests--wait (lambda () (assoc "tag" fake-requests))))
      (let ((buffer (romacs-mail-desktop-tests--restart buffer))
            (own romacs-mail-desktop-tests--messages))
        ;; The index was built again: 2 is another message now, also unread.
        (setq romacs-mail-desktop-tests--messages
              (list (romacs-mail-desktop-tests--message 2 "other@example.org" "unread")))
        (romacs-mail-desktop-tests--asks 0 "tag"
          (romacs-mail-desktop-tests--show buffer)
          (romacs-mail-desktop-tests--explained buffer "not found"))
        (should-not (string-search "other@example.org" (buffer-string)))
        (should-not romacs-mail-show--messages)
        (should-not romacs-mail-show--number)
        (should-error (romacs-mail-show--current-message) :type 'user-error)
        (romacs-mail-desktop-tests--asks 1 "show"
          (romacs-mail-show--on-changed (romacs-agent-rpc-object "threads" [90])))
        ;; An index without it answers with no message, or with an error.
        (setq romacs-mail-desktop-tests--messages nil)
        (romacs-mail-desktop-tests--asks 1 "show" (call-interactively (key-binding "g")))
        (romacs-mail-desktop-tests--explained buffer "not found")
        (setq romacs-mail-desktop-tests--error "disk on fire")
        (call-interactively (key-binding "g"))
        (romacs-mail-desktop-tests--explained buffer "disk on fire")
        (setq romacs-mail-desktop-tests--error nil romacs-mail-desktop-tests--messages own)
        (romacs-mail-desktop-tests--asks 0 "tag"
          (call-interactively (key-binding "g"))
          (romacs-mail-desktop-tests--settled buffer))
        (should (string-search "body of m2@example.org" (buffer-string)))
        (should (equal romacs-mail-show--thread-id "m2@example.org"))))))

(ert-deftest romacs-mail-desktop-opening-a-thread-over-an-unseen-one-asks-once ()
  (romacs-mail-desktop-tests--with
    (let ((buffer (romacs-mail-desktop-tests--restart (romacs-mail-desktop-tests--thread))))
      (romacs-mail-desktop-tests--asks 1 "show"
        (romacs-mail-show-flat "m1@example.org")
        (romacs--run-window-change-functions)
        (should (romacs-mail-tests--wait (lambda () (assoc "tag" fake-requests)))))
      (should (eq (window-buffer) buffer))
      (should-not (buffer-local-value 'romacs-desktop-view--recipe buffer)))))

(ert-deftest romacs-mail-desktop-saves-no-message-text ()
  (romacs-mail-desktop-tests--with
    (dolist (buffer (list (romacs-mail-desktop-tests--thread) (romacs-mail-desktop-tests--tree)))
      (let ((saved (prin1-to-string (with-current-buffer buffer (romacs-desktop-view-save nil)))))
        (should (string-search "m1@example.org" saved))
        (should-not (string-match-p "body\\|First reply\\|#<\\|#s(" saved))
        (should (equal (car (read-from-string saved))
                       (with-current-buffer buffer (romacs-desktop-view-save nil))))))))

(provide 'romacs-mail-desktop-tests)
;;; romacs-mail-desktop-tests.el ends here
