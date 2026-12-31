;;; romacs-mail-home-tests.el --- The home view follows the daemon -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; What the home view asks and shows as mail changes and the daemon comes
;; and goes, with the fake daemon of romacs-mail-test-support.el.

;;; Code:

(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-test-support))

(defvar romacs-complete-position)

(defun romacs-mail-home-tests--status (state)
  "A daemon's status with one account, in STATE."
  (romacs-agent-rpc-object
   "accounts" (vector (romacs-agent-rpc-object "name" "Work" "state" state "error" :null "last" 1764900300))
   "index" (romacs-agent-rpc-object "messages" 6 "threads" 3 "indexing" :null)))

(ert-deftest romacs-mail-home-percent-in-a-live-binding ()
  (with-temp-buffer
    (romacs-mail-home-mode)
    (use-local-map (copy-keymap (current-local-map)))
    (keymap-local-unset "s")
    (keymap-local-set "%" #'romacs-mail-search)
    (should (string-prefix-p " %% new search" (eval (cadar header-line-format))))))

(ert-deftest romacs-mail-home-menu-hint-fits-whole ()
  (romacs-mail-test-buffers--excursion
    (with-temp-buffer
      (romacs-mail-home-mode)
      (dolist (width '(5 6 7))
        (cl-letf (((symbol-function 'window-width) (lambda (&rest _) width)))
          (let ((hint (eval (cadar header-line-format))))
            (should (<= (string-width hint) width))
            (when (= width 7) (should (equal hint " ? keys")))))))))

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
  (romacs-mail-test-buffers--excursion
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
            (should-not (bright))))))))

