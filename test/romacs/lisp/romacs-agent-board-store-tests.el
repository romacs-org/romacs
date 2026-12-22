;;; romacs-agent-board-store-tests.el --- The board paints before it reads the store  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent-board)
(require 'romacs-agent-ui)

(defun romacs-agent-board-store-tests--row (id at &optional settled)
  "An unloaded session ID's store row, last active AT, SETTLED or not."
  (list id nil "claude" nil (concat "stored " id) nil "/p/stored/" nil "idle" at nil nil 0
        nil (and settled -1) nil 0 nil nil nil nil 0 nil))

(defmacro romacs-agent-board-store-tests--with (&rest body)
  "BODY with a shown board reading the store after paint.  `stored' holds
the rows the store answers, `reads' the store reads, `drawn' row draws."
  (declare (indent 0))
  `(save-window-excursion
     (with-temp-buffer
       (let* ((romacs-agent-board--name (buffer-name))
              (romacs-agent-board--after-paint t)
              (romacs-agent-board-source romacs-agent-log-local)
              (romacs-agent-board-window-limit 64)
              (romacs-agent--sessions (make-hash-table :test #'equal))
              (romacs-agent--children (make-hash-table :test #'equal))
              (romacs-agent--summaries (make-hash-table :test #'equal))
              (romacs-agent-event-functions '(romacs-agent-board--listing-event))
              (romacs-agent-ui-changed-hook '(romacs-agent-board--local-refresh))
              (stored nil) (reads nil) (known 0) (one nil) (during nil) (drawn nil))
         (dotimes (i 3)
           (let ((session (romacs-agent--make :id (format "live%d" i) :title (format "live %d" i)
                                              :harness 'claude :provider "claude" :cwd "/p/live/"
                                              :state 'idle :last-time (+ 2e9 i))))
             (puthash (romacs-agent-id session) session romacs-agent--sessions)))
         (cl-letf (((symbol-function 'romacs-agent-index-window)
                    (lambda (limit &optional settled words _names)
                      (push limit reads)
                      (when during (funcall (prog1 during (setq during nil))))
                      ;; As the store's window: the roots of the view asked for.
                      (let ((found (seq-filter
                                    (lambda (row)
                                      (and (eq (and (nth 14 row) t) settled)
                                           (seq-every-p (lambda (word) (string-search (downcase word) (nth 4 row))) words)))
                                    stored)))
                        (list :rows (seq-take found limit) :more (max 0 (- (length found) limit))
                              :total (length found)))))
                   ((symbol-function 'romacs-agent-index-one)
                    (lambda (id) (push id one) (assoc id stored)))
                   ((symbol-function 'romacs-agent-index-unloaded) (lambda (&rest _) stored))
                   ((symbol-function 'romacs-agent-know-sessions) (lambda () (cl-incf known))))
           (switch-to-buffer (current-buffer))
           (romacs-agent-board-mode)
           (let ((line romacs-list-line-function))
             (setq-local romacs-list-line-function
                         (lambda (row width) (push (plist-get row :id) drawn) (funcall line row width))))
           (unwind-protect (progn ,@body)
             (when (timerp romacs-agent-board--store-timer)
               (cancel-timer romacs-agent-board--store-timer))))))))

(defun romacs-agent-board-store-tests--ids ()
  (mapcar (lambda (row) (plist-get row :id)) (romacs-list-shown-rows)))

(defun romacs-agent-board-store-tests--read (&rest rows)
  "A finished read of the active view that found ROWS."
  (romacs-agent-board--read-make :source romacs-agent-log-local :view '(nil) :limit 64 :rows rows))

(defun romacs-agent-board-store-tests--after-paint ()
  "Run the board's pending store read as its idle timer would."
  (should (timerp romacs-agent-board--store-timer))
  (cancel-timer romacs-agent-board--store-timer)
  (romacs-agent-board--store-refresh (current-buffer)))

(ert-deftest romacs-agent-board-store-open-and-events-wait-on-no-store ()
  (romacs-agent-board-store-tests--with
    (setq stored (list (romacs-agent-board-store-tests--row "old" 1e9)))
    (romacs-agent-board--show)
    ;; Painted from the loaded sessions alone; the store is read after.
    (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live1" "live0")))
    (should (and (null reads) (= known 0)))
    (romacs-agent-board-store-tests--after-paint)
    (should (equal reads '(64)))
    (should (= known 1))
    (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live1" "live0" "old")))
    ;; A loaded session's event draws from the last read: no store read.
    (setf (romacs-agent-title (gethash "live1" romacs-agent--sessions)) "renamed")
    (romacs-agent--summary-stale "live1")
    (setq drawn nil)
    (run-hooks 'romacs-agent-ui-changed-hook)
    (should (equal drawn '("live1")))
    ;; Reopening keeps every row drawn and reads nothing before paint.
    (setq drawn nil)
    (romacs-agent-board--show)
    (should (null drawn))
    (should (equal reads '(64)))
    (should-not one)
    ;; An unchanged read after paint draws nothing.
    (romacs-agent-board-store-tests--after-paint)
    (should (null drawn))))

(ert-deftest romacs-agent-board-store-coalesces-and-drops-outdated-reads ()
  (romacs-agent-board-store-tests--with
    (romacs-agent-board--show)
    (setq stored (list (romacs-agent-board-store-tests--row "stale" 1e9)))
    ;; While the read waits, another open starts no second read, and a
    ;; newer read is kept: the waiting one is dropped, and read again after.
    (setq during (lambda ()
                   (romacs-agent-board--refresh-soon (current-buffer))
                   (should (eq romacs-agent-board--store-timer 'again))
                   (romacs-agent-board--keep-unloaded
                    (romacs-agent-board-store-tests--read (romacs-agent-board-store-tests--row "newer" 2e8)))))
    (romacs-agent-board-store-tests--after-paint)
    (should (equal reads '(64)))
    (romacs-agent-board--redraw t)
    (should (member "newer" (romacs-agent-board-store-tests--ids)))
    (should-not (member "stale" (romacs-agent-board-store-tests--ids)))
    (setq stored nil)
    (romacs-agent-board-store-tests--after-paint)
    (should (equal reads '(64 64)))
    (should-not romacs-agent-board--store-timer)
    (romacs-agent-board--keep-unloaded
     (romacs-agent-board-store-tests--read (romacs-agent-board-store-tests--row "newer" 2e8)))
    ;; Another source while it waits: dropped too.
    (romacs-agent-board--refresh-soon (current-buffer))
    (setq during (lambda () (setq-local romacs-agent-board-source (copy-sequence romacs-agent-log-local))))
    (romacs-agent-board-store-tests--after-paint)
    (should (equal (romacs-agent-board--read-rows romacs-agent-board--unloaded)
                   (list (romacs-agent-board-store-tests--row "newer" 2e8))))))

(ert-deftest romacs-agent-board-store-filter-and-settled-paint-first ()
  (romacs-agent-board-store-tests--with
    (setq stored (list (romacs-agent-board-store-tests--row "kept" 1e9)
                       (romacs-agent-board-store-tests--row "other" 9e8)
                       (romacs-agent-board-store-tests--row "done" 8e8 t)))
    (setq romacs-agent-board--history-stale nil)
    (romacs-agent-board--show)
    (romacs-agent-board-store-tests--after-paint)
    ;; A filter narrows what is drawn at once and reads its own rows after.
    (setq romacs-agent-board--words '("Kept"))
    (romacs-agent-board--redraw)
    (should (equal (romacs-agent-board-store-tests--ids) '("kept")))
    (should (equal reads '(64)))
    (should (romacs-agent-board--reading-p))
    (romacs-agent-board-store-tests--after-paint)
    (should (equal reads '(64 64)))
    (should (equal (romacs-agent-board-store-tests--ids) '("kept")))
    (should-not (romacs-agent-board--reading-p))
    ;; Settled paints before its read too, without the active rows.
    (setq romacs-agent-board--words nil)
    (romacs-agent-board-toggle-settled)
    (should (equal reads '(64 64)))
    (should-not (seq-intersection '("kept" "other") (romacs-agent-board-store-tests--ids)))
    (romacs-agent-board-store-tests--after-paint)
    (should (equal (romacs-agent-board-store-tests--ids) '("done")))))

(ert-deftest romacs-agent-board-store-a-view-shown-before-paints-its-last-read ()
  (romacs-agent-board-store-tests--with
    (setq stored (list (romacs-agent-board-store-tests--row "kept" 1e9)
                       (romacs-agent-board-store-tests--row "done" 8e8 t))
          romacs-agent-board--history-stale nil)
    (romacs-agent-board--show)
    (romacs-agent-board-store-tests--after-paint)
    (romacs-agent-board-toggle-settled)
    (romacs-agent-board-store-tests--after-paint)
    ;; Back to the active view: its last read at once, then read anew.
    (romacs-agent-board-toggle-settled)
    (should (member "kept" (romacs-agent-board-store-tests--ids)))
    (should-not (romacs-agent-board--reading-p))
    (should (equal reads '(64 64)))
    (push (romacs-agent-board-store-tests--row "newer" 1.1e9) stored)
    (romacs-agent-board-store-tests--after-paint)
    (should (member "newer" (romacs-agent-board-store-tests--ids)))))

(ert-deftest romacs-agent-board-store-an-empty-board-says-it-is-still-reading ()
  (romacs-agent-board-store-tests--with
    (clrhash romacs-agent--sessions)
    (romacs-agent-board--show)
    (should (string-search "Reading sessions" (buffer-string)))
    (romacs-agent-board-store-tests--after-paint)
    (should (string-search "No active sessions" (buffer-string)))
    (should-not (string-search "Reading sessions" (buffer-string)))))

(ert-deftest romacs-agent-board-store-a-new-transcript-alone-draws-settled-again ()
  (romacs-agent-board-store-tests--with
    (let ((romacs-agent-history--listing nil)
          (new '(:path "/t/new.jsonl" :id "n" :harness claude :title "New one" :cwd "/p/" :mtime 1e9)))
      (setq romacs-agent-board--history-stale nil)
      (romacs-agent-board--show)
      (romacs-agent-board-toggle-settled)
      (romacs-agent-board-store-tests--after-paint)
      (should-not (string-search "New one" (buffer-string)))
      (cl-letf (((symbol-function 'romacs-agent-history-list)
                 (lambda () (setq romacs-agent-history--listing (list new)))))
        (romacs-agent-board--revert)
        (romacs-agent-board-store-tests--after-paint))
      (should (string-search "New one" (buffer-string)))
      ;; A listing quit is made again by the next read.
      (setq romacs-agent-board--history-stale t)
      (cl-letf (((symbol-function 'romacs-agent-history-list) (lambda () (signal 'quit nil))))
        (romacs-agent-board--refresh-soon (current-buffer))
        (should (eq 'quit (condition-case nil (romacs-agent-board-store-tests--after-paint) (quit 'quit)))))
      (should (and romacs-agent-board--history-stale romacs-agent-board--store-stale)))))

(ert-deftest romacs-agent-board-store-another-event-while-a-filter-reads-waits-its-turn ()
  (romacs-agent-board-store-tests--with
    (romacs-agent-board--show)
    (romacs-agent-board-store-tests--after-paint)
    (setq romacs-agent-board--words '("live"))
    (romacs-agent-board--redraw)
    (setq during (lambda ()
                   (romacs-agent-board--refresh 'later)
                   (should (eq romacs-agent-board--store-timer 'again-later))))
    (romacs-agent-board-store-tests--after-paint)
    (should (memq romacs-agent-board--store-timer timer-list))))

(ert-deftest romacs-agent-board-store-settling-forgets-the-other-views-read ()
  (romacs-agent-board-store-tests--with
    (setq romacs-agent-board--history-stale nil)
    (romacs-agent-board--show)
    (romacs-agent-board-store-tests--after-paint)
    (romacs-agent-board-toggle-settled)
    (romacs-agent-board-store-tests--after-paint)
    (should romacs-agent-board--other-view)
    (romacs-agent--raise (gethash "live1" romacs-agent--sessions) (list :type 'settled))
    (should-not romacs-agent-board--other-view)))

(ert-deftest romacs-agent-board-store-settling-right-after-a-switch-keeps-the-list ()
  (romacs-agent-board-store-tests--with
    (setq stored (list (romacs-agent-board-store-tests--row "u1" 1e9)
                       (romacs-agent-board-store-tests--row "u2" 9e8))
          romacs-agent-board--history-stale nil)
    (romacs-agent-board--show)
    (romacs-agent-board-store-tests--after-paint)
    (romacs-agent-board-toggle-settled)
    (romacs-agent-board-store-tests--after-paint)
    (romacs-agent-board-toggle-settled)
    ;; Active shows from its earlier read, not read anew yet.
    (setf (nth 14 (car stored)) -1)
    (romacs-agent--raise (romacs-agent--make :id "u1") (list :type 'settled))
    (romacs-agent-board--redraw t)
    (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live1" "live0" "u2")))
    (should romacs-agent-board--store-stale)))

(ert-deftest romacs-agent-board-store-settled-first-read-stays-at-the-top ()
  (romacs-agent-board-store-tests--with
    (setq stored (cl-loop for i below 40 collect
                          (romacs-agent-board-store-tests--row (format "s%02d" i) (- 3e9 i) t))
          romacs-agent-board--history-stale nil)
    (setf (romacs-agent-settled-seq (gethash "live1" romacs-agent--sessions)) -1)
    (romacs-agent-board--show)
    (romacs-agent-board-toggle-settled)
    (should (equal (plist-get (romacs-list-row) :id) "live1"))
    (romacs-agent-board-store-tests--after-paint)
    (should (= (window-start) (point-min)))
    (should (equal (plist-get (romacs-list-row) :id) "s00"))))

(ert-deftest romacs-agent-board-store-typing-a-filter-ends-with-its-own-read ()
  (romacs-agent-board-store-tests--with
    (setq stored (list (romacs-agent-board-store-tests--row "alpha" 1e9)
                       (romacs-agent-board-store-tests--row "beta" 9e8)))
    (romacs-agent-board--show)
    ;; The filter changes while the first read waits: that read is dropped.
    (setq during (lambda () (setq romacs-agent-board--words '("beta")) (romacs-agent-board--redraw)))
    (romacs-agent-board-store-tests--after-paint)
    (should (romacs-agent-board--reading-p))
    (romacs-agent-board-store-tests--after-paint)
    (should (equal (romacs-agent-board-store-tests--ids) '("beta")))
    (should-not romacs-agent-board--store-timer)))

(ert-deftest romacs-agent-board-store-other-sessions-events-are-paced ()
  (romacs-agent-board-store-tests--with
    (romacs-agent-board--show)
    (romacs-agent-board-store-tests--after-paint)
    (romacs-agent-board--refresh-soon (current-buffer) t)
    ;; Soon after a read, another session's event waits; asking does not.
    (should (memq romacs-agent-board--store-timer timer-list))
    (romacs-agent-board--refresh-soon (current-buffer))
    (should (memq romacs-agent-board--store-timer timer-idle-list))))

(ert-deftest romacs-agent-board-store-settling-unloaded-reads-its-row-alone ()
  (romacs-agent-board-store-tests--with
    (setq stored (list (romacs-agent-board-store-tests--row "u1" 1e9)
                       (romacs-agent-board-store-tests--row "u2" 9e8)))
    (romacs-agent-board--show)
    (romacs-agent-board-store-tests--after-paint)
    (setq stored (list (romacs-agent-board-store-tests--row "u1" 1e9 t)
                       (romacs-agent-board-store-tests--row "u2" 9e8)))
    (romacs-agent--raise (romacs-agent--make :id "u1") (list :type 'settled))
    (romacs-agent-board--redraw t)
    (should (equal one '("u1")))
    (should (equal reads '(64)))
    (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live1" "live0" "u2")))))

(ert-deftest romacs-agent-board-store-scrolling-past-the-read-reads-after-paint ()
  (romacs-agent-board-store-tests--with
    (setq stored (cl-loop for i below 6 collect (romacs-agent-board-store-tests--row (format "u%d" i) (- 1e9 i))))
    (let ((romacs-agent-board-window-limit 2))
      (romacs-agent-board--show)
      (romacs-agent-board-store-tests--after-paint)
      (should (= romacs-agent-board--more-sessions 4))
      ;; The header counts them all: three loaded, six stored.
      (should (string-suffix-p "9" (string-trim-right (substring-no-properties header-line-format))))
      (setq romacs-agent-board--window-size 4)
      (romacs-agent-board--redraw)
      (should (equal reads '(2)))
      (should (= (length (romacs-agent-board-store-tests--ids)) 5))
      (romacs-agent-board-store-tests--after-paint)
      (should (equal reads '(4 2)))
      (should (= (length (romacs-agent-board-store-tests--ids)) 7)))))

(ert-deftest romacs-agent-board-store-batch-reads-before-paint ()
  (romacs-agent-board-store-tests--with
    (let ((romacs-agent-board--after-paint 'interactive))
      (setq stored (list (romacs-agent-board-store-tests--row "old" 1e9)))
      (romacs-agent-board--show)
      (should (= known 1))
      (should (equal reads '(64)))
      (should-not romacs-agent-board--store-timer)
      (should (member "old" (romacs-agent-board-store-tests--ids))))))

(ert-deftest romacs-agent-board-store-idle-unload-reads-the-store-once ()
  (romacs-agent-board-store-tests--with
    (romacs-agent-board--show)
    (romacs-agent-board-store-tests--after-paint)
    (setq stored (list (romacs-agent-board-store-tests--row "live2" (+ 2e9 2))
                       (romacs-agent-board-store-tests--row "live1" (+ 2e9 1))
                       (romacs-agent-board-store-tests--row "live0" 2e9)))
    (let ((notified 0) (romacs-agent-unloaded-hook romacs-agent-unloaded-hook))
      (add-hook 'romacs-agent-unloaded-hook (lambda () (cl-incf notified)))
      (cl-letf (((symbol-function 'romacs-agent--to-load) #'ignore))
        (should (= (romacs-agent-unload-idle) 3)))
      (should (= notified 1)))
    (should (= (hash-table-count romacs-agent--sessions) 0))
    (romacs-agent-board-store-tests--after-paint)
    (should (equal reads '(64 64)))
    (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live1" "live0")))))

(ert-deftest romacs-agent-board-store-outdated-or-asked-again-reads-again ()
  (romacs-agent-board-store-tests--with
    (setq stored (list (romacs-agent-board-store-tests--row "u1" 1e9)))
    (romacs-agent-board--show)
    (romacs-agent-board-store-tests--after-paint)
    ;; Settling an unloaded thread while a read waits outdates the read:
    ;; another follows, which finds the session recorded meanwhile.
    (romacs-agent-board--refresh-soon (current-buffer))
    (setq during (lambda ()
                   (setq stored (list (romacs-agent-board-store-tests--row "new" 1.5e9)
                                      (romacs-agent-board-store-tests--row "u1" 1e9 t)))
                   (romacs-agent--raise (romacs-agent--make :id "u1") (list :type 'settled))))
    (romacs-agent-board-store-tests--after-paint)
    (should-not (member "new" (romacs-agent-board-store-tests--ids)))
    (romacs-agent-board-store-tests--after-paint)
    (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live1" "live0" "new")))
    (should-not romacs-agent-board--store-timer)
    ;; Reopened while a read runs: one more read after it, no more.
    (romacs-agent-board--refresh-soon (current-buffer))
    (setq during (lambda () (romacs-agent-board--show) (romacs-agent-board--show)
                   (should (eq romacs-agent-board--store-timer 'again))))
    (romacs-agent-board-store-tests--after-paint)
    (romacs-agent-board-store-tests--after-paint)
    (should-not romacs-agent-board--store-timer)
    (should (= (length reads) 5))))

(ert-deftest romacs-agent-board-store-batches-read-disk-after-paint-while-shown ()
  (romacs-agent-board-store-tests--with
    (romacs-agent-board--show)
    (romacs-agent-board-store-tests--after-paint)
    ;; Another process asked for attention: a local batch shows it after paint.
    (setq stored (list (romacs-agent-board-store-tests--row "ext" 1e9)))
    (run-hooks 'romacs-agent-ui-changed-hook)
    (should (equal reads '(64)))
    (romacs-agent-board-store-tests--after-paint)
    (should (member "ext" (romacs-agent-board-store-tests--ids)))
    ;; Batches while a read runs collapse into one more read, which
    ;; asks for none itself.
    (setq during (lambda () (dotimes (_ 3) (run-hooks 'romacs-agent-ui-changed-hook))))
    (run-hooks 'romacs-agent-ui-changed-hook)
    (romacs-agent-board-store-tests--after-paint)
    (romacs-agent-board-store-tests--after-paint)
    (should-not romacs-agent-board--store-timer)
    (should (equal reads '(64 64 64 64)))
    ;; Hidden, a batch reads nothing.
    (cl-letf (((symbol-function 'romacs-agent-board--shown) #'ignore))
      (run-hooks 'romacs-agent-ui-changed-hook))
    (should-not romacs-agent-board--store-timer)
    ;; Filtered, a batch reads the filter's rows after paint too.
    (setq romacs-agent-board--words '("ext"))
    (run-hooks 'romacs-agent-ui-changed-hook)
    (romacs-agent-board-store-tests--after-paint)
    (should (member "ext" (romacs-agent-board-store-tests--ids)))))

(ert-deftest romacs-agent-board-store-back-to-local-reads-after-paint ()
  (romacs-agent-board-store-tests--with
    (setq stored (list (romacs-agent-board-store-tests--row "old" 1e9)))
    ;; A remote board, disconnected, shows this editor's sessions again.
    (let ((remote (make-symbol "remote")))
      (cl-letf (((symbol-function 'romacs-agent-board--full-needed-p) (lambda (source) (eq source remote))))
        (setq romacs-agent-board-source remote)
        (romacs-agent-board--refresh)
        (should-not romacs-agent-board--store-timer)
        (setq romacs-agent-board-source romacs-agent-log-local)
        (romacs-agent-board--refresh)))
    (should (null reads))
    (romacs-agent-board-store-tests--after-paint)
    (should (equal reads '(64)))
    (should (member "old" (romacs-agent-board-store-tests--ids)))))

(ert-deftest romacs-agent-board-store-settling-the-window-refills-it ()
  (romacs-agent-board-store-tests--with
    (setq stored (cl-loop for i from 1 to 4 collect (romacs-agent-board-store-tests--row (format "u%d" i) (- 1e9 i))))
    (let ((romacs-agent-board-window-limit 2))
      (romacs-agent-board--show)
      (romacs-agent-board-store-tests--after-paint)
      (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live1" "live0" "u1" "u2")))
      (setq stored (cl-loop for i from 1 to 4
                            collect (romacs-agent-board-store-tests--row (format "u%d" i) (- 1e9 i) (<= i 2))))
      (dolist (id '("u1" "u2"))
        (romacs-agent--raise (romacs-agent--make :id id) (list :type 'settled)))
      (romacs-agent-board--redraw t)
      (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live1" "live0")))
      ;; The settlement alone asks for the next page, read after paint.
      (romacs-agent-board-store-tests--after-paint)
      (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live1" "live0" "u3" "u4")))
      (should-not romacs-agent-board--store-timer))))

(ert-deftest romacs-agent-board-store-settling-during-the-first-read-reads-again ()
  (romacs-agent-board-store-tests--with
    (setq stored (list (romacs-agent-board-store-tests--row "u1" 1e9)))
    (romacs-agent-board--show)
    (setq during (lambda ()
                   (setq stored (list (romacs-agent-board-store-tests--row "u1" 1e9 t)))
                   (romacs-agent--raise (romacs-agent--make :id "u1") (list :type 'settled))))
    (romacs-agent-board-store-tests--after-paint)
    (should-not (member "u1" (romacs-agent-board-store-tests--ids)))
    (romacs-agent-board-store-tests--after-paint)
    (should-not (member "u1" (romacs-agent-board-store-tests--ids)))
    (should (equal reads '(64 64)))
    ;; In Settled while it waits: that view reads its own rows, and the
    ;; active one reads again once it shows.
    (romacs-agent-board--refresh-soon (current-buffer))
    (setq during (lambda ()
                   (setq romacs-agent-board--settled t)
                   (setq stored (list (romacs-agent-board-store-tests--row "u1" 1e9)))
                   (romacs-agent--raise (romacs-agent--make :id "u1") (list :type 'settled))))
    (romacs-agent-board-store-tests--after-paint)
    (romacs-agent-board-store-tests--after-paint)
    (should (equal (car (romacs-agent-board--read-view romacs-agent-board--unloaded)) t))
    (should-not romacs-agent-board--store-timer)
    (setq romacs-agent-board--settled nil)
    (romacs-agent-board--redraw t)
    (romacs-agent-board-store-tests--after-paint)
    (should (member "u1" (romacs-agent-board-store-tests--ids)))))

(ert-deftest romacs-agent-board-store-hidden-unload-reads-once-shown-again ()
  (romacs-agent-board-store-tests--with
    (romacs-agent-board--show)
    (romacs-agent-board-store-tests--after-paint)
    (setq stored (list (romacs-agent-board-store-tests--row "live0" 2e9)))
    (cl-letf (((symbol-function 'romacs-agent-board--shown) #'ignore))
      (run-hooks 'romacs-agent-unloaded-hook))
    (should-not romacs-agent-board--store-timer)
    (remhash "live0" romacs-agent--sessions)
    ;; Shown again as a window shows it (`romacs-list--shown-in').
    (romacs-agent-board--redraw)
    (romacs-agent-board-store-tests--after-paint)
    (should (member "live0" (romacs-agent-board-store-tests--ids)))))

(ert-deftest romacs-agent-board-store-reads-leave-a-buffer-no-longer-a-board ()
  (romacs-agent-board-store-tests--with
    (romacs-agent-board--show)
    (let ((timer romacs-agent-board--store-timer))
      (should (timerp timer))
      (fundamental-mode)
      (should-not (memq timer timer-idle-list)))
    (romacs-agent-board-mode)
    (romacs-agent-board--show)
    (cancel-timer romacs-agent-board--store-timer)
    (setq stored (list (romacs-agent-board-store-tests--row "u1" 1e9)))
    (setq during #'fundamental-mode)
    (romacs-agent-board--store-refresh (current-buffer))
    (should (eq major-mode 'fundamental-mode))
    (should-not romacs-agent-board--unloaded)
    (should-not romacs-agent-board--store-timer)))

(provide 'romacs-agent-board-store-tests)
;;; romacs-agent-board-store-tests.el ends here
