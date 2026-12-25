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
    (split-string (substring-no-properties (romacs-agent-test-activity-lines rows 80 since)) "\n" t)))

(ert-deftest romacs-agent-log-threads-count-the-round ()
  (cl-letf (((symbol-function 'romacs-working-mark) (lambda (&rest _) "~")))
    (let ((open (mapcar (lambda (i) (romacs-agent-log-threads-tests--row (format "t%d" i) 'working :started (- 100 i) :time i))
                        (number-sequence 1 9)))
          (asks (romacs-agent-log-threads-tests--row "last" 'question :started 200 :time 1))
          (ended (list (romacs-agent-log-threads-tests--ended "done" 60) (romacs-agent-log-threads-tests--ended "broke" 61 t)
                       (romacs-agent-log-threads-tests--ended "before" 49 t)
                       ;; An old record that does not say when.
                       (romacs-agent-log-threads-tests--ended "unknown" nil t))))
      ;; The one that asks, then the others as they started; the rest are counted.
      (should (equal (romacs-agent-log-threads-tests--lines (append open (list asks) ended) 50)
                     (append '("12 threads 1 waiting on you" "◆ last Asks you")
                             (mapcar (lambda (i) (format "~ t%d Working" i)) (number-sequence 9 3 -1))
                             '("4 more, 1 failed"))))
      ;; None that needs the user is only counted.
      (should (equal (length (romacs-agent-log-threads-tests--lines
                              (mapcar (lambda (row) (plist-put (copy-sequence row) :key 'approval)) (append open (list asks))) 50))
                     11))
      ;; All ended, one line says so until the user writes again.
      (should (equal (romacs-agent-log-threads-tests--lines ended 50) '("2 threads 1 failed")))
      (should (equal (romacs-agent-log-threads-tests--lines (take 1 ended) 50) '("1 thread all done")))
      (should-not (romacs-agent-log-threads-tests--lines ended 62))
      ;; No one knows when the round began: what goes on is known all the same.
      (should (equal (romacs-agent-log-threads-tests--lines (cons asks ended) nil) '("1 thread 1 waiting on you" "◆ last Asks you"))))))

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
          (should (equal (romacs-agent-log-threads-tests--lines (list row) nil 120) (list "1 thread" (concat "○ x " (cadr case)))))
          ;; Short of room, it says that much.
          (should (equal (romacs-agent-log-threads-tests--lines (list row) nil 80) '("1 thread" "○ x Limit"))))))))

(ert-deftest romacs-agent-log-threads-give-up-the-model-before-the-title ()
  "Each line fits a card of any width, its state whole and at one stop."
  (cl-letf (((symbol-function 'romacs-working-mark) (lambda (&rest _) "~~")))
    (dolist (case '((120 "opus-5-6") (64 "opus-5-6") (63 nil) (40 nil)))
      (pcase-let* ((`(,width ,model) case)
                   (row (romacs-agent-log-threads-tests--row (make-string 90 ?t) 'working
                                                             :harness 'claude :model "claude-opus-5-6"))
                   (line (romacs-agent-log-threads-line row "~~" width))
                   (at (string-search "Working" line))
                   ;; The stop before the state, in columns from the card's left edge.
                   (`(space :align-to (- right ,left)) (get-text-property (1- at) 'display line))
                   (stop (- width left)))
        (should (eq (and (string-search "opus-5-6" line) t) (and model t)))
        ;; A mark and a space, the title, and two columns free before the state.
        (should (string-search (truncate-string-ellipsis) line))
        (should (= (+ 5 (string-width (substring line 3 (1- at))) 2) stop))
        (should (<= (+ stop (length "Waits for a job")) (- width 2)))))))

(ert-deftest romacs-agent-log-threads-colour-only-those-that-need-the-user ()
  (dolist (key '(working approval question watching waiting queued limited))
    (let* ((row (romacs-agent-log-threads-tests--row "title" key :harness 'codex :model "gpt-6.3-astra" :resets 1.0))
           (line (romacs-agent-log-threads-line row nil 120)) (at 0) (coloured nil))
      (while at
        (when (eq (get-text-property at 'face line) 'romacs-agent-approval)
          (push (substring-no-properties line at (next-single-property-change at 'face line (length line))) coloured))
        (setq at (next-single-property-change at 'face line)))
      (should (equal (nreverse coloured)
                     (when (romacs-agent-log-threads-asks-p row)
                       (list (romacs-agent-glyph 'chip-you) (romacs-agent-log-threads-label row))))))))

(ert-deftest romacs-agent-log-threads-open-from-their-counts ()
  "RET where threads are counted offers the round's, in the chat's order,
until the user writes again; the menu's digits have that order too."
  (romacs-agent-log-tests--with
    (let ((romacs-agent--sessions (make-hash-table :test #'equal))
          (romacs-agent--children (make-hash-table :test #'equal))
          (offered nil))
      (puthash "L" session romacs-agent--sessions)
      (setq-local romacs-agent-log--session-id "L")
      (setf (romacs-agent-round-at session) 50.0)
      (dolist (spec '(("early" idle 10.0 20.0) ("ended" idle 11.0 60.0) ("second" running 30.0) ("first" running 12.0) ("asks" waiting-approval 40.0)))
        (pcase-let* ((`(,id ,state ,created ,ended) spec)
                     (child (romacs-agent--make :id id :title id :state state :created created :ended-at ended :done-seq (if ended 1 0)
                                                :options '(:parent "L") :last-time created)))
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
          (should (equal (romacs-agent-menu--workers) '("asks" "first" "second")))
          (open-at "1 more")
          (should (equal (titles) '("asks" "first" "second" "ended")))
          (dolist (id '("second" "first" "asks"))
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
