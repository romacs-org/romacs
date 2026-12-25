;;; romacs-mail-place-tests.el --- Point stays on its mail  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A view that is drawn again, restored or left for a prompt has each
;; window's point on the mail it was on, while that is drawn.  A command acts
;; on the mail its user saw at point, or says that point is on another.  On a
;; real daemon, as romacs-mail-identity-tests.el; what a command did is read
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
    (dolist (window windows) (with-selected-window window (romacs-mail-point-seen)))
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
                     (romacs-mail-place-tests--settled buffer 1)
                     ;; The daemon is done before it says what changed: a list shows the mail lost till then.
                     (when list
                       (with-current-buffer buffer
                         (romacs-mail-place-tests--drawn (lambda () (not (string-search (capitalize gone) (buffer-string)))))))))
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
      (romacs-mail-tag-named (romacs-mail-term 'thread (romacs-mail-identity-tests--name "start")) '("zzz") nil)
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

;; Coming back to a view is a command of the user's, and shows where point is.

(ert-deftest romacs-mail-place-a-command-that-comes-back-shows-its-mail ()
  "What is at point as a search given up, a buffer shown again or a window
configuration ends is what goes, unasked, also when it is another mail."
  (dolist (back '("s a n n <f8> C-g" "C-x b * o t h e r * RET <f8> C-x b RET" "C-x r w q <f8> C-x r j q"))
    (romacs-mail-place-tests--each (buffer id other)
      (ignore other)
      (romacs-mail-place-tests--go id)
      (let ((romacs-mail-place-tests--do #'redraw)) (romacs-mail-place-tests--type back))
      (should (eq buffer (window-buffer)))
      (set-buffer buffer)
      (when list (romacs-list-rows--freshen t))
      (romacs-mail-point-seen)
      (let ((shown (romacs-mail-place-tests--here)))
        (should shown)
        (should-not (romacs-mail-place-tests--type "d"))
        (should (equal (list shown) (romacs-mail-identity-tests--tagged "deleted")))))))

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
          (should (member (romacs-mail-place-tests--act #'romacs-mail-delete (next-window)) `(asked (,far)))))))))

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
        (should (member (romacs-mail-place-tests--act #'romacs-mail-delete (next-window)) `(asked (,far))))))))

(ert-deftest romacs-mail-place-a-redraw-in-a-prompt-changes-no-target ()
  "Tags read for a mail go to that one, which the prompt names."
  (romacs-mail-place-tests--with-view 'thread
    (romacs-mail-place-tests--go two)
    (let ((prompt nil))
      (let ((romacs-mail-place-tests--do
             (lambda ()
               (setq prompt (minibuffer-prompt))
               (with-selected-window (minibuffer-selected-window) (goto-char (point-min))))))
        (should-not (romacs-mail-place-tests--type "+ h e l d <f8> RET")))
      (should (string-suffix-p "Add tags (Re: Plans): " prompt)))
    (should (equal (list two) (romacs-mail-identity-tests--tagged "held")))))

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

(ert-deftest romacs-mail-place-a-redraw-after-a-click-is-still-asked-about ()
  (romacs-mail-place-tests--beside
    (romacs-mail-place-tests--click window id)
    (romacs-mail-place-tests--put window other) ; As a redraw does.
    (should (string-search "another mail" (romacs-mail-place-tests--type "d")))
    (should-not (romacs-mail-identity-tests--tagged "deleted"))))

;;; The rule: a command acts on the mail that was seen, or asks

(defconst romacs-mail-place-tests--acts
  '((list romacs-mail-delete romacs-mail-archive romacs-mail-toggle-unread romacs-mail-add-tag
          romacs-mail-search-show-thread romacs-mail-search-tree romacs-mail-search-reply)
    (tree romacs-mail-delete romacs-mail-archive romacs-mail-toggle-unread romacs-mail-add-tag
          romacs-mail-tree-show-message romacs-mail-tree-reply)
    (thread romacs-mail-delete romacs-mail-archive romacs-mail-toggle-unread romacs-mail-add-tag romacs-mail-show-reply))
  "Commands that act on the mail at point, by view.")

(defun romacs-mail-place-tests--act (command window)
  "Do COMMAND by key in WINDOW as it is, and undo what it did here.
Return `asked', nil when it acted on nothing, or the mails it named to the
daemon or a reply."
  (with-current-buffer (window-buffer window)
    (let ((seen romacs-mail-point--seen) (at (window-point window)) (named nil)
          (romacs-mail-place-tests--do (lambda () (call-interactively command))))
      (setq romacs-mail-point--seen (copy-hash-table seen))
      (unwind-protect
          (save-window-excursion
            (cl-letf (((symbol-function 'romacs-mail-request) (lambda (_ params &rest _) (push (json-serialize params) named)))
                      ((symbol-function 'romacs-mail-reply) (lambda (mail &rest _) (push (romacs-mail-name mail) named)))
                      ((symbol-function 'romacs-mail-read-tags) (lambda (&rest _) '("held"))))
              (select-window window)
              (let ((said (romacs-mail-place-tests--type "<f8>")))
                (cond ((null said)
                       (delete-dups (mapcan (lambda (text) (cl-loop with at = 0 while (string-match "\\([a-z0-9]+\\)@example.org~" text at)
                                                                    do (setq at (match-end 0)) collect (match-string 1 text)))
                                            named)))
                      ((string-search "another mail" said) (should-not named) 'asked)
                      (t (should (string-search "No message" said)) (should-not named) nil)))))
        (with-current-buffer (window-buffer window)
          (setq romacs-mail-point--seen seen)
          (set-window-point window at))))))

(defun romacs-mail-place-tests--unmarked (command window)
  "What COMMAND does in WINDOW when any mail at point passes for the one seen."
  (cl-letf (((symbol-function 'romacs-mail-point--same-p) #'always)) (romacs-mail-place-tests--act command window)))

(defun romacs-mail-place-tests--check (view saw)
  "Check every command of VIEW in each window of SAW, (WINDOW . MAIL)...:
it is for MAIL alone, or asks.  Return, for each, what it did, and what it
does with no mail marked."
  (cl-loop for (window . id) in saw append
           (cl-loop for command in (cdr (assq view romacs-mail-place-tests--acts))
                    for did = (romacs-mail-place-tests--act command window)
                    do (ert-info ((format "%s for %s in %s did %s" command id window did))
                         (should (member did `(asked nil (,id)))))
                    collect (cons did (romacs-mail-place-tests--unmarked command window)))))

(defconst romacs-mail-place-tests--draws '(above elsewhere gone rebuilt filled restored split cut)
  "What draws a view again: mail that comes, the other mail or the one at
point removed, a new index, one that has the mail at point no more and was
empty first, a restart with the mail gone, threads joined and split again,
and the daemon lost as a filter is asked and the mail goes.")

(defun romacs-mail-place-tests--cut (view gone)
  "Filter VIEW by key, call GONE before that is answered, then lose the daemon
and find it again."
  (let ((request (symbol-function 'romacs-mail-request)) (waits nil) (method (if (eq view 'tree) "filter" "search")))
    (cl-letf (((symbol-function 'romacs-mail-request)
               (lambda (asked params &optional callback &rest rest)
                 (if (equal asked method) (push callback waits) ; Also as it is typed.
                   (apply request asked params callback rest)))))
      (should-not (romacs-mail-place-tests--type (if (eq view 'tree) "/ z z z RET" "t z z z RET")))
      (should waits)
      (funcall gone))
    (romacs-mail-disconnect)
    (romacs-mail--fail-callbacks waits (romacs-mail--error "disconnected" "The daemon is gone"))
    (setq romacs-mail--was-connected t)
    (romacs-mail-connect)
    (should (romacs-mail-e2e--wait #'romacs-mail-connected-p))
    (romacs-mail-e2e--wait #'ignore 0.2)))

(defun romacs-mail-place-tests--missing (view id)
  "The mails of VIEW less ID, as `romacs-mail-identity-tests--with' has them."
  (cl-remove id (if (eq view 'list) romacs-mail-place-tests--twins romacs-mail-identity-tests--mine) :key #'cadr :test #'equal))

(defun romacs-mail-place-tests--drawn-by (draw)
  "Check each view and command after DRAW, in one window and in two.
Where a mail goes, the same commands hit another one with nothing marked."
  (let ((did nil))
    (dolist (beside '(nil t))
      (romacs-mail-place-tests--each (buffer id other)
        (ert-info ((format "%s %s at %s, beside %s" draw view id beside))
          (romacs-mail-place-tests--go other)
          (when beside (romacs-mail-place-tests--type "C-x 2"))
          (romacs-mail-place-tests--go id)
          (pcase draw
            ('above (if (not list) (redraw)
                      (index '(("200" "new" "New")))
                      (romacs-mail-place-tests--drawn (lambda () (string-search "New" (buffer-string))))))
            ('elsewhere (lose other))
            ('gone (lose id))
            ('rebuilt (redraw))
            ('split (index '(("110" "mid" "Mid" "In-Reply-To: <one@example.org>" "References: <start@example.org> <two@example.org> <one@example.org>")))
                    (when list (romacs-mail-place-tests--drawn (lambda () (string-search "(3)" (buffer-string)))))
                    (delete-file (car (directory-files-recursively root "\\`110")))
                    (index nil))
            ('cut (if (eq view 'thread) (lose id)
                    (romacs-mail-place-tests--cut
                     view (lambda ()
                            (delete-file (car (directory-files-recursively root (if (member id '("one" "start")) "\\`100" (if list "\\`160" "\\`101")))))
                            (index nil)))))
            ('filled (replace)
                       (should (romacs-mail-e2e--wait (lambda () (with-current-buffer buffer (null (romacs-mail-point-name))))))
                       (index (romacs-mail-place-tests--missing view id))
                       (should (romacs-mail-e2e--wait
                                (lambda ()
                                  (set-buffer buffer)
                                  (when list (romacs-list-rows--freshen t))
                                  (or (romacs-mail-point-name) ; As below.
                                      (and (equal id "start") (string-search "not found" (buffer-string))))))))
            ('restored (let ((warm-restart-activate-functions nil))
                         (delete-other-windows)
                         (setq buffer (romacs-mail-desktop-tests--restart buffer))
                         (rebuild (romacs-mail-place-tests--missing view id))
                         (romacs-mail-desktop-tests--show buffer)
                         ;; A thread kept by the mail that went is found no more.
                         (should (romacs-mail-e2e--wait
                                  (lambda () (with-current-buffer buffer (or (not (romacs-desktop-view-recipe))
                                                                             (string-search "not found" (buffer-string))))))))))
          (when (memq draw '(gone elsewhere cut)) (romacs-mail-place-tests--settled buffer 1))
          (set-buffer buffer)
          (unless (eq view 'thread) (romacs-list-rows--freshen t))
          (setq did (append (romacs-mail-place-tests--check
                             view (cons (cons (selected-window) id)
                                        (and (cdr (window-list)) (list (cons (next-window) other)))))
                            did)))))
    (ert-info ((format "%s" draw))
      (when (memq draw '(elsewhere gone filled restored split cut))
        (should (cl-some (lambda (one) (and (eq (car one) 'asked) (consp (cdr one)))) did))))))

(dolist (draw romacs-mail-place-tests--draws)
  (eval `(ert-deftest ,(intern (format "romacs-mail-place-no-command-hits-a-mail-not-seen-%s" draw)) ()
           (romacs-mail-place-tests--drawn-by ',draw))
        t))

(defmacro romacs-mail-place-tests--holding (&rest body)
  "Run BODY in a list of two threads, point on the one of Subject One.
In it (filter TEXT) filters by key, and its search waits; (answer N) sends
the Nth that waits, and takes the answer; (acts) is what each command does."
  (declare (indent 0) (debug t))
  `(romacs-mail-place-tests--with-view 'list
     (let ((held nil) (request (symbol-function 'romacs-mail-request)) (holding nil))
       (delete-other-windows)
       (switch-to-buffer buffer)
       (romacs-mail-place-tests--go one)
       (cl-letf (((symbol-function 'romacs-mail-request)
                  (lambda (method params &optional callback &rest rest)
                    (if (and holding (equal method "search")) (setq held (append held (list (list params callback))))
                      (apply request method params callback rest)))))
         (cl-flet ((filter (text)
                     (let ((holding-was holding)
                           (romacs-mail-place-tests--do (lambda () (romacs-mail-search-filter text))))
                       (setq holding t)
                       (should-not (romacs-mail-place-tests--type "<f8>"))
                       (setq holding holding-was)))
                   (answer (n)
                     (let ((done nil))
                       (pcase-let ((`(,params ,callback) (nth n held)))
                         (funcall request "search" params (lambda (&rest reply) (apply callback reply) (setq done t))))
                       (should (romacs-mail-e2e--wait (lambda () done)))
                       (set-buffer buffer)
                       (romacs-list-rows--freshen t)))
                   (acts ()
                     (delete-dups (mapcar (lambda (command) (romacs-mail-place-tests--act command (selected-window)))
                                          (cdr (assq 'list romacs-mail-place-tests--acts))))))
           (ignore #'filter #'answer #'acts)
           ,@body)))))

(ert-deftest romacs-mail-place-a-filter-s-answer-is-what-its-user-asked-for ()
  "It may put another mail at point: the one answer, once."
  (romacs-mail-place-tests--holding     ; It has the mail.
    (filter "subject:one") (answer 0)
    (should (equal '(("one")) (acts))))
  (romacs-mail-place-tests--holding     ; It has another.
    (filter "subject:two")
    (should (equal '(("one")) (acts)))
    (answer 0)
    (should (equal '(("two")) (acts)))
    (rebuild (list (car romacs-mail-place-tests--twins)) nil) ; A later draw has no leave.
    (should-not (member '("one") (acts))))
  (romacs-mail-place-tests--holding     ; None, then one comes.
    (filter "subject:zzz") (answer 0)
    (should (equal '(nil) (acts)))
    (index '(("200" "zzz" "zzz")))
    (romacs-mail-place-tests--drawn (lambda () (string-search "zzz" (buffer-string))))
    (should (equal '(asked) (acts))))
  (romacs-mail-place-tests--holding     ; None, and cleared.
    (filter "subject:zzz") (answer 0)
    (filter nil) (answer 1)
    (should (equal (list (list (romacs-mail-place-tests--here))) (acts)))))

(ert-deftest romacs-mail-place-only-the-newest-filter-s-answer-has-leave ()
  (dolist (order '((0 1) (1 0)))
    (romacs-mail-place-tests--holding
      (filter "subject:zzz")
      (filter "subject:two")
      (dolist (n order)
        (answer n)
        (should (equal (if (or (= n 1) (equal order '(1 0))) '(("two")) '(("one"))) (acts)))))))

(ert-deftest romacs-mail-place-another-draw-or-command-has-not-a-filter-s-leave ()
  (romacs-mail-place-tests--holding     ; A draw before the answer.
    (filter "subject:two")
    (romacs-mail-place-tests--put (selected-window) two)
    (romacs-mail-point-drawn)
    (should (equal '(asked) (acts))))
  (romacs-mail-place-tests--holding     ; A command before it.
    (filter "subject:two")
    (should-not (romacs-mail-place-tests--type "C-l"))
    (answer 0)
    (should (equal '(asked) (acts)))))

(ert-deftest romacs-mail-place-a-draw-between-two-keys-is-asked-about ()
  "The second was typed ahead, for the mail that was there."
  (romacs-mail-place-tests--with-view 'tree
    (delete-other-windows)
    (switch-to-buffer buffer)
    (romacs-mail-place-tests--go one)
    (letrec ((draw (lambda ()           ; Once the first command is over.
                     (when (equal two (romacs-mail-place-tests--here))
                       (remove-hook 'post-command-hook draw)
                       (romacs-mail-place-tests--put (selected-window) one)))))
      (add-hook 'post-command-hook draw 90)
      (unwind-protect (should (string-search "another mail" (romacs-mail-place-tests--type "<down> d")))
        (remove-hook 'post-command-hook draw)))
    (should-not (romacs-mail-identity-tests--tagged "deleted"))))

(ert-deftest romacs-mail-place-a-window-no-command-was-in-is-guarded ()
  "Just opened, split off, or shown by Lisp and drawn: it is held to what it
had first."
  (dolist (view romacs-mail-place-tests--views)
    (romacs-mail-place-tests--with-view view
      (let* ((here (romacs-mail-place-tests--here)) (other (if (equal here one) two one)))
        (should here)
        (romacs-mail-place-tests--put (selected-window) other) ; As a redraw does.
        (should (eq 'asked (romacs-mail-place-tests--act #'romacs-mail-delete (selected-window)))))))
  (dolist (how '(split shown))
    (romacs-mail-place-tests--with-view 'thread
      (delete-other-windows)
      (switch-to-buffer buffer)
      (romacs-mail-place-tests--go one)
      (if (eq how 'split) (romacs-mail-place-tests--type "C-x 2")
        (set-window-buffer (split-window) buffer)
        (romacs-mail-show--render))
      (romacs-mail-place-tests--put (next-window) two) ; As a redraw does.
      (should (eq 'asked (romacs-mail-place-tests--act #'romacs-mail-delete (next-window)))))))

(ert-deftest romacs-mail-place-the-end-of-a-thread-is-in-no-message ()
  "Nor does a thread's length matter there."
  (romacs-mail-place-tests--with-view 'thread
    (delete-other-windows)
    (switch-to-buffer buffer)
    (should-not (romacs-mail-place-tests--type "M->"))
    (should (equal "No message here" (romacs-mail-place-tests--type "d")))
    (should-not (romacs-mail-identity-tests--tagged "deleted"))
    (cl-letf (((symbol-function 'last) (lambda (&rest _) (error "Walks every message"))))
      (should-not (romacs-mail-point-name)))))


;;; Ordinary use is never refused

(ert-deftest romacs-mail-place-a-window-drawn-again-is-not-asked ()
  (romacs-mail-place-tests--each (buffer id other)
    (ignore buffer other)
    (romacs-mail-place-tests--go id)
    (redraw)
    (should-not (romacs-mail-place-tests--deletes-only id))))

(ert-deftest romacs-mail-place-mails-are-deleted-in-a-row ()
  "Each leaves the list: by hand, with new mail coming, in a macro, by Evil's keys."
  (dolist (keys '(nil mail "d d d" vim))
    (let ((threads (cl-loop for n from 100 to 107 collect (list (number-to-string n) (format "m%d" n) (format "Mail %d" n)))))
      (romacs-mail-identity-tests--with threads
        (romacs-mail-request "tag" (romacs-agent-rpc-object "query" "*" "add" ["inbox"] "remove" []) #'ignore)
        (let ((list (romacs-mail-identity-tests--search "tag:inbox and from:ann" 8)))
          (delete-other-windows)
          (switch-to-buffer list)
          (unwind-protect
              (progn
                (when (eq keys 'vim) (romacs-set-editing-style 'vim) (setq keys "d d d"))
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
  "A command not in the list above refuses a mail its user did not see.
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
      (romacs-mail-point-seen)
      (cl-letf (((symbol-function 'romacs-mail-read-tags)
                 (lambda (&rest _)
                   (rebuild (list (car romacs-mail-place-tests--twins)))
                   (setq e2e-toasts nil)
                   '("held"))))
        (call-interactively #'romacs-mail-add-tag))
      (should-not (romacs-mail-identity-tests--tagged "held"))
      (should (romacs-mail-place-tests--said-p "The list has changed; press g and look again")))))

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
