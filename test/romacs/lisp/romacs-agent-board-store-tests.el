;;; romacs-agent-board-store-tests.el --- The board lists from the index  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent-board)
(require 'romacs-agent-ui)

(defun romacs-agent-board-store-tests--row (id at &optional settled parent)
  "An unloaded session ID's store row, last active AT, SETTLED or not, of PARENT."
  (list id nil "claude" nil (concat "stored " id) nil "/p/stored/" parent "idle" at nil nil 0
        nil (and settled -1) nil 0 nil nil nil nil 0 nil))

(defmacro romacs-agent-board-store-tests--with (&rest body)
  "BODY with a shown board of three loaded sessions.
`stored' holds the index's rows; `unread' says it is not read yet, or
when `stale' that changes were missed since; `asked' the windows asked
for, `known' the looks for new sessions, `drawn' row draws."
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
              (stored nil) (unread nil) (asked nil) (known 0) (new #'ignore) (drawn nil))
         (dotimes (i 3)
           (let ((session (romacs-agent--make :id (format "live%d" i) :title (format "live %d" i)
                                              :harness 'claude :provider "claude" :cwd "/p/live/"
                                              :state 'idle :last-time (+ 2e9 i))))
             (puthash (romacs-agent-id session) session romacs-agent--sessions)))
         (cl-labels ((unloaded () (seq-remove (lambda (row) (gethash (car row) romacs-agent--sessions)) stored)))
           (cl-letf (((symbol-function 'romacs-agent-board--now-p) #'always)
                     ((symbol-function 'romacs-agent-index-window)
                      (lambda (limit &optional group)
                        (push (list limit group romacs-agent-index-held) asked)
                        (cond ((and (eq unread t) romacs-agent-index-held) (signal 'romacs-agent-store-unread nil))
                              (t (unless romacs-agent-index-held (setq unread nil))
                                 (let ((rows (seq-remove (lambda (row) (or (nth 7 row) (and (not group) (nth 14 row)))) (unloaded))))
                                   (list :rows (if limit (seq-take rows limit) rows) :total (length rows) :stale unread
                                         :more (and limit (> (length rows) limit))))))))
                     ((symbol-function 'romacs-agent-index-unloaded)
                      (lambda (&optional parent _)
                        (should parent)
                        (seq-filter (lambda (row) (equal (nth 7 row) parent)) (unloaded))))
                     ((symbol-function 'romacs-agent-index-one) (lambda (id) (assoc id stored)))
                     ((symbol-function 'romacs-agent-know-sessions) (lambda () (cl-incf known) (funcall new))))
             (switch-to-buffer (current-buffer))
             (romacs-agent-board-mode)
             (let ((line romacs-list-line-function))
               (setq-local romacs-list-line-function
                           (lambda (row width) (push (plist-get row :id) drawn) (funcall line row width))))
             (unwind-protect (progn ,@body) (romacs-agent-board--know-stop))))))))

(defun romacs-agent-board-store-tests--ids ()
  (mapcar (lambda (row) (plist-get row :id)) (romacs-list-shown-rows)))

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
    (should (equal asked '((64 nil t))))
    (should (= known 0))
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
    (should-not (romacs-agent-board-store-tests--ids))
    (romacs-agent-board-store-tests--after-paint)
    (should (equal (romacs-agent-board-store-tests--ids) '("done")))))

(ert-deftest romacs-agent-board-store-keeps-its-rows-while-the-store-is-read-again ()
  (romacs-agent-board-store-tests--with
    (setq stored (list (romacs-agent-board-store-tests--row "old" 1e9)
                       (romacs-agent-board-store-tests--row "task" 9e8 nil "old")))
    (romacs-agent-board--show)
    (romacs-agent-board-store-tests--after-paint)
    (setq unread 'stale)
    (run-hooks 'romacs-agent-ui-changed-hook)
    (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live1" "live0" "old")))
    (setq stored (cons (romacs-agent-board-store-tests--row "missed" 1.1e9) stored))
    (romacs-agent-board-store-tests--after-paint)
    (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live1" "live0" "missed" "old")))
    (setq unread 'stale romacs-agent-board--words '("parent:old") romacs-agent-board--listing nil)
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
    ;; Typing on filters the same listing.
    (setq romacs-agent-board--words '("stored" "ke"))
    (romacs-agent-board--redraw)
    (should (equal asked '((nil roots t))))
    (setq romacs-agent-board--words '("parent:kept"))
    (romacs-agent-board--redraw)
    (should (equal (romacs-agent-board-store-tests--ids) '("task")))
    (setq romacs-agent-board--words nil)
    (romacs-agent-board-toggle-settled)
    (should (equal (romacs-agent-board-store-tests--ids) '("done")))))

(ert-deftest romacs-agent-board-store-lists-a-child-changed-between-questions-once ()
  (romacs-agent-board-store-tests--with
    (cl-flet ((summary (title)
                (romacs-agent-summary--make :id "task" :title title :parent "kept" :state-key 'idle :cwd "/p/")))
      (cl-letf (((symbol-function 'romacs-agent-summary-window) (lambda (&rest _) (list :summaries (list (summary "old")))))
                ((symbol-function 'romacs-agent-summaries-under) (lambda (_) (list (summary "new")))))
        (should (equal (mapcar #'romacs-agent-summary-title
                               (plist-get (romacs-agent-board--sessions nil 'roots '("kept")) :summaries))
                       '("new")))))))

(ert-deftest romacs-agent-board-store-window-grows-and-refills ()
  (romacs-agent-board-store-tests--with
    (setq stored (cl-loop for i below 6 collect (romacs-agent-board-store-tests--row (format "u%d" i) (- 1e9 i))))
    (let ((romacs-agent-board-window-limit 2))
      (romacs-agent-board--show)
      (should romacs-agent-board--more-sessions)
      (setq romacs-agent-board--window-size 4)
      (romacs-agent-board--redraw)
      (should (= (length (romacs-agent-board-store-tests--ids)) 7))
      ;; Two settled where they are not loaded: older ones take their place.
      (setq stored (cl-loop for i below 6
                            collect (romacs-agent-board-store-tests--row (format "u%d" i) (- 1e9 i) (< i 2))))
      (romacs-agent--raise (romacs-agent--make :id "u1") (list :type 'settled))
      (romacs-agent-board--redraw)
      (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live1" "live0" "u2" "u3" "u4" "u5")))
      (should-not romacs-agent-board--more-sessions))))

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
