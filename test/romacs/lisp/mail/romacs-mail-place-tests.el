;;; romacs-mail-place-tests.el --- Point stays on its mail  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A view that is drawn again, restored or left for a prompt has each
;; window's point on the mail it was on, while that is drawn.  A command acts
;; on the mail its user went to, or says that point is on another.  On a real
;; daemon, as romacs-mail-identity-tests.el; what a command did is read
;; from the index.

;;; Code:

(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-identity-tests))
(require 'romacs-editing-style)

(defconst romacs-mail-place-tests--twins '(("100" "one" "One") ("160" "two" "Two"))
  "Two threads of one date.")

(defun romacs-mail-place-tests--here ()
  "The Message-ID at point, less its host, in a thread, a tree or a list."
  (when-let* ((name (or (get-text-property (point) 'romacs-mail-message-id)
                        (if (derived-mode-p 'romacs-mail-search-mode) (romacs-mail-point-name)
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

(defun romacs-mail-place-tests--settled (buffer count)
  "Wait until BUFFER, a view, has COUNT mails, or, a list, its answer."
  (should (romacs-mail-e2e--wait
           (lambda ()
             (with-current-buffer buffer
               (if (derived-mode-p 'romacs-mail-search-mode) (and romacs-mail-search--shown (not romacs-mail-search--pending))
                 (= count (length (or romacs-mail-tree--rows romacs-mail-show--messages)))))))))

(defun romacs-mail-place-tests--drawn (when)
  "Draw the current list as an idle Romacs does, until WHEN returns non-nil."
  (should (romacs-mail-e2e--wait (lambda () (romacs-list-rows--freshen t) (funcall when)))))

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
                     (romacs-mail-place-tests--settled buffer (if list 2 3)))
                   (lose (gone)
                     (delete-file (car (directory-files-recursively
                                        root (concat "\\`" (pcase gone ("one" "100") ("two" "160") ("start" "100") (_ "101"))))))
                     (index nil)
                     (romacs-mail-place-tests--settled buffer 1)))
           (ignore one two #'redraw #'lose)
           ,@body)))))

(defvar romacs-mail-place-tests--do #'ignore "What the key f8 does, as while a prompt reads.")

(defun romacs-mail-place-tests--type (keys)
  "Type KEYS through the command loop; return what a command refused with."
  (set-buffer (window-buffer))
  (let ((overriding-terminal-local-map (define-keymap "<f8>" (lambda () (interactive) (funcall romacs-mail-place-tests--do)))))
    (condition-case err (progn (execute-kbd-macro (kbd keys)) nil)
      (user-error (cadr err))
      (quit nil))))

(defun romacs-mail-place-tests--go (id)
  "Go to the mail ID in the selected window as a user does, by a command."
  (let ((romacs-mail-place-tests--do (lambda () (romacs-mail-place-tests--put (selected-window) id))))
    (should-not (romacs-mail-place-tests--type "<f8>"))))

(defun romacs-mail-place-tests--deletes-only (id)
  "Delete at point by key: ID went, or nothing and it is said.
Then what is at point goes, if any is.
Return whether it was said."
  (let* ((said (romacs-mail-place-tests--type "d")) (deleted (romacs-mail-identity-tests--tagged "deleted")))
    (if (not said) (should (equal (list id) deleted))
      (should-not deleted)
      (when-let* ((now (romacs-mail-place-tests--here)))
        (should (string-search "another mail" said))
        (should-not (romacs-mail-place-tests--type "d"))
        (should (equal (list now) (romacs-mail-identity-tests--tagged "deleted")))))
    said))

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

;;; A list drawn again

(ert-deftest romacs-mail-place-an-open-list-keeps-the-selected-window-on-its-thread ()
  "The two threads have each other's numbers in the new index."
  (romacs-mail-identity-tests--with '(("100" "two" "Two"))
    (index '(("101" "one" "One")))
    (let* ((list (romacs-mail-identity-tests--search "*" 2)) (windows (romacs-mail-place-tests--two list "one" "two")))
      (rebuild '(("101" "one" "One")) '(("100" "two" "Two")))
      (should (romacs-mail-e2e--wait
               (lambda () (with-current-buffer list (and romacs-mail-search--shown (not romacs-mail-search--pending))))))
      (should (equal "one" (romacs-mail-place-tests--id (car windows)))))))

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
      (should (equal "one" (romacs-mail-place-tests--id (car windows)))))))

;;; A command after the view was drawn again

(defconst romacs-mail-place-tests--views '(thread tree list))

(defmacro romacs-mail-place-tests--each (vars &rest body)
  "Run BODY in every view, VARS being BUFFER, a mail of its ID and its OTHER,
both ways round."
  (declare (indent 1) (debug t))
  `(dolist (view romacs-mail-place-tests--views)
     (dolist (swapped '(nil t))
       (romacs-mail-place-tests--with-view view
         (cl-destructuring-bind ,vars (if swapped (list buffer two one) (list buffer one two))
           (delete-other-windows)
           (switch-to-buffer buffer)
           ,@body)))))

(ert-deftest romacs-mail-place-a-search-given-up-deletes-no-other-mail ()
  "Another window shows the same view, at another mail."
  (romacs-mail-place-tests--each (buffer id other)
    (romacs-mail-place-tests--type "C-x 2")
    (romacs-mail-place-tests--go other)
    (romacs-mail-place-tests--type "C-x o")
    (romacs-mail-place-tests--go id)
    (let ((romacs-mail-place-tests--do #'redraw)) (romacs-mail-place-tests--type "s a n n <f8> C-g"))
    (should (eq buffer (window-buffer)))
    (romacs-mail-place-tests--deletes-only id)))

(ert-deftest romacs-mail-place-a-view-come-back-to-deletes-no-other-mail ()
  "Its mail went, or it was drawn again, while the window showed another buffer."
  (dolist (gone '(nil t))
    (romacs-mail-place-tests--each (buffer id other)
      (romacs-mail-place-tests--go id)
      (romacs-mail-place-tests--type "C-x b * o t h e r * RET")
      (should-not (eq buffer (window-buffer)))
      (if gone (lose id) (redraw))
      (let ((romacs-mail-place-tests--do (lambda () (switch-to-buffer buffer)))) (romacs-mail-place-tests--type "<f8>"))
      (when (and gone list) (romacs-mail-place-tests--drawn (lambda () (equal other (romacs-mail-place-tests--here)))))
      (let ((said (romacs-mail-place-tests--deletes-only id)))
        (when gone (should said) (should (equal (list other) (romacs-mail-identity-tests--tagged "deleted"))))))))

(ert-deftest romacs-mail-place-a-window-configuration-deletes-no-other-mail ()
  "One saved before the view was drawn again, whose windows moved since."
  (dolist (moved '(nil t))
    (romacs-mail-place-tests--each (buffer id other)
      (ignore buffer)
      (romacs-mail-place-tests--type "C-x 2")
      (romacs-mail-place-tests--go other)
      (romacs-mail-place-tests--type "C-x o")
      (romacs-mail-place-tests--go id)
      (romacs-mail-place-tests--type "C-x o C-x r w q")
      (redraw)
      (romacs-mail-place-tests--type "C-x r j q C-x o")
      (when moved (romacs-mail-place-tests--type "C-u 1 C-x o C-x o"))
      (romacs-mail-place-tests--deletes-only id))))

(ert-deftest romacs-mail-place-a-far-window-deletes-no-other-mail ()
  "Its row is far below what a new index has drawn."
  (let ((threads (cl-loop for n from 100 to 459 collect (list (number-to-string n) (format "m%d" n) (format "Mail %d" n)))))
    (romacs-mail-identity-tests--with threads
      (let ((list (romacs-mail-search "*")) (rows nil))
        (should (romacs-mail-e2e--wait (lambda () (with-current-buffer list romacs-mail-search--shown))))
        (delete-other-windows)
        (switch-to-buffer list)
        (romacs-list-rows-grow)
        (setq rows (length (romacs-list-shown-rows)))
        (should (= 360 rows))
        (romacs-mail-place-tests--type "C-x 2 C-x o M-> <up>")
        (romacs-mail-place-tests--type "C-u 8 <up>")
        (let ((far (romacs-mail-place-tests--here)))
          (romacs-mail-place-tests--type "C-x o M-<")
          (rebuild (reverse threads))
          (should (romacs-mail-e2e--wait (lambda () (with-current-buffer list (and romacs-mail-search--shown (not romacs-mail-search--pending))))))
          (romacs-mail-place-tests--type "C-x o")
          (romacs-mail-place-tests--deletes-only far))))))

(ert-deftest romacs-mail-place-a-far-window-of-a-tree-deletes-no-other-mail ()
  "Its row is far below what a tree drawn again has."
  (romacs-mail-identity-tests--with
      (cons '("100" "m100" "Plans")
            (cl-loop for n from 101 to 459 collect
                     (list (number-to-string n) (format "m%d" n) "Re: Plans" "In-Reply-To: <m100@example.org>")))
    (let ((tree (romacs-mail-identity-tests--open "subject:plans" t)))
      (delete-other-windows)
      (switch-to-buffer tree)
      (romacs-mail-place-tests--type "C-x 2 C-x o M-> C-u 8 <up>")
      (let ((far (romacs-mail-place-tests--here)))
        (should far)
        (romacs-mail-place-tests--type "C-x o M-<")
        (index '(("099" "early" "Plans" "In-Reply-To: <m100@example.org>")))
        (romacs-mail-place-tests--settled tree 361)
        (romacs-mail-place-tests--type "C-x o")
        (romacs-mail-place-tests--deletes-only far)))))

(ert-deftest romacs-mail-place-a-mail-that-left-lends-its-place-to-the-next-alone ()
  "Not to the one before it, where a window configuration can put point."
  (let ((threads (cl-loop for n from 100 to 107 collect (list (number-to-string n) (format "m%d" n) (format "Mail %d" n)))))
    (romacs-mail-identity-tests--with threads
      (romacs-mail-request "tag" (romacs-agent-rpc-object "query" "*" "add" ["inbox"] "remove" []) #'ignore)
      (let ((list (romacs-mail-identity-tests--search "tag:inbox and from:ann" 8)))
        (delete-other-windows)
        (switch-to-buffer list)
        (romacs-mail-place-tests--go "m104")
        (should-not (romacs-mail-place-tests--type "d"))
        (romacs-mail-place-tests--drawn (lambda () (not (string-search "Mail 104" (buffer-string)))))
        (romacs-mail-place-tests--put (selected-window) "m105") ; As a configuration does.
        (should (string-search "another mail" (romacs-mail-place-tests--type "d")))
        (should (equal '("m104") (romacs-mail-identity-tests--tagged "deleted")))))))

(ert-deftest romacs-mail-place-a-restored-view-deletes-no-other-mail ()
  "The mail point was on is not in the index any more."
  (dolist (view romacs-mail-place-tests--views)
    (romacs-mail-place-tests--with-view view
      (let ((warm-restart-activate-functions nil))
        (romacs-mail-place-tests--go two)
        (let ((buffer (romacs-mail-desktop-tests--restart buffer)))
          (rebuild (list (car (if list romacs-mail-place-tests--twins romacs-mail-identity-tests--mine))))
          (romacs-mail-desktop-tests--show buffer)
          (romacs-mail-desktop-tests--settled buffer)
          (should (romacs-mail-place-tests--deletes-only two)))))))

(ert-deftest romacs-mail-place-only-going-to-a-mail-confirms-it ()
  "Not a prefix argument, a redraw or a prompt that is quit."
  (dolist (keys '("C-u 3" "C-l" "s a C-g"))
    (romacs-mail-place-tests--with-view 'thread
      (romacs-mail-place-tests--go two)
      (goto-char (point-min))           ; As a redraw does.
      (romacs-mail-place-tests--type keys)
      (should (romacs-mail-place-tests--deletes-only two)))))

(ert-deftest romacs-mail-place-a-redraw-in-a-prompt-confirms-nothing ()
  "Tags read for a mail go to that; the one now at point is not gone to."
  (romacs-mail-place-tests--with-view 'thread
    (romacs-mail-place-tests--go two)
    (let ((romacs-mail-place-tests--do
           (lambda () (with-selected-window (minibuffer-selected-window) (goto-char (point-min))))))
      (romacs-mail-place-tests--type "+ h e l d <f8> RET"))
    (should (equal (list two) (romacs-mail-identity-tests--tagged "held")))
    (should (equal one (romacs-mail-place-tests--here)))
    (should (romacs-mail-place-tests--deletes-only two))))

(defun romacs-mail-place-tests--click (window id &optional command)
  "Click the first line of the mail ID in WINDOW, by COMMAND if given."
  (let ((at (with-current-buffer (window-buffer window)
              (save-excursion
                (goto-char (point-min))
                (while (not (equal id (romacs-mail-place-tests--here))) (should (= 0 (forward-line))))
                (point)))))
    (set-buffer (window-buffer))
    (let ((overriding-terminal-local-map (define-keymap "<mouse-1>" (or command #'mouse-set-point))))
      (execute-kbd-macro (vector `(mouse-1 (,window ,at (0 . 0) 0 nil ,at)))))
    (should (eq window (selected-window)))))

