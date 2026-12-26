;;; romacs-mail-identity-tests.el --- Commands act on the mail that shows  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Views are opened and left as a user does, on a real daemon with a
;; private index.  The index is then built again so that its numbers are
;; other mail's, and what a command did is read from the index.

;;; Code:

(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-e2e-tests)
  (require 'romacs-mail-desktop-tests))

(defconst romacs-mail-identity-tests--mine
  '(("100" "start" "Plans" "In-Reply-To: <none@example.org>")
    ("101" "reply" "Re: Plans" "In-Reply-To: <start@example.org>"))
  "The mail views show, `romacs-mail-e2e--message' arguments each.")

(defconst romacs-mail-identity-tests--theirs '(("001" "private" "Private"))
  "Mail that comes first in the index built again.")

(defmacro romacs-mail-identity-tests--with (mails &rest body)
  "BODY with a real daemon that has indexed MAILS.
In it (rebuild MAILS...) has the editor connect to a daemon with a new
index, of the lists MAILS, each read after the one before.  (index MAILS)
adds mail, and COUNT says how many messages there are then, by default
one for each file.  (replace) is
a daemon with an empty index that the editor finds by itself."
  (declare (indent 1) (debug t))
  `(let ((root (make-temp-file "rmail-identity-" t)) (romacs-mail-thread-view 'flat))
     (unwind-protect
         (romacs-mail-e2e--with-daemon root "allowed@example.org"
           (cl-letf (((symbol-function 'romacs-mail--spawn-daemon) #'always))
             (cl-labels
                 ((index (mails &optional count)
                    (dolist (mail mails) (apply #'romacs-mail-e2e--message root mail))
                    (romacs-mail-request "configure" (romacs-mail--configure-params))
                    (romacs-mail-e2e--indexed (or count (length (directory-files-recursively root "")))))
                  (replace ()
                    (delete-process daemon-proc)
                    (should (romacs-mail-e2e--wait (lambda () (not (romacs-mail-connected-p)))))
                    (delete-directory data-dir t)
                    (delete-directory root t)
                    (delete-file sock)
                    (setq daemon-proc (make-process :name "romacs-mail-e2e-daemon" :command (list prog "serve")
                                                    :connection-type 'pipe :noquery t :buffer nil))
                    (should (romacs-mail-e2e--wait (lambda () (file-exists-p sock)))))
                  (rebuild (&rest lists)
                    (replace)
                    (romacs-mail-disconnect)
                    (let ((romacs-mail-changed-functions nil) (romacs-mail-reconnect-functions nil))
                      (mapc #'index lists)
                      (romacs-mail-disconnect))
                    (setq romacs-mail--was-connected t)
                    (romacs-mail-connect)
                    (should (romacs-mail-e2e--wait #'romacs-mail-connected-p))
                    (romacs-mail-e2e--wait #'ignore 0.2)))
               (ignore #'rebuild)
               (save-window-excursion
                 (delete-other-windows)
                 (index ,mails)
                 ,@body))))
       (dolist (buffer (buffer-list)) ; Named for their subjects, some outlive the daemon's test.
         (when (provided-mode-derived-p (buffer-local-value 'major-mode buffer)
                                        '(romacs-mail-show-mode romacs-mail-tree-mode romacs-mail-search-mode))
           (kill-buffer buffer)))
       (delete-directory root t))))

(defun romacs-mail-identity-tests--rows (sql &rest args)
  "The rows of SQL with ARGS in the daemon's index."
  (let ((db (sqlite-open (romacs-mail--conn-index-path romacs-mail--conn) t)))
    (unwind-protect (sqlite-select db sql args) (sqlite-close db))))

(defun romacs-mail-identity-tests--number (name)
  "The index's number for the thread of the message NAME."
  (caar (romacs-mail-identity-tests--rows "select thread_id from messages where name like ? || '~%'" (concat name "@example.org"))))

(defun romacs-mail-identity-tests--name (name)
  "What the index calls the message NAME."
  (caar (romacs-mail-identity-tests--rows "select name from messages where name like ? || '~%'" (concat name "@example.org"))))

(defun romacs-mail-identity-tests--tagged (tag)
  "The names of the messages that have TAG once the daemon did what it was asked."
  (let ((done nil))
    (romacs-mail-request "status" (romacs-agent-rpc-object) (lambda (&rest _) (setq done t)))
    (should (romacs-mail-e2e--wait (lambda () done)))
    (mapcar (lambda (row) (string-remove-suffix "@example.org" (romacs-mail-message-id (car row))))
            (romacs-mail-identity-tests--rows
             "select m.name from messages m join tags t on t.message_id = m.id where t.tag = ? order by 1" tag))))

(defmacro romacs-mail-identity-tests--refusing (&rest body)
  "BODY, whose commands may refuse: that harms no mail."
  (declare (indent 0) (debug t))
  `(condition-case nil (progn ,@body) (user-error nil)))

