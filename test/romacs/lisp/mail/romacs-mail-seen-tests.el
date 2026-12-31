;;; romacs-mail-seen-tests.el --- Commands act on the mail that was seen  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Ways another mail came to point unasked and a key then hit it, typed as
;; they were found.  The rule itself, for each draw and command, is in
;; romacs-mail-place-tests.el, whose daemon, views and keys these use.

;;; Code:

(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-place-test-support))

(defun romacs-mail-seen-tests--asks ()
  "The key that deletes asks which mail, and deletes none."
  (set-buffer (window-buffer))
  (when (derived-mode-p 'romacs-list-rows-mode) (romacs-list-rows--freshen t))
  (should (string-search "another mail" (or (romacs-mail-place-tests--type "d") "nothing said")))
  (should-not (romacs-mail-identity-tests--tagged "deleted")))

(defun romacs-mail-seen-tests--remove (root file)
  "Remove the mail in FILE below ROOT."
  (delete-file (car (directory-files-recursively root (concat "\\`" file)))))

(defun romacs-mail-seen-tests--waits-tagged (buffer tag)
  "Wait until the mail at point of BUFFER shows TAG."
  (should (romacs-mail-e2e--wait
           (lambda ()
             (with-current-buffer buffer
               (when (derived-mode-p 'romacs-list-rows-mode) (romacs-list-rows--freshen t))
               (member tag (plist-get (romacs-mail--target) :tags)))))))

(defun romacs-mail-seen-tests--lost (buffer id)
  "Wait until BUFFER is drawn without the mail ID."
  (should (romacs-mail-e2e--wait
           (lambda ()
             (with-current-buffer buffer
               (when (derived-mode-p 'romacs-list-rows-mode) (romacs-list-rows--freshen t))
               (and (romacs-mail-point-name)
                    (save-excursion
                      (goto-char (romacs-list-rows--from))
                      (while (not (or (eobp) (equal id (romacs-mail-place-tests--here)))) (forward-line))
                      (eobp))))))))

(setq keymap-popup-backend #'keymap-popup-backend-side-window) ; A batch run draws no layers.

(defun romacs-mail-seen-tests--replace-tree-fetch ()
  "Refresh before the pending tree fetch answers and wait for the replacement."
  (should (romacs-mail-view-asked-p "tree"))
  (romacs-mail-tree-refresh)
  (should (romacs-mail-e2e--wait (lambda () (not (romacs-mail-view-asked-p "tree"))))))

(ert-deftest romacs-mail-seen-tree-refresh-during-reopen ()
  "A replacement fetch draws the whole thread after reopening clears the filter."
  (romacs-mail-e2e--with-seeded-tree root
    (let ((tree (current-buffer)))
      (romacs-mail-tree-filter "tag:unread")
      (should (= 1 (length romacs-mail-tree--visible)))
      (should (eq tree (romacs-mail-tree romacs-mail-tree--thread-id)))
      (romacs-mail-seen-tests--replace-tree-fetch)
      (should-not (romacs-mail-tree--filter))
      (should (= 2 (length romacs-mail-tree--visible))))))

(ert-deftest romacs-mail-seen-tree-refresh-during-search-open ()
  "Only the opening selects the newest hit.  A refresh gives no leave to act."
  (romacs-mail-e2e--with-seeded-tree root
    (should (equal "e2e-root-1" (romacs-mail-place-tests--here)))
    (romacs-mail-point-seen)
    (romacs-mail-tree romacs-mail-tree--thread-id "subject:alpha")
    (romacs-mail-seen-tests--replace-tree-fetch)
    (should (equal "e2e-reply-1" (romacs-mail-place-tests--here)))
    (should-error (romacs-mail-point) :type 'user-error)
    (romacs-mail-tree-previous-matching)
    (romacs-mail-point-seen)
    (romacs-mail-tree-refresh)
    (romacs-mail-seen-tests--replace-tree-fetch)
    (should (equal "e2e-root-1" (romacs-mail-place-tests--here)))
    (should (romacs-mail-point))))

;;; Tags

(ert-deftest romacs-mail-seen-refresh-during-open-marks-once ()
  "A refresh can answer for the opening, but cannot undo a later unread mark."
  (romacs-mail-e2e--with-seeded-tree root
    (let ((tree (current-buffer)) (id (romacs-mail-tree--id-at-point)))
      (romacs-mail-point-seen)
      (romacs-mail-tree-show-message)
      (set-buffer (window-buffer))
      (romacs-mail-show-refresh)
      (should (romacs-mail-e2e--wait (lambda () romacs-mail-show--messages)))
      (should-not (romacs-mail-identity-tests--tagged "unread"))
      (should (file-exists-p (expand-file-name "Work/Inbox/cur/1000.1:2,S" root)))
      ;; Mark it unread while its next opening is still in flight.
      (switch-to-buffer tree)
      (romacs-mail-point-seen)
      (romacs-mail-tree-show-message)
      (set-buffer (window-buffer))
      (romacs-mail-point-seen)
      (romacs-mail-toggle-unread)
      (romacs-mail-show-refresh)
      (should (romacs-mail-e2e--wait (lambda () (not (romacs-mail-view-asked-p "show")))))
      (should (member "unread" (romacs-mail-message-tags (car romacs-mail-show--messages))))
      (should (equal '("e2e-root-1") (romacs-mail-identity-tests--tagged "unread")))
      ;; Quitting a draw must not leave a read for a background update.
      (switch-to-buffer tree)
      (romacs-mail-point-seen)
      (romacs-mail-identity-tests--interrupted 'romacs-mail-show--insert-message
        (romacs-mail-tree-show-message)
        (set-buffer (window-buffer))
        (should (romacs-mail-e2e--wait (lambda () (not (romacs-mail-view-asked-p "show"))))))
      (let ((viewer (current-buffer)))
        (switch-to-buffer tree)
        (romacs-mail-tag-message id '("flagged") nil)
        (should (romacs-mail-e2e--wait
                 (lambda () (with-current-buffer viewer
                              (member "flagged" (romacs-mail-message-tags (car romacs-mail-show--messages)))))))
        (should (equal '("e2e-root-1") (romacs-mail-identity-tests--tagged "unread")))))))

(ert-deftest romacs-mail-seen-flat-opening-respects-newer-unread ()
  "The opening reads just the messages outside a later unread command."
  (dolist (all '(nil t))
    (romacs-mail-e2e--with-seeded-tree root
      (let ((tree (current-buffer)) (reply (romacs-mail-identity-tests--name "e2e-reply-1")))
        (romacs-mail-point-seen)
        (romacs-mail-show-flat (romacs-mail-tree--id-at-point))
        (set-buffer (window-buffer))
        (with-current-buffer tree
          (if all (romacs-mail-tag-all '(("unread"))) (romacs-mail-tag-message reply '("unread") nil)))
        (romacs-mail-show-refresh)
        (should (romacs-mail-e2e--wait (lambda () (not (romacs-mail-view-asked-p "show")))))
        (should (equal (if all '("e2e-reply-1" "e2e-root-1") '("e2e-reply-1"))
                       (romacs-mail-identity-tests--tagged "unread")))))))

(ert-deftest romacs-mail-seen-a-tag-gives-no-leave ()
  "The tagged mail stays, is drawn so, and goes later: also when it had the tag."
  (dolist (again '(nil t))
    (dolist (view romacs-mail-place-tests--views)
      (romacs-mail-place-tests--with-view view
        (delete-other-windows)
        (switch-to-buffer buffer)
        (romacs-mail-place-tests--go one)
        (dotimes (_ (if again 2 1))
          (should-not (romacs-mail-place-tests--type "+ h e l d RET"))
          (romacs-mail-seen-tests--waits-tagged buffer "held"))
        (lose one)
        (romacs-mail-seen-tests--asks)))))

(ert-deftest romacs-mail-seen-no-order-has-a-key-hit-another-mail ()
  "The tagged mail is lost, the view is told so and the tag is answered, in
each order and with some not come yet, and then the key that deletes is typed.
With the loss drawn it asks; before, it is for the mail lost and changes none."
  (dolist (view romacs-mail-place-tests--views)
    (dolist (order '((lose) (tag lose) (lose tag) (lose draw) (tag lose draw) (lose tag draw) (lose draw tag)))
      (ert-info ((format "%s %s" view order))
        (romacs-mail-place-tests--with-view view
          (delete-other-windows)
          (switch-to-buffer buffer)
          (romacs-mail-place-tests--go one)
          (let* ((views romacs-mail-changed-functions) (events nil) (told nil)
                 (tell (lambda (event) (dolist (view views) (funcall view event))))
                 (romacs-mail-changed-functions (list (lambda (event) (if told (funcall tell event) (push event events)))))
                 (ask (symbol-function 'romacs-mail-request)) (answers nil) (held t))
            (cl-letf (((symbol-function 'romacs-mail-request)
                       (lambda (method params &optional callback &rest more)
                         (apply ask method params
                                (if (not (and held callback (equal method "tag"))) callback
                                  (lambda (&rest answer) (push (lambda () (apply callback answer)) answers)))
                                more))))
              (should-not (romacs-mail-place-tests--type "+ h e l d RET"))
              (should (romacs-mail-e2e--wait (lambda () answers)))
              (setq held nil)
              (dolist (step order)
                (pcase step
                  ('tag (mapc #'funcall answers))
                  ('lose (romacs-mail-seen-tests--remove root "100") (index nil))
                  ('draw (setq told t)
                         (mapc tell (nreverse events))
                         (romacs-mail-seen-tests--lost buffer one))))
              (set-buffer (window-buffer))
              (let ((said (romacs-mail-place-tests--type "d")))
                (if (memq 'draw order) (should (string-search "another mail" (or said "nothing said")))
                  (should-not said)))
              ;; What the key asked for is answered.
              (accept-process-output nil 0.1)
              (should-not (romacs-mail-identity-tests--tagged "deleted")))))))))

(ert-deftest romacs-mail-seen-what-leaves-by-another-tag-is-asked-about-once ()
  (romacs-mail-place-tests--with-view 'list
    (romacs-mail-request "tag" (romacs-agent-rpc-object "query" "*" "add" ["new"] "remove" []) #'ignore)
    (let ((list (romacs-mail-identity-tests--search "tag:new" 2)))
      (delete-other-windows)
      (switch-to-buffer list)
      (romacs-mail-place-tests--go one)
      (should-not (romacs-mail-place-tests--type "- n e w RET"))
      (romacs-mail-place-tests--drawn (lambda () (not (string-search "One" (buffer-string)))))
      (romacs-mail-seen-tests--asks)
      (should-not (romacs-mail-place-tests--type "d"))
      (should (equal (list two) (romacs-mail-identity-tests--tagged "deleted"))))))

(defmacro romacs-mail-seen-tests--eight (tree &rest body)
  "Run BODY in a list of mail in the inbox, or with TREE one thread's tree:
m100 to m107, point on the second."
  (declare (indent 1) (debug t))
  `(romacs-mail-identity-tests--with
       (cl-loop for n from 100 to 107 collect
                (list (number-to-string n) (format "m%d" n) (if ,tree "Plans" (format "Mail %d" n))
                      (format "In-Reply-To: <%s@example.org>" (if (and ,tree (> n 100)) "m100" (format "none%d" n)))))
     (romacs-mail-request "tag" (romacs-agent-rpc-object "query" "*" "add" ["inbox"] "remove" []) #'ignore)
     (let ((buffer (if ,tree (romacs-mail-identity-tests--open "subject:plans" t)
                     (romacs-mail-identity-tests--search "tag:inbox" 8))))
       (delete-other-windows)
       (switch-to-buffer buffer)
       (should-not (romacs-mail-place-tests--type "M-< <down>"))
       ,@body)))

(ert-deftest romacs-mail-seen-each-delete-goes-to-the-next ()
  "Typed at once or as the list is drawn, with a count or a region, from the
menu too; the way back is the row above."
  (dolist (tree '(nil t))
    (dolist (keys '(("d d d") ("d" "d" "d") ("C-u 3 d 2 d d") ("C-SPC <down> <up> d d d") ("k d k s a")))
      (romacs-mail-seen-tests--eight tree
        (let* ((all (mapcar (lambda (row) (string-remove-suffix "@example.org" (romacs-mail-message-id row)))
                            (save-excursion
                              (goto-char (romacs-list-rows--from))
                              (cl-loop until (eobp) collect (romacs-mail-point-name) do (forward-line)))))
               (gone (lambda () (sort (append (romacs-mail-identity-tests--tagged "deleted") (romacs-mail-identity-tests--tagged "spam")
                                              (romacs-mail-identity-tests--tagged "archived"))
                                      #'string<))))
          (should (= 8 (length all)))
          (dolist (some keys)
            (should-not (romacs-mail-place-tests--type some))
            (when (cdr keys)
              (let ((left (length (funcall gone))))
                (should (romacs-mail-e2e--wait
                         (lambda () (with-current-buffer buffer
                                      (romacs-list-rows--freshen t)
                                      (or tree (= (- 8 left) (length (romacs-list-shown-rows)))))))))))
          (should (equal (sort (take 3 (cdr all)) #'string<) (funcall gone)))
          (set-buffer buffer)
          (should (equal (nth 4 all) (romacs-mail-place-tests--here)))
          (when tree
            (should-not (romacs-mail-place-tests--type "<up>"))
            (should (equal (nth 3 all) (romacs-mail-place-tests--here)))))))))

(ert-deftest romacs-mail-seen-the-last-row-is-stayed-on ()
  (dolist (tree '(nil t))
    (romacs-mail-seen-tests--eight tree
      (should-not (romacs-mail-place-tests--type "M->"))
      (let ((last (romacs-mail-place-tests--here)))
        (should last)
        (should-not (romacs-mail-place-tests--type "d"))
        (should (equal last (romacs-mail-place-tests--here)))
        (should (equal (list last) (romacs-mail-identity-tests--tagged "deleted")))
        (unless tree
          (romacs-mail-place-tests--drawn (lambda () (= 7 (length (romacs-list-shown-rows)))))
          (should (string-search "another mail" (or (romacs-mail-place-tests--type "d") "nothing said")))
          (should (equal (list last) (romacs-mail-identity-tests--tagged "deleted"))))))))

(ert-deftest romacs-mail-seen-a-thread-s-message-is-stayed-on ()
  "It shows its messages deleted: none leaves."
  (romacs-mail-place-tests--with-view 'thread
    (delete-other-windows)
    (switch-to-buffer buffer)
    (romacs-mail-place-tests--go one)
    (should-not (romacs-mail-place-tests--type "d"))
    (should (equal one (romacs-mail-place-tests--here)))
    (should-not (romacs-mail-place-tests--type "d"))
    (should (equal (list one) (romacs-mail-identity-tests--tagged "deleted")))))

(ert-deftest romacs-mail-seen-step-past-a-folded-message ()
  "Each folded header is a separate stop, even beside other folded headers."
  (romacs-mail-identity-tests--with
      (append romacs-mail-identity-tests--mine
              '(("102" "third" "Re: Plans" "In-Reply-To: <reply@example.org>")
                ("103" "last" "Re: Plans" "In-Reply-To: <third@example.org>")))
    (let ((viewer (romacs-mail-identity-tests--open "subject:plans")))
      (romacs-mail-place-tests--go "reply")
      (pcase-dolist (`(,key ,mail) '(("n" "third") ("p" "reply") ("a" "third") ("x" "last")))
        (should-not (romacs-mail-place-tests--type key))
        (should (equal mail (romacs-mail-place-tests--here))))
      (should (equal '("reply" "third") (romacs-mail-identity-tests--tagged "archived")))
      (should-not (romacs-mail-place-tests--type "a"))
      (should (eq (window-buffer) viewer))
      (should (equal '("last" "reply" "third") (romacs-mail-identity-tests--tagged "archived")))
      (should-not (romacs-mail-place-tests--type "x"))
      (should-not (eq (window-buffer) viewer)))))

;;; Filters

(ert-deftest romacs-mail-seen-viewer-keeps-its-place-among-unread-replies ()
  "Step from the opened reply even after reading it hides its row."
  (romacs-mail-seen-tests--eight t
    (let ((names (mapcar #'romacs-mail-identity-tests--name '("m101" "m102" "m103" "m104"))))
      (romacs-mail-tag-named (romacs-mail-names-terms names) '("unread") nil))
    (should (romacs-mail-e2e--wait
             (lambda () (= 4 (seq-count #'romacs-mail-tree--unread-p romacs-mail-tree--rows)))))
    (romacs-mail-tree-filter "tag:unread")
    (romacs-mail-place-tests--go "m102")
    (pcase-dolist (`(,key ,mail) '(("RET" "m102") ("n" "m103") ("x" "m104") ("p" "m101")))
      (should-not (romacs-mail-place-tests--type key))
      (let ((id (romacs-mail-identity-tests--name mail)))
        (should (equal id (buffer-local-value 'romacs-mail-show--message-id (window-buffer))))
        (should (romacs-mail-e2e--wait
                 (lambda () (with-current-buffer buffer (not (gethash id romacs-mail-tree--index))))))))
    (should (equal '("m103") (romacs-mail-identity-tests--tagged "archived")))
    (should (zerop (length (buffer-local-value 'romacs-mail-tree--visible buffer))))
    (should-not (romacs-mail-place-tests--type "x"))
    (should (eq buffer (window-buffer)))
    (should (equal '("m101" "m103") (romacs-mail-identity-tests--tagged "archived")))))

(ert-deftest romacs-mail-seen-a-filter-that-failed-gives-no-leave ()
  "Its mail goes while the filter is asked, then the daemon does."
  (dolist (view '(tree list))
    (romacs-mail-place-tests--with-view view
      (delete-other-windows)
      (switch-to-buffer buffer)
      (romacs-mail-place-tests--go one)
      (romacs-mail-place-tests--cut view (lambda () (romacs-mail-seen-tests--remove root "100") (index nil)))
      (romacs-mail-place-tests--settled buffer 1)
      (romacs-mail-seen-tests--asks))))

(ert-deftest romacs-mail-seen-all-shown-is-not-the-query-before-a-filter ()
  "A filter is typed and all it is to show tagged before it has its answer."
  (romacs-mail-place-tests--with-view 'list
    (delete-other-windows)
    (switch-to-buffer buffer)
    (romacs-mail-place-tests--go two)
    (should-not (romacs-mail-place-tests--type "+ b l u e RET"))
    (romacs-mail-seen-tests--waits-tagged buffer "blue")
    (let ((said (romacs-mail-place-tests--type "t b l u e RET * + h e l d RET")))
      (should-not (romacs-mail-identity-tests--tagged "held"))
      (should (string-search "The filter has no answer" said)))
    (should (romacs-mail-e2e--wait (lambda () (with-current-buffer buffer (null (romacs-mail-search-state-asked romacs-mail-search--state))))))
    (should-not (romacs-mail-place-tests--type "* + h e l d RET"))
    (should (equal (list two) (romacs-mail-identity-tests--tagged "held")))))

(ert-deftest romacs-mail-seen-all-shown-is-what-showed-as-tags-were-read ()
  "A filter is answered while the prompt reads."
  (dolist (view '(list tree))
    (romacs-mail-place-tests--with-view view
      (delete-other-windows)
      (switch-to-buffer buffer)
      (romacs-mail-place-tests--go one)
      (let ((said nil)
            (romacs-mail-place-tests--do
             (lambda ()
               (with-current-buffer buffer
                 (if list (romacs-mail-search-filter "subject:two") (romacs-mail-tree-filter "tag:none"))
                 (should (romacs-mail-e2e--wait (lambda () (with-current-buffer buffer (or (not list) (null (romacs-mail-search-state-asked romacs-mail-search--state)))))))))))
        (setq said (romacs-mail-place-tests--type "* + h e l d <f8> RET"))
        (should-not (romacs-mail-identity-tests--tagged "held"))
        (should said)))))

;;; Threads

(ert-deftest romacs-mail-seen-threads-that-were-one-for-a-while-are-two ()
  "The mail seen was in the row of another's thread, and has its own again."
  (dolist (how '(removed rebuilt))
    (romacs-mail-identity-tests--with '(("100" "one" "One") ("115" "three" "Three" "In-Reply-To: <two@example.org>"))
      (let ((list (romacs-mail-identity-tests--search "*" 2)) (rows (lambda (n) (lambda () (romacs-list-rows-grow) (= n (length (romacs-list-shown-rows)))))))
        (delete-other-windows)
        (switch-to-buffer list)
        (romacs-mail-place-tests--go "three")
        (index '(("110" "two" "Two" "In-Reply-To: <one@example.org>")))
        (romacs-mail-place-tests--drawn (funcall rows 1))
        (if (eq how 'rebuilt) (rebuild '(("100" "one" "One") ("115" "three" "Three" "In-Reply-To: <two@example.org>")))
          (romacs-mail-seen-tests--remove root "110")
          (index nil))
        (romacs-mail-place-tests--drawn (funcall rows 2))
        (let ((here (progn (set-buffer list) (romacs-mail-place-tests--here))) (said (romacs-mail-place-tests--type "d")))
          (should (equal (if said nil '("three")) (romacs-mail-identity-tests--tagged "deleted")))
          (should (eq (null said) (equal here "three"))))))))

;;; Keys before the command

(ert-deftest romacs-mail-seen-copy-query ()
  "Quit copies nothing.  Query works directly and under Help's Copy menu."
  (romacs-mail-seen-tests--eight nil
    (let ((kill-ring '("untouched")) (interprogram-cut-function nil))
      (romacs-mail-place-tests--type "c C-g")
      (should-not (keymap-popup--popup-buffer))
      (should (equal kill-ring '("untouched")))
      (dolist (keys '("c q" "? c q"))
        (setq kill-ring nil)
        (should-not (romacs-mail-place-tests--type keys))
        (should (equal kill-ring '("tag:inbox")))))))

(ert-deftest romacs-mail-seen-a-key-before-the-command-sees-nothing ()
  "A menu or a count, typed ahead of a draw that puts another mail at point."
  (dolist (view romacs-mail-place-tests--views)
    (dolist (keys '("C-l k d" "C-l ? d" "C-l h d" "C-l C-u d" "C-l 3 d" "C-l c i"))
      (ert-info ((format "%s in a %s" keys view))
        (romacs-mail-place-tests--with-view view
          (delete-other-windows)
          (switch-to-buffer buffer)
          (romacs-mail-place-tests--go one)
          (letrec ((kill-ring nil) (first t)
                   (draw (lambda ()   ; Once the first command is over.
                           (when (and (not first) (eq this-command 'recenter-top-bottom))
                             (remove-hook 'post-command-hook draw)
                             (romacs-mail-place-tests--put (selected-window) two))
                           (setq first nil))))
            (add-hook 'post-command-hook draw 90)
            (unwind-protect (should (string-search "another mail" (or (romacs-mail-place-tests--type keys) "done")))
              (remove-hook 'post-command-hook draw)
              (keymap-popup-dismiss))
            (should-not kill-ring))
          (should-not (romacs-mail-identity-tests--tagged "deleted")))))))

(defun romacs-mail-seen-tests--under-menu (keys id)
  "Open the menu, have a draw put the mail ID at point, and type KEYS.
Return what a command refused with."
  (letrec ((draw (lambda ()
                   (when (equal (this-command-keys) "?")
                     (remove-hook 'post-command-hook draw)
                     (romacs-mail-place-tests--put (selected-window) id)))))
    (add-hook 'post-command-hook draw 90)
    (unwind-protect (romacs-mail-place-tests--type (concat "? " keys))
      (remove-hook 'post-command-hook draw)
      (keymap-popup-dismiss))))

(ert-deftest romacs-mail-seen-what-works-the-menu-sees-nothing ()
  "Paging or dismissing a menu does not confirm the mail a draw put at point."
  (dolist (view romacs-mail-place-tests--views)
    (dolist (keys '("C-v" "C-v M-v" "C-g"))
      (ert-info ((format "%s in a %s" keys view))
        (romacs-mail-place-tests--with-view view
          (delete-other-windows)
          (switch-to-buffer buffer)
          (romacs-mail-place-tests--go one)
          (should (string-search "another mail"
                                 (or (if (equal keys "C-g")
                                         (progn (romacs-mail-seen-tests--under-menu keys two)
                                                (romacs-mail-place-tests--type "d"))
                                       (romacs-mail-seen-tests--under-menu (concat keys " d") two))
                                     "deleted")))
          (should-not (romacs-mail-identity-tests--tagged "deleted")))))))

(defun romacs-mail-seen-tests--tags ()
  "All message tags after the daemon has processed pending requests."
  (romacs-mail-identity-tests--tagged "deleted") ; Wait for the daemon.
  (romacs-mail-identity-tests--rows "select message_id, tag from tags order by 1, 2"))

(ert-deftest romacs-mail-seen-the-menu-closes-a-view-as-its-key-does ()
  "Closing a view by either route leaves the same destination and all tags intact."
  (dolist (view romacs-mail-place-tests--views)
    (let ((left (mapcar (lambda (menu)
                          (romacs-mail-place-tests--with-view view
                            (delete-other-windows)
                            (switch-to-buffer buffer)
                            (romacs-mail-place-tests--go one)
                            (let ((before (romacs-mail-seen-tests--tags)))
                              (if menu (romacs-mail-seen-tests--under-menu "q" two)
                                (romacs-mail-place-tests--type "q"))
                              (should-not (eq (current-buffer) buffer))
                              (should (equal before (romacs-mail-seen-tests--tags))))
                            (list (buffer-name) (romacs-mail-place-tests--here))))
                        '(nil t))))
      (ert-info ((format "%s: %S" view left))
        (should (equal (car left) (cadr left)))))))

(ert-deftest romacs-mail-seen-quitting-a-thread-does-not-confirm-a-replacement ()
  "After q or ? q, d refuses the mail that took the old row in the list."
  (dolist (menu '(nil t))
    (romacs-mail-place-test--with-fast 'list nil
      (switch-to-buffer buffer)
      (romacs-mail-place-tests--go one)
      (let* ((origin (selected-window))
             (thread (romacs-mail-wire-test--open wire 'thread)))
        (switch-to-buffer buffer)
        (romacs-mail-place-tests--go one)
        (pop-to-buffer thread '(display-buffer-pop-up-window (inhibit-same-window . t)))
        (should-not (eq origin (selected-window)))
        (romacs-mail-place-tests--go "start")
        (lose one)
        (should (equal two (romacs-mail-place-tests--id origin)))
        (clear-rpcs)
        (let ((said (if menu (romacs-mail-seen-tests--under-menu "q d" "reply")
                      (romacs-mail-place-tests--put (selected-window) "reply")
                      (romacs-mail-place-tests--type "q d"))))
          (should (eq origin (selected-window)))
          (should-not (rpc-tagged "deleted"))
          (should (string-search "another mail" (or said ""))))))))

(ert-deftest romacs-mail-seen-a-thread-menu-leaves-with-the-thread ()
  "Even with persistent menus, a after ? q belongs to the buffer underneath."
  (romacs-mail-place-test--with-fast 'thread nil
    (let ((keymap-popup-persistent t))
      (with-temp-buffer
        (let ((origin (current-buffer)))
          (switch-to-buffer origin)
          (pop-to-buffer buffer '(display-buffer-pop-up-window (inhibit-same-window . t)))
          (unwind-protect
              (progn
                (should-not (romacs-mail-place-tests--type "? q a"))
                (should (eq origin (window-buffer)))
                (should (equal "a" (buffer-string)))
                (should-not (rpc-tagged "archived")))
            (keymap-popup-dismiss)))))))

(ert-deftest romacs-mail-seen-a-move-from-the-menu-is-seen ()
  "Also when the menu stays open after it."
  (dolist (tree '(nil t))
    (dolist (keymap-popup-persistent '(nil t))
      (romacs-mail-seen-tests--eight tree
        (should-not (romacs-mail-seen-tests--under-menu "C-n d" "m103"))
        (should (equal (list (if tree "m104" "m102")) (romacs-mail-identity-tests--tagged "deleted")))))))

(provide 'romacs-mail-seen-tests)
;;; romacs-mail-seen-tests.el ends here
