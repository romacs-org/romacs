;;; romacs-mail-place-tests.el --- Point stays on its mail  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A view that is drawn again, restored or left for a prompt has each
;; window's point on the mail it was on, or says that this mail is gone.  A
;; command changes the mail it was given, or says that it did not.  On a
;; real daemon, as romacs-mail-identity-tests.el; what a command did is read
;; from the index.

;;; Code:

(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-identity-tests))

(defconst romacs-mail-place-tests--twins '(("100" "one" "One") ("160" "two" "Two"))
  "Two threads of one date.")

(defun romacs-mail-place-tests--here ()
  "The Message-ID at point, less its host, in a thread, a tree or a list."
  (when-let* ((name (or (get-text-property (point) 'romacs-mail-message-id)
                        (if (derived-mode-p 'romacs-mail-search-mode) (romacs-mail-search--thread)
                          (get-text-property (pos-bol) 'romacs-list-id)))))
    (string-remove-suffix "@example.org" (romacs-mail-message-id name))))

(defun romacs-mail-place-tests--id (window)
  "The Message-ID at WINDOW's point."
  (with-current-buffer (window-buffer window)
    (save-excursion (goto-char (window-point window)) (romacs-mail-place-tests--here))))

(defun romacs-mail-place-tests--put (window id)
  "Put WINDOW's point on the first line of the message or thread ID."
  (with-current-buffer (window-buffer window)
    (let ((at (save-excursion
                (goto-char (point-min))
                (while (not (equal id (romacs-mail-place-tests--here))) (should (= 0 (forward-line))))
                (point))))
      (when (eq window (selected-window)) (goto-char at))
      (set-window-point window at)))
  (should (equal id (romacs-mail-place-tests--id window))))

(defun romacs-mail-place-tests--two (buffer one two)
  "Show BUFFER in two windows, on ONE and, not selected, on TWO; return them."
  (delete-other-windows)
  (switch-to-buffer buffer)
  (let ((windows (list (selected-window) (split-window))))
    (set-window-buffer (cadr windows) buffer)
    (cl-mapc #'romacs-mail-place-tests--put windows (list one two))
    windows))

(defmacro romacs-mail-place-tests--said-p (text)
  "Whether a toast had TEXT."
  `(cl-find-if (lambda (toast) (string-search ,text (car toast))) e2e-toasts))

(defun romacs-mail-place-tests--shows (buffer text)
  "Wait until BUFFER has TEXT."
  (should (romacs-mail-e2e--wait (lambda () (with-current-buffer buffer (string-search text (buffer-string)))))))

;;; A thread drawn again

(ert-deftest romacs-mail-place-a-longer-tag-strip-moves-no-point ()
  "Every message gets a tag: each window stays on its own, at its line."
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (let* ((thread (romacs-mail-identity-tests--open "subject:plans"))
           (windows (romacs-mail-place-tests--two thread "reply" "start")))
      (romacs-mail-tag-thread (romacs-mail-identity-tests--name "start") '("zzz") nil)
      (romacs-mail-place-tests--shows thread "zzz")
      (should (equal '("reply" "start") (mapcar #'romacs-mail-place-tests--id windows)))
      (should (bolp))
      (romacs-mail-delete)
      (should (equal '("reply") (romacs-mail-identity-tests--tagged "deleted"))))))

(ert-deftest romacs-mail-place-a-new-index-moves-no-point ()
  "It has none of the tags the old one had."
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (romacs-mail-tag-message "start@example.org" '("zzz") nil)
    (let* ((thread (romacs-mail-identity-tests--open "subject:plans"))
           (windows (romacs-mail-place-tests--two thread "reply" "start")))
      (romacs-mail-place-tests--shows thread "zzz")
      (romacs-mail-place-tests--put (selected-window) "reply")
      (rebuild romacs-mail-identity-tests--theirs romacs-mail-identity-tests--mine)
      (should (romacs-mail-e2e--wait (lambda () (with-current-buffer thread (not (string-search "zzz" (buffer-string)))))))
      (should (equal '("reply" "start") (mapcar #'romacs-mail-place-tests--id windows))))))

(ert-deftest romacs-mail-place-a-new-message-moves-no-point ()
  "Also not in a window that is not selected, nor at the end, whose message
is the last there was."
  (dolist (tree '(nil t))
    (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
      (let* ((view (romacs-mail-identity-tests--open "subject:plans" tree))
             (windows (romacs-mail-place-tests--two view "start" "reply")))
        (unless tree (set-window-point (cadr windows) (point-max)))
        (index '(("102" "more" "Re: Plans" "In-Reply-To: <start@example.org>")))
        (should (romacs-mail-e2e--wait
                 (lambda () (with-current-buffer view (= 3 (length (or romacs-mail-show--messages romacs-mail-tree--rows)))))))
        (should (equal '("start" "reply") (mapcar #'romacs-mail-place-tests--id windows)))))))

(ert-deftest romacs-mail-place-folding-moves-no-other-window ()
  (dolist (tree '(nil t))
    (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
      (index '(("102" "more" "Re: Plans" "In-Reply-To: <start@example.org>")
               ("103" "under" "Re: Plans" "In-Reply-To: <reply@example.org>")))
      (let ((windows (romacs-mail-place-tests--two (romacs-mail-identity-tests--open "subject:plans" tree) "reply" "more")))
        (if tree (romacs-mail-tree-toggle-subtree) (romacs-mail-show-toggle))
        (should (equal '("reply" "more") (mapcar #'romacs-mail-place-tests--id windows)))))))

(ert-deftest romacs-mail-place-a-quote-folded-from-inside-has-point-on-its-line ()
  (romacs-mail-identity-tests--with nil
    (romacs-mail-e2e--write-msg
     root "Work/Inbox/cur" "100:2,"
     (concat "Message-ID: <quote@example.org>\r\nFrom: Ann <ann@example.org>\r\nSubject: Plans\r\n\r\nText.\r\n"
             (mapconcat (lambda (n) (format ">>> old %d\r\n" n)) (number-sequence 1 9)) "End.\r\n"))
    (index nil)
    (romacs-mail-identity-tests--open "subject:plans")
    (romacs-mail-identity-tests--at "9 quoted lines")
    (romacs-mail-show-toggle)
    (should (get-text-property (point) 'romacs-mail-fold-line))
    (romacs-mail-identity-tests--at "old 7")
    (romacs-mail-show-toggle)
    (should-not (string-search "old 7" (buffer-string)))
    (should (get-text-property (point) 'romacs-mail-fold-line))))

(ert-deftest romacs-mail-place-a-message-that-is-gone-is-said-to-be ()
  "Point has to go to another, and a command there is on that one."
  (dolist (tree '(nil t))
    (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
      (let ((view (romacs-mail-identity-tests--open "subject:plans" tree)))
        (romacs-mail-place-tests--put (selected-window) "reply")
        (setq e2e-toasts nil)
        (delete-file (car (directory-files-recursively root "\\`101")))
        (index nil)
        (should (romacs-mail-e2e--wait
                 (lambda () (with-current-buffer view (= 1 (length (or romacs-mail-show--messages romacs-mail-tree--rows)))))))
        (should (romacs-mail-place-tests--said-p "is gone"))))))

;;; A view drawn again while its window shows another, or while a prompt reads

(defmacro romacs-mail-place-tests--with-view (view &rest body)
  "Run BODY with BUFFER showing VIEW, a `thread', a `tree' or a `list', whose
first and second mails are ONE and TWO; (redraw) has it drawn again, with a
mail more or, a list, from a new index with each other's numbers."
  (declare (indent 1) (debug t))
  `(let* ((list (eq ,view 'list)) (one (if list "one" "start")) (two (if list "two" "reply")))
     (romacs-mail-identity-tests--with (if list (list (car romacs-mail-place-tests--twins)) romacs-mail-identity-tests--mine)
       (when list (index (cdr romacs-mail-place-tests--twins)))
       (let ((buffer (if list (romacs-mail-identity-tests--search "*" 2)
                       (romacs-mail-identity-tests--open "subject:plans" (eq ,view 'tree)))))
         (cl-flet ((redraw ()
                     (if list (rebuild (cdr romacs-mail-place-tests--twins) (list (car romacs-mail-place-tests--twins)))
                       (index '(("002" "early" "Plans" "In-Reply-To: <start@example.org>"))))
                     (should (romacs-mail-e2e--wait
                              (lambda ()
                                (with-current-buffer buffer
                                  (if list (and romacs-mail-search--shown (not romacs-mail-search--pending))
                                    (= 3 (length (or romacs-mail-show--messages romacs-mail-tree--rows))))))))))
           ,@body)))))

(ert-deftest romacs-mail-place-a-view-drawn-while-hidden-is-come-back-to-at-its-mail ()
  "By `switch-to-buffer', by quitting what hid it, and in another window."
  (dolist (view '(thread tree list))
    (romacs-mail-place-tests--with-view view
      (pcase-let ((`(,left ,right) (romacs-mail-place-tests--two buffer two one)))
        (switch-to-buffer "*scratch*")
        (with-selected-window right (pop-to-buffer-same-window "*scratch*"))
        (should-not (get-buffer-window buffer t))
        (redraw)
        (switch-to-buffer buffer)
        (with-selected-window right (quit-window))
        (should (equal (list two one) (mapcar #'romacs-mail-place-tests--id (list left right))))))))

(ert-deftest romacs-mail-place-a-window-configuration-has-its-mail ()
  "As a minibuffer puts back the windows beside the one it was asked from."
  (dolist (view '(thread tree list))
    (dolist (second '(nil t))
      (romacs-mail-place-tests--with-view view
        (delete-other-windows)
        (switch-to-buffer "*scratch*")
        (let ((beside (split-window)) (mail (if second two one)))
          (set-window-buffer beside buffer)
          (romacs-mail-place-tests--put beside mail)
          (let ((windows (current-window-configuration)))
            (redraw)
            (set-window-configuration windows))
          (should (equal mail (romacs-mail-place-tests--id beside))))))))

(ert-deftest romacs-mail-place-a-search-given-up-leaves-point-on-its-mail ()
  "The view it was asked from is drawn again while the query is typed."
  (dolist (view '(thread tree list))
    (dolist (second '(nil t))
      (romacs-mail-place-tests--with-view view
        (let ((mail (if second two one)))
          (romacs-mail-place-tests--put (selected-window) mail)
          (cl-letf (((symbol-function 'romacs-mail-read-query)
                     (lambda (_prompt _initial on-change &rest _)
                       (funcall on-change "ann")
                       (redraw)
                       (signal 'quit nil))))
            (condition-case nil (romacs-mail-search-read "Mail search: ") (quit nil)))
          (should (eq buffer (window-buffer)))
          (should (equal mail (romacs-mail-place-tests--id (selected-window)))))))))

;;; A restart

(ert-deftest romacs-mail-place-a-restored-list-finds-its-thread-by-name ()
  "Another has its number and its date in the new index."
  (romacs-mail-identity-tests--with (list (car romacs-mail-place-tests--twins))
    (index (cdr romacs-mail-place-tests--twins))
    (let ((warm-restart-activate-functions nil) (list (romacs-mail-identity-tests--search "*" 2)))
      (romacs-mail-place-tests--put (selected-window) "one")
      (let ((number (romacs-mail-identity-tests--number "one")) (list (romacs-mail-desktop-tests--restart list)))
        (rebuild (cdr romacs-mail-place-tests--twins) (list (car romacs-mail-place-tests--twins)))
        (should (= number (romacs-mail-identity-tests--number "two")))
        (romacs-mail-desktop-tests--show list)
        (romacs-mail-desktop-tests--settled list)
        (should (equal "one" (romacs-mail-place-tests--id (selected-window))))
        (romacs-mail-delete)
        (should (equal '("one") (romacs-mail-identity-tests--tagged "deleted")))))))

(ert-deftest romacs-mail-place-a-restored-view-says-its-mail-is-gone ()
  (dolist (view '(list thread tree))
    (romacs-mail-identity-tests--with (if (eq view 'list) romacs-mail-place-tests--twins romacs-mail-identity-tests--mine)
      (let ((warm-restart-activate-functions nil) (rest (list (car (if (eq view 'list) romacs-mail-place-tests--twins romacs-mail-identity-tests--mine))))
            (buffer (if (eq view 'list) (romacs-mail-identity-tests--search "*" 2)
                      (romacs-mail-identity-tests--open "subject:plans" (eq view 'tree)))))
        (romacs-mail-place-tests--put (selected-window) (if (eq view 'list) "two" "reply"))
        (let ((buffer (romacs-mail-desktop-tests--restart buffer)))
          (rebuild rest)
          (setq e2e-toasts nil)
          (romacs-mail-desktop-tests--show buffer)
          (romacs-mail-desktop-tests--settled buffer)
          (should (romacs-mail-place-tests--said-p "is gone")))))))

;;; A list drawn again

(ert-deftest romacs-mail-place-an-open-list-keeps-each-window-on-its-thread ()
  "The two threads have each other's numbers in the new index."
  (romacs-mail-identity-tests--with (list (car romacs-mail-place-tests--twins))
    (index (cdr romacs-mail-place-tests--twins))
    (let* ((list (romacs-mail-identity-tests--search "*" 2)) (windows (romacs-mail-place-tests--two list "one" "two")))
      (setq e2e-toasts nil)
      (rebuild (cdr romacs-mail-place-tests--twins) (list (car romacs-mail-place-tests--twins)))
      (should (romacs-mail-e2e--wait
               (lambda () (with-current-buffer list (and romacs-mail-search--shown (not romacs-mail-search--pending))))))
      (should (equal '("one" "two") (mapcar #'romacs-mail-place-tests--id windows)))
      (should-not (romacs-mail-place-tests--said-p "is gone")))))

(ert-deftest romacs-mail-place-a-filter-given-up-leaves-point-on-its-thread ()
  "The index is built again while the filter is typed."
  (romacs-mail-identity-tests--with (list (car romacs-mail-place-tests--twins))
    (index (cdr romacs-mail-place-tests--twins))
    (let* ((list (romacs-mail-identity-tests--search "*" 2)) (windows (romacs-mail-place-tests--two list "one" "two")))
      (cl-flet ((shown () (romacs-mail-e2e--wait
                           (lambda () (with-current-buffer list (and romacs-mail-search--shown (not romacs-mail-search--pending)))))))
        (cl-letf (((symbol-function 'romacs-mail-read-query)
                   (lambda (_prompt _initial on-change &rest _)
                     (funcall on-change "subject:one")
                     (should (shown))
                     (rebuild (cdr romacs-mail-place-tests--twins) (list (car romacs-mail-place-tests--twins)))
                     (should (shown))
                     (signal 'quit nil))))
          (condition-case nil (call-interactively #'romacs-mail-search-filter) (quit nil)))
        (should (shown)))
      (should (equal '("one" "two") (mapcar #'romacs-mail-place-tests--id windows))))))

;;; What a command says

(ert-deftest romacs-mail-place-tags-for-mail-that-is-gone-are-refused-aloud ()
  "It went while the tags were read."
  (dolist (view '(list thread tree))
    (romacs-mail-identity-tests--with romacs-mail-place-tests--twins
      (if (eq view 'list) (romacs-mail-identity-tests--search "*" 2) (romacs-mail-identity-tests--open "subject:two" (eq view 'tree)))
      (romacs-mail-place-tests--put (selected-window) "two")
      (cl-letf (((symbol-function 'romacs-mail-read-tags)
                 (lambda (&rest _)
                   (rebuild (list (car romacs-mail-place-tests--twins)))
                   (setq e2e-toasts nil)
                   '("held"))))
        (call-interactively #'romacs-mail-add-tag))
      (should-not (romacs-mail-identity-tests--tagged "held"))
      (should (romacs-mail-place-tests--said-p "Tag failed: no mail has the Message-ID <two@example.org>")))))

(ert-deftest romacs-mail-place-a-command-that-changes-nothing-says-so ()
  (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine
    (romacs-mail-identity-tests--open "subject:plans")
    (romacs-mail-delete)
    (should (romacs-mail-identity-tests--tagged "deleted"))
    (setq e2e-toasts nil)
    (romacs-mail-delete)
    (should (romacs-mail-identity-tests--tagged "deleted"))
    (should (romacs-mail-place-tests--said-p "No tag changed"))))

(ert-deftest romacs-mail-place-only-what-was-shown-is-marked-read ()
  "A message comes between the thread's text and its mark."
  (romacs-mail-identity-tests--with nil
    (cl-flet ((mail (file id) (romacs-mail-e2e--write-msg
                               root "Work/Inbox/cur" (concat file ":2,")
                               (format "Message-ID: <%s@example.org>\r\nIn-Reply-To: <none@example.org>\r\nFrom: Ann <ann@example.org>\r\nSubject: Plans\r\n\r\nText.\r\n" id))))
      (mail "100" "first")
      (mail "101" "second")
      (index nil)
      (romacs-mail-e2e--wait #'ignore 0.3) ; What that told is over.
      (let ((mark (symbol-function 'romacs-mail-show--mark-read)) (came nil))
        (cl-letf (((symbol-function 'romacs-mail-show--mark-read)
                   (lambda (messages)
                     (unless came
                       (setq came t)
                       (mail "102" "late")
                       (index nil))
                     (funcall mark messages))))
          (romacs-mail-identity-tests--open "subject:plans")
          (should (romacs-mail-e2e--wait (lambda () came))))
        (should (equal '("late") (romacs-mail-identity-tests--tagged "unread")))))))

(provide 'romacs-mail-place-tests)
;;; romacs-mail-place-tests.el ends here