(defmacro romacs-mail-identity-tests--interrupted (function &rest body)
  "BODY with a quit whenever a reply that is taken gets to FUNCTION."
  (declare (indent 1) (debug t))
  `(let ((receive (symbol-function 'romacs-mail--receive)))
     (cl-letf (((symbol-function 'romacs-mail--receive)
                (lambda (&rest args) (condition-case nil (apply receive args) (quit nil))))
               ((symbol-function ,function) (lambda (&rest _) (signal 'quit nil))))
       ,@body)))

(defun romacs-mail-identity-tests--search (query count)
  "The list of QUERY, shown with its COUNT rows."
  (romacs-mail-search query)
  (should (romacs-mail-e2e--wait
           (lambda () (and romacs-mail-search--source (= count (length (romacs-list-shown-rows)))))))
  (current-buffer))

(defun romacs-mail-identity-tests--open (query &optional tree)
  "The thread QUERY finds, opened from its list, flat unless TREE."
  (romacs-mail-identity-tests--search query 1)
  (goto-char (point-min))
  (let ((romacs-mail-thread-view (if tree 'tree 'flat))) (romacs-mail-search-show-thread))
  (set-buffer (window-buffer))
  (should (romacs-mail-e2e--wait
           (lambda () (or romacs-mail-show--messages
                          (and romacs-mail-tree--rows (not (romacs-mail-view-asked-p "tree")))))))
  (current-buffer))

(defun romacs-mail-identity-tests--at (text)
  "Put point on the line of TEXT here."
  (goto-char (point-min))
  (should (search-forward text nil t))
  (beginning-of-line)
  (romacs-mail-point-seen))

;;; An interrupted reply

(ert-deftest romacs-mail-identity-an-interrupted-list-acts-on-its-own-rows ()
  "A quit as the new rows come, or an index that is not there, leaves the old ones."
  (dolist (broken '(romacs-list-rows-show romacs-mail-index-db))
    (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
      (let ((list (romacs-mail-identity-tests--search "*" 1)))
        (romacs-mail-identity-tests--interrupted broken
          (rebuild romacs-mail-identity-tests--theirs romacs-mail-identity-tests--mine))
        (should (= 1 (romacs-mail-identity-tests--number "private")))
        (set-buffer list)
        (romacs-mail-identity-tests--at "Plans")
        (romacs-mail-identity-tests--refusing (romacs-mail-delete))
        (should-not (member "private" (romacs-mail-identity-tests--tagged "deleted")))
        ;; Its key reads it whole.
        (call-interactively (key-binding "g"))
        (should (romacs-mail-e2e--wait (lambda () (string-search "Private" (buffer-string)))))))))

(ert-deftest romacs-mail-identity-an-interrupted-thread-opens-its-own-attachment ()
  "Its messages have each other's numbers in the new index."
  (cl-flet ((mail (file name &rest headers)
              `(,file ,name "Plans" ,@headers "MIME-Version: 1.0" "Content-Type: text/x-mine"
                      ,(format "Content-Disposition: attachment; filename=\"%s.txt\"" name))))
    (let ((one (mail "100" "one" "In-Reply-To: <none@example.org>")) (two (mail "101" "two" "In-Reply-To: <one@example.org>")))
      (dolist (broken '(romacs-mail-show--render romacs-mail-show--insert-message))
        (romacs-mail-identity-tests--with (list one)
          (index (list two))
          (let ((thread (romacs-mail-identity-tests--open "from:ann")) (opened nil))
            (romacs-mail-show-toggle)
            (should (string-search "one.txt" (buffer-string)))
            (romacs-mail-identity-tests--interrupted broken (rebuild (list two) (list one)))
            (set-buffer thread)
            (romacs-mail-identity-tests--at "one.txt")
            (cl-letf (((symbol-function 'find-file) (lambda (file) (push (file-name-nondirectory file) opened))))
              (romacs-mail-identity-tests--refusing (romacs-mail-show-open-or-toggle))
              (romacs-mail-e2e--wait (lambda () opened) 1.0))
            (should (= 1 (length opened)))
            (should (string-search "one.txt" (car opened)))))))))

(ert-deftest romacs-mail-identity-an-interrupted-tree-acts-on-its-own-rows ()
  (pcase-let ((`(,start ,reply) romacs-mail-identity-tests--mine))
    (romacs-mail-identity-tests--with (list start)
      (index (list reply))
      (let ((tree (romacs-mail-identity-tests--open "from:ann" t)))
        (goto-char (point-min))
        (romacs-mail-point-seen)
        (romacs-mail-identity-tests--interrupted 'romacs-list-rows-show
          (rebuild (list reply) (list start)))
        (set-buffer tree)
        (goto-char (point-min))
        (romacs-mail-identity-tests--refusing (romacs-mail-delete))
        (should-not (member "reply" (romacs-mail-identity-tests--tagged "deleted")))))))

;;; A new index

(ert-deftest romacs-mail-identity-an-open-view-finds-its-mail-as-it-is-indexed ()
  "Not found while the new index is empty, it shows without a key."
  (dolist (tree '(nil t))
    (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
      (with-current-buffer (romacs-mail-identity-tests--open "subject:plans" tree)
        (replace)
        (should (romacs-mail-e2e--wait (lambda () (string-search "not found" (buffer-string)))))
        (index romacs-mail-identity-tests--theirs)
        (should (string-search "not found" (buffer-string)))
        (index romacs-mail-identity-tests--mine)
        (should (romacs-mail-e2e--wait (lambda () (and (not (romacs-desktop-view-recipe)) (string-search "Ann" (buffer-string))))))
        (if tree (romacs-mail-tree-archive-thread) (romacs-mail-show-archive-thread))
        (should (equal '("reply" "start") (romacs-mail-identity-tests--tagged "archived")))))))

;;; A page that outlives its connection

(ert-deftest romacs-mail-identity-an-html-page-shown-again-is-its-own-mail ()
  "Remote media allowed after a reconnect are the shown mail's."
  (cl-flet ((mail (file name) (list file name name "Content-Type: text/html" (format "List-Id: %s" name))))
    (romacs-mail-identity-tests--with (list (mail "100" "mine"))
      (romacs-mail-identity-tests--open "subject:mine")
      (let ((pages nil) (web nil) (romacs-mail-html-display 'on-demand))
        (cl-letf (((symbol-function 'romacs-browser-cef-runtime) (lambda () "/fake/cef"))
                  ((symbol-function 'romacs-browser-open-url)
                   (lambda (url &optional new)
                     (push url pages)
                     (if new (setq web (generate-new-buffer "*web*")) web))))
          (romacs-mail-html-open)
          (should (romacs-mail-e2e--wait (lambda () pages)))
          (rebuild (list (mail "001" "theirs")) (list (mail "100" "mine")))
          (let ((asked nil) (ask (symbol-function 'romacs-mail-request)))
            (cl-letf (((symbol-function 'romacs-mail-request)
                       (lambda (method params &rest rest)
                         (when (equal method "html") (push (gethash "message" params) asked))
                         (apply ask method params rest))))
              (with-current-buffer web (romacs-mail-identity-tests--refusing (romacs-mail-html-toggle-remote-media)))
              (romacs-mail-e2e--wait (lambda () (cdr pages)) 1.0)
              (should (equal (mapcar #'romacs-mail-message-id asked) '("mine@example.org")))
              (should (cdr pages)))))
        (kill-buffer web)))))

;;; A thread that is another now

(ert-deftest romacs-mail-identity-a-message-whose-thread-split-is-deleted ()
  "The message that held the thread together is gone: its tree has not this one."
  (let ((one '("100" "one" "Plans")) (two '("101" "two" "Re: Plans" "In-Reply-To: <one@example.org>"))
        (three '("102" "three" "Else" "In-Reply-To: <two@example.org>")))
    (romacs-mail-identity-tests--with (list one)
      (index (list two))
      (index (list three))
      (let ((tree (romacs-mail-identity-tests--open "from:ann" t)))
        (goto-char (point-max))
        (while (not (get-text-property (pos-bol) 'romacs-list-id)) (forward-line -1))
        (romacs-mail-point-seen)
        (romacs-mail-tree-show-message)
        (let ((viewer (window-buffer)))
          (with-current-buffer viewer
            (should (romacs-mail-e2e--wait (lambda () romacs-mail-show--messages)))
            (should (equal "three@example.org" (gethash "message_id" (car romacs-mail-show--messages)))))
          (rebuild (list one) romacs-mail-identity-tests--theirs (list three))
          (with-current-buffer tree (should (romacs-mail-e2e--wait (lambda () (= 1 (length romacs-mail-tree--rows))))))
          (with-current-buffer viewer (romacs-mail-delete))
          (should (equal '("three") (romacs-mail-identity-tests--tagged "deleted"))))))))

(ert-deftest romacs-mail-identity-point-stays-on-its-message ()
  "The numbers in a thread are the same again, its messages others."
  (cl-flet ((mail (n) (list (format "10%d" n) (format "m%d" n) "Plans" "In-Reply-To: <none@example.org>" (format "X-N: %d" n))))
    (romacs-mail-identity-tests--with (list (mail 1))
      (index (list (mail 2)))           ; One at a time, for the numbers to be in order.
      (index (list (mail 3)))
      (let ((thread (romacs-mail-identity-tests--open "subject:plans")))
        (goto-char (next-single-property-change (point-min) 'romacs-mail-message))
        (let ((on (gethash "message_id" (get-text-property (point) 'romacs-mail-message)))
              (ids (mapcar (lambda (m) (gethash "id" m)) romacs-mail-show--messages)))
          (should (equal on "m2@example.org"))
          (rebuild (list (mail 2)) (list (mail 3)) (list (mail 4)))
          (set-buffer thread)
          (should (romacs-mail-e2e--wait (lambda () (string-search "Plans" (format "%s" header-line-format)))))
          (should (romacs-mail-e2e--wait
                   (lambda () (equal '("m2@example.org" "m3@example.org" "m4@example.org")
                                     (mapcar (lambda (m) (gethash "message_id" m)) romacs-mail-show--messages)))))
          (should (equal ids (mapcar (lambda (m) (gethash "id" m)) romacs-mail-show--messages)))
          (should (equal on (gethash "message_id" (get-text-property (point) 'romacs-mail-message)))))))))

;;; Names strangers write

(ert-deftest romacs-mail-identity-a-message-id-is-only-a-name ()
  "Quotes, brackets, blanks and operators in it reach no other mail."
  (should (equal (romacs-mail-term 'id "a\" or \\id") "id:\"<a\\\" or \\\\id>\""))
  (let ((name (concat "a\\@x~" (make-string 32 ?0))))
    (should (equal (romacs-mail-term 'thread name) (format "thread:\"a\\\\@x~%s\"" (make-string 32 ?0))))
    (should (equal (romacs-mail-term 'thread (format "<%s>" name)) (format "thread:\"<a\\\\@x~%s>\"" (make-string 32 ?0))))
    (should (equal (romacs-mail-reference (concat "a@x~" (make-string 32 ?A))) (format "<a@x~%s>" (make-string 32 ?A))))
    (should (equal (romacs-mail-message-id name) "a\\@x"))
    (let ((other (concat "a@x~" (make-string 32 ?A)))) (should (equal (romacs-mail-message-id other) other)))
    ;; What a desktop of before has is a Message-ID, whatever it looks like.
    (should (equal (romacs-mail-desktop-names (list 7 name 9)) (make-list 2 (format "<%s>" name))))
    (should (equal (romacs-mail-desktop-names (list name)) (list name))))
  (let ((names '("a\" or id:\"private" "b\\\" or *" "c or tag:inbox" "x<y" "(z")))
    (romacs-mail-identity-tests--with romacs-mail-identity-tests--theirs
      (index (cl-loop for name in names for i from 100
                      collect (list (number-to-string i) name (format "Odd%d" i))))
      (cl-loop for name in names for i from 100
               do (romacs-mail-identity-tests--open (format "subject:odd%d" i))
               do (romacs-mail-archive) (romacs-mail-show-archive-thread)
               do (should (member name (romacs-mail-identity-tests--tagged "archived"))))
      (should (equal (sort names #'string<) (sort (romacs-mail-identity-tests--tagged "archived") #'string<))))))

(ert-deftest romacs-mail-identity-mail-without-a-message-id-keeps-its-name ()
  "None, an empty one and one in no brackets: the file's own digest names it."
  (romacs-mail-identity-tests--with nil
    (cl-flet ((write () (cl-loop for line in '("X-None: 1" "Message-ID:" "Message-ID: <>" "Message-ID: < >") for i from 1
                                 do (romacs-mail-e2e--write-msg
                                     root "Work/Inbox/cur" (format "10%d:2,S" i)
                                     (format "%s\r\nFrom: Ann <ann@example.org>\r\nSubject: Nameless%d\r\n\r\nText.\r\n" line i)))))
      (write)
      (index nil)
      (let ((view (romacs-mail-identity-tests--open "subject:nameless2")))
        (replace)
        (write)
        (index romacs-mail-identity-tests--theirs)
        (with-current-buffer view
          (should (romacs-mail-e2e--wait (lambda () (and romacs-mail-show--messages (not (romacs-desktop-view-recipe))))))
          (romacs-mail-delete)
          (let ((name (gethash "message_id" (car romacs-mail-show--messages))))
            (should (string-prefix-p "notmuch-sha1-" name))
            (should (equal (list name) (romacs-mail-identity-tests--tagged "deleted")))))))))

(ert-deftest romacs-mail-identity-a-view-shows-one-file-whole ()
  "Another file can have the Message-ID: text decoded from the first is not
shown as the second's."
  (cl-flet ((mail (root text)
              (romacs-mail-e2e--write-msg
               root "Work/Inbox/cur" "100:2,S"
               (format "Message-ID: <twin@example.org>\r\nFrom: Ann <ann@example.org>\r\nSubject: Twin\r\n\r\n%s\r\n" text))))
    (romacs-mail-identity-tests--with nil
      (mail root "The first file.")
      (index nil)
      (with-current-buffer (romacs-mail-identity-tests--open "subject:twin")
        (should (string-search "The first file." (buffer-string)))
        (replace)
        (mail root "The second file.")
        (index nil)
        (should (romacs-mail-e2e--wait (lambda () (string-search "The second file." (buffer-string)))))
        (should-not (string-search "The first file." (buffer-string)))))))

(defun romacs-mail-identity-tests--forge (root)
  "Write a mail of Eve's below ROOT that has the Message-ID of Ann's \"mine\"."
  (romacs-mail-e2e--write-msg root "Work/Inbox/cur" "200:2,S"
                              "Message-ID: <mine@example.org>\r\nFrom: Eve <eve@example.net>\r\nSubject: Forged\r\n\r\nEvewords.\r\n"))

(defun romacs-mail-identity-tests--replied-to (command)
  "Whom COMMAND, a reply, is to."
  (let ((to nil))
    (cl-letf (((symbol-function 'romacs-mail-reply) (lambda (msg &rest _) (setq to (gethash "from" msg)))))
      (funcall command)
      (should (romacs-mail-e2e--wait (lambda () to)))
      to)))

(defun romacs-mail-identity-tests--senders-of (tag)
  "The sender addresses of the mail that has TAG."
  (romacs-mail-identity-tests--tagged tag) ; Once all is done.
  (mapcar (lambda (row) (cadr (mail-extract-address-components (car row)))) (romacs-mail-identity-tests--rows
                 "select m.from_addr from messages m join tags t on t.message_id = m.id where t.tag = ? order by 1" tag)))

;;; One mail wherever it shows

(ert-deftest romacs-mail-identity-mails-of-one-message-id-are-two ()
  "Ann's mail and Eve's have a row each, and what is done at one is to it."
  (romacs-mail-identity-tests--with '(("100" "mine" "Mine"))
    (romacs-mail-identity-tests--forge root)
    (index nil)
    (with-current-buffer (romacs-mail-tree "mine@example.org")
      (cl-flet ((senders () (mapcar (lambda (row) (gethash "from" row)) (append romacs-mail-tree--rows nil)))
                (snippets () (mapcar (lambda (row) (gethash "snippet" row)) (append romacs-mail-tree--rows nil))))
        (should (romacs-mail-e2e--wait (lambda () (and romacs-mail-tree--source (= 2 (length romacs-mail-tree--rows))))))
        (should (equal '("Ann <ann@example.org>" "Eve <eve@example.net>") (sort (senders) #'string<)))
        (should (romacs-mail-e2e--wait (lambda () (member "Evewords." (snippets)))))
        (dolist (who '("ann@example.org" "eve@example.net"))
          (let ((row (cl-find-if (lambda (row) (string-search who (gethash "from" row))) (append romacs-mail-tree--rows nil)))
                (tree (current-buffer)))
            (should (equal (string-search "eve" who) (and (equal "Evewords." (gethash "snippet" row)) 0)))
            (romacs-mail-tree--goto (romacs-mail-name row))
            (romacs-mail-point-seen)
            (should (string-search who (romacs-mail-identity-tests--replied-to #'romacs-mail-tree-reply-sender)))
            (romacs-mail-tree-show-message)
            (with-current-buffer (window-buffer)
              (should (romacs-mail-e2e--wait (lambda () (and romacs-mail-show--messages (string-search who (buffer-string))))))
              (should (string-search who (romacs-mail-identity-tests--replied-to
                                          (lambda () (romacs-mail--with-message #'romacs-mail-reply)))))
              (romacs-mail-delete))
            (should (equal (list who) (romacs-mail-identity-tests--senders-of "deleted")))
            (romacs-mail-tag-message (romacs-mail-name row) nil '("deleted"))
            (should-not (romacs-mail-identity-tests--tagged "deleted"))
            (delete-other-windows)
            (switch-to-buffer tree)))
        ;; With Ann's gone, Eve's is as it was.
        (let ((eve (cl-find-if (lambda (row) (string-search "Eve" (gethash "from" row))) (append romacs-mail-tree--rows nil))))
          (delete-file (car (directory-files-recursively root "\\`100")))
          (index nil)
          (should (romacs-mail-e2e--wait (lambda () (equal '("Eve <eve@example.net>") (senders)))))
          (should (equal (romacs-mail-name eve) (romacs-mail-name (aref (vconcat romacs-mail-tree--rows) 0)))))))))

(ert-deftest romacs-mail-identity-a-message-id-of-several-is-no-mail-s-name ()
  "A command that has no more than it, as a saved view, says so and changes none."
  (romacs-mail-identity-tests--with '(("100" "mine" "Mine"))
    (romacs-mail-identity-tests--forge root)
    (index nil)
    (let ((error nil))
      (romacs-mail-request "tag" (romacs-agent-rpc-object "query" (romacs-mail-term 'id "mine@example.org") "add" ["deleted"])
                           (lambda (_ err) (setq error err)))
      (should (romacs-mail-e2e--wait (lambda () error)))
      (should-not (romacs-mail-identity-tests--tagged "deleted")))))

;;; All that a view shows

(ert-deftest romacs-mail-identity-a-copied-message-id-is-in-brackets ()
  "So it finds the mail it was copied from, and no other by its name."
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (dolist (tree '(nil t))
      (with-current-buffer (romacs-mail-identity-tests--open "subject:plans" tree)
        (goto-char (point-min))
        (romacs-mail-point-seen)
        (should (string-match-p "\\`<[^<>]+@example\\.org>\\'" (plist-get (plist-get (romacs-mail--target) :stash) :id)))))))

(ert-deftest romacs-mail-identity-all-is-not-a-tree-that-was-cut ()
  "Also when the same rows come again and the thread has others by then."
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (with-current-buffer (romacs-mail-identity-tests--open "subject:plans" t)
      (let ((take (symbol-function 'romacs-mail-tree--take-reply)) (taken nil))
        (cl-letf (((symbol-function 'romacs-mail-tree--take-reply)
                   (lambda (result &rest rest) (puthash "truncated" t result) (apply take result rest) (setq taken t))))
          (romacs-mail-tree-refresh)
          (should (romacs-mail-e2e--wait (lambda () taken)))))
      (should-error (romacs-mail-tag-all '(("cut"))) :type 'user-error)
      (romacs-mail-tree-filter "ann")
      (should-error (romacs-mail-tag-all '(("cut"))) :type 'user-error)
      (should-not (romacs-mail-identity-tests--tagged "cut")))))

(ert-deftest romacs-mail-identity-a-filter-asks-by-every-message-known ()
  "One of them can be gone by then, and the thread is still there."
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (with-current-buffer (romacs-mail-identity-tests--open "subject:plans" t)
      (let ((asked nil))
        (cl-letf (((symbol-function 'romacs-mail-view-request) (lambda (_ params &rest _) (setq asked (gethash "thread" params)))))
          (romacs-mail-tree--ask-filter '("plans")))
        (should (seq-set-equal-p asked (list (romacs-mail-identity-tests--name "start") (romacs-mail-identity-tests--name "reply"))))))))

(ert-deftest romacs-mail-identity-all-shown-can-be-taken-back ()
  "Spam, deleted and muted mail that a view shows is tagged with the rest;
a search leaves out what it does not list."
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (dolist (tag '("deleted" "spam" "muted"))
      (dolist (view '(message tree thread))
        (let ((buffer (romacs-mail-identity-tests--open "subject:plans" (not (eq view 'thread))))
              (mine (if (eq view 'message) '("start") '("reply" "start"))))
          (with-current-buffer buffer
            (when (eq view 'message)
              (romacs-mail-tree--goto (romacs-mail-identity-tests--name "start"))
              (romacs-mail-point-seen)
              (romacs-mail-tree-show-message)
              (set-buffer (window-buffer))
              (should (romacs-mail-e2e--wait (lambda () romacs-mail-show--messages))))
            (romacs-mail-tag-all (list (list tag)))
            (should (equal mine (romacs-mail-identity-tests--tagged tag)))
            (romacs-mail-tag-all (list nil tag))
            (should-not (romacs-mail-identity-tests--tagged tag)))
          (delete-other-windows))))
    (romacs-mail-tag-message "reply@example.org" '("deleted") nil)
    (should (romacs-mail-identity-tests--tagged "deleted"))
    (with-current-buffer (romacs-mail-identity-tests--search "subject:plans" 1)
      (goto-char (point-min))
      (should (romacs-list-rows-grow))
      (romacs-mail-tag-all '(("listed"))))
    (should (equal '("start") (romacs-mail-identity-tests--tagged "listed")))))

;; Late mail comes, and no view has drawn it when the command is given.

(defmacro romacs-mail-identity-tests--late (name &rest body)
  "BODY once a reply NAME came to the last mail and views were not told."
  (declare (indent 1) (debug t))
  `(let ((romacs-mail-changed-functions nil))
     (index (list (list (substring (secure-hash 'sha1 ,name) 0 9) ,name "Re: Plans" "In-Reply-To: <reply@example.org>")))
     ,@body))

(ert-deftest romacs-mail-identity-a-thread-is-changed-as-it-showed ()
  "By a list's row, and by all of the thread or its archive key where it is open."
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (let ((shown '("reply" "start")))
      (pcase-dolist (`(,tag ,open ,act)
                     `(("row" ,(lambda () (romacs-mail-identity-tests--search "subject:plans" 1)) ,(lambda () (romacs-mail-add-tag '("row"))))
                       ("tree" ,(lambda () (romacs-mail-identity-tests--open "subject:plans" t)) ,(lambda () (romacs-mail-tag-all '(("tree")))))
                       ("flat" ,(lambda () (romacs-mail-identity-tests--open "subject:plans")) ,(lambda () (romacs-mail-tag-all '(("flat")))))
                       ("archived" ,(lambda () (romacs-mail-identity-tests--open "subject:plans" t)) romacs-mail-tree-archive-thread)))
        (with-current-buffer (funcall open)
          (goto-char (point-min))
          (romacs-mail-point-seen)
          (romacs-mail-identity-tests--late (concat "late-" tag) (funcall act))
          (should (equal shown (romacs-mail-identity-tests--tagged tag)))
          (push (concat "late-" tag) shown)
          (setq shown (sort shown #'string<))
          (kill-buffer))
        (delete-other-windows)))))

(ert-deftest romacs-mail-identity-a-message-s-thread-is-as-its-tree-showed-it ()
  "Not with a reply its hidden tree took in since, but with one stepped to."
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (let* ((tree (romacs-mail-identity-tests--open "subject:plans" t))
           (late (lambda (n)
                   (index (list (list (concat "20" n) (concat "late" n) "Re: Plans" "In-Reply-To: <reply@example.org>")))
                   (should (romacs-mail-e2e--wait
                            (lambda () (gethash (romacs-mail-identity-tests--name (concat "late" n))
                                                (buffer-local-value 'romacs-mail-tree--by-id tree)))))))
           (read (lambda (name)
                   (set-buffer (window-buffer))
                   (should (romacs-mail-e2e--wait
                            (lambda () (and romacs-mail-show--messages
                                            (equal romacs-mail-show--message-id (romacs-mail-identity-tests--name name)))))))))
      (romacs-mail-tree--goto (romacs-mail-identity-tests--name "reply"))
      (romacs-mail-point-seen)
      (romacs-mail-tree-show-message)
      (funcall read "reply")
      (funcall late "1")
      (romacs-mail-show-archive-thread)
      (should (equal '("reply" "start") (romacs-mail-identity-tests--tagged "archived")))
      (funcall late "2")
      (romacs-mail-show-next)
      (funcall read "late1")
      (romacs-mail-show-archive-thread)
      (should (equal '("late1" "reply" "start") (romacs-mail-identity-tests--tagged "archived")))
      (should (equal '("late2") (romacs-mail-identity-tests--tagged "inbox"))))))

(ert-deftest romacs-mail-identity-a-late-reply-keeps-its-thread-in-the-inbox ()
  "Archived by a row drawn before it came, the row comes back with it."
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (with-current-buffer (romacs-mail-identity-tests--search "tag:inbox" 1)
      (goto-char (point-min))
      (romacs-mail-point-seen)
      (romacs-mail-identity-tests--late "late" (romacs-mail-archive))
      (should (equal '("reply" "start") (romacs-mail-identity-tests--tagged "archived")))
      (should (equal '("late") (romacs-mail-identity-tests--tagged "inbox")))
      (should (romacs-mail-e2e--wait
               (lambda ()
                 (goto-char (point-min))
                 (and (romacs-list-rows-grow) (length= (romacs-list-shown-rows) 1)
                      (string-search "late" (plist-get (nth 1 (funcall romacs-mail-point-function)) :mails)))))))))

(ert-deftest romacs-mail-identity-all-of-an-outdated-list-is-refused ()
  "And how to go on is said.  Its last answer stands for one the user looks at."
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    ;; One is read straight from the index, one from a slot.
    (dolist (query '("tag:inbox" "subject:plans"))
      (with-current-buffer (romacs-mail-identity-tests--search query 1)
        (goto-char (point-min))
        (romacs-mail-point-seen)
        (should (romacs-list-rows-grow))
        (let ((said nil) (tag (concat "all-" (substring query 0 3))))
          (cl-letf (((symbol-function 'romacs-mail--notify) (lambda (text &rest _) (push text said))))
            (romacs-mail-identity-tests--late (concat "late-" (substring query 0 3))
              (romacs-mail-tag-all (list (list tag))))
            (should-not (romacs-mail-identity-tests--tagged tag))
            (should (member "The list has changed; press g and look again" said))
            (call-interactively (key-binding "g"))
            (should (romacs-mail-e2e--wait (lambda () (not romacs-mail-search--pending))))
            (should (romacs-list-rows-grow))
            (romacs-mail-tag-all (list (list tag)))
            (should (member (concat "late-" (substring query 0 3)) (romacs-mail-identity-tests--tagged tag)))))))))

(ert-deftest romacs-mail-identity-a-list-told-of-late-mail-tags-it-too ()
  "Also one read straight from the index, which needs no search to draw."
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (with-current-buffer (romacs-mail-identity-tests--search "tag:inbox" 1)
      (goto-char (point-min))
      (romacs-mail-point-seen)
      (let ((seen romacs-mail-search--seen))
        (index '(("200" "late" "Re: Plans" "In-Reply-To: <reply@example.org>")))
        (should (romacs-mail-e2e--wait (lambda () (not (equal seen romacs-mail-search--seen))))))
      ;; Until it draws them it refuses.
      (should-error (romacs-mail-tag-all '(("all"))) :type 'user-error)
      (should (romacs-list-rows-grow))
      (romacs-mail-tag-all '(("all")))
      (should (equal '("late" "reply" "start") (romacs-mail-identity-tests--tagged "all"))))))

(ert-deftest romacs-mail-identity-all-is-what-is-drawn ()
  "Not what a view was just asked to show."
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (with-current-buffer (romacs-mail-identity-tests--open "subject:plans" t)
      (romacs-mail-tag-message "reply@example.org" '("x") nil)
      (should (romacs-mail-e2e--wait
               (lambda () (member "x" (romacs-mail-message-tags (gethash (romacs-mail-identity-tests--name "reply") romacs-mail-tree--by-id))))))
      (romacs-mail-tree-filter "tag:x")
      (romacs-mail-point-seen)
      ;; Opened again, its rows are asked for and not there yet.
      (romacs-mail-tree (romacs-mail-identity-tests--name "start"))
      (romacs-mail-tag-all '(("asked")))
      (should (equal '("reply") (romacs-mail-identity-tests--tagged "asked")))
      (should (romacs-mail-e2e--wait (lambda () (= 2 (length (romacs-list-shown-rows))))))
      ;; Its filter cleared, but a quit left the rows as they were.
      (romacs-mail-tree-filter "tag:x")
      (cl-letf (((symbol-function 'romacs-list-rows-show) (lambda (&rest _) (signal 'quit nil))))
        (condition-case nil (romacs-mail-tree-clear-filter) (quit nil)))
      (should-error (romacs-mail-tag-all '(("quit"))) :type 'user-error)
      (romacs-mail-tree-refresh)
      (should (romacs-mail-e2e--wait (lambda () (and romacs-mail-tree--source (= 2 (length (romacs-list-shown-rows)))))))
      (romacs-mail-tag-all '(("whole")))
      (should (equal '("reply" "start") (romacs-mail-identity-tests--tagged "whole")))
      ;; One message opened from it shows that one.
      (romacs-mail-tree--goto (romacs-mail-identity-tests--name "start"))
      (romacs-mail-point-seen)
      (romacs-mail-tree-show-message)
      (with-current-buffer (window-buffer)
        (should (romacs-mail-e2e--wait (lambda () romacs-mail-show--messages)))
        (romacs-mail-tag-all '(("one"))))
      (should (equal '("start") (romacs-mail-identity-tests--tagged "one"))))))

(ert-deftest romacs-mail-identity-all-is-not-the-newest-of-more ()
  "A list of a query as it is typed has not all it finds."
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--theirs
    (index (cl-loop for n from 0 to romacs-mail-search-live-limit
                    collect (let ((n (number-to-string n))) (list (concat "9" n) (concat "more" n) (concat "More " n)))))
    (with-current-buffer (romacs-mail-identity-tests--search "subject:private" 1)
      (romacs-mail-search--run "subject:more" t)
      (should (romacs-mail-e2e--wait (lambda () romacs-mail-search--partial)))
      (goto-char (point-min))
      (romacs-mail-point-seen)
      (should (string-search "Not all of this shows" (cadr (should-error (romacs-mail-tag-all '(("all"))) :type 'user-error))))
      (should-not (romacs-mail-identity-tests--tagged "all"))
      ;; What it says to do does it: a list read again has them all.
      (romacs-mail-search-refresh)
      (should (romacs-mail-e2e--wait (lambda () (not (or romacs-mail-search--pending romacs-mail-search--partial)))))
      (should (romacs-list-rows-grow))
      (goto-char (point-min))
      (romacs-mail-point-seen)
      (romacs-mail-tag-all '(("all")))
      (should (length= (romacs-mail-identity-tests--tagged "all") (1+ romacs-mail-search-live-limit))))))

(ert-deftest romacs-mail-identity-tags-go-to-what-was-at-point-when-they-were-asked-for ()
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (with-current-buffer (romacs-mail-identity-tests--open "subject:plans" t)
      (romacs-mail-tree--goto (romacs-mail-identity-tests--name "start"))
      (romacs-mail-point-seen)
      (cl-letf (((symbol-function 'romacs-mail-read-tags)
                 (lambda (&rest _) (romacs-mail-tree--goto (romacs-mail-identity-tests--name "reply")) '("held"))))
        (call-interactively #'romacs-mail-add-tag))
      (should (equal '("start") (romacs-mail-identity-tests--tagged "held")))
      (romacs-mail-tree--goto (romacs-mail-identity-tests--name "start"))
      (romacs-mail-point-seen)
      (let ((piped nil))
        (cl-letf (((symbol-function 'read-shell-command) (lambda (&rest _) (romacs-mail-tree--goto (romacs-mail-identity-tests--name "reply")) "cat"))
                  ((symbol-function 'shell-command-on-region) (lambda (&rest _) (setq piped (buffer-string)))))
          (call-interactively #'romacs-mail-pipe-message)
          (should (romacs-mail-e2e--wait (lambda () piped)))
          (should (string-search "Message-ID: <start@example.org>" piped)))))))

;;; Threads that become one

(ert-deftest romacs-mail-identity-a-merged-thread-shows-before-it-is-changed ()
  (romacs-mail-identity-tests--with '(("100" "one" "Plans"))
    (index '(("101" "two" "Else")))
    (with-current-buffer (romacs-mail-identity-tests--open "subject:else")
      (should (= 1 (length romacs-mail-show--messages)))
      (index '(("102" "three" "Re: Else" "In-Reply-To: <two@example.org>" "References: <one@example.org> <two@example.org>")))
      (should (romacs-mail-e2e--wait (lambda () (= 3 (length romacs-mail-show--messages)))))
      (romacs-mail-show-archive-thread)
      (should (equal '("one" "three" "two") (romacs-mail-identity-tests--tagged "archived"))))))

;;; A send whose answer is lost

(ert-deftest romacs-mail-identity-a-send-with-no-answer-is-not-sent-again ()
  "The server can have the message.  What waited for the next daemon is asked
of it; the send was asked of the last one, and only the user repeats it."
  (romacs-mail-desktop-tests--with
    (let ((spool (make-temp-file "rmail-spool-" nil ".eml" "Subject: S\n\nText\n"))
          (answer (symbol-function 'romacs-mail-tests--default-handler)))
      (cl-letf (((symbol-function 'romacs-mail-tests--default-handler)
                 (lambda (method &rest rest) (unless (equal method "send") (apply answer method rest)))))
        (cl-flet ((asked (method) (cl-count method fake-requests :key #'car :test #'equal)))
          (romacs-mail-connect)
          (should (romacs-mail-tests--wait #'romacs-mail-connected-p))
          (romacs-mail-send--dispatch-spool spool "me@example.org" "To: a@example.org\n\nText\n")
          (should (romacs-mail-tests--wait (lambda () (= 1 (asked "send")))))
          (romacs-mail-desktop-tests--dropped
            (with-current-buffer "*romacs-mail-failed-draft*"
              (should (string-search "may have done this" (format "%S" header-line-format))))
            (romacs-mail-tag-message "m1@example.org" '("x") nil))
          (should (romacs-mail-tests--wait (lambda () (= 1 (asked "tag")))))
          (should (= 1 (asked "send")))
          (should (equal spool (plist-get romacs-mail-send--last-failed :spool)))))
      (delete-file spool)
      (kill-buffer "*romacs-mail-failed-draft*"))))

;;; A daemon older than the editor

(ert-deftest romacs-mail-identity-an-older-daemon-is-asked-for-nothing ()
  "Views say why, and read their mail once another daemon answers."
  (romacs-mail-desktop-tests--with
    (let ((buffer (romacs-mail-desktop-tests--thread)) (list nil) (error nil))
      (romacs-mail-desktop-tests--dropped (setq romacs-mail-tests--capabilities ["search" "show" "tag" "tree"])
        (romacs-mail-connect)
        (should (romacs-mail-tests--wait (lambda () (romacs-mail--conn-refused romacs-mail--conn))))
        (setq fake-requests nil)
        (with-current-buffer buffer
          (romacs-mail-show-archive-thread)
          (romacs-mail-show-refresh))
        (romacs-mail-request "search" (romacs-agent-rpc-object "query" "*") (lambda (_ err) (setq error err)))
        (romacs-mail-search "tag:new")
        (setq list (current-buffer))
        (accept-process-output nil 0.1)
        (should (string-search "romacs-mail-restart-daemon" (buffer-string)))
        (should-not fake-requests)
        (should (equal "outdated" (gethash "kind" (gethash "data" error))))
        (should (string-search "romacs-mail-restart-daemon" (gethash "message" error)))
        (cl-letf (((symbol-function 'y-or-n-p) #'ignore)
                  ((symbol-function 'make-process) (lambda (&rest _) (ert-fail "Ended without a yes"))))
          (romacs-mail-restart-daemon))
        (should (cl-find-if (lambda (toast) (string-search "older than this Romacs" (car toast))) fake-toasts))
        (setq romacs-mail-tests--capabilities ["client" "seen" "search" "show" "tag" "tree"]
              romacs-mail-desktop-tests--peer fake-peer)
        (romacs-mail-desktop-tests--drop))
      (should (romacs-mail-tests--wait (lambda () (assoc "show" fake-requests))))
      (should-not (assoc "tag" fake-requests))
      (with-current-buffer list
        (should (romacs-mail-tests--wait (lambda () (and romacs-mail-search--source (not (romacs-desktop-view-recipe))))))))))

(ert-deftest romacs-mail-identity-a-daemon-that-heeds-not-what-was-seen-changes-nothing ()
  "Nor is it read, for its lists have not whose mail a row is."
  (let ((romacs-mail-tests--capabilities (vconcat (remove "seen" romacs-mail-tests--capabilities))) (said nil))
    (romacs-mail-tests--with-daemon #'romacs-mail-tests--default-handler
      (romacs-mail-tag-query "*" '("x") nil "1.0000000000000001")
      (romacs-mail-request "tag" (romacs-agent-rpc-object "change" "id:\"a\"") (lambda (_ err) (setq said (romacs-mail-error-text err))))
      (should (romacs-mail-tests--wait (lambda () said)))
      (should (string-search "romacs-mail-restart-daemon" said))
      (accept-process-output nil 0.1)
      (should (equal '("client") (mapcar #'car fake-requests))))))

(defmacro romacs-mail-identity-tests--spawning (program &rest body)
  "BODY, in which the editor starts PROGRAM when it finds no daemon."
  (declare (indent 1) (debug t))
  `(cl-letf (((symbol-function 'romacs-mail--spawn-daemon)
              (lambda ()
                (setq daemon-proc (make-process :name "romacs-mail-next" :command (list ,program "serve")
                                                :connection-type 'pipe :noquery t :buffer nil)))))
     ,@body))

(ert-deftest romacs-mail-identity-an-installed-daemon-replaces-the-one-that-runs ()
  "An editor started after an install asks its first question of its own daemon."
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (let ((old daemon-proc) (installed (expand-file-name "romacs-mail" tmp)) (romacs-mail--replaced nil))
      (copy-file prog installed)
      (set-file-modes installed #o755)
      (romacs-mail-disconnect)
      (let ((romacs-mail-program installed))
        (romacs-mail-identity-tests--spawning installed
          (romacs-mail-identity-tests--open "subject:plans")
          (should (romacs-mail-e2e--wait (lambda () (not (process-live-p old)))))
          (should-not (eq old daemon-proc))
          (romacs-mail-show-archive-thread)
          (should (equal '("reply" "start") (romacs-mail-identity-tests--tagged "archived")))
          ;; One of another editor's program is kept then: no taking turns.
          (let ((current daemon-proc) (romacs-mail-program prog))
            (romacs-mail-disconnect)
            (romacs-mail-connect)
            (should (romacs-mail-e2e--wait #'romacs-mail-connected-p))
            (should (process-live-p current))))))))

(ert-deftest romacs-mail-identity-a-command-restarts-the-daemon ()
  "What was open reads its mail from the next one."
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (let ((old daemon-proc) (romacs-mail-program prog))
      (with-current-buffer (romacs-mail-identity-tests--open "subject:plans")
        (romacs-mail-identity-tests--spawning prog
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) (ert-fail "Asked, though it can tell"))))
            (romacs-mail-restart-daemon))
          (should (romacs-mail-e2e--wait (lambda () (not (process-live-p old)))))
          (should (romacs-mail-e2e--wait #'romacs-mail-connected-p))
          (romacs-mail-show-archive-thread)
          (should (equal '("reply" "start") (romacs-mail-identity-tests--tagged "archived"))))))))

;;; An index of before is upgraded first

(defmacro romacs-mail-identity-tests--upgrading (&rest body)
  "BODY while the daemon upgrades the index and cannot go on: (go) lets it.
The editor has asked for its mail, by `romacs-mail-connect'."
  (declare (indent 0) (debug t))
  `(romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
     (let ((romacs-mail-program prog) (writer (sqlite-open (romacs-mail--conn-index-path romacs-mail--conn))))
       (romacs-mail-identity-tests--open "subject:plans")
       (romacs-mail-disconnect)
       (delete-process daemon-proc)
       (delete-file sock)
       (sqlite-execute writer "update messages set name = null")
       (sqlite-execute writer "begin immediate")
       (setq e2e-toasts nil)
       (cl-flet ((go () (sqlite-execute writer "rollback") (sqlite-close writer)))
         (ignore #'go)
         (romacs-mail-identity-tests--spawning prog
           (romacs-mail-connect)
           (should (romacs-mail-e2e--wait (lambda () (romacs-mail--conn-refused romacs-mail--conn))))
           ,@body)))))

(ert-deftest romacs-mail-identity-an-upgrade-is-waited-for ()
  "Said once, and why each request is refused.  Views then read by themselves."
  (romacs-mail-identity-tests--upgrading
    (let ((daemon daemon-proc) (errors nil) (list nil))
      (dolist (method '("status" "tag" "send"))
        (romacs-mail-request method nil (lambda (_ err) (push (gethash "message" err) errors))))
      (should (equal (make-list 3 romacs-mail--upgrading) errors))
      (should (equal '(("The mail index is being upgraded.  Mail is back when that is done")) e2e-toasts))
      ;; Another editor, or this one started again, finds the same daemon.
      (romacs-mail-disconnect)
      (romacs-mail-connect)
      (should (romacs-mail-e2e--wait (lambda () (romacs-mail--conn-refused romacs-mail--conn))))
      (should (eq daemon daemon-proc))
      (setq e2e-toasts nil)
      (save-window-excursion
        (romacs-mail-search "plans")
        (setq list (current-buffer))
        (should (string-search romacs-mail--upgrading (buffer-string))))
      (go)
      (should (romacs-mail-e2e--wait #'romacs-mail-connected-p))
      (should (equal '(("The mail index is upgraded")) e2e-toasts))
      (should-not (romacs-mail--conn-refused romacs-mail--conn))
      (save-window-excursion
        (switch-to-buffer list)
        (romacs--run-window-change-functions)
        (should (romacs-mail-e2e--wait (lambda () (with-current-buffer list (romacs-list-shown-rows))))))
      (kill-buffer list)
      (romacs-mail-show-archive-thread)
      (should (equal '("reply" "start") (romacs-mail-identity-tests--tagged "archived"))))))

(ert-deftest romacs-mail-identity-a-list-needs-no-other-view ()
  "The first list of a session shows its rows, or why it has none."
  (with-temp-buffer
    (should (equal 0 (apply #'call-process (expand-file-name invocation-name invocation-directory) nil t nil "-Q" "--batch"
                            (append (mapcan (lambda (dir) (list "-L" dir)) (copy-sequence load-path))
                                    '("-l" "romacs-mail-search" "--eval"
                                      "(or (and (fboundp 'romacs-mail-desktop-show-rows) (fboundp 'romacs-mail-desktop-refused-p)) (kill-emacs 1))")))))))

(ert-deftest romacs-mail-identity-an-upgrade-that-ends-early-is-told ()
  "At once, and it is not begun again and again."
  (romacs-mail-identity-tests--upgrading
    (setq e2e-toasts nil)
    (delete-process daemon-proc)
    (should (romacs-mail-e2e--wait (lambda () (null romacs-mail--conn))))
    (should (string-search "ended before the index was upgraded" (caar e2e-toasts)))
    (should-not romacs-mail--reconnect-timer)
    (go)
    (romacs-mail-connect)
    (should (romacs-mail-e2e--wait #'romacs-mail-connected-p))))

(ert-deftest romacs-mail-identity-an-upgrade-that-fails-says-why ()
  "As when the disk is full."
  (romacs-mail-identity-tests--upgrading
    (setq e2e-toasts nil)
    ;; It waits five seconds for the lock.
    (should (romacs-mail-e2e--wait (lambda () (null romacs-mail--conn)) 20))
    (should (= 1 (length e2e-toasts)))
    (should (string-match-p "\\`Mail index upgrade failed: .*locked.*The index is whole" (caar e2e-toasts)))
    (should-not romacs-mail--reconnect-timer)
    (should (sqlite-select writer "select 1 from messages where name is null"))
    (go)))

(ert-deftest romacs-mail-identity-a-daemon-that-cannot-start-is-given-up-soon ()
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (romacs-mail-disconnect)
    (delete-process daemon-proc)
    (delete-file sock)
    (cl-letf (((symbol-function 'romacs-mail--spawn-daemon) #'ignore))
      (let ((error nil) (start (float-time)))
        (romacs-mail-request "status" nil (lambda (_ err) (setq error err)))
        (setf (romacs-mail--conn-attempts romacs-mail--conn) 190) ; Of 200, in ten seconds.
        (should (romacs-mail-e2e--wait (lambda () error)))
        (should (< (- (float-time) start) 5))))))

;;; Asked once

(ert-deftest romacs-mail-identity-a-view-shown-as-the-daemon-comes-back-is-read-once ()
  "The connection a restored view asks for by being shown is the new one."
  (romacs-mail-desktop-tests--with
    (let ((buffer (romacs-mail-desktop-tests--restart (romacs-mail-desktop-tests--thread)))
          (romacs-mail-desktop-tests--peer fake-peer))
      (romacs-mail-desktop-tests--drop)
      (romacs-mail-desktop-tests--asks 1 "show"
        (romacs-mail-desktop-tests--show buffer)
        (romacs-mail-desktop-tests--settled buffer)
        (accept-process-output nil 0.1)))))

(ert-deftest romacs-mail-identity-home-settles-on-its-newest-tags-alone ()
  "The tags an older fill asked for leave what the newer one goes to."
  (romacs-mail-desktop-tests--with
    (romacs-mail)
    (set-buffer romacs-mail-home-buffer-name)
    (should (romacs-mail-tests--wait (lambda () (romacs-mail-home--find-span 'romacs-mail-search-query "tag:travel"))))
    (romacs-desktop-view-goto (car (romacs-mail-home--find-span 'romacs-mail-search-query "tag:travel")))
    (let ((buffer (romacs-mail-desktop-tests--restart (current-buffer)))
          (tags (romacs-agent-rpc-object "tags" (vector (romacs-agent-rpc-object "tag" "travel" "threads" 2)) "folders" [])))
      (setq romacs-mail--tag-counts nil)
      (romacs-mail-desktop-tests--holding
        (romacs-mail-desktop-tests--show buffer)
        (let ((old (cdr (assoc "tags" held))))
          (setq held nil)
          (call-interactively (key-binding "g"))
          (let ((new (cdr (assoc "tags" held))))
            (setq romacs-mail--tag-counts nil)
            (funcall old (romacs-agent-rpc-object "tags" [] "folders" []) nil)
            (should (romacs-desktop-view-recipe))
            (funcall new tags nil)
            (should-not (romacs-desktop-view-recipe))
            (should (equal "tag:travel" (get-text-property (point) 'romacs-mail-search-query)))))))))

(ert-deftest romacs-mail-identity-an-open-thread-is-read-again-in-linear-time ()
  (let ((calls (lambda (n)
                 (let ((messages (cl-loop for i from 1 to n
                                          collect (romacs-mail-desktop-tests--message i (format "m%d@example.org" i) "unread")))
                       (count 0) (get (symbol-function 'gethash)))
                   (romacs-mail-desktop-tests--with
                     (setq romacs-mail-desktop-tests--messages messages)
                     (let ((buffer (romacs-mail-desktop-tests--restart (romacs-mail-desktop-tests--thread))))
                       (cl-letf (((symbol-function 'gethash)
                                  (lambda (key table &optional default)
                                    (when (equal key "mail") (setq count (1+ count)))
                                    (funcall get key table default))))
                         (romacs-mail-desktop-tests--show buffer)
                         (romacs-mail-desktop-tests--settled buffer))))
                   count))))
    (let ((few (funcall calls 20)) (many (funcall calls 80)))
      (should (> few 0))
      (should (< many (* 5 few))))))

(provide 'romacs-mail-identity-tests)
;;; romacs-mail-identity-tests.el ends here