(defmacro romacs-mail-place-tests--beside (&rest body)
  "Run BODY in every view, both ways round, with BUFFER in WINDOW, not
selected, whose user went to OTHER there; the selected window began in the
same view or in another buffer."
  (declare (indent 0) (debug t))
  `(dolist (elsewhere '(nil t))
     (romacs-mail-place-tests--each (buffer id other)
       (romacs-mail-place-tests--go other)
       (romacs-mail-place-tests--type "C-x 2 C-x o")
       (let ((window (next-window)))
         (when elsewhere (switch-to-buffer "*elsewhere*"))
         (ignore buffer id window)
         ,@body))))

(ert-deftest romacs-mail-place-a-mail-clicked-in-another-window-is-gone-to ()
  (romacs-mail-place-tests--beside
    (romacs-mail-place-tests--click window id)
    (should-not (romacs-mail-place-tests--type "d"))
    (should (equal (list id) (romacs-mail-identity-tests--tagged "deleted")))))

(ert-deftest romacs-mail-place-a-click-that-only-selects-goes-to-no-mail ()
  "Point is on another mail since a redraw, and stays there."
  (romacs-mail-place-tests--beside
    (romacs-mail-place-tests--put window id)
    (romacs-mail-place-tests--click window other (lambda (event) (interactive "e") (select-window (posn-window (event-end event)))))
    (should (string-search "another mail" (romacs-mail-place-tests--type "d")))
    (should-not (romacs-mail-identity-tests--tagged "deleted"))))

(ert-deftest romacs-mail-place-a-redraw-after-a-click-is-still-asked-about ()
  (romacs-mail-place-tests--beside
    (romacs-mail-place-tests--click window id)
    (romacs-mail-place-tests--put window other) ; As a redraw does.
    (should (string-search "another mail" (romacs-mail-place-tests--type "d")))
    (should-not (romacs-mail-identity-tests--tagged "deleted"))))

;;; Ordinary use is never refused

(ert-deftest romacs-mail-place-a-window-drawn-again-is-not-asked ()
  (romacs-mail-place-tests--each (buffer id other)
    (ignore buffer other)
    (romacs-mail-place-tests--go id)
    (redraw)
    (should-not (romacs-mail-place-tests--deletes-only id))))

(ert-deftest romacs-mail-place-mails-are-deleted-in-a-row ()
  "Each leaves the list: by hand, with new mail coming, in a macro, by Evil's keys."
  (dolist (keys '(nil mail "d n d n d" "d j d j d"))
    (let ((threads (cl-loop for n from 100 to 107 collect (list (number-to-string n) (format "m%d" n) (format "Mail %d" n)))))
      (romacs-mail-identity-tests--with threads
        (romacs-mail-request "tag" (romacs-agent-rpc-object "query" "*" "add" ["inbox"] "remove" []) #'ignore)
        (let ((list (romacs-mail-identity-tests--search "tag:inbox and from:ann" 8)))
          (delete-other-windows)
          (switch-to-buffer list)
          (unwind-protect
              (progn
                (when (equal keys "d j d j d") (romacs-set-editing-style 'vim))
                (romacs-mail-place-tests--go "m107")
                (should-not (romacs-mail-place-tests--type "C-u 1 <down>"))
                (when (eq keys 'mail) (index '(("110" "new" "New"))))
                (if (stringp keys) (should-not (romacs-mail-place-tests--type keys))
                  (dotimes (n 3)
                    (should-not (romacs-mail-place-tests--type "d"))
                    (romacs-mail-place-tests--drawn ; It left.
                     (lambda () (not (string-search (format "Mail %d" (- 106 n)) (buffer-string)))))))
                (should (equal '("m104" "m105" "m106") (romacs-mail-identity-tests--tagged "deleted"))))
            (romacs-set-editing-style 'emacs)))))))

(ert-deftest romacs-mail-place-counts-marks-and-all-are-not-asked-about ()
  "A counted move, a mark set and gone back to, and tags for all shown."
  (dolist (view romacs-mail-place-tests--views)
    (romacs-mail-place-tests--with-view view
      (switch-to-buffer buffer)
      (romacs-mail-place-tests--go one)
      (should-not (romacs-mail-place-tests--type "* + h e l d RET"))
      (should (equal (sort (list one two) #'string<) (romacs-mail-identity-tests--tagged "held")))
      (should-not (romacs-mail-place-tests--type "C-SPC C-u 1 <down> C-u C-SPC d"))
      (should (equal (list one) (romacs-mail-identity-tests--tagged "deleted"))))))

(ert-deftest romacs-mail-place-what-a-command-shows-is-not-asked-about ()
  "The row a filter, a step in the viewer or a mail opened leaves point on."
  (romacs-mail-place-tests--with-view 'list
    (romacs-mail-place-tests--go "one")
    (should-not (romacs-mail-place-tests--type "/ s u b j e c t : t w o RET"))
    (romacs-mail-place-tests--settled buffer 1)
    (should-not (romacs-mail-place-tests--type "d"))
    (should (equal '("two") (romacs-mail-identity-tests--tagged "deleted"))))
  (romacs-mail-place-tests--with-view 'tree
    (switch-to-buffer buffer)
    (romacs-mail-place-tests--go one)
    (dolist (keys '("RET" "n" "q" "f8" "RET" "d"))
      (unless (equal keys "f8")
        (should-not (romacs-mail-place-tests--type keys))
        (romacs-mail-e2e--wait #'ignore 0.2)))
    (should (equal (list two) (romacs-mail-identity-tests--tagged "deleted")))))

(ert-deftest romacs-mail-place-an-older-mail-renames-no-row ()
  "A thread goes by its first mail, which can come last."
  (romacs-mail-identity-tests--with '(("110" "late" "Plans" "In-Reply-To: <early@example.org>"))
    (let ((list (romacs-mail-identity-tests--search "*" 1)))
      (delete-other-windows)
      (switch-to-buffer list)
      (romacs-mail-place-tests--go "late")
      (index '(("101" "early" "Plans")))
      (romacs-mail-place-tests--drawn (lambda () (equal "early" (romacs-mail-place-tests--here))))
      (should-not (romacs-mail-place-tests--type "d"))
      (should (equal '("early" "late") (romacs-mail-identity-tests--tagged "deleted"))))))

;;; No command forgets to ask

(defconst romacs-mail-place-tests--acts-on-none
  '(romacs-mail-search romacs-mail-search-by-tag romacs-mail-search-edit romacs-mail-search-save romacs-mail-search-filter
    romacs-mail-search-clear-filter romacs-mail-search-filter-by-tag romacs-mail-search-refresh romacs-mail-search-help
    romacs-mail-tree-filter romacs-mail-tree-clear-filter romacs-mail-tree-filter-by-tag romacs-mail-tree-refresh romacs-mail-tree-help
    romacs-mail-tree-next-matching romacs-mail-tree-previous-matching romacs-mail-tree-next-unread romacs-mail-tree-previous-unread
    romacs-mail-tree-next-sibling romacs-mail-tree-previous-sibling romacs-mail-tree-parent
    romacs-mail-show-next romacs-mail-show-previous romacs-mail-show-next-button romacs-mail-show-refresh romacs-mail-show-help
    romacs-mail-show-quit romacs-mail-jump romacs-mail-sync romacs-mail-compose romacs-mail-tag-jump
    ;; The thread the whole buffer is of, wherever point is.
    romacs-mail-show-archive-thread romacs-mail-show-archive-thread-then-exit romacs-mail-show-toggle-view
    romacs-mail-tree-archive-thread romacs-mail-tree-archive-thread-then-exit romacs-mail-tree-toggle-view)
  "The mail views' commands that act on no mail at point.")

(defun romacs-mail-place-tests--commands (map)
  "Every mail command MAP binds, in its prefixes and menus too."
  (let ((found nil))                    ; What enters a menu acts on nothing itself.
    (map-keymap (lambda (_ binding)
                  (cond ((keymapp binding) (setq found (append (romacs-mail-place-tests--commands binding) found)))
                        ((and (symbolp binding) (commandp binding) (string-prefix-p "romacs-mail-" (symbol-name binding))
                              (not (string-match-p "-map-\\(?:popup\\|-enter\\)" (symbol-name binding))))
                         (push binding found))))
                map)
    (delete-dups found)))

(ert-deftest romacs-mail-place-every-command-on-a-mail-asks-which ()
  "A command not in the list above refuses a mail its user did not go to.
A new command is one of these, or goes there with its reason."
  (dolist (spec `((list ,romacs-mail-search-mode-map) (tree ,romacs-mail-tree-mode-map) (thread ,romacs-mail-show-mode-map)))
    (romacs-mail-place-tests--with-view (car spec)
      (switch-to-buffer buffer)
      (let ((commands (cl-set-difference (append (romacs-mail-place-tests--commands (cadr spec))
                                                 (romacs-mail-place-tests--commands romacs-mail-tag-jump-map)
                                                 (romacs-mail-place-tests--commands romacs-mail-stash-map))
                                         romacs-mail-place-tests--acts-on-none))
            (asked nil))
        (should (< 15 (length commands)))
        (dolist (command commands)
          (romacs-mail-place-tests--go two)
          (goto-char (point-min))
          (cl-letf (((symbol-function 'romacs-mail-request) (lambda (&rest call) (push (cons command call) asked))))
            (ert-info ((symbol-name command))
              (should (string-search "another mail" (cadr (should-error (call-interactively command) :type 'user-error)))))))
        (should-not asked)))))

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
