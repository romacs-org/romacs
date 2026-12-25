;;; romacs-agent-board-store-tests.el --- The board lists from the index  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-test-state))
(require 'cl-lib)
(require 'romacs-agent-board)
(require 'romacs-agent-ui)

(defun romacs-agent-board-store-tests--row (id at &optional settled parent)
  "An unloaded session ID's store row, last active AT, SETTLED or not, of PARENT."
  (list id nil "claude" nil (concat "stored " id) nil "/p/stored/" parent "idle" at nil nil 0
        nil (and settled -1) nil 0 nil nil nil nil 0 nil))

(defmacro romacs-agent-board-store-tests--with (&rest body)
  "BODY with a shown board of three loaded sessions.
`stored' holds the index's rows; `unread' says it is not read yet, or as
a symbol what it is stale by; `asked' the windows asked for, `waited' the
waits for it, during which `during' is called once, `compared' the looks
views asked for, `known' the looks for new sessions, `drawn' row draws,
`listed' the transcripts a listing finds."
  (declare (indent 0))
  `(save-window-excursion
     (with-temp-buffer
       (let* ((romacs-agent-board--name (buffer-name))
              ;; Drawn at once: romacs-agent-board-order-tests.el paces bursts.
              (romacs-agent-board--draw-seconds 0)
              (romacs-agent-board-source romacs-agent-log-local)
              (romacs-agent-board-window-limit 64)
              (romacs-agent--sessions (make-hash-table :test #'equal))
              (romacs-agent--children (make-hash-table :test #'equal))
              (romacs-agent--summaries (make-hash-table :test #'equal))
              (romacs-agent-event-functions '(romacs-agent-board--listing-event))
              (romacs-agent-ui-changed-hook '(romacs-agent-board--local-refresh))
              (romacs-agent-history--listing nil)
              (stored nil) (unread nil) (asked nil) (waited 0) (compared 0) (during nil)
              (known 0) (new #'ignore) (drawn nil) (listed nil))
         (dotimes (i 3)
           (let ((session (romacs-agent--make :id (format "live%d" i) :title (format "live %d" i)
                                              :harness 'claude :provider "claude" :cwd "/p/live/"
                                              :state 'idle :last-time (+ 2e9 i))))
             (puthash (romacs-agent-id session) session romacs-agent--sessions)))
         (cl-labels ((unloaded () (seq-remove (lambda (row) (gethash (car row) romacs-agent--sessions)) stored)))
           (cl-letf (((symbol-function 'romacs-agent-board--now-p) #'always)
                     ((symbol-function 'romacs-agent-index-window)
                      (lambda (limit &optional group words)
                        (should romacs-agent-index-held)
                        (push (append (list limit group) words) asked)
                        (when (eq unread t) (signal 'romacs-agent-store-unread nil))
                        (let* ((parent (and (stringp (car words)) (string-prefix-p "parent:" (car words)) (substring (car words) 7)))
                               (rows (seq-filter
                                      (lambda (row)
                                        (and (equal (nth 7 row) parent) (eq (and (nth 14 row) 'settled) group)
                                             (or parent (seq-every-p (lambda (word)
                                                                       (if (consp word) (member (car word) row)
                                                                         (string-search (downcase word) (nth 4 row))))
                                                                     words))))
                                      (unloaded))))
                          (list :rows (if limit (seq-take rows limit) rows) :total (length rows) :stale unread
                                :more (if limit (max 0 (- (length rows) limit)) 0)))))
                     ((symbol-function 'romacs-agent-index-compare)
                      (lambda (&optional wait)
                        (if (not wait) (cl-incf compared)
                          (cl-incf waited)
                          (when during (funcall (prog1 during (setq during nil))))
                          (setq unread nil))))
                     ((symbol-function 'romacs-agent-history-list) (lambda () (setq romacs-agent-history--listing listed)))
                     ((symbol-function 'romacs-agent-index-named) #'ignore)
                     ((symbol-function 'romacs-agent-index-one) (lambda (id) (assoc id stored)))
                     ((symbol-function 'romacs-agent-know-sessions) (lambda () (cl-incf known) (funcall new))))
             (switch-to-buffer (current-buffer))
             (romacs-agent-board-mode)
             (let ((line romacs-list-line-function))
               (setq-local romacs-list-line-function
                           (lambda (row width) (push (plist-get row :id) drawn) (funcall line row width))))
             (unwind-protect (progn ,@body) (romacs-agent-board--know-stop))))))))

(defun romacs-agent-board-store-tests--ids ()
  "The threads shown, whatever headings they are under."
  (cl-loop for row in (romacs-list-shown-rows) unless (memq (plist-get row :kind) '(section fold)) collect (plist-get row :id)))

(defun romacs-agent-board-store-tests--after-paint ()
  "Run the board's pending look for new sessions as its idle timer would."
  (let ((timer romacs-agent-board--know-timer))
    (should (timerp timer))
    (cancel-timer timer)
    (apply (timer--function timer) (timer--args timer))))

(ert-deftest romacs-agent-board-store-paints-all-at-once-and-redraws-what-moved ()
  (romacs-agent-board-store-tests--with
    (setq stored (list (romacs-agent-board-store-tests--row "old" 1e9)))
    (romacs-agent-board--show)
    (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live1" "live0" "old")))
    (should (equal asked '((64 nil))))
    (should (and (= known 0) (= waited 0)))
    (romacs-agent-board-store-tests--after-paint)
    (should (= known 1))
    ;; A loaded session's event draws its row alone.
    (setf (romacs-agent-title (gethash "live1" romacs-agent--sessions)) "renamed")
    (romacs-agent--summary-stale "live1")
    (setq drawn nil)
    (run-hooks 'romacs-agent-ui-changed-hook)
    (should (equal drawn '("live1")))
    (romacs-agent-board-store-tests--after-paint)
    ;; Reopening keeps every row drawn.
    (setq drawn nil)
    (romacs-agent-board--show)
    (romacs-agent-board-store-tests--after-paint)
    (should (null drawn))))

(ert-deftest romacs-agent-board-store-paints-what-is-known-until-the-store-is-read ()
  (romacs-agent-board-store-tests--with
    (setq stored (list (romacs-agent-board-store-tests--row "old" 1e9)
                       (romacs-agent-board-store-tests--row "done" 9e8 t))
          unread t)
    (romacs-agent-board--show)
    (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live1" "live0")))
    ;; Batches meanwhile paint what is known and ask for one look more.
    (let ((timer romacs-agent-board--know-timer))
      (run-hooks 'romacs-agent-ui-changed-hook)
      (should (eq timer romacs-agent-board--know-timer)))
    (romacs-agent-board-store-tests--after-paint)
    (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live1" "live0" "old")))
    (should-not romacs-agent-board--know-timer)
    ;; The Settled view too.
    (setq unread t)
    (romacs-agent-board-toggle-settled)
    (should (equal (romacs-agent-board-store-tests--ids) nil))
    (should (string-search "Reading sessions" (buffer-string)))
    (romacs-agent-board-store-tests--after-paint)
    (should (equal (romacs-agent-board-store-tests--ids) '("done")))))

(ert-deftest romacs-agent-board-store-keeps-its-rows-while-the-store-is-read-again ()
  (romacs-agent-board-store-tests--with
    (setq stored (list (romacs-agent-board-store-tests--row "old" 1e9)
                       (romacs-agent-board-store-tests--row "task" 9e8 nil "old")))
    (romacs-agent-board--show)
    (romacs-agent-board-store-tests--after-paint)
    ;; Changes were missed, or are being looked for: what is held shows, and
    ;; is said to be read again only when no answer holds meanwhile.
    (dolist (stale '(comparing reading))
      (setq unread stale)
      (run-hooks 'romacs-agent-ui-changed-hook)
      (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live1" "live0" "old")))
      (should (eq (and (string-search "reading" header-line-format) 'reading) (car (memq stale '(reading))))))
    (setq stored (cons (romacs-agent-board-store-tests--row "missed" 1.1e9) stored))
    (romacs-agent-board-store-tests--after-paint)
    (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live1" "live0" "missed" "old")))
    (should-not (string-search "reading" header-line-format))
    (setq unread 'reading romacs-agent-board--words '("parent:old") romacs-agent-board--listing nil)
    (romacs-agent-board--redraw)
    (should (equal (romacs-agent-board-store-tests--ids) '("task")))))

(ert-deftest romacs-agent-board-store-lists-what-another-process-wrote ()
  (romacs-agent-board-store-tests--with
    (setq stored (list (romacs-agent-board-store-tests--row "u1" 1e9) (romacs-agent-board-store-tests--row "u2" 9e8)))
    (romacs-agent-board--show)
    (romacs-agent-board-store-tests--after-paint)
    ;; One settled there, one made and loaded here.
    (setq stored (list (romacs-agent-board-store-tests--row "u1" 1e9 t) (romacs-agent-board-store-tests--row "u2" 9e8))
          new (lambda ()
                (puthash "new" (romacs-agent--make :id "new" :harness 'codex :provider "codex" :cwd "/p/" :state 'idle
                                                   :last-time 3e9)
                         romacs-agent--sessions)))
    (run-hooks 'romacs-agent-ui-changed-hook)
    (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live1" "live0" "u2")))
    (romacs-agent-board-store-tests--after-paint)
    (should (equal (romacs-agent-board-store-tests--ids) '("new" "live2" "live1" "live0" "u2")))
    ;; Hidden, a batch draws and asks nothing; shown again it is current.
    (setq asked nil stored nil)
    (cl-letf (((symbol-function 'romacs-agent-board--shown) #'ignore))
      (run-hooks 'romacs-agent-ui-changed-hook)
      (run-hooks 'romacs-agent-unloaded-hook))
    (should-not asked)
    (romacs-agent-board--redraw)
    (should (equal (romacs-agent-board-store-tests--ids) '("new" "live2" "live1" "live0")))))

(ert-deftest romacs-agent-board-store-views-ask-for-what-they-list ()
  (romacs-agent-board-store-tests--with
    (setq stored (list (romacs-agent-board-store-tests--row "kept" 1e9)
                       (romacs-agent-board-store-tests--row "done" 9e8 t)
                       (romacs-agent-board-store-tests--row "task" 8e8 nil "kept")))
    (romacs-agent-board--show)
    (setq asked nil)
    (setq romacs-agent-board--words '("stored"))
    (romacs-agent-board--redraw)
    (should (equal (romacs-agent-board-store-tests--ids) '("kept")))
    ;; Typing on asks for its own rows, and waits for nothing.
    (setq romacs-agent-board--words '("stored" "ke"))
    (romacs-agent-board--redraw)
    (should (equal asked '((64 nil "stored" "ke") (64 nil "stored"))))
    (setq romacs-agent-board--words '("parent:kept"))
    (romacs-agent-board--redraw)
    (should (equal (romacs-agent-board-store-tests--ids) '("task")))
    (setq romacs-agent-board--words nil)
    (romacs-agent-board-toggle-settled)
    (should (equal (romacs-agent-board-store-tests--ids) '("done")))))

(ert-deftest romacs-agent-board-store-window-grows-and-refills ()
  (romacs-agent-board-store-tests--with
    (setq stored (cl-loop for i below 6 collect (romacs-agent-board-store-tests--row (format "u%d" i) (- 1e9 i))))
    (let ((romacs-agent-board-window-limit 2))
      (romacs-agent-board--show)
      (should (= romacs-agent-board--more-sessions 4))
      ;; The header counts them all: three loaded, six stored.
      (should (string-suffix-p "9 sessions" (string-trim-right (substring-no-properties header-line-format))))
      (setq romacs-agent-board--window-size 4)
      (romacs-agent-board--redraw)
      (should (= (length (romacs-agent-board-store-tests--ids)) 7))
      ;; Two settled where they are not loaded: older ones take their place.
      (setq stored (cl-loop for i below 6
                            collect (romacs-agent-board-store-tests--row (format "u%d" i) (- 1e9 i) (< i 2))))
      (romacs-agent--raise (romacs-agent--make :id "u1") (list :type 'settled))
      (romacs-agent-board--redraw)
      (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live1" "live0" "u2" "u3" "u4" "u5")))
      (should (= romacs-agent-board--more-sessions 0)))))

;; Defect: at the only row drawn, moving on loaded nothing.
(ert-deftest romacs-agent-board-store-moving-on-from-the-only-row-loads-more ()
  (romacs-agent-board-store-tests--with
    (setq stored (cl-loop for i below 3 collect (romacs-agent-board-store-tests--row (format "u%d" i) (- 1e9 i) t)))
    (let ((romacs-agent-board-window-limit 1))
      (romacs-agent-board--show)
      (romacs-agent-board-toggle-settled)
      (romacs-agent-board--maybe-grow)
      (should (equal (romacs-agent-board-store-tests--ids) '("u0")))
      (let ((this-command 'romacs-list-next)) (romacs-agent-board--maybe-grow))
      (should (equal (romacs-agent-board-store-tests--ids) '("u0" "u1"))))))

(ert-deftest romacs-agent-board-store-every-view-paints-before-it-reads ()
  (romacs-agent-board-store-tests--with
    (setq stored (list (romacs-agent-board-store-tests--row "kept" 1e9)
                       (romacs-agent-board-store-tests--row "other" 9e8)
                       (romacs-agent-board-store-tests--row "done" 8e8 t))
          unread t)
    ;; Before the store is read each view says so, with what is loaded.
    (romacs-agent-board--show)
    (pcase-dolist (`(,settled ,words ,drawn ,then)
                   '((nil nil ("live2" "live1" "live0") ("live2" "live1" "live0" "kept" "other"))
                     (nil ("Kept") nil ("kept")) (nil ("live 1") ("live1") ("live1")) (t nil nil ("done"))))
      (setq unread t romacs-agent-board--settled settled romacs-agent-board--words words)
      (romacs-agent-board--redraw t)
      (should (equal (romacs-agent-board-store-tests--ids) drawn))
      (should (romacs-agent-board--reading-p))
      (should (string-search "reading" header-line-format))
      (unless drawn (should (string-search "Reading sessions" (buffer-string))))
      ;; Nobody asks again: the end of the read draws it.
      (romacs-agent-board-store-tests--after-paint)
      (should (equal (romacs-agent-board-store-tests--ids) then))
      (should-not (romacs-agent-board--reading-p))
      (should-not (string-search "reading" header-line-format)))
    ;; Read, a view is whole at once, whichever showed before it.
    (setq asked nil waited 0)
    (romacs-agent-board-toggle-settled)
    (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live1" "live0" "kept" "other")))
    (should (and (= waited 0) (equal asked '((64 nil)))))))

(ert-deftest romacs-agent-board-store-an-empty-board-says-it-is-still-reading ()
  (romacs-agent-board-store-tests--with
    (clrhash romacs-agent--sessions)
    (setq unread t)
    (romacs-agent-board--show)
    (should (string-search "Reading sessions" (buffer-string)))
    (romacs-agent-board-store-tests--after-paint)
    (should (string-search "No active sessions" (buffer-string)))
    (should-not (string-search "Reading sessions" (buffer-string)))))

(ert-deftest romacs-agent-board-store-draws-what-was-read-when-no-session-loads ()
  (romacs-agent-board-store-tests--with
    (setq stored (list (romacs-agent-board-store-tests--row "old" 1e9)) unread t
          new (lambda () (error "No session loads")))
    (romacs-agent-board--show)
    (should-error (romacs-agent-board-store-tests--after-paint))
    (should (member "old" (romacs-agent-board-store-tests--ids)))
    (should-not (romacs-agent-board--reading-p))))

(ert-deftest romacs-agent-board-store-reads-on-with-the-board-let-go ()
  "What it waits for next holds up no key of the board it drew."
  (romacs-agent-board-store-tests--with
    (let ((ours nil) (waits 0) (redraw (symbol-function 'romacs-agent-board--redraw)))
      (cl-letf (((symbol-function 'romacs-agent-board--redraw) (lambda (&rest args) (setq ours t) (apply redraw args)))
                ((symbol-function 'romacs--release-claim)
                 (lambda (buffer) (should (eq buffer (current-buffer))) (setq ours nil)))
                ((symbol-function 'romacs-agent-history-list)
                 (lambda ()
                   (cl-incf waits)
                   (should-not ours)
                   ;; A key meanwhile draws a board that still says it reads.
                   (setq romacs-agent-board--words '("none"))
                   (funcall redraw)
                   (should (string-search "reading" header-line-format))
                   (should-not (string-search "No match" (buffer-string))))))
        (setq unread t new (lambda () (cl-incf waits) (should-not ours)))
        (romacs-agent-board--show)
        (setq romacs-agent-board--settled t)
        (romacs-agent-board-store-tests--after-paint)
        (should (= waits 2))
        (should-not ours)
        (should (string-search "No match" (buffer-string)))))))

(ert-deftest romacs-agent-board-store-a-filter-key-reads-no-transcript-again ()
  (romacs-agent-board-store-tests--with
    (setq listed (list '(:path "/t/one.jsonl" :id "o" :harness claude :title "First one" :cwd "/p/" :mtime 1e9)))
    (romacs-agent-board--show)
    (romacs-agent-board-toggle-settled)
    (romacs-agent-board-store-tests--after-paint)
    (let ((read 0) (items (symbol-function 'romacs-agent-history-items)))
      (cl-letf (((symbol-function 'romacs-agent-history-items) (lambda (&rest args) (cl-incf read) (apply items args))))
        (dolist (word '("f" "fi" "first"))
          (setq romacs-agent-board--words (list word))
          (romacs-agent-board--redraw)
          (should (equal (romacs-agent-board-store-tests--ids) '("/t/one.jsonl"))))
        (should (= read 0))
        (romacs-agent-board--revert)
        (should (= read 1))))))

(ert-deftest romacs-agent-board-store-opening-and-refreshing-look-for-changes ()
  "Where the system tells of none, an event does not."
  (romacs-agent-board-store-tests--with
    (romacs-agent-board--show)
    (should (= compared 1))
    (romacs-agent-board-store-tests--after-paint)
    (run-hooks 'romacs-agent-ui-changed-hook)
    (romacs-agent-board-toggle-settled)
    (romacs-agent-board-toggle-settled)
    (should (= compared 1))
    (romacs-agent-board--revert)
    (should (= compared 2))
    ;; Another machine's sessions are not in this store.
    (cl-letf (((symbol-function 'romacs-agent-log-local-source-p) #'ignore))
      (romacs-agent-board--compare))
    (should (= compared 2))))

(ert-deftest romacs-agent-board-store-transcripts-are-listed-after-the-paint ()
  (romacs-agent-board-store-tests--with
    (setq listed (list '(:path "/t/one.jsonl" :id "o" :harness claude :title "First one" :cwd "/p/" :mtime 1e9))
          stored (list (romacs-agent-board-store-tests--row "done" 8e8 t) (romacs-agent-board-store-tests--row "older" 7e8 t)))
    (romacs-agent-board--show)
    (romacs-agent-board-store-tests--after-paint)
    (should-not romacs-agent-history--listing)
    (romacs-agent-board-toggle-settled)
    (should-not romacs-agent-history--listing)
    (should (equal (romacs-agent-board-store-tests--ids) '("done" "older")))
    (romacs-agent-board-store-tests--after-paint)
    (should (equal (romacs-agent-board-store-tests--ids) '("done" "older" "/t/one.jsonl")))
    ;; A new one alone draws the view again.
    (setq listed (cons '(:path "/t/new.jsonl" :id "n" :harness claude :title "New one" :cwd "/p/" :mtime 2e9) listed))
    (romacs-agent-board--revert)
    (should-not (string-search "New one" (buffer-string)))
    (romacs-agent-board-store-tests--after-paint)
    (should (string-search "New one" (buffer-string)))
    ;; They come after the last settled thread, or once all are asked for.
    (let ((romacs-agent-board-window-limit 1))
      (romacs-agent-board--revert)
      (should (equal (romacs-agent-board-store-tests--ids) '("done")))
      (romacs-agent-board-history)
      (should (equal (romacs-agent-board-store-tests--ids) '("done" "/t/new.jsonl" "/t/one.jsonl"))))
    ;; A listing quit is made again after the next paint.
    (romacs-agent-board-store-tests--after-paint)
    (setq romacs-agent-board--history-stale t)
    (romacs-agent-board--redraw t)
    (cl-letf (((symbol-function 'romacs-agent-history-list) (lambda () (signal 'quit nil))))
      (should (eq 'quit (condition-case nil (romacs-agent-board-store-tests--after-paint) (quit 'quit)))))
    (should romacs-agent-board--history-stale)
    (romacs-agent-board--redraw)
    (should (timerp romacs-agent-board--know-timer))))

(ert-deftest romacs-agent-board-store-a-settled-thread-leaves-no-old-row ()
  (romacs-agent-board-store-tests--with
    (setq stored (list (romacs-agent-board-store-tests--row "u1" 1e9) (romacs-agent-board-store-tests--row "u2" 9e8)))
    (romacs-agent-board--show)
    (romacs-agent-board-toggle-settled)
    (romacs-agent-board-store-tests--after-paint)
    (romacs-agent-board-toggle-settled)
    ;; One unloaded and one loaded, right after a switch: each is in the
    ;; other view at once, and no more in this one.
    (setf (nth 14 (car stored)) -1)
    (romacs-agent--raise (romacs-agent--make :id "u1") (list :type 'settled))
    (setf (romacs-agent-settled-seq (gethash "live1" romacs-agent--sessions)) -1)
    (romacs-agent--summary-stale "live1")
    (romacs-agent--raise (gethash "live1" romacs-agent--sessions) (list :type 'settled))
    (romacs-agent-board--redraw)
    (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live0" "u2")))
    (romacs-agent-board-toggle-settled)
    (should (equal (romacs-agent-board-store-tests--ids) '("live1" "u1")))))

(ert-deftest romacs-agent-board-store-settled-first-read-stays-at-the-top ()
  (romacs-agent-board-store-tests--with
    (setq stored (cl-loop for i below 40 collect
                          (romacs-agent-board-store-tests--row (format "s%02d" i) (- 3e9 i) t))
          unread t)
    (setf (romacs-agent-settled-seq (gethash "live1" romacs-agent--sessions)) -1)
    (romacs-agent-board--show)
    (romacs-agent-board-toggle-settled)
    (should (equal (plist-get (romacs-list-row) :id) "live1"))
    (romacs-agent-board-store-tests--after-paint)
    (should (= (window-start) (point-min)))
    (should (equal (plist-get (romacs-list-row) :id) "s00"))))

(ert-deftest romacs-agent-board-store-typing-while-the-store-is-read-ends-with-its-own-rows ()
  (romacs-agent-board-store-tests--with
    (setq stored (list (romacs-agent-board-store-tests--row "alpha" 1e9)
                       (romacs-agent-board-store-tests--row "beta" 9e8))
          unread t)
    (romacs-agent-board--show)
    (setq during (lambda () (setq romacs-agent-board--words '("beta")) (romacs-agent-board--redraw)))
    (romacs-agent-board-store-tests--after-paint)
    (should (equal (romacs-agent-board-store-tests--ids) '("beta")))
    (should-not (romacs-agent-board--reading-p))))

(ert-deftest romacs-agent-board-store-a-draw-that-waited-shows-the-view-as-it-is ()
  "A draw waits for the turn that holds the board, which goes on filtering:
over a listing of each view's own, or one for every view as a remote's is."
  (dolist (scoped '(t nil))
    (romacs-agent-board-store-tests--with
      (romacs-agent-board--show)
      (let ((render (symbol-function 'romacs-list-render)) (scope (symbol-function 'romacs-agent-board--scope)) (held t))
        (cl-letf (((symbol-function 'romacs-agent-board--scope) (lambda (source) (and scoped (funcall scope source))))
                  ((symbol-function 'romacs-list-render)
                   (lambda (&rest args)
                     (when held
                       (setq held nil romacs-agent-board--words '("live" "1"))
                       (romacs-agent-board--redraw))
                     (apply render args))))
          (setq romacs-agent-board--words '("live"))
          (romacs-agent-board--redraw)))
      (should (string-search "/ live 1" header-line-format))
      (should (equal (romacs-agent-board-store-tests--ids) '("live1")))
      (should romacs-agent-board--has-finished))))

(ert-deftest romacs-agent-board-store-batch-reads-before-paint ()
  (romacs-agent-board-store-tests--with
    (cl-letf (((symbol-function 'romacs-agent-board--now-p) #'ignore)
              ((symbol-function 'romacs-agent-index-window)
               (lambda (&rest _) (should-not romacs-agent-index-held) (list :rows stored :more 0 :total 1))))
      (setq stored (list (romacs-agent-board-store-tests--row "old" 1e9)))
      (romacs-agent-board--show)
      (should (and (= known 1) (= waited 1) (= compared 1)))
      (should-not romacs-agent-board--know-timer)
      (should (member "old" (romacs-agent-board-store-tests--ids))))))

(ert-deftest romacs-agent-board-store-idle-unload-keeps-the-threads ()
  (romacs-agent-board-store-tests--with
    (romacs-agent-board--show)
    (romacs-agent-board-store-tests--after-paint)
    (setq stored (cl-loop for i from 2 downto 0 collect
                          (romacs-agent-board-store-tests--row (format "live%d" i) (+ 2e9 i))))
    (let ((notified 0) (romacs-agent-unloaded-hook '(romacs-agent-board--local-refresh)))
      (add-hook 'romacs-agent-unloaded-hook (lambda () (cl-incf notified)))
      (cl-letf (((symbol-function 'romacs-agent--to-load) #'ignore))
        (should (= (romacs-agent-unload-idle) 3)))
      (should (= notified 1)))
    (should (= (hash-table-count romacs-agent--sessions) 0))
    (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live1" "live0")))))

(ert-deftest romacs-agent-board-store-back-to-local-lists-the-store ()
  (romacs-agent-board-store-tests--with
    (setq stored (list (romacs-agent-board-store-tests--row "old" 1e9)))
    ;; A remote board, disconnected, shows this editor's sessions again.
    (let ((remote (make-symbol "remote")) (local (symbol-function 'romacs-agent-log-local-source-p)))
      (cl-letf (((symbol-function 'romacs-agent-log-local-source-p)
                 (lambda (source) (and (not (eq source remote)) (funcall local source))))
                ((symbol-function 'romacs-agent-summary) #'ignore)
                ((symbol-function 'romacs-agent-board-source-machine) #'ignore)
                ((symbol-function 'romacs-agent-board-source-history) #'ignore))
        (setq romacs-agent-board-source remote)
        (romacs-agent-board--refresh))
      (should-not asked)
      (setq romacs-agent-board-source romacs-agent-log-local)
      (romacs-agent-board--refresh))
    (should (member "old" (romacs-agent-board-store-tests--ids)))))

(ert-deftest romacs-agent-board-store-looks-leave-a-buffer-no-longer-a-board ()
  (romacs-agent-board-store-tests--with
    (romacs-agent-board--show)
    (let ((timer romacs-agent-board--know-timer))
      (should (timerp timer))
      (fundamental-mode)
      (should-not (memq timer timer-idle-list)))
    (romacs-agent-board-mode)
    (setq unread t)
    (romacs-agent-board--show)
    (setq new #'fundamental-mode)
    (romacs-agent-board-store-tests--after-paint)
    (should (eq major-mode 'fundamental-mode))
    (should-not romacs-agent-board--know-timer)))

(provide 'romacs-agent-board-store-tests)
;;; romacs-agent-board-store-tests.el ends here
