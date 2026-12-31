;;; romacs-mail-place-tests.el --- Point stays on its mail  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A view that is drawn again, restored or left for a prompt has each
;; window's point on the mail it was on, while that is drawn.  A command acts
;; on the mail its user saw at point, or says that point is on another.
;; Pure window/guard/command-loop/request-identity policy runs in-process over
;; real views; index replacement, restart, split/join, cut, far-page recovery
;; and SQLite tag effects run against a real `romacs-mail' daemon.

;;; Code:

(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-place-test-support))

;;; A thread drawn again

(ert-deftest romacs-mail-place-a-longer-tag-strip-moves-no-point ()
  "Every message gets a tag: each window stays on its own, at its line."
  (romacs-mail-place-tests--with romacs-mail-identity-tests--mine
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
  (romacs-mail-place-tests--with romacs-mail-identity-tests--mine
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
  (romacs-mail-place-tests--with romacs-mail-identity-tests--mine
    (dolist (tree '(nil t))
      (romacs-mail-place-test--kill-views)
      (romacs-mail-place-test--sync-seed root romacs-mail-identity-tests--mine #'index)
      (let* ((view (romacs-mail-identity-tests--open "subject:plans" tree))
             (windows (romacs-mail-place-tests--two view "start" "reply")))
        (unless tree (set-window-point (cadr windows) (point-max)))
        (index '(("102" "more" "Re: Plans" "In-Reply-To: <start@example.org>")))
        (should (romacs-mail-e2e--wait
                 (lambda () (with-current-buffer view (= 3 (length (or romacs-mail-show--messages romacs-mail-tree--rows)))))))
        (should (equal '("start" "reply") (mapcar #'romacs-mail-place-tests--id windows)))))))

(ert-deftest romacs-mail-place-folding-moves-no-other-window ()
  (let ((specs (list (list 1 "start" "Plans" nil 0 "Text.\n" '("inbox"))
                     (list 2 "reply" "Re: Plans" 1 1 "Text.\n" '("inbox"))
                     (list 4 "under" "Re: Plans" 2 2 "Text.\n" '("inbox"))
                     (list 3 "more" "Re: Plans" 1 1 "Text.\n" '("inbox")))))
    (dolist (view '(thread tree))
      (romacs-mail-place-test--with-fast view specs
        (let ((windows (romacs-mail-place-tests--two buffer "reply" "more")))
          (if (eq view 'tree) (romacs-mail-tree-toggle-subtree) (romacs-mail-show-toggle))
          (should (equal '("reply" "more") (mapcar #'romacs-mail-place-tests--id windows))))))))

(ert-deftest romacs-mail-place-a-quote-folded-from-inside-has-point-on-its-line ()
  (let ((body (concat "Text.\n" (mapconcat (lambda (n) (format ">>> old %d\n" n)) (number-sequence 1 9)) "End.\n")))
    (romacs-mail-place-test--with-fast 'thread (list (list 1 "quote" "Plans" nil 0 body '("inbox")))
      (switch-to-buffer buffer)
      (romacs-mail-identity-tests--at "9 quoted lines")
      (romacs-mail-show-toggle)
      (should (get-text-property (point) 'romacs-mail-fold-line))
      (romacs-mail-identity-tests--at "old 7")
      (romacs-mail-show-toggle)
      (should-not (string-search "old 7" (buffer-string)))
      (should (get-text-property (point) 'romacs-mail-fold-line)))))

;;; A restart

(ert-deftest romacs-mail-place-a-restored-list-finds-its-thread-by-name ()
  "Another has its number and its date in the new index."
  (romacs-mail-place-tests--with (list (car romacs-mail-place-tests--twins))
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
  (romacs-mail-place-tests--with '(("100" "two" "Two"))
    (index '(("101" "one" "One")))
    (let* ((list (romacs-mail-identity-tests--search "*" 2))
           (windows (romacs-mail-place-tests--two list "one" "two")))
      (rebuild '(("101" "one" "One")) '(("100" "two" "Two")))
      (romacs-mail-place-tests--settled list 2)
      (should (equal "one" (romacs-mail-place-tests--id (car windows)))))))

(ert-deftest romacs-mail-place-a-filter-given-up-leaves-point-on-its-thread ()
  "The index is built again while the filter is typed."
  (romacs-mail-place-tests--with (list (car romacs-mail-place-tests--twins))
    (index (cdr romacs-mail-place-tests--twins))
    (let* ((list (romacs-mail-identity-tests--search "*" 2))
           (windows (romacs-mail-place-tests--two list "one" "two")))
      (cl-letf (((symbol-function 'romacs-mail-read-query)
                 (lambda (_prompt _initial on-change &rest _)
                   (funcall on-change "subject:one")
                   (romacs-mail-place-tests--settled list 1)
                   (rebuild (cdr romacs-mail-place-tests--twins) (list (car romacs-mail-place-tests--twins)))
                   (romacs-mail-place-tests--settled list 2)
                   (signal 'quit nil))))
        (condition-case nil (call-interactively #'romacs-mail-search-filter) (quit nil)))
      (romacs-mail-place-tests--settled list 2)
      (should (equal "one" (romacs-mail-place-tests--id (car windows)))))))

;;; A command after the view was drawn again

(ert-deftest romacs-mail-place-a-command-that-comes-back-shows-its-mail ()
  "What is at point as a buffer shown again or a window configuration ends is
what goes, unasked, also when it is another mail."
  (dolist (back '("C-x b * o t h e r * RET <f8> C-x b RET" "C-x r w q <f8> C-x r j q"))
    (romacs-mail-place-test--fast-each (buffer id other)
      (ignore other)
      (romacs-mail-place-tests--go id)
      (let ((romacs-mail-place-tests--do #'redraw)) (romacs-mail-place-tests--type back))
      (should (eq buffer (window-buffer)))
      (set-buffer buffer)
      (when list (romacs-list-rows--freshen t))
      (romacs-mail-point-seen)
      (let ((shown (romacs-mail-place-tests--here)))
        (should shown)
        (clear-rpcs)
        (should-not (romacs-mail-place-tests--type "d"))
        (should (equal (list shown) (rpc-tagged "deleted")))))))

(ert-deftest romacs-mail-place-a-search-given-up-shows-no-other-mail ()
  (dolist (what '(redraw lose))
    (romacs-mail-place-test--fast-each (buffer id other)
      (romacs-mail-place-tests--go id)
      (let ((romacs-mail-place-tests--do (if (eq what 'redraw) #'redraw (lambda () (lose id)))))
        (romacs-mail-place-tests--type "s a n n <f8> C-g"))
      (should (eq buffer (window-buffer)))
      (set-buffer buffer)
      (when list (romacs-list-rows--freshen t))
      (should (equal (list view what (if (eq what 'redraw) id other)) (list view what (romacs-mail-place-tests--here))))
      (should (eq (eq what 'lose) (and (romacs-mail-place-test--deletes-only-fast id #'rpc-tagged #'rpc-all #'clear-rpcs) t))))))

(ert-deftest romacs-mail-place-a-tree-filter-given-up-shows-no-other-mail ()
  (let ((specs (list (list 1 "start" "Plans" nil 0 "Text.\n" '("inbox" "held"))
                     (list 2 "reply" "Re: Plans" 1 1 "Text.\n" '("inbox")))))
    (dolist (gone '(nil t))
      (romacs-mail-place-test--with-fast 'tree specs
        (switch-to-buffer buffer)
        (romacs-mail-place-tests--go two)
        (let ((romacs-mail-place-tests--do
               (lambda ()
                 (should (equal one (romacs-mail-place-tests--id (minibuffer-selected-window))))
                 (when gone (lose two)))))
          (romacs-mail-place-tests--type "/ t a g : h e l d <f8> C-g"))
        (should (equal (if gone one two) (romacs-mail-place-tests--here)))
        (should (eq gone (and (romacs-mail-place-test--deletes-only-fast two #'rpc-tagged #'rpc-all #'clear-rpcs) t)))))))

(ert-deftest romacs-mail-place-a-far-window-deletes-no-other-mail ()
  "Its row is far below what a new index has drawn."
  (let ((threads (cl-loop for n from 100 to 459 collect (list (number-to-string n) (format "m%d" n) (format "Mail %d" n)))))
    (romacs-mail-place-tests--with threads
      (let ((list (romacs-mail-search "*")))
        (should (romacs-mail-e2e--wait (lambda () (with-current-buffer list romacs-mail-search--shown))))
        (delete-other-windows)
        (switch-to-buffer list)
        (romacs-list-rows-grow)
        (should (= 360 (length (romacs-list-shown-rows))))
        (romacs-mail-place-tests--type "C-x 2 C-x o M-> <up>")
        (romacs-mail-place-tests--type "C-u 8 <up>")
        (let ((far (romacs-mail-place-tests--here)))
          (romacs-mail-place-tests--type "C-x o M-<")
          (dolist (order (list (reverse threads) threads))
            (rebuild order)
            (romacs-mail-place-tests--settled list 360))
          (should (member (romacs-mail-place-tests--act #'romacs-mail-delete (next-window)) `(nil (,far))))
          (romacs-mail-place-tests--drawn (lambda () (romacs-list-rows-grow) (equal far (romacs-mail-place-tests--id (next-window)))))
          (should (equal (list far) (romacs-mail-place-tests--act #'romacs-mail-delete (next-window)))))))))

(ert-deftest romacs-mail-place-a-far-window-of-a-tree-deletes-no-other-mail ()
  "Its row is far below what a tree drawn again has."
  (romacs-mail-place-tests--with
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
        (should (member (romacs-mail-place-tests--act #'romacs-mail-delete (next-window)) `(nil asked (,far))))
        (romacs-mail-place-tests--drawn (lambda () (romacs-list-rows-grow) (equal far (romacs-mail-place-tests--id (next-window)))))
        (should (member (romacs-mail-place-tests--act #'romacs-mail-delete (next-window)) `(asked (,far))))))))

(ert-deftest romacs-mail-place-a-redraw-in-a-prompt-changes-no-target ()
  "Tags read for a mail go to that one, which the prompt names."
  (romacs-mail-place-tests--with-view 'thread
    (romacs-mail-place-tests--go two)
    (let ((prompt nil))
      (let ((romacs-mail-place-tests--do
             (lambda ()
               (setq prompt (minibuffer-prompt))
               (with-selected-window (minibuffer-selected-window) (goto-char (romacs-list-rows--from))))))
        (should-not (romacs-mail-place-tests--type "+ h e l d <f8> RET")))
      (should (string-suffix-p "Add tags (Re: Plans): " prompt)))
    (should (equal (list two) (romacs-mail-identity-tests--tagged "held")))))

(ert-deftest romacs-mail-place-a-mail-clicked-in-another-window-is-gone-to ()
  (romacs-mail-place-test--fast-beside
    (romacs-mail-place-tests--click window id)
    (clear-rpcs)
    (should-not (romacs-mail-place-tests--type "d"))
    (should (equal (list id) (rpc-tagged "deleted")))))

(ert-deftest romacs-mail-place-a-redraw-after-a-click-is-still-asked-about ()
  (romacs-mail-place-test--fast-beside
    (romacs-mail-place-tests--click window id)
    (romacs-mail-place-tests--put window other)
    (clear-rpcs)
    (should (string-search "another mail" (romacs-mail-place-tests--type "d")))
    (should-not (rpc-all))))

;;; The rule: a command acts on the mail that was seen, or asks

(dolist (draw romacs-mail-place-tests--draws)
  (eval `(ert-deftest ,(intern (format "romacs-mail-place-no-command-hits-a-mail-not-seen-%s" draw)) ()
           (romacs-mail-place-tests--drawn-by ',draw))
        t))

(ert-deftest romacs-mail-place-a-filter-s-answer-is-what-its-user-asked-for ()
  "It may put another mail at point: the one answer, once."
  (romacs-mail-place-test--fast-holding
    (filter "subject:one") (answer 0)
    (should (equal '(("one")) (acts))))
  (romacs-mail-place-test--fast-holding
    (filter "subject:zzz") (answer 0)
    (filter nil) (answer 1)
    (should (equal (list (list (romacs-mail-place-tests--here))) (acts))))
  ;; Real indexing for late arrivals and index replacement.
  (romacs-mail-place-tests--holding
    (filter "subject:zzz") (answer 0)
    (should (equal '(nil) (acts)))
    (index '(("200" "zzz" "zzz")))
    (romacs-mail-place-tests--drawn (lambda () (equal "zzz" (romacs-mail-place-tests--here))))
    (should (equal '(asked) (acts)))
    (delete-file (car (directory-files-recursively root "\\`200")))
    (index nil)
    (filter nil) (answer 1)
    (romacs-mail-place-tests--go one)
    (filter "subject:two")
    (should (equal '(refused) (acts)))
    (answer 2)
    (should (equal '(("two")) (acts)))
    (rebuild (list (car romacs-mail-place-tests--twins)) nil)
    (should-not (member '("one") (acts)))))

(ert-deftest romacs-mail-place-only-the-newest-filter-s-answer-has-leave ()
  (dolist (order '((0 1) (1 0)))
    (romacs-mail-place-test--fast-holding
      (filter "subject:zzz")
      (filter "subject:two")
      (dolist (n order)
        (answer n)
        (should (equal (if (or (= n 1) (equal order '(1 0))) '(("two")) '(refused)) (acts)))))))

(ert-deftest romacs-mail-place-another-draw-or-command-has-not-a-filter-s-leave ()
  (romacs-mail-place-test--fast-holding
    (filter "subject:two")
    (romacs-mail-place-tests--put (selected-window) two)
    (romacs-mail-point-drawn)
    (should (equal '(refused) (acts)))
    (let ((romacs-mail-point--seen (copy-hash-table romacs-mail-point--seen)))
      (should-error (romacs-mail-point-check) :type 'user-error))
    (answer 0)
    (should (equal '(("two")) (acts))))
  (romacs-mail-place-test--fast-holding
    (filter "subject:two")
    (should-not (romacs-mail-place-tests--type "C-l"))
    (answer 0)
    (should (equal '(asked) (acts)))))

(ert-deftest romacs-mail-place-a-draw-between-two-keys-is-asked-about ()
  "The second was typed ahead, for the mail that was there."
  (romacs-mail-place-test--with-fast 'tree nil
    (delete-other-windows)
    (switch-to-buffer buffer)
    (romacs-mail-place-tests--go one)
    (letrec ((draw (lambda ()
                     (when (equal two (romacs-mail-place-tests--here))
                       (remove-hook 'post-command-hook draw)
                       (romacs-mail-place-tests--put (selected-window) one)))))
      (add-hook 'post-command-hook draw 90)
      (clear-rpcs)
      (unwind-protect (should (string-search "another mail" (romacs-mail-place-tests--type "<down> d")))
        (remove-hook 'post-command-hook draw)))
    (should-not (rpc-all))))

(ert-deftest romacs-mail-place-a-window-no-command-was-in-is-guarded ()
  "Just opened, split off, or shown by Lisp and drawn: it is held to what it
had first."
  (dolist (view romacs-mail-place-tests--views)
    (romacs-mail-place-test--with-fast view nil
      (let* ((here (romacs-mail-place-tests--here)) (other (if (equal here one) two one)))
        (should here)
        (romacs-mail-place-tests--put (selected-window) other)
        (should (eq 'asked (romacs-mail-place-tests--act #'romacs-mail-delete (selected-window)))))))
  (dolist (how '(split shown))
    (romacs-mail-place-test--with-fast 'thread nil
      (delete-other-windows)
      (switch-to-buffer buffer)
      (romacs-mail-place-tests--go one)
      (if (eq how 'split) (romacs-mail-place-tests--type "C-x 2")
        (set-window-buffer (split-window) buffer)
        (romacs-mail-show--render))
      (romacs-mail-place-tests--put (next-window) two)
      (should (eq 'asked (romacs-mail-place-tests--act #'romacs-mail-delete (next-window)))))))

(ert-deftest romacs-mail-place-the-end-of-a-thread-is-in-no-message ()
  "Nor does a thread's length matter there."
  (romacs-mail-place-test--with-fast 'thread nil
    (delete-other-windows)
    (switch-to-buffer buffer)
    (should-not (romacs-mail-place-tests--type "M->"))
    (clear-rpcs)
    (should (equal "No message here" (romacs-mail-place-tests--type "d")))
    (should-not (rpc-all))
    (cl-letf (((symbol-function 'last) (lambda (&rest _) (error "Walks every message"))))
      (should-not (romacs-mail-point-name)))))

;;; Ordinary use is never refused

(ert-deftest romacs-mail-place-a-window-drawn-again-is-not-asked ()
  (romacs-mail-place-test--fast-each (buffer id other)
    (ignore buffer other)
    (romacs-mail-place-tests--go id)
    (redraw)
    (should-not (romacs-mail-place-test--deletes-only-fast id #'rpc-tagged #'rpc-all #'clear-rpcs))))

(ert-deftest romacs-mail-place-mails-are-deleted-in-a-row ()
  "Each leaves the list: by hand, with new mail coming, in a macro, by Evil's keys."
  (let ((threads (cl-loop for n from 100 to 107 collect (list (number-to-string n) (format "m%d" n) (format "Mail %d" n)))))
    (romacs-mail-place-tests--with threads
      (dolist (keys '(nil mail "d d d" vim))
        (romacs-mail-place-test--kill-views)
        (romacs-mail-place-test--sync-seed root threads #'index)
        (romacs-mail-request "tag" (romacs-agent-rpc-object "query" "*" "add" ["inbox"] "remove" ["deleted"]) #'ignore)
        (should-not (romacs-mail-identity-tests--tagged "deleted"))
        (should (= 8 (length (romacs-mail-identity-tests--tagged "inbox"))))
        (romacs-mail-place-test--wait-idle)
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
                    (romacs-mail-place-tests--drawn
                     (lambda () (not (string-search (format "Mail %d" (- 106 n)) (buffer-string)))))))
                (should (equal '("m104" "m105" "m106") (romacs-mail-identity-tests--tagged "deleted"))))
            (romacs-set-editing-style 'emacs)))))))

(ert-deftest romacs-mail-place-counts-marks-and-all-are-not-asked-about ()
  "A counted move, a mark set and gone back to, and tags for all shown."
  (romacs-mail-place-tests--with romacs-mail-identity-tests--mine
    (dolist (tree '(nil t))
      (romacs-mail-place-test--kill-views)
      (romacs-mail-request "tag" (romacs-agent-rpc-object "query" "*" "add" ["inbox"] "remove" ["held" "deleted"]) #'ignore)
      (should-not (romacs-mail-identity-tests--tagged "deleted"))
      (should-not (romacs-mail-identity-tests--tagged "held"))
      (should (equal '("reply" "start") (romacs-mail-identity-tests--tagged "inbox")))
      (romacs-mail-place-test--wait-idle)
      (switch-to-buffer (romacs-mail-identity-tests--open "subject:plans" tree))
      (romacs-mail-place-tests--go "start")
      (should-not (romacs-mail-place-tests--type "* + h e l d RET"))
      (should (equal '("reply" "start") (romacs-mail-identity-tests--tagged "held")))
      (should-not (romacs-mail-place-tests--type "C-SPC C-u 1 <down> C-u C-SPC d"))
      (should (equal '("start") (romacs-mail-identity-tests--tagged "deleted")))))
  (romacs-mail-place-tests--with-view 'list
    (switch-to-buffer buffer)
    (romacs-mail-place-tests--go one)
    (should-not (romacs-mail-place-tests--type "* + h e l d RET"))
    (should (equal (sort (list one two) #'string<) (romacs-mail-identity-tests--tagged "held")))
    (should-not (romacs-mail-place-tests--type "C-SPC C-u 1 <down> C-u C-SPC d"))
    (should (equal (list one) (romacs-mail-identity-tests--tagged "deleted")))))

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
    (dolist (keys '("RET" "n" "q" "RET" "d"))
      (should-not (romacs-mail-place-tests--type keys))
      (romacs-mail-place-test--wait-idle (window-buffer)))
    (should (equal (list two) (romacs-mail-identity-tests--tagged "deleted")))))

(ert-deftest romacs-mail-place-an-older-mail-renames-no-row ()
  "A thread goes by its first mail, which can come last."
  (romacs-mail-place-tests--with '(("110" "late" "Plans" "In-Reply-To: <early@example.org>"))
    (let ((list (romacs-mail-identity-tests--search "*" 1)))
      (delete-other-windows)
      (switch-to-buffer list)
      (romacs-mail-place-tests--go "late")
      (index '(("101" "early" "Plans")))
      (romacs-mail-place-tests--drawn (lambda () (equal "early" (romacs-mail-place-tests--here))))
      (should-not (romacs-mail-place-tests--type "d"))
      (should (equal '("early" "late") (romacs-mail-identity-tests--tagged "deleted"))))))

;;; No command forgets to ask

(ert-deftest romacs-mail-place-every-command-on-a-mail-asks-which ()
  "A command not in the list above refuses a mail its user did not see.
A new command is one of these, or goes there with its reason."
  (dolist (spec `((list ,romacs-mail-search-mode-map) (tree ,romacs-mail-tree-mode-map) (thread ,romacs-mail-show-mode-map)))
    (romacs-mail-place-test--with-fast (car spec) nil
      (switch-to-buffer buffer)
      (let ((commands (cl-set-difference (append (romacs-mail-place-tests--commands (cadr spec))
                                                 (romacs-mail-place-tests--commands romacs-mail-tag-jump-map)
                                                 (romacs-mail-place-tests--commands romacs-mail-stash-map))
                                         romacs-mail-place-tests--acts-on-none))
            (asked nil))
        (should (< 15 (length commands)))
        (dolist (command commands)
          (romacs-mail-place-tests--go two)
          (goto-char (romacs-list-rows--from))
          (cl-letf (((symbol-function 'romacs-mail-request) (lambda (&rest call) (push (cons command call) asked))))
            (ert-info ((symbol-name command))
              (should (string-search "another mail" (cadr (should-error (call-interactively command) :type 'user-error)))))))
        (should-not asked)))))

;;; What a command says

(ert-deftest romacs-mail-place-tags-for-mail-that-is-gone-are-refused-aloud ()
  "It went while the tags were read."
  (romacs-mail-place-tests--with romacs-mail-place-tests--twins
    (dolist (view '(list thread tree))
      (romacs-mail-place-test--kill-views)
      (romacs-mail-place-test--sync-seed root romacs-mail-place-tests--twins #'index)
      (if (eq view 'list) (romacs-mail-identity-tests--search "*" 2)
        (romacs-mail-identity-tests--open "subject:two" (eq view 'tree)))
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
  (romacs-mail-place-tests--with romacs-mail-identity-tests--mine
    (romacs-mail-identity-tests--open "subject:plans")
    (romacs-mail-delete)
    (should (romacs-mail-identity-tests--tagged "deleted"))
    (setq e2e-toasts nil)
    (romacs-mail-delete)
    (should (romacs-mail-identity-tests--tagged "deleted"))
    (should (romacs-mail-place-tests--said-p "No tag changed"))))

(ert-deftest romacs-mail-place-only-what-was-shown-is-marked-read ()
  "A message comes between the thread's text and its mark."
  (romacs-mail-place-tests--with nil
    (cl-flet ((mail (file id)
                (romacs-mail-e2e--write-msg
                 root "Work/Inbox/cur" (concat file ":2,")
                 (format "Message-ID: <%s@example.org>\r\nIn-Reply-To: <none@example.org>\r\nFrom: Ann <ann@example.org>\r\nSubject: Plans\r\n\r\nText.\r\n" id))))
      (mail "100" "first")
      (mail "101" "second")
      (romacs-mail-place-test--run-and-wait-changed (lambda () (index nil)))
      (romacs-mail-place-test--wait-idle)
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

;; Defect: a jump in one window has the other stand on the thread's last message
;; until its own comes, and `d' there deletes that.
(ert-deftest romacs-mail-place-a-jump-has-another-window-delete-no-other-mail ()
  (romacs-mail-place-tests--with
      (cons '("100" "m100" "Plans")
            (cl-loop for n from 101 to 459 collect
                     (list (number-to-string n) (format "m%d" n) "Re: Plans" "In-Reply-To: <m100@example.org>")))
    (let ((tree (romacs-mail-identity-tests--open "subject:plans" t))
          (romacs-list-rows--walk 50) (romacs-list-rows--budget 0))
      (delete-other-windows)
      (switch-to-buffer tree)
      (romacs-list-rows-redraw t)
      (romacs-mail-place-tests--type "M-< C-x 2 C-x o C-u 2 0 <down>")
      (let ((here (romacs-mail-place-tests--here)))
        (should here)
        (should-not (cdr (romacs-list-rows-held)))
        (romacs-mail-place-tests--type "C-x o M->")
        (should (romacs-list-pending-p (next-window)))
        (should-not (romacs-mail-place-tests--id (next-window)))
        (dolist (seen '(t nil))
          (should-not (funcall (if seen #'romacs-mail-place-tests--act #'romacs-mail-place-tests--unmarked)
                               #'romacs-mail-delete (next-window))))
        (romacs-mail-place-tests--drawn (lambda () (romacs-list-rows-grow) (equal here (romacs-mail-place-tests--id (next-window)))))
        (should (equal (list here) (romacs-mail-place-tests--act #'romacs-mail-delete (next-window))))))))

;;; The fixtures

(defconst romacs-mail-place-tests--fixtures
  (list (lambda (body) (romacs-mail-tests--with-daemon #'romacs-mail-tests--default-handler (funcall body)))
        (lambda (body) (romacs-mail-wire-test--run nil (lambda (wire) (romacs-mail-wire-test--greet wire) (funcall body))))
        (lambda (body) (romacs-mail-identity-tests--with romacs-mail-identity-tests--mine (funcall body)))
        (lambda (body) (romacs-mail-place-tests--with romacs-mail-identity-tests--mine (funcall body)))
        (lambda (body) (romacs-mail-e2e--with-seeded-tree root (funcall body)))
        (lambda (body) (romacs-mail-test-buffers--with-drafts (ignore dir) (funcall body))))
  "What calls a function with the fake daemon, the wire, the real daemon,
that daemon waited for by its events, a tree on it and the drafts of a restart.")

(defun romacs-mail-place-tests--draft (save)
  "Write a message, in its file too if SAVE, and return its buffer."
  (save-window-excursion
    (romacs-mail-compose "ann@example.org" "Theirs" '(("From" . "me@example.org")))
    (insert "Mine")
    (when save (let ((inhibit-message t)) (save-buffer)))
    (current-buffer)))

(defun romacs-mail-place-tests--session (dir)
  "All that a fixture could change of a session whose drafts are in DIR."
  (list (buffer-list) (mapcar (lambda (b) (with-current-buffer b (list (buffer-name) major-mode buffer-file-name (buffer-modified-p) (buffer-string)))) (buffer-list))
        (process-list) (copy-sequence timer-list) (copy-sequence timer-idle-list)
        (mapcar (lambda (file) (cons file (with-temp-buffer (insert-file-contents file) (buffer-string)))) (directory-files dir t directory-files-no-dot-files-regexp))
        (directory-files temporary-file-directory)
        romacs-mail--conn romacs-mail-send--last-failed romacs-mail--reconnect-delay message-buffer-list
        message-setup-hook minibuffer-setup-hook romacs-mail-status-functions romacs-mail-changed-functions))

(ert-deftest romacs-mail-place-a-fixture-refuses-a-session-in-use ()
  "Where someone can answer it calls no body, and all there is stays."
  (romacs-mail-test-buffers--excursion
    (let* ((dir (make-temp-file "mail-user-" t)) (message-auto-save-directory dir)
           (called nil) (hook (lambda (&rest _) (setq called t)))
           (drafts (mapcar #'romacs-mail-place-tests--draft '(nil t)))
           (view (generate-new-buffer (format "*romacs-mail-search: %s*" "*")))
           (timer (run-at-time 600 nil #'ignore)) (romacs-mail--autostart-timer (run-with-idle-timer 600 nil #'ignore)))
      (unwind-protect
          (let ((message-setup-hook (list hook)) (minibuffer-setup-hook (list hook))
                (romacs-mail-status-functions (list hook)) (romacs-mail-changed-functions (list hook)))
            (with-current-buffer view (romacs-mail-search-mode))
            (let ((before (romacs-mail-place-tests--session dir)))
              (dolist (fixture romacs-mail-place-tests--fixtures)
                (let ((noninteractive nil)) (should-error (funcall fixture hook) :type 'user-error))
                (romacs-mail-test-buffers--should-refuse fixture)
                (should-not called)
                (should (memq timer timer-list))
                (should (equal before (romacs-mail-place-tests--session dir))))))
        (mapc #'cancel-timer (list timer romacs-mail--autostart-timer))
        (mapc (lambda (buffer) (with-current-buffer buffer (set-buffer-modified-p nil)) (kill-buffer buffer)) (cons view drafts))
        (delete-directory dir t)))))

(ert-deftest romacs-mail-place-a-fixture-leaves-no-buffer ()
  "The next test would find its views, and each client of a daemon can have one."
  (dolist (fixture (butlast romacs-mail-place-tests--fixtures)) ; The last has no daemon.
    (let ((before (buffer-list)))
      (funcall fixture (lambda ()
                         (romacs-mail-place-tests--draft nil)
                         (romacs-mail-search "*")
                         (should (romacs-mail-tests--wait #'romacs-mail-connected-p))))
      ;; What Lisp keeps to work in has a name that starts with a space.
      (should-not (seq-remove (lambda (buffer) (string-prefix-p " " (buffer-name buffer)))
                              (seq-difference (buffer-list) before))))))

(provide 'romacs-mail-place-tests)
;;; romacs-mail-place-tests.el ends here
