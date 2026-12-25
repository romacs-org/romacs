;;; romacs-agent-log-threads-tests.el --- The threads of a chat's round -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)

;; Import the chat fixture without selecting the other file's tests.
(let ((load-path (cons (file-name-directory load-file-name) load-path)))
  (cl-letf (((symbol-function 'ert-set-test) #'ignore))
    (require 'romacs-agent-log-tests))
  (require 'romacs-agent-test-activity))
(require 'romacs-agent-menu)

(defun romacs-agent-log-threads-tests--row (id key &rest fields)
  "The row of thread ID in state KEY, with FIELDS."
  (append (list :id id :title id :key key) fields))

(defun romacs-agent-log-threads-tests--ended (id at &optional failed)
  "The row of thread ID, settled since it ended AT, FAILED or not."
  (romacs-agent-log-threads-tests--row id 'settled :inactive (if failed 'failed 'completed) :ended at))

(defun romacs-agent-log-threads-tests--lines (rows since &optional width)
  "What a chat whose round began SINCE says of thread ROWS, WIDTH columns wide."
  (let ((romacs-agent-log-activity--card (or width 80)))
    (mapcar #'string-trim
            (split-string (substring-no-properties (romacs-agent-test-activity-lines rows 80 since)) "\n" t))))

(ert-deftest romacs-agent-log-threads-count-the-round ()
  (cl-letf (((symbol-function 'romacs-working-mark) (lambda (&rest _) "~")))
    (cl-flet ((lines #'romacs-agent-log-threads-tests--lines) (ended #'romacs-agent-log-threads-tests--ended))
      (let ((open (mapcar (lambda (i) (romacs-agent-log-threads-tests--row (format "t%d" i) 'working :started (- 100 i) :time i))
                          (number-sequence 1 9)))
            (asks (romacs-agent-log-threads-tests--row "last" 'question :started 200 :time 1))
            (failed (list (append (ended "late" 61 t) '(:started 300)) (append (ended "broke" 62 t) '(:started 250))))
            (rest (list (ended "done" 60) (ended "before" 49 t)
                        ;; An old record that does not say when.
                        (ended "unknown" nil t))))
        ;; The one that asks, those that failed, then the others, each as they
        ;; started; what is done and what has no room is counted.
        (should (equal (lines (append open failed (list asks) rest) 50)
                       (append '("13 threads 1 waiting on you" "◆ last Asks you" "✗ broke Failed" "✗ late Failed")
                               (mapcar (lambda (i) (format "~ t%d Working" i)) (number-sequence 9 5 -1))
                               '("5 more: 4 working, 1 done"))))
        ;; One that waits for something is not at work; none is said to be.
        (should (equal (last (lines (append (mapcar (lambda (row) (plist-put (copy-sequence row) :key 'limited)) open) rest) 50))
                       '("2 more: 1 held up, 1 done")))
        ;; What has not ended can stand before what failed.
        (should (equal (lines (list asks (car failed) (car rest)) 50)
                       '("3 threads 1 waiting on you" "◆ last Asks you" "✗ late Failed" "1 more: 1 done")))
        ;; None that needs the user is only counted: the failed say so there.
        (should (equal (last (lines (append failed (mapcar (lambda (row) (plist-put (copy-sequence row) :key 'approval)) (append open (list asks)))) 50) 2)
                       '("◆ last Needs approval" "2 more: 2 failed")))
        ;; All ended, those that failed stay until the user writes again.
        (should (equal (lines (append failed rest) 50) '("3 threads 1 done" "✗ broke Failed" "✗ late Failed")))
        (should (equal (lines failed 50) '("2 threads" "✗ broke Failed" "✗ late Failed")))
        (should (equal (lines rest 50) '("1 thread all done")))
        (should-not (lines (append failed rest) 63))
        ;; One that ended says a new title: only its own line, if any, does.
        (let ((threads (romacs-agent-log-threads-of (append failed rest) 50)))
          (dolist (old (list (car failed) (car rest)))
            (should-not (romacs-agent-log-threads-change threads old (plist-put (copy-sequence old) :title "new")))))
        ;; No one knows when the round began: what goes on is known all the same.
        (should (equal (lines (append failed (list asks)) nil) '("1 thread 1 waiting on you" "◆ last Asks you")))))))

(ert-deftest romacs-agent-log-threads-keep-what-is-settled-or-at-its-limit ()
  (cl-letf (((symbol-function 'romacs-working-mark) (lambda (&rest _) "~"))
            ((symbol-function 'float-time) (lambda (&optional of) (or of 1000.0))))
    (let ((child (romacs-agent--make :id "x" :title "x" :state 'running :input-seq 3 :settled-seq 3 :options '(:parent "L"))))
      (should (equal (romacs-agent-log-threads-tests--lines (list (romacs-agent-ui--child-row child)) nil)
                     '("1 thread" "~ x Working")))
      (setf (romacs-agent-state child) 'idle (romacs-agent-settled-seq child) nil)
      (dolist (case `((nil "Limit") (900.0 "Limit") (4600.0 ,(format-time-string "Limit until %H:%M" 4600.0))
                      (900000.0 ,(format-time-string "Limit until %b %-d" 900000.0))))
        (setf (romacs-agent-limited child) (list :text "limit" :resets (car case)))
        (let ((row (romacs-agent-ui--child-row child)))
          (should (equal (romacs-agent-log-threads-tests--lines (list row) nil 80) (list "1 thread" (concat "○ x " (cadr case)))))
          ;; Short of room, it says that much.
          (should (equal (romacs-agent-log-threads-tests--lines (list row) nil 26) '("1 thread" "○ x Limit"))))))))

(ert-deftest romacs-agent-log-threads-cut-a-title-last ()
  "Models show where no title is cut for them, the longest up to the edge;
each line fits its card, with its state at one stop."
  (cl-letf (((symbol-function 'romacs-working-mark) (lambda (&rest _) "~~")))
    (let ((rows (list (romacs-agent-log-threads-tests--row (make-string 35 ?t) 'working :harness 'claude :model "claude-opus-5-6")
                      (romacs-agent-log-threads-tests--row "short" 'watching :harness 'codex :model "gpt-6.3-astra")
                      (romacs-agent-log-threads-tests--row "none" 'question))))
      ;; 5 + 35 + 2 + 15 + 3 + 13 + 2, and the same without the model.
      (dolist (case '((75 35 (15 13)) (74 35 (15 nil)) (59 35 (15 nil)) (58 34 (15 nil)) (24 8 (7 nil))))
        (pcase-let* ((`(,width ,title ,columns) case))
          (should (equal (romacs-agent-log-threads-columns rows width) columns))
          (dolist (row rows)
            (let* ((line (romacs-agent-log-threads-line row "~~" columns width))
                   (stop (next-single-property-change 3 'display line)) (model (and (cadr columns) (plist-get row :model))))
              (should (equal (get-text-property stop 'display line)
                             `(space :align-to (- right ,(+ 2 (car columns) (if (cadr columns) (+ 3 (cadr columns)) 0))))))
              (should (= (string-width (substring line 3 stop)) (min title (length (plist-get row :title)))))
              (should (eq (and (string-match-p "opus-5-6\\|astra" line) t) (and model t)))
              (unless model
                (should (<= (string-width (substring line (1+ stop) -1)) (car columns))))))))
      ;; No room is kept for a model no row has.
      (should (equal (romacs-agent-log-threads-columns (last rows) 200) '(15 nil)))
      ;; Once all ended, the states are as wide as the longest.
      (should (equal (romacs-agent-log-threads-columns (list (romacs-agent-log-threads-tests--ended "broke" 60 t)) 200 t) '(6 nil))))))

(ert-deftest romacs-agent-log-threads-colour-only-what-needs-the-user-or-failed ()
  (dolist (key '(working approval question watching waiting queued limited ended))
    (let* ((row (romacs-agent-log-threads-tests--row "title" key :harness 'codex :model "gpt-6.3-astra" :resets 1.0
                                                     :inactive (if (eq key 'ended) 'failed 'idle)))
           (line (romacs-agent-log-threads-line row nil '(15 13) 120)) (at 0) (coloured nil))
      (while at
        (let ((face (get-text-property at 'face line)))
          (when (memq face '(romacs-agent-approval romacs-agent-error))
            (push (cons face (substring-no-properties line at (next-single-property-change at 'face line (length line)))) coloured)))
        (setq at (next-single-property-change at 'face line)))
      (should (equal (nreverse coloured)
                     (pcase key
                       ((or 'approval 'question)
                        `((romacs-agent-approval . ,(romacs-agent-glyph 'chip-you)) (romacs-agent-approval . ,(romacs-agent-log-threads-label row))))
                       ('ended `((romacs-agent-error . ,(romacs-agent-glyph 'failure)) (romacs-agent-error . "Failed")))))))))

(ert-deftest romacs-agent-log-threads-count-in-colour-only-those-that-failed ()
  "The count of those without a row fits a narrow card."
  (let* ((rows (append (mapcar (lambda (i) (romacs-agent-log-threads-tests--row (format "t%d" i) 'question :started i)) (number-sequence 1 9))
                       (list (romacs-agent-log-threads-tests--ended "broke" 60 t) (romacs-agent-log-threads-tests--ended "done" 61))))
         (threads (romacs-agent-log-threads-of rows 50)))
    (pcase-dolist (`(,width ,text) `((80 "2 more: 1 failed, 1 done") (20 ,(concat "2 more: 1 fa" (truncate-string-ellipsis)))))
      (let ((line (romacs-agent-log-threads-more threads width)))
        (should (equal (string-trim (substring-no-properties line)) text))
        (should (equal (seq-filter (lambda (at) (memq 'romacs-agent-error (ensure-list (get-text-property at 'face line))))
                                   (number-sequence 0 (1- (length line))))
                       (let ((at (string-search "1 fa" line)))
                         (number-sequence at (+ at (if (= width 20) (length "1 fa") (length "1 failed")) -1)))))))))

(ert-deftest romacs-agent-log-threads-open-from-their-counts ()
  "RET where threads are counted offers the round's, in the chat's order,
until the user writes again; the menu's digits have that order too."
  (romacs-agent-log-tests--with
    (ignore #'draw)
    (let ((romacs-agent--sessions (make-hash-table :test #'equal))
          (romacs-agent--children (make-hash-table :test #'equal))
          (offered nil))
      (puthash "L" session romacs-agent--sessions)
      (setq-local romacs-agent-log--session-id "L")
      (setf (romacs-agent-round-at session) 50.0)
      (dolist (spec '(("early" idle 10.0 20.0) ("ended" idle 11.0 60.0) ("second" running 30.0) ("first" running 12.0) ("asks" waiting-approval 40.0)
                      ("broke" idle 13.0 61.0 t)))
        (pcase-let* ((`(,id ,state ,created ,ended ,failed) spec)
                     (child (romacs-agent--make :id id :title id :state state :created created :ended-at ended :done-seq (if ended 1 0) :failed failed
                                                :input-seq 1 :dir temporary-file-directory :options '(:parent "L") :last-time created)))
          (puthash id child romacs-agent--sessions)
          (romacs-agent--index child)))
      (save-window-excursion
        (switch-to-buffer (current-buffer))
        (cl-flet ((show () (romacs-agent-ui--summarize-children session) (romacs-agent-log--activity-refresh))
                  (open-at (words)
                    (goto-char (point-min))
                    (when (search-forward words nil t)
                      (cl-letf (((symbol-function 'romacs-agent--read-ordered)
                                 (lambda (_prompt lines &rest _) (setq offered lines) (car lines)))
                                ((symbol-function 'romacs-agent-show) (lambda (shown &rest _) (romacs-agent-id shown))))
                        (call-interactively (key-binding (kbd "RET"))))))
                  (titles () (mapcar (lambda (line) (nth 1 (split-string line))) offered)))
          (show)
          (should (equal (romacs-agent-menu--workers) '("asks" "broke" "first" "second")))
          (dolist (line '("5 threads" "1 more: 1 done"))
            (setq offered nil)
            (open-at line)
            (should (equal (titles) '("asks" "broke" "first" "second" "ended"))))
          ;; One is cancelled at its work, as its parent does.
          (let ((child (gethash "second" romacs-agent--sessions)))
            (setf (romacs-agent-cancelled child) t)
            (romacs-agent--raise child (list :type 'status :text "cancelled" :time 65.0))
            (cl-letf (((symbol-function 'romacs-agent--stop-harness) #'ignore) ((symbol-function 'romacs-agent--set-stopped) #'ignore)
                      ((symbol-function 'romacs-agent--revoke) #'ignore))
              (romacs-agent-stop child)))
          (show)
          (open-at "2 more: 2 done")
          (should (equal (titles) '("asks" "broke" "first" "second" "ended")))
          (remhash "broke" romacs-agent--sessions)
          (dolist (id '("first" "asks"))
            (let ((child (gethash id romacs-agent--sessions)))
              (setf (romacs-agent-state child) 'idle (romacs-agent-done-seq child) 1 (romacs-agent-ended-at child) 70.0)))
          (show)
          (setq offered nil)
          (open-at "all done")
          (should (equal (sort (titles) #'string<) '("asks" "ended" "first" "second")))
          ;; Its user wrote again.
          (setf (romacs-agent-round-at session) 80.0)
          (romacs-agent-log--activity-refresh)
          (should-not (romacs-agent-log-activity-bounds)))))))

(provide 'romacs-agent-log-threads-tests)
;;; romacs-agent-log-threads-tests.el ends here
