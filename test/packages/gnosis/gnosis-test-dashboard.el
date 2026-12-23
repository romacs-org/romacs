;;; gnosis-test-dashboard.el --- Dashboard tests  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; What the dashboard shows: rows, statistics, filters, Back and tags.
;; Each test uses a temporary database.

;;; Code:
(require 'ert)
(require 'gnosis)
(require 'gnosis-review)
(require 'gnosis-dashboard)
(require 'gnosis-test-helpers)

(defmacro gnosis-test-with-dashboard-buffer (&rest body)
  "Run BODY with a dashboard buffer of its own.
Timers are kept in `timers', newest last, instead of run."
  (declare (indent 0) (debug t))
  `(let ((gnosis-dashboard-buffer-name "*Gnosis Dashboard Test*")
         timers)
     (ignore timers)
     (unwind-protect
         (save-window-excursion
           (cl-letf (((symbol-function 'run-with-timer)
                      (lambda (_delay _repeat function &rest args)
                        (setq timers (append timers (list (cons function args))))
                        nil))
                     ((symbol-function 'keymap-popup) #'ignore))
             ,@body))
       (when-let* ((buffer (get-buffer gnosis-dashboard-buffer-name)))
         (kill-buffer buffer)))))

(defun gnosis-test-dashboard--ids ()
  "The IDs of the rows drawn in the current view."
  (gnosis-dashboard--shown-ids))

;;; Statistics

(ert-deftest gnosis-test-dashboard-streak ()
  "A streak counts back from today or yesterday to the first missed day."
  (pcase-dolist (`(,expected . ,days) '(("0") ("1" -1) ("3" -1 -2 -3) ("1" 0)
                                        ("3" 0 -1 -2) ("1" -1 -3) ("1" 0 -2)))
    (ert-info ((format "%S" days))
      (should (equal expected
                     (gnosis-dashboard--streak
                      (mapcar (lambda (day) (gnosis--date-to-int (gnosis-date day))) days)))))))

(ert-deftest gnosis-test-dashboard-activity-renders-aggregate-evidence ()
  "Today, average, streak and history add imported days to reviews."
  (gnosis-test-with-db
    (let* ((today (gnosis--today-int))
           (yesterday (gnosis--date-to-int (gnosis-date -1)))
           (two-days-ago (gnosis--date-to-int (gnosis-date -2)))
           (id (gnosis-test--add-basic-thema "Q" "A"))
           (evidence (lambda ()
                       (list (gnosis-sqlite-select gnosis-db "SELECT * FROM review_activity_baseline")
                             (gnosis-sqlite-select gnosis-db "SELECT * FROM review_events"))))
           before)
      (gnosis-sqlite-execute
       gnosis-db "INSERT INTO review_activity_baseline VALUES (?, ?, ?), (?, ?, ?), (?, ?, ?)"
       (list two-days-ago 0 0 yesterday 2 1 today 5 1))
      (gnosis-scheduler-accept-review (make-string 64 ?a) id 'success 1000000 today)
      (setq before (funcall evidence))
      (with-temp-buffer
        (funcall gnosis-dashboard-module-today-stats)
        (funcall gnosis-dashboard-module-average-rev)
        (dolist (line '("Studied today: 6 attempts" "Reviews per active day: 4.00"
                        "Review streak: 2 days"))
          (should (string-search line (buffer-string)))))
      (unwind-protect
          (cl-letf (((symbol-function 'pop-to-buffer) #'ignore))
            (gnosis-dashboard-history)
            (with-current-buffer "*Gnosis History*"
              (should (equal `((,today "6" "2") (,yesterday "2" "1") (,two-days-ago "0" "0"))
                             (mapcar (lambda (entry)
                                       (list (car entry) (aref (cadr entry) 1) (aref (cadr entry) 2)))
                                     tabulated-list-entries)))))
        (when (get-buffer "*Gnosis History*") (kill-buffer "*Gnosis History*")))
      (should (equal before (funcall evidence))))))

(ert-deftest gnosis-test-dashboard-due-count-does-not-materialize-cards ()
  "Counting due cards returns aggregates, with the same new-card limit."
  (gnosis-test-with-db
    (should (= (gnosis-review-count-due) 0))
    (dotimes (i 600)
      (gnosis-test--add-basic-thema "Question" "Answer" nil nil (1+ i)))
    ;; Include due old, overdue, future and suspended cards in the oracle.
    (gnosis-sqlite-execute gnosis-db
                           "UPDATE scheduler_state SET reps = 1 WHERE thema_id <= 20")
    (gnosis-sqlite-execute gnosis-db
                           "UPDATE scheduler_state SET suspended = 1 WHERE thema_id = 1")
    (gnosis-sqlite-execute gnosis-db
                           "UPDATE scheduler_state SET due_day = ? WHERE thema_id = 2"
                           (list (1+ (gnosis--today-int))))
    (let ((gnosis-new-themata-limit -900))
      (should-error (gnosis-review-get--due-themata))
      (should-error (gnosis-review-count-due)))
    ;; 18 old cards are due, and 580 new ones up to the limit.
    (pcase-dolist (`(,limit . ,expected) '((nil . 598) (0 . 18) (7 . 25) (900 . 598)
                                          (-1 . 597) (-580 . 18)))
      (let* ((gnosis-new-themata-limit limit)
             (select (symbol-function 'gnosis-sqlite-select)))
        (should (= expected (length (gnosis-review-get--due-themata))))
        (with-temp-buffer
          (cl-letf (((symbol-function 'gnosis-sqlite-select)
                     (lambda (&rest args)
                       (let ((rows (apply select args)))
                         (should (<= (length rows) 2))
                         rows))))
            (funcall gnosis-dashboard-module-today-stats))
          (should (string-search (format "Due themata: %d " expected)
                                 (buffer-string))))))))

;;; Rows

(ert-deftest gnosis-test-dashboard-rows ()
  "Each card is one line in the order asked for, its last cell what is due."
  (gnosis-test-with-db
    (gnosis-test--add-basic-thema "See [[id:abc-123][My Node]]\nfor\tdetails" "alpha\nbeta"
                                  '("math" "algebra") nil 101)
    (gnosis-test--add-basic-thema "Overdue?" "yes" '("t") nil 102)
    (gnosis-test--add-basic-thema "Today?" "now" '("t") nil 103)
    (gnosis-test--add-basic-thema "Later?" "wait" '("t") nil 104)
    (gnosis-test--add-basic-thema "Resting?" "zz" '("t") nil 105 1)
    (let* ((day (lambda (offset) (gnosis-date offset)))
           (text (lambda (offset) (apply #'format "%04d-%02d-%02d" (funcall day offset)))))
      (pcase-dolist (`(,id . ,offset) '((102 . -1) (103 . 0) (104 . 3)))
        (gnosis-sqlite-execute
         gnosis-db "UPDATE scheduler_state SET reps = 1, due_day = ? WHERE thema_id = ?"
         (list (gnosis--date-to-int (funcall day offset)) id)))
      (let ((rows (let ((gnosis-sqlite--max-vars 4)) ; two queries
                    (gnosis-dashboard--output-themata '(104 101 999 105 103 102)))))
        (should (equal
                 `((104 ["Later?" "" "wait" "t" "Basic" ,(funcall text 3)])
                   (101 ["See My Node for details" "" "alpha beta" "algebra, math" "Basic" "New"])
                   (105 ["Resting?" "" "zz" "t" "Basic" "Suspended"])
                   (103 ["Today?" "" "now" "t" "Basic" ,(funcall text 0)])
                   (102 ["Overdue?" "" "yes" "t" "Basic" ,(funcall text -1)]))
                 rows))
        (should (equal '(gnosis-dashboard-scheduled gnosis-dashboard-new gnosis-dashboard-suspended
                                                    gnosis-dashboard-due gnosis-dashboard-overdue)
                       (mapcar (lambda (row) (get-text-property 0 'face (aref (cadr row) 5)))
                               rows)))))))

(ert-deftest gnosis-test-dashboard-columns-fill-the-width ()
  "The columns fill the window, never so narrow that a heading is cut."
  (dolist (width '(30 80 120 160))
    (ert-info ((format "%d" width))
      (let ((widths (mapcar #'cadr (gnosis-dashboard--compute-column-format width))))
        (when (>= width 80)
          (should (= width (+ 2 (* 5 2) (apply #'+ widths)))))
        (should (>= (nth 0 widths) 10))
        (should (>= (nth 1 widths) (length "Hypothesis")))
        (should (>= (nth 5 widths) (length "2026-12-10")))))))

(ert-deftest gnosis-test-dashboard-counts-sort-as-numbers ()
  "Tag and node counts sort by value: 2 before 10."
  (gnosis-test-with-db
    (dotimes (n 10)
      (gnosis-test--add-basic-thema "Q" "A" (if (< n 2) '("few" "many") '("many")) nil (1+ n)))
    (gnosis--insert-into 'nodes '(["a" "a.org" "Zeta" 0 nil "0" "a"]
                                  ["b" "b.org" "Eta" 0 nil "0" "b"]))
    (gnosis--insert-into 'thema-links (cl-loop for n from 1 to 10 collect (vector n "a")))
    (gnosis--insert-into 'thema-links '([1 "b"] [2 "b"]))
    (gnosis-test-with-dashboard-buffer
      (gnosis-dashboard-output-tags)
      (tabulated-list-sort 1)
      (should (equal '(("few" ["few" "2"]) ("many" ["many" "10"])) tabulated-list-entries))
      (should (equal '("few" "many") (gnosis-test-dashboard--ids)))
      (gnosis-dashboard-output-nodes)
      (gnosis-dashboard-nodes-sort-by-themata)
      (should (equal '("a" "b") (gnosis-test-dashboard--ids)))
      (gnosis-dashboard-nodes-sort-by-title)
      (should (equal '("b" "a") (gnosis-test-dashboard--ids))))))

(ert-deftest gnosis-test-dashboard-review-count-filters ()
  "New cards come from the whole collection, or from the view being filtered."
  (gnosis-test-with-db
    (pcase-dolist (`(,id . ,reps) '((101 . 0) (102 . 3) (103 . 5) (104 . 0)))
      (gnosis-test--add-basic-thema "Q" "A" nil nil id)
      (gnosis-update 'scheduler-state `(= reps ,reps) `(= thema-id ,id)))
    (gnosis-test-with-dashboard-buffer
      (pcase-dolist (`(,limit . ,expected) '((0 101 104) (3 101 102 104) (5 101 102 103 104)))
        (gnosis-dashboard-themata-show-new limit)
        (should (equal expected (sort (gnosis-test-dashboard--ids) #'<))))
      ;; RET at either prompt keeps the new cards alone.
      (cl-letf (((symbol-function 'read-number) (lambda (_ default &rest _) default))
                (current-prefix-arg '(4)))
        (dolist (command '(gnosis-dashboard-themata-show-new
                           gnosis-dashboard-filter-themata-by-reviews))
          (ert-info ((symbol-name command))
            (gnosis-dashboard-output-themata '(101 102 103 104))
            (call-interactively command)
            (should (equal '(101 104) (sort (gnosis-test-dashboard--ids) #'<))))))
      (gnosis-dashboard-output-themata '(101 102 103))
      (gnosis-dashboard-filter-themata-by-reviews 3)
      (should (equal '(101 102) (sort (gnosis-test-dashboard--ids) #'<))))))

;;; Back

(ert-deftest gnosis-test-dashboard-themata-back ()
  "Back from a filter restores the cards and the row, though loaded late."
  (gnosis-test-with-db
    (pcase-dolist (`(,id . ,text) '((1 . "Needle one") (2 . "Other") (3 . "Needle three")
                                    (4 . "Last")))
      (gnosis-test--add-basic-thema text "A" nil nil id))
    (dolist (gnosis-dashboard-render-chunk-size '(1 500))
      (gnosis-test-with-dashboard-buffer
        (cl-flet ((drain () (while timers
                              (let ((timer (pop timers))) (apply (car timer) (cdr timer))))))
          (gnosis-dashboard-output-themata '(3 2 1 4))
          (drain)
          (gnosis-dashboard--goto-id 4)
          (gnosis-dashboard-filter-themata "Needle")
          (drain)
          (should (equal '(3 1) gnosis-dashboard-themata-current-ids))
          (gnosis-dashboard-themata-back)
          (drain)
          (should (equal '(3 2 1 4) (gnosis-test-dashboard--ids)))
          (should (equal 4 (tabulated-list-get-id))))))))

(ert-deftest gnosis-test-dashboard-back-crosses-view-modes ()
  "Back returns from cards to the nodes or filtered tags they came from."
  (gnosis-test-with-db
    (gnosis-test--add-basic-thema "Q1" "A1" '("alpha") nil 1)
    (gnosis-test--add-basic-thema "Q2" "A2" '("alpine") nil 2)
    (gnosis-test--add-basic-thema "Q3" "A3" '("beta") nil 3)
    (gnosis--insert-into 'nodes '(["n1" "one.org" "One" 0 nil "0" "one"]
                                  ["n2" "two.org" "Two" 0 nil "0" "two"]))
    (gnosis--insert-into 'node-links '(["n1" "n2"]))
    (gnosis--insert-into 'thema-links '([1 "n1"]))
    (gnosis-test-with-dashboard-buffer
      (gnosis-dashboard-output-nodes)
      (gnosis-dashboard--goto-id "n1")
      (gnosis-dashboard-nodes-show-links)
      (should (equal '("n2") gnosis-dashboard-nodes-current-ids))
      (gnosis-dashboard-nodes-back)
      (should (equal "n1" (tabulated-list-get-id)))
      (gnosis-dashboard-nodes-show-themata-links)
      (should (equal '(1) gnosis-dashboard-themata-current-ids))
      (gnosis-dashboard-themata-back)
      (should (eq major-mode 'gnosis-dashboard-nodes-mode))
      (should (equal '("n1" "n2") (sort (gnosis-test-dashboard--ids) #'string<)))
      (should (equal "n1" (tabulated-list-get-id)))
      (gnosis-dashboard-output-tags)
      (gnosis-dashboard-filter-tags "^a")
      (gnosis-dashboard--goto-id "alpine")
      (gnosis-dashboard-tag-view-themata)
      (should (equal '(2) gnosis-dashboard-themata-current-ids))
      (gnosis-dashboard-themata-back)
      (should (eq major-mode 'gnosis-dashboard-tags-mode))
      (should (equal '("alpha" "alpine") (sort (gnosis-test-dashboard--ids) #'string<)))
      (should (equal "alpine" (tabulated-list-get-id))))))

(ert-deftest gnosis-test-dashboard-view-by-tags-back ()
  "Back from the home's tag filter shows the tags there were, even none."
  (dolist (tags '(("alpha" "beta") nil))
    (ert-info ((format "%S" tags))
      (gnosis-test-with-db
        (gnosis-test--add-basic-thema "Q1" "A1" tags)
        (unless tags (gnosis-sqlite-execute gnosis-db "DELETE FROM thema_tag"))
        (gnosis-test-with-dashboard-buffer
          (cl-letf (((symbol-function 'gnosis-tags-filter-prompt)
                     (lambda () (list (and tags '("alpha"))))))
            (gnosis-dashboard)
            (set-buffer gnosis-dashboard-buffer-name)
            (gnosis-dashboard-view-by-tags))
          (gnosis-test--add-basic-thema "Q2" "A2" '("new"))
          (gnosis-dashboard-themata-back)
          (should (eq major-mode 'gnosis-dashboard-tags-mode))
          (should (equal tags (sort (copy-sequence gnosis-dashboard-tags-current)
                                    #'string<))))))))

;;; Late work

(ert-deftest gnosis-test-dashboard-late-work-spares-later-views ()
  "Cards or statistics that load late leave the view shown since alone."
  (gnosis-test-with-db
    (gnosis-test--add-basic-thema "First" "A" '("tag") nil 1)
    (gnosis-test--add-basic-thema "Second" "A" '("tag") nil 2)
    (gnosis-test--add-basic-thema "Third" "A" '("tag") nil 3)
    (pcase-dolist (`(,start . ,later) '((rows . tags) (rows . nodes) (rows . themata)
                                        (statistics . tags) (statistics . nodes)))
      (ert-info ((format "%s then %s" start later))
        (let ((gnosis-dashboard-render-chunk-size 1))
          (gnosis-test-with-dashboard-buffer
            (if (eq start 'rows) (gnosis-dashboard-output-themata '(1 2))
              (gnosis-dashboard))
            (let ((late (pop timers)))
              (should late)
              (pcase later
                ('tags (gnosis-dashboard-output-tags))
                ('nodes (gnosis-dashboard-output-nodes))
                ('themata (gnosis-dashboard-output-themata '(3 1))))
              (let ((shown (list major-mode (buffer-string) (copy-tree tabulated-list-entries))))
                (apply (car late) (cdr late))
                (should (equal shown (list major-mode (buffer-string)
                                           tabulated-list-entries)))))))))))

;;; Tags

(ert-deftest gnosis-test-tag-rename ()
  "Renaming or merging tags leaves every card its tags, each once."
  (pcase-dolist
      (`(,pairs ,first ,second . ,expected)
       '((("old" . "new") ("old") ("old" "other") ("new") ("new" "other"))
         ;; The first card has the new tag already.
         (("old" . "new") ("old" "new") ("old") ("new") ("new"))
         ((("01_Math" . "Math") ("02_History" . "History"))
          ("01_Math" "Science") ("01_Math" "02_History") ("Math" "Science") ("History" "Math"))
         ((("01_Math" . "Math") ("02_Math" . "Math")) ("01_Math" "02_Math") ("Math") ("Math") ("Math"))
         ;; An empty name deletes the tag.
         ((("42" . "")) ("42" "Math") ("42") ("Math") nil)))
    (ert-info ((format "%S %S %S" pairs first second))
      (gnosis-test-with-db
        (gnosis-test--add-basic-thema "Q1" "A1" first nil 1)
        (gnosis-test--add-basic-thema "Q2" "A2" second nil 2)
        (if (stringp (car pairs)) (gnosis-tag-rename (car pairs) (cdr pairs))
          (let ((gnosis-sqlite--max-vars 2)) ; one insert for each pair
            (gnosis--tag-rename-batch pairs)))
        (should (equal expected
                       (cl-loop for id in '(1 2)
                                collect (sort (gnosis-select 'tag 'thema-tag `(= thema-id ,id) t)
                                              #'string<)))))))
  (gnosis-test-with-db
    (gnosis-test--add-basic-thema "Q1" "A1" '("foo"))
    (should-error (gnosis-tag-rename "foo" "foo") :type 'user-error)
    (should (equal '("foo") (gnosis-select 'tag 'thema-tag nil t)))))

(ert-deftest gnosis-test-tag-merge-case-duplicates ()
  "Spellings that differ by case become the one most cards use."
  (gnosis-test-with-db
    (gnosis-test--add-basic-thema "Q1" "A" '("math" "Other") nil 1)
    (gnosis-test--add-basic-thema "Q2" "A" '("Math") nil 2)
    (gnosis-test--add-basic-thema "Q3" "A" '("Math" "math") nil 3)
    (gnosis-test--add-basic-thema "Q4" "A" '("Math") nil 4)
    (gnosis-test-with-dashboard-buffer
      (gnosis-dashboard-output-tags)
      (cl-letf (((symbol-function 'y-or-n-p) #'always))
        (call-interactively (local-key-binding (kbd "C"))))
      (should (equal '(("Math" ["Math" "4"]) ("Other" ["Other" "1"]))
                     (sort (copy-sequence tabulated-list-entries)
                           (lambda (a b) (string< (car a) (car b)))))))))

(provide 'gnosis-test-dashboard)

;;; gnosis-test-dashboard.el ends here