(defmacro romacs-mail-home-tests--drawn (tags &rest body)
  "BODY in the home view, shown with TAGS, its account idle and the index
built.  What it asks for is in `asked', (METHOD . CALLBACK), newest first."
  (declare (indent 1) (debug t))
  `(romacs-mail-test-buffers--excursion
     (let* ((asked nil) (romacs-mail--tag-counts ,tags)
            (romacs-mail-saved-searches '((:name "Inbox" :query "tag:inbox") (:name "All" :query "*")))
            (romacs-mail--conn (romacs-mail--conn-make :status (romacs-mail-home-tests--status "idle"))))
       (ignore asked)
       (cl-letf (((symbol-function 'romacs-mail-view-request) (lambda (method _params callback &rest _) (push (cons method callback) asked))))
         (delete-other-windows)
         (switch-to-buffer (get-buffer-create romacs-mail-home-buffer-name))
         (romacs-mail-home-mode)
         (romacs-mail-home--draw)
         ,@body))))

(ert-deftest romacs-mail-home-refuses-a-session-in-use ()
  (romacs-mail-test-buffers--should-refuse (lambda (body) (romacs-mail-home-tests--drawn nil (funcall body)))))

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
  (romacs-mail-test-buffers--excursion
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
          (should (equal (get-text-property (window-start) 'romacs-page-item) '(tags "tag:tag24990"))))))))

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

(ert-deftest romacs-mail-home-shows-only-working-jumps ()
  "The modal jump key opens each advertised query.  RET still opens the rest."
  (romacs-mail-test-buffers--excursion
    (require 'romacs-evil-views)
    (romacs-mail-home-tests--drawn nil
      (let ((romacs-mail-saved-searches
             '((:name "Inbox" :query "tag:i" :key "i")
               (:name "Under" :query "tag:u" :key "i u")
               (:name "First" :query "tag:f" :key "a")
               (:name "Last" :query "tag:l" :key "a")
               (:name "One" :query "tag:1" :key "1 1")
               (:name "Two" :query "tag:2" :key "1 C-v")
               (:name "Long" :query "tag:3" :key "2 1")
               (:name "Short" :query "tag:4" :key "2")
               (:name "Page" :query "tag:p" :key "ESC v")
               (:name "Quit" :query "tag:q" :key "C-g")
               (:name "Missing" :query "tag:m" :key "<nil>")
               (:name "Wildcard" :query "tag:w" :key "<t>")
               (:name "Prefix" :query "tag:b" :key "C-u x")))
            (keymap-popup-backend #'keymap-popup-backend-side-window)
            (case-fold-search nil) opened)
        (use-local-map (make-composed-keymap romacs-evil-views-mail-home-map (current-local-map)))
        (romacs-mail-home--draw)
        (cl-letf (((symbol-function 'romacs-mail-search) (lambda (query) (setq opened query))))
          (dolist (entry romacs-mail-saved-searches)
            (goto-char (point-min))
            (re-search-forward (concat "^" (plist-get entry :name) " +"))
            (setq opened nil)
            (if (member (plist-get entry :name) '("Inbox" "Last" "One" "Two" "Short"))
                (let ((keys (concat "J " (plist-get entry :key))))
                  (should (looking-at (regexp-quote keys)))
                  (execute-kbd-macro (kbd keys)))
              (ert-info ((plist-get entry :key)) (should-not (looking-at "[jJ] ")))
              (execute-kbd-macro (kbd "RET")))
            (should (equal opened (plist-get entry :query)))))))))

(ert-deftest romacs-mail-home-jump-quit-unless-bound ()
  (romacs-mail-home-tests--drawn nil
    (let ((romacs-mail-saved-searches '((:name "Today" :query "date:today" :key "t")
                                        (:name "Wildcard" :query "wild" :key "<t>")
                                        (:name "Reserved" :query "bad" :key "C-g")))
          (keymap-popup-backend #'keymap-popup-backend-side-window) opened)
      (cl-letf (((symbol-function 'romacs-mail-search) (lambda (query) (setq opened query))))
        (condition-case nil (execute-kbd-macro (kbd "j C-g")) (quit nil))
        (should-not (keymap-popup--popup-buffer))
        (should-not opened)
        (execute-kbd-macro (kbd "j q"))
        (should-not (keymap-popup--popup-buffer))
        (should-not opened)
        (execute-kbd-macro (kbd "j t"))
        (should (equal opened "date:today"))
        (push '(:name "Queue" :query "tag:q" :key "q u") romacs-mail-saved-searches)
        (execute-kbd-macro (kbd "j q u"))
        (should (equal opened "tag:q"))))))

(ert-deftest romacs-mail-home-save-rejects-unusable-jumps ()
  "Even from Lisp, neither take another query's key nor save one that cannot run."
  (romacs-mail-test-buffers--excursion
    (require 'romacs-option)
    (let ((romacs-mail-saved-searches '((:name "Inbox" :query "tag:i" :key "i")
                                        (:name "One" :query "tag:1" :key "1 1")))
          saved)
      (cl-letf (((symbol-function 'romacs-option-save) (lambda (_ value) (setq saved value))))
        (dolist (key '("ab" "i" "i u" "1" "C-g" "C-u" "C-v x" "M-v" "ESC v" "<keymap-popup>"
                       "<nil>" "<t>" "1 <t>"))
          (should-error (romacs-mail-search-save "Two" key "tag:2") :type 'user-error)
          (should-not saved))
        (romacs-mail-search-save "Two" "1 2" "tag:2")
        (should (equal (car (last saved)) '(:name "Two" :query "tag:2" :key "1 2")))))))

(ert-deftest romacs-mail-home-counts-the-first-search-that-is-saved ()
  "By the commands of its keys.  Home was drawn without any."
  (romacs-mail-test-buffers--excursion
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
                (should (romacs-mail-tests--wait (lambda () (and (fboundp 'romacs-mail-search--query) (equal (romacs-mail-search--query) "tag:inbox")))))
                (cl-letf (((symbol-function 'read-string) (lambda (&rest _) (pop answers))))
                  (press "S"))
                (press "q")
                (should (eq (window-buffer) home))
                (set-buffer home)
                (press "g")
                (should (romacs-mail-tests--wait
                         (lambda () (equal (alist-get 'saved (romacs-page-items)) '((:name "Trips" :query "tag:inbox" :key "t") "Trips" "2")))))))))))))

;; Defect: the list takes the page's place before there is an answer, or by one
;; that is late, with nothing typed any more; or the field is gone from it, or the
;; page comes back elsewhere, or with the search's keys.
(ert-deftest romacs-mail-home-is-searched-in-its-field ()
  "By its keys: typed over the page, then over what is found, and back.  The
page stays until something is, and the cursor is after a query had again."
  (let ((held nil) (seen nil) (romacs-mail-find-live-delay 0) (romacs-mail-query-history '("from:ann tea")))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (if (equal method "search") (progn (push id held) nil) (romacs-mail-tests--default-handler method params id)))
      (save-window-excursion
        (delete-other-windows)
        (romacs-mail)
        (execute-kbd-macro (kbd "n n"))
        (let ((window (selected-window)) (home (current-buffer)) (selected (romacs-page-selected-name)))
          (cl-flet* ((shown () (with-current-buffer (window-buffer window)
                                 (list (if (eq (current-buffer) home) 'home (if (eq (get-text-property (point-min) 'romacs-list-rows-side) 'head) 'list-in-field 'list))
                                       (and (string-search "cancel" (or (with-selected-window window (romacs-ui-field-keys nil)) "")) t))))
                     (look () (interactive) (push (shown) seen))
                     (answer () (interactive)
                             (romacs-mail-tests--wait (lambda () held))
                             (let ((reply (romacs-mail-tests--default-handler "search" (romacs-agent-rpc-object "query" "*") (pop held))))
                               ;; <f8> answers without their number.
                               (pcase last-command-event
                                 ('f6 (puthash "total" 3 (gethash "result" reply)))
                                 ('f7 (puthash "total" 0 (gethash "result" reply)))
                                 ('f9 (puthash "where" "1 = 0" (gethash "result" reply))))
                               (romacs-agent-rpc-send fake-peer reply))
                             (romacs-mail-tests--wait #'ignore 0.2)
                             (push (shown) seen)))
            (minibuffer-with-setup-hook
                (lambda () (local-set-key [f5] #'look) (local-set-key [f6] #'answer) (local-set-key [f7] #'answer)
                  (local-set-key [f8] #'answer) (local-set-key [f9] #'answer))
              (condition-case nil (execute-kbd-macro (kbd "s <f5> x <f7> y <f6> z <f7> C-a C-k <f5> y <f5> DEL <f6> z <f6> C-a C-k t <f9> C-a C-k * <f8> C-g")) (quit nil)))
            (should (equal (nreverse seen) '((home t) (home t) (list-in-field t) (list-in-field t) (home t) (home t) (home t) (list-in-field t) (home t) (list-in-field t))))
            (should (equal (minibuffer-with-setup-hook (lambda () (local-set-key [f5] (lambda () (interactive) (push (list (minibuffer-contents) (eobp)) seen))))
                             (condition-case nil (execute-kbd-macro (kbd "s M-p <f5> C-g")) (quit nil))
                             (car seen))
                           '("from:ann tea" t)))
            (should (equal (shown) '(home nil)))
            (should (equal (with-selected-window window (romacs-page-selected-name)) selected))
            (should-not (get-buffer "*romacs-mail-search*"))))))))

;; Red when RET asks again for a list that shows all it found: the rows of `*' and
;; a tag are read where the index keeps them, however many there are.
(ert-deftest romacs-mail-home-a-list-read-where-it-is-kept-is-whole ()
  (let ((romacs-mail-find-live-delay 0) (romacs-mail-query-history nil))
    (romacs-mail-tests--with-daemon
        (lambda (method params id)
          (let ((reply (romacs-mail-tests--default-handler method params id)))
            (when (equal method "search") (puthash "total" 900 (gethash "result" reply)))
            reply))
      (save-window-excursion
        (delete-other-windows)
        (romacs-mail)
        (cl-flet ((state () (buffer-local-value 'romacs-mail-search--state (get-buffer "*romacs-mail-search*"))))
          (minibuffer-with-setup-hook
              (lambda ()
                (local-set-key [f5] (lambda () (interactive)
                                      (romacs-mail-tests--wait (lambda () (and (get-buffer "*romacs-mail-search*") (romacs-mail-search-state-settled-p (state))))))))
            (execute-kbd-macro (kbd "s * <f5> RET"))))
        (should (equal (buffer-name) "*romacs-mail-search: **"))
        (should (equal (romacs-mail-search-state-says romacs-mail-search--state) "900 threads"))
        (should-not (romacs-mail-search-state-asked romacs-mail-search--state))))))

(defun romacs-mail-home-tests--show (buffer)
  "Show BUFFER in the selected window, as redisplay notices it."
  (set-window-buffer (selected-window) buffer)
  (romacs--run-window-change-functions))

;; Red when what the user showed there is replaced, or a list, a hold or a
;; reading outlives a search whose window or list went its own way.
(ert-deftest romacs-mail-home-a-search-ends-whole-whatever-became-of-its-window ()
  (romacs-mail-home-tests--with-search
    (cl-flet ((ended (buffer) (should (equal (cons (window-buffer window) (left)) (list buffer nil nil nil)))
                     (set-window-dedicated-p window nil)
                     (set-window-buffer window home)))
      ;; It shows another buffer, before threads are found and after.
      (search "s <f6> x <f5> C-g" (lambda () (set-window-buffer window "*Messages*")))
      (ended (get-buffer "*Messages*"))
      (search "s x <f5> <f6> y <f5> C-g" (lambda () (set-window-buffer window "*Messages*")))
      (ended (get-buffer "*Messages*"))
      ;; It may show no other, from the start or since the list shows.
      (set-window-dedicated-p window t)
      (search "s x <f5> <f6> C-g" (lambda () (should (eq (window-buffer window) home))))
      (ended home)
      (search "s x <f5> <f6> C-g" (lambda () (should (eq (window-buffer window) (preview))) (set-window-dedicated-p window t)))
      (should (window-dedicated-p window))
      (ended home)
      (search "s x <f5> <f6> C-g" (lambda () (kill-buffer (preview))))
      (ended home)
      (search "s x <f5> <f6> RET" (lambda () (kill-buffer (preview))))
      (ended (get-buffer "*romacs-mail-search: x*")))))

;; Red when Home comes back on the tag that was put before the selected one.
(ert-deftest romacs-mail-home-a-search-leaves-its-item-selected ()
  (romacs-mail-home-tests--with-search
    (setq romacs-mail--tag-counts (append (cl-loop for i below 290 collect (cons (format "item-%03d" i) 1)) '(("work" . 1))))
    (romacs-mail-home--draw)
    (romacs-page-goto 'tags "tag:work")
    (set-window-start window (point))
    (search "s x <f5> <f6> C-g"
            (lambda ()
              (with-current-buffer home
                (setq romacs-mail--tag-counts '(("mid" . 1) ("urgent" . 1) ("work" . 2)))
                (romacs-mail-home--draw))))
    (romacs--run-window-change-functions)
    (should (string-search "urgent" (buffer-string)))
    (should (equal (romacs-page-selected-name window) '(tags "tag:work")))))

;; Red when a search asks how the page it is made from is saved, and that is
;; not: nothing is asked, as from the startup page.
(ert-deftest romacs-mail-home-a-page-saved-by-nothing-is-searched-from ()
  (romacs-mail-home-tests--with-search
    (with-temp-buffer
      (use-local-map (define-keymap "s" #'romacs-mail-search))
      (romacs-page-mode)
      (romacs-page-show (list (romacs-page-section 'start "Start" 'rows (list (romacs-page-item 'a "One") (romacs-page-item 'b "Two")))))
      (switch-to-buffer (current-buffer))
      (romacs-page-goto 'start 'b)
      (let ((shown nil) (page (current-buffer)))
        (search "s x <f5> <f6> C-g" (lambda () (push (window-buffer window) shown) (push (preview) shown)))
        (should (and (car shown) (eq (car shown) (cadr shown))))
        (should (equal (list (window-buffer window) (preview) (romacs-page-selected-name window)) (list page nil '(start b))))))))

;; Red when what is typed over a zoomed page, or the list under it, is of
;; another size: the note is cut, or the field moves with the header line.
(ert-deftest romacs-mail-home-a-search-is-as-large-as-its-page ()
  (romacs-mail-home-tests--with-search
    (let ((seen nil))
      (cl-flet ((look () (romacs-mail-find-status "3 threads")
                      (push (list (romacs-ui-zoom)
                                  (pcase (and romacs-ui-field--note (get-text-property 1 'display (overlay-get romacs-ui-field--note 'after-string)))
                                    (`(space :align-to (- right (,_ . ,unit) . ,_)) unit))
                                  (with-current-buffer (preview) (romacs-ui-zoom)))
                            seen)))
        (search "s x <f5> <f6> C-g" #'look)
        (text-scale-set 2)
        (search "s x <f5> <f6> C-g" #'look))
      (should (equal (nreverse seen) `((0 1 0) (2 (,(default-font-width)) 2)))))))

;; Red when the list has another size once its search is typed: that of one of
;; the query that was there, or none as RET came before the answer.
(ert-deftest romacs-mail-home-a-search-stays-as-large-once-typed ()
  (romacs-mail-home-tests--with-search
    (let ((sizes nil))
      (pcase-dolist (`(,zoom . ,keys) '((0 . "s x <f5> RET") (2 . "s x <f5> RET") (0 . "s x <f5> RET") (2 . "s x <f5> y RET")))
        (with-current-buffer home (text-scale-set zoom))
        (search keys)
        (push (with-current-buffer (window-buffer window) (cons (buffer-name) (romacs-ui-zoom))) sizes)
        (set-window-buffer window home)
        (set-buffer home))
      (should (equal (nreverse sizes) '(("*romacs-mail-search: x*" . 0) ("*romacs-mail-search: x*" . 2)
                                        ("*romacs-mail-search: x*" . 0) ("*romacs-mail-search: xy*" . 2)))))))

;; Red when the page gets another size, as by the wheel over it, and what is
;; typed there stays small, where the field was.
(ert-deftest romacs-mail-home-a-search-follows-the-size-of-its-page ()
  (romacs-mail-home-tests--with-search
    (let ((place nil))
      (search "s x <f5> <f6> <f6> C-g"
              (lambda ()
                (setq place romacs-complete-position)
                (with-current-buffer (window-buffer window) (text-scale-set 2)))
              (lambda ()
                (should (romacs-mail-tests--wait (lambda () (= (romacs-ui-zoom) 2))))
                (should (functionp romacs-complete-position))
                (should-not (eq romacs-complete-position place))))
      (should place)
      (should-not (default-value 'text-scale-mode-hook)))))

;; Red when the list under the field is narrowed by a filter while that says
;; what it was found by.
(ert-deftest romacs-mail-home-a-list-still-typed-takes-no-filter ()
  (romacs-mail-home-tests--with-search
    (let ((seen nil))
      (cl-flet ((filter (command) (lambda ()
                                    (with-selected-window window
                                      (should-error (call-interactively command) :type 'user-error)
                                      (push (romacs-mail-search-state-query romacs-mail-search--state) seen)))))
        (search "s x <f5> <f6> <f6> <f6> RET" (filter #'romacs-mail-search-filter)
                (lambda () (with-selected-window window (should-error (romacs-mail-search-filter-by-tag "work") :type 'user-error)))
                (filter #'romacs-mail-search-filter)))
      (should (equal seen '("x" "x")))
      ;; Once it is typed it does.
      (with-current-buffer (window-buffer window)
        (romacs-mail-search-filter-by-tag "work")
        (should (romacs-mail-search-filtered-p))))))

;; Red when a search in a second window ends the first one's too: its keys, what
;; it is saved by, or that its field is typed in.
(ert-deftest romacs-mail-home-a-search-within-another-leaves-that-one ()
  (romacs-mail-home-tests--with-search
    (let ((two (split-window)) (seen nil))
      (cl-flet ((look () (push (with-current-buffer home
                                 (list (romacs-ui-field-typed-p window) (romacs-ui-field-typed-p two) (and romacs-desktop-view--held t)
                                       (and (with-selected-window window (romacs-ui-field-keys nil)) t)))
                               seen)))
        (dolist (end '("C-g" "RET"))
          (set-window-buffer two home)
          (search "s <f6> <f6> <f6> C-g" #'look
                  (lambda ()
                    (with-selected-window two
                      (search (concat "s <f6> x <f5> " end) #'look)))
                  #'look)
          (should (equal (nreverse seen) '((t nil t t) (t t t nil) (t nil t t))))
          (setq seen nil)
          (should (equal (left) '(nil nil nil))))))))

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
