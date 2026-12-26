;;; romacs-mail-home-tests.el --- The home view follows the daemon -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; What the home view asks and shows as mail changes and the daemon comes
;; and goes, with the fake daemon of romacs-mail-tests.el.

;;; Code:

(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-tests))

(defun romacs-mail-home-tests--status (state)
  "A daemon's status with one account, in STATE."
  (romacs-agent-rpc-object
   "accounts" (vector (romacs-agent-rpc-object "name" "Work" "state" state "error" :null "last" 1764900300))
   "index" (romacs-agent-rpc-object "messages" 6 "threads" 3 "indexing" :null)))

(ert-deftest romacs-mail-home-shows-no-sync-of-a-daemon-that-left ()
  (romacs-mail-tests--with-daemon
      (lambda (method params id)
        (if (equal method "status") (romacs-agent-rpc-result id (romacs-mail-home-tests--status "syncing"))
          (romacs-mail-tests--default-handler method params id)))
    (save-window-excursion
      (romacs-mail)
      (should (romacs-mail-tests--wait (lambda () (string-search "syncing" (buffer-string)))))
      (should (text-property-not-all (point-min) (point-max) 'romacs-film nil))
      (romacs-agent-rpc-close fake-peer)
      (should (romacs-mail-tests--wait (lambda () romacs-mail--reconnect-timer)))
      (should-not (romacs-mail-syncing-p))
      (should-not (string-search "syncing" (buffer-string)))
      (should-not (text-property-not-all (point-min) (point-max) 'romacs-film nil))
      (should (string-search "connecting" (buffer-string))))))

(ert-deftest romacs-mail-home-progress-brightens-its-mark-alone ()
  "What is heard of the index or a sync shows on that mark for a moment, and
leaves the rest of its line, the other marks and what follows as they are."
  (let* ((romacs-working--heard nil) (romacs-working--news-time 0)
         (status (lambda (done)
                   (romacs-agent-rpc-object
                    "accounts" (vconcat (mapcar (lambda (name) (romacs-agent-rpc-object "name" name "state" "syncing" "error" :null "last" 1764900300))
                                                '("Work" "Home")))
                    "index" (romacs-agent-rpc-object "indexing" (romacs-agent-rpc-object "done" done "total" 200)))))
         (romacs-mail--conn (romacs-mail--conn-make :status (funcall status 50))))
    (cl-letf (((symbol-function 'romacs-animate-motion-p) #'always) ((symbol-function 'romacs-animate-seen-p) #'always)
              ((symbol-function 'run-at-time) #'ignore))
      (with-temp-buffer
        (romacs-mail-home-mode)
        (romacs-mail-home--draw)
        (cl-flet ((bright () (cl-loop for at = (text-property-any (point-min) (point-max) 'face 'romacs-working-news)
                                      then (text-property-any end (point-max) 'face 'romacs-working-news)
                                      while at for end = (next-single-property-change at 'face)
                                      collect (list (cadr (get-text-property at 'romacs-page-item)) (- end at)))))
          (let ((before (buffer-string)))
            (romacs-page-heard 'accounts "Home")
            (should (equal (bright) '(("Home" 4))))
            (romacs-working--unhear)
            (should (equal-including-properties (buffer-string) before)))
          (setf (romacs-mail--conn-status romacs-mail--conn) (funcall status 60))
          (romacs-mail-home--update-status)
          (should (equal (bright) '((summary 4) ("Work" 4) ("Home" 4))))
          (romacs-working--unhear)
          (should-not romacs-working--heard)
          (should-not (bright)))))))

(defmacro romacs-mail-home-tests--drawn (tags &rest body)
  "BODY in the home view, shown with TAGS, its account idle and the index
built.  What it asks for is in `asked', (METHOD . CALLBACK), newest first."
  (declare (indent 1) (debug t))
  `(let* ((asked nil) (romacs-mail--tag-counts ,tags)
          (romacs-mail-saved-searches '((:name "Inbox" :query "tag:inbox") (:name "All" :query "*")))
          (romacs-mail--conn (romacs-mail--conn-make :status (romacs-mail-home-tests--status "idle"))))
     (ignore asked)
     (cl-letf (((symbol-function 'romacs-mail-view-request) (lambda (method _params callback &rest _) (push (cons method callback) asked))))
       (save-window-excursion
         (delete-other-windows)
         (unwind-protect
             (progn (switch-to-buffer (get-buffer-create romacs-mail-home-buffer-name))
                    (romacs-mail-home-mode)
                    (romacs-mail-home--draw)
                    ,@body)
           (kill-buffer romacs-mail-home-buffer-name))))))

(defun romacs-mail-home-tests--says (status)
  "Have the daemon say STATUS."
  (setf (romacs-mail--conn-status romacs-mail--conn) status)
  (romacs-mail-home--on-status status))

(ert-deftest romacs-mail-home-counts-wait-for-the-index ()
  "While it is built no count shows, nor is one asked for.  Once it is, each
is asked for once; and not when the daemon left in the meantime."
  (let ((indexing (romacs-agent-rpc-object "index" (romacs-agent-rpc-object "indexing" (romacs-agent-rpc-object "done" 1 "total" 9))))
        (built (romacs-mail-home-tests--status "idle")))
    (romacs-mail-home-tests--drawn '(("inbox" . 0))
      (cl-flet* ((notes (of) (cl-loop for (key _id _text note) in (romacs-page-items) when (eq key of) collect note))
                 (counts () (notes 'saved))
                 (tags () (cl-loop for (key _id text) in (romacs-page-items) when (eq key 'tags) collect text)))
        (puthash "*" 12 romacs-mail-home--counts)
        (puthash "tag:inbox" 0 romacs-mail-home--counts)
        (romacs-mail-home--draw)
        (should (equal (list (counts) (tags)) '(("0" "12") ("No tags"))))
        ;; Mail that waits stands out from none.
        (should (equal (mapcar (lambda (query)
                                 (let ((at (romacs-page--find (romacs-mail-home--name query))))
                                   (get-text-property (text-property-any at (romacs-page--end at) 'romacs-page-part 'note) 'face)))
                               '("tag:inbox" "*"))
                       '(romacs-ui-muted bold)))
        (romacs-mail-home-tests--says indexing)
        (should (equal (list (counts) (tags)) '(("–" "–") ("…"))))
        (romacs-mail-home--fetch-counts)
        (should-not asked)
        (romacs-mail-home-tests--says nil)
        (should-not asked)
        (should (equal (tags) '("…")))
        (romacs-mail-home-tests--says indexing)
        (romacs-mail-home-tests--says built)
        (should (equal (mapcar #'car asked) '("count" "count")))
        (should (equal (counts) '("0" "12")))
        (romacs-mail-home-tests--says built)
        (should (= (length asked) 2))
        ;; Those of the tags wait too, which are known from before.
        (setq romacs-mail--tag-counts '(("inbox" . 4) ("work" . 12)))
        (romacs-mail-home--on-tags)
        (should (equal (notes 'tags) '("4" "12")))
        (romacs-mail-home-tests--says indexing)
        (should (equal (list (tags) (notes 'tags)) '(("inbox" "work") ("–" " –"))))
        ;; A quit as they come back leaves it to the next status.
        (let ((stops (lambda (&rest _) (when (eq (get-text-property (point) 'romacs-page-section) 'saved) (signal 'quit nil)))))
          (add-hook 'after-change-functions stops nil t)
          (should (eq 'quit (condition-case nil (romacs-mail-home-tests--says built) (quit 'quit))))
          (remove-hook 'after-change-functions stops t))
        (should (equal (counts) '("–" "–")))
        (romacs-mail-home-tests--says built)
        (should (equal (list (counts) (notes 'tags)) '(("0" "12") ("4" "12"))))
        (should (= (length asked) 4))
        ;; One as they go, too, though the next says what was so before.
        (let ((stops (lambda (&rest _) (when (eq (get-text-property (point) 'romacs-page-section) 'tags) (signal 'quit nil)))))
          (add-hook 'after-change-functions stops nil t)
          (should (eq 'quit (condition-case nil (romacs-mail-home-tests--says indexing) (quit 'quit))))
          (remove-hook 'after-change-functions stops t))
        (should (equal (list (counts) (notes 'tags)) '(("–" "–") ("4" "12"))))
        (romacs-mail-home-tests--says built)
        (should (equal (list (counts) (notes 'tags)) '(("0" "12") ("4" "12"))))
        (should (= (length asked) 6))))))

(ert-deftest romacs-mail-home-says-why-it-has-no-status-until-one-comes ()
  "The daemon leaves as its status is waited for.  That there are no accounts
is said once it is known, too."
  (let ((answers nil))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (if (equal method "status") (and answers (romacs-agent-rpc-result id (romacs-agent-rpc-object "accounts" [] "index" (romacs-agent-rpc-object "messages" 6 "threads" 3 "indexing" :null))))
            (romacs-mail-tests--default-handler method params id)))
      (setq romacs-mail-accounts nil)
      (save-window-excursion
        (romacs-mail)
        (should (romacs-mail-tests--wait (lambda () (assoc "status" fake-requests))))
        (cl-flet ((says (key id) (nth 2 (seq-find (lambda (item) (equal (take 2 item) (list key id))) (romacs-page-items)))))
          (should (equal (says 'accounts '(empty)) "…"))
          (romacs-agent-rpc-close fake-peer)
          (should (romacs-mail-tests--wait (lambda () romacs-mail--reconnect-timer)))
          (should (string-prefix-p "unavailable: " (says 'search 'summary)))
          (romacs-mail-home--draw)
          (should (string-prefix-p "unavailable: " (says 'search 'summary)))
          (setq answers t)
          (should (romacs-mail-tests--wait (lambda () (equal (says 'search 'summary) "3 threads · 6 messages")) 10))
          (should (string-prefix-p "No accounts" (says 'accounts '(empty)))))))))

(ert-deftest romacs-mail-home-is-the-same-text-in-any-window ()
  (let ((tags (cl-loop for n from 1 to 60 collect (cons (format "garden/%d" n) n))))
    (romacs-mail-home-tests--drawn (cons '("lists" . 12500) (cons '("empty" . 0) tags))
      (let ((whole (buffer-string)))
        (split-window-right 24)
        (let ((inhibit-read-only t)) (erase-buffer))
        (romacs-mail-home--draw)
        (should (equal-including-properties whole (buffer-string))))
      (should (member '(tags "tag:lists" "lists" "12k") (romacs-page-items)))
      (should-not (romacs-page--find '(tags "tag:empty"))))))

(ert-deftest romacs-mail-home-tags-stay-in-their-lines-while-indexing ()
  "A dash is as wide as the count it stands for, but has more bytes."
  (let ((indexing (romacs-agent-rpc-object "index" (romacs-agent-rpc-object "indexing" (romacs-agent-rpc-object "done" 1 "total" 9)))))
    (dolist (count '(3 412 2210))
      (romacs-mail-home-tests--drawn (cl-loop for n from 1 to 200 collect (cons (format "%054d" n) count))
        (cl-flet ((widths () (mapcar #'string-width (split-string (buffer-string) "\n"))))
          (let ((before (nthcdr 5 (widths))))
            (should (> (length before) 6))
            (romacs-mail-home-tests--says indexing)
            (should (string-search "–" (buffer-string)))
            (should (equal (seq-filter (lambda (width) (> width 1000)) (widths)) (seq-filter (lambda (width) (> width 1000)) before)))))))))

(ert-deftest romacs-mail-home-windows-keep-their-items ()
  "A count, the tags and a whole new page leave each window on its own search
or tag; one on a tag that a saved search asks for too stays on the tag."
  (romacs-mail-home-tests--drawn (list (cons "inbox" 4) (cons "work" 2))
    (let ((there (split-window)))
      (dolist (tag '("tag:work" "tag:inbox"))
        (set-window-point there (romacs-page--find (list 'tags tag)))
        (dolist (redraw (list (lambda () (puthash "tag:inbox" 12345 romacs-mail-home--counts) (romacs-page-replace (romacs-mail-home--searches)))
                              (lambda () (push (cons (concat "added" tag) 7) romacs-mail--tag-counts) (romacs-mail-home--on-tags))
                              (lambda () (romacs-mail-home-tests--says (romacs-mail-home-tests--status "syncing")))
                              #'romacs-mail-home--draw))
          (funcall redraw)
          (should (equal (romacs-page-selected-name) (romacs-mail-home--name "tag:inbox")))
          (should (equal (romacs-page-selected-name there) (list 'tags tag))))))))

(ert-deftest romacs-mail-home-a-count-writes-itself-alone ()
  "However many tags there are: none is drawn again for a count or an account."
  (let ((drawn 0) (written nil) (face (symbol-function 'romacs-mail-tag-face)))
    (cl-letf (((symbol-function 'romacs-mail-tag-face) (lambda (tag) (cl-incf drawn) (funcall face tag))))
      (romacs-mail-home-tests--drawn (cl-loop for n from 1 to 25000 collect (cons (format "tag%05d" n) 3))
        (should (= drawn 25000))
        (setq drawn 0)
        (romacs-page-goto 'tags "tag:tag25000")
        (set-window-start nil (romacs-page--find '(tags "tag:tag24990")) t)
        (add-hook 'after-change-functions (lambda (beg end _) (push (buffer-substring-no-properties beg end) written)) nil t)
        (romacs-mail-home--fetch-counts)
        ;; Of the first that was asked for.  Its name turns bold with it.
        (let ((heard (lambda (count) (funcall (cdar (last asked)) (romacs-agent-rpc-object "count" count) nil))))
          (funcall heard 17)
          (should (equal (delete "" written) '("Inbox · 17")))
          (setq written nil)
          (funcall heard 18)
          (should (equal (delete "" written) '("8"))))
        (setq written nil)
        ;; Nor is one looked at for what an account's sync is heard of.
        (let ((ends 0) (end (symbol-function 'romacs-page--end)))
          (cl-letf (((symbol-function 'romacs-page--end) (lambda (at) (cl-incf ends) (funcall end at))))
            (romacs-mail-home-tests--says (romacs-mail-home-tests--status "syncing")))
          (should (< 0 ends 200)))
        (should (= (length (delete "" written)) 1))
        (should (string-suffix-p "syncing" (car (delete "" written))))
        (should (zerop drawn))
        (should (equal (romacs-page-selected-name) '(tags "tag:tag25000")))
        (should (equal (get-text-property (window-start) 'romacs-page-item) '(tags "tag:tag24990")))))))

(ert-deftest romacs-mail-home-counts-take-the-last-answer-of-each-search ()
  "Two rounds are asked, and answered newest first."
  (let ((held nil) (romacs-mail-saved-searches '((:name "A" :query "tag:a") (:name "B" :query "tag:b"))))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (if (equal method "count") (progn (push (cons id (gethash "query" params)) held) nil)
            (romacs-mail-tests--default-handler method params id)))
      (save-window-excursion
        (romacs-mail)
        (should (romacs-mail-tests--wait (lambda () (= (length held) 2))))
        (romacs-mail-home-refresh)
        (should (romacs-mail-tests--wait (lambda () (= (length held) 4))))
        (let ((n 40))
          (pcase-dolist (`(,id . ,_) held)
            (romacs-agent-rpc-send fake-peer (romacs-agent-rpc-result id (romacs-agent-rpc-object "count" n)))
            (cl-decf n 10)))
        (should (romacs-mail-tests--wait (lambda () (not (romacs-mail-awaiting-p "count")))))
        (should (equal '(30 40) (mapcar (lambda (query) (gethash query romacs-mail-home--counts)) '("tag:a" "tag:b"))))))))

(ert-deftest romacs-mail-home-counts-the-first-search-that-is-saved ()
  "By the commands of its keys.  Home was drawn without any."
  (let ((romacs-mail-saved-searches nil))
    (cl-letf (((get 'romacs-mail-saved-searches 'saved-value) nil))
      (romacs-mail-tests--with-daemon #'romacs-mail-tests--default-handler
        (save-window-excursion
          (delete-other-windows)
          (romacs-mail)
          (let ((home (current-buffer)) (answers '("Trips" "t")))
            (cl-flet ((press (key) (call-interactively (key-binding (kbd key)))))
              (should (string-search "No saved searches: S in a search saves it" (buffer-string)))
              (cl-letf (((symbol-function 'romacs-mail-search-read) (lambda (&rest _) "tag:inbox")))
                (press "s"))
              (should (romacs-mail-tests--wait (lambda () (equal (bound-and-true-p romacs-mail-search--query) "tag:inbox"))))
              (cl-letf (((symbol-function 'read-string) (lambda (&rest _) (pop answers))))
                (press "S"))
              (press "q")
              (should (eq (window-buffer) home))
              (set-buffer home)
              (press "g")
              (should (romacs-mail-tests--wait
                       (lambda () (equal (alist-get 'saved (romacs-page-items)) '((:name "Trips" :query "tag:inbox" :key "t") "Trips" "2"))))))))))))

(defun romacs-mail-home-tests--show (buffer)
  "Show BUFFER in the selected window, as redisplay notices it."
  (set-window-buffer (selected-window) buffer)
  (romacs--run-window-change-functions))

(ert-deftest romacs-mail-home-asks-again-once-shown-or-after-a-burst ()
  "Mail that changes while the view is covered is counted when it shows, and
several changes at once are one round of counts and tags."
  (let ((romacs-mail-saved-searches '((:name "Inbox" :query "tag:inbox") (:name "All" :query "*")))
        (changed (romacs-agent-rpc-object "threads" [1])))
    (romacs-mail-tests--with-daemon #'romacs-mail-tests--default-handler
      (cl-flet ((asked () (list (cl-count "count" fake-requests :key #'car :test #'equal)
                                (cl-count "tags" fake-requests :key #'car :test #'equal)))
                (rest-a-while () (romacs-mail-tests--wait #'ignore 0.15)))
        (save-window-excursion
          (delete-other-windows)
          (romacs-mail)
          (romacs--run-window-change-functions)
          (should (romacs-mail-tests--wait (lambda () (equal (asked) '(2 1)))))
          (let ((home (current-buffer)))
            ;; Shown, a burst.
            (dotimes (_ 3) (run-hook-with-args 'romacs-mail-changed-functions changed))
            (rest-a-while)
            (should (equal (asked) '(4 2)))
            ;; Covered, nothing; shown again, one round.
            (romacs-mail-home-tests--show (get-buffer-create "*scratch*"))
            (dotimes (_ 2) (run-hook-with-args 'romacs-mail-changed-functions changed))
            (rest-a-while)
            (should (equal (asked) '(4 2)))
            (romacs-mail-home-tests--show home)
            (rest-a-while)
            (should (equal (asked) '(6 3)))
            ;; Nothing changed.
            (romacs-mail-home-tests--show (get-buffer "*scratch*"))
            (romacs-mail-home-tests--show home)
            (rest-a-while)
            (should (equal (asked) '(6 3)))
            ;; The command asks by itself, not twice.
            (romacs-mail-home-tests--show (get-buffer "*scratch*"))
            (run-hook-with-args 'romacs-mail-changed-functions changed)
            (romacs-mail)
            (romacs--run-window-change-functions)
            (rest-a-while)
            (should (equal (asked) '(8 4)))))))))

(provide 'romacs-mail-home-tests)
;;; romacs-mail-home-tests.el ends here
