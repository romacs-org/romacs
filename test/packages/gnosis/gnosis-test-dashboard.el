;;; gnosis-test-dashboard.el --- Dashboard tests  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Tests for gnosis-dashboard.el functionality.
;; Uses a temporary SQLite database so the user's real DB is untouched.

;;; Code:
(require 'ert)
(require 'gnosis)
(require 'gnosis-review)
(require 'gnosis-dashboard-table)
(require 'gnosis-dashboard)

(defvar gnosis-dashboard--history)

(require 'gnosis-test-helpers)

;; ──────────────────────────────────────────────────────────
;; Dashboard-specific test helpers
;; ──────────────────────────────────────────────────────────

(defmacro gnosis-test-with-dashboard-state (&rest body)
  "Run BODY with isolated dashboard selection and navigation state."
  (declare (indent 0) (debug t))
  `(let ((gnosis-dashboard--selected-ids nil)
         (gnosis-dashboard--history nil))
     ,@body))

(defmacro gnosis-test-with-dashboard-buffer (&rest body)
  "Run BODY in a temporary dashboard buffer with tabulated-list-mode.
Stubs `pop-to-buffer-same-window' so tests work in batch mode.
Includes `gnosis-test-with-dashboard-state' for isolation."
  (declare (indent 0) (debug t))
  `(gnosis-test-with-dashboard-state
    (let ((gnosis-dashboard-buffer-name "*Gnosis Dashboard Test*"))
      (with-current-buffer (get-buffer-create gnosis-dashboard-buffer-name)
        (gnosis-dashboard-mode))
      (cl-letf (((symbol-function 'pop-to-buffer-same-window)
                 (lambda (buf &rest _) (set-buffer (get-buffer-create buf)))))
        (unwind-protect
            (progn ,@body)
          (when (get-buffer gnosis-dashboard-buffer-name)
            (kill-buffer gnosis-dashboard-buffer-name)))))))

(defun gnosis-test--add-link (thema-id node-id)
  "Insert a link from THEMA-ID to NODE-ID string."
  (gnosis--insert-into 'thema-links `([,thema-id ,node-id])))

;; ──────────────────────────────────────────────────────────
;; Pure function tests
;; ──────────────────────────────────────────────────────────

(ert-deftest gnosis-test-dashboard-streak-gap ()
  "A gap in dates stops the streak."
  ;; Yesterday and 3-days-ago, but NOT 2-days-ago
  (let ((dates (list (gnosis--date-to-int (gnosis-date -1))
                     (gnosis--date-to-int (gnosis-date -3)))))
    (should (equal (gnosis-dashboard--streak dates) "1"))))

(ert-deftest gnosis-test-dashboard-activity-renders-aggregate-evidence ()
  "Render today, average, streak, and history from aggregate activity."
  (gnosis-test-with-db
   (let* ((today (gnosis--today-int))
          (yesterday (gnosis--date-to-int (gnosis-date -1)))
          (two-days-ago (gnosis--date-to-int (gnosis-date -2)))
          (id (gnosis-test--add-basic-thema "Q" "A")))
     (gnosis-sqlite-execute
      gnosis-db
      "INSERT INTO review_activity_baseline
         VALUES (?, ?, ?), (?, ?, ?), (?, ?, ?)"
      (list two-days-ago 0 0 yesterday 2 1 today 5 1))
     (gnosis-scheduler-accept-review
      (make-string 64 ?a) id 'success 1000000 today)
     (let ((before
            (list
             (gnosis-sqlite-select
              gnosis-db "SELECT * FROM review_activity_baseline")
             (gnosis-sqlite-select gnosis-db "SELECT * FROM review_events"))))
       (with-temp-buffer
         (funcall gnosis-dashboard-module-today-stats)
         (funcall gnosis-dashboard-module-average-rev)
         (should (string-search "Studied today: 6 attempts" (buffer-string)))
         (should (string-search "Reviews per active day: 4.00" (buffer-string)))
         (should (string-search "Review streak: 2 days" (buffer-string))))
       (unwind-protect
           (cl-letf (((symbol-function 'pop-to-buffer) #'ignore))
             (gnosis-dashboard-history)
             (with-current-buffer "*Gnosis History*"
               (should (equal (list today yesterday two-days-ago)
                              (mapcar #'car tabulated-list-entries)))
               (should
                (equal '(("6" "2") ("2" "1") ("0" "0"))
                       (mapcar
                        (lambda (entry)
                          (mapcar #'substring-no-properties
                                  (list (aref (cadr entry) 1)
                                        (aref (cadr entry) 2))))
                        tabulated-list-entries)))))
         (when (get-buffer "*Gnosis History*")
           (kill-buffer "*Gnosis History*")))
       (should
        (equal before
               (list
                (gnosis-sqlite-select
                 gnosis-db "SELECT * FROM review_activity_baseline")
                (gnosis-sqlite-select gnosis-db "SELECT * FROM review_events"))))))))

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
    (dolist (limit '(nil 0 7 900 -1 -580))
      (let* ((gnosis-new-themata-limit limit)
             (expected (length (gnosis-review-get--due-themata)))
             (select (symbol-function 'gnosis-sqlite-select)))
        (with-temp-buffer
          (cl-letf (((symbol-function 'gnosis-sqlite-select)
                     (lambda (&rest args)
                       (let ((rows (apply select args)))
                         (should (<= (length rows) 2))
                         rows))))
            (funcall gnosis-dashboard-module-today-stats))
          (should (string-search (format "Due themata: %d " expected)
                                 (buffer-string))))))))

(ert-deftest gnosis-test-dashboard-sort-total-themata ()
  "Sort entries by column index 1 (total themata count)."
  (let ((entry-small '("tag-a" ["tag-a" "5"]))
        (entry-large '("tag-b" ["tag-b" "20"])))
    (should (gnosis-dashboard-sort-total-themata entry-small entry-large))
    (should-not (gnosis-dashboard-sort-total-themata entry-large entry-small))))

;; ──────────────────────────────────────────────────────────
;; Data-formatting function tests
;; ──────────────────────────────────────────────────────────

(ert-deftest gnosis-test-dashboard-output-themata-due ()
  "Reviewed themata distinguish overdue dates from due-today and future dates."
  (gnosis-test-with-db
   (gnosis-test-with-dashboard-state
    (let ((id (gnosis-test--add-basic-thema "Q?" "A")))
      (dolist (case '((-1 . gnosis-dashboard-overdue)
                      (0 . gnosis-dashboard-due)
                      (3 . gnosis-dashboard-scheduled)))
        (let ((offset (car case))
              (expected-face (cdr case)))
          (gnosis-sqlite-execute
           gnosis-db "UPDATE scheduler_state SET reps = 1, due_day = ? WHERE thema_id = ?"
           (list (gnosis--date-to-int (gnosis-date offset)) id))
          (let ((due (aref (cadar (gnosis-dashboard--output-themata (list id))) 5)))
            (should (equal due (apply #'format "%04d-%02d-%02d" (gnosis-date offset))))
            (should (eq expected-face (get-text-property 0 'face due))))))))))

(ert-deftest gnosis-test-dashboard-suspend-tag-refreshes-entry ()
  "Suspend-by-tag makes the next formatted entry reflect SQLite state."
  (gnosis-test-with-db
   (gnosis-test-with-dashboard-buffer
    (let ((id (gnosis-test--add-basic-thema "Q?" "A" '("math"))))
      (should (equal
               (aref (cadar (gnosis-dashboard--output-themata (list id))) 5)
               "New"))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
        (let ((current-prefix-arg nil))
          (gnosis-dashboard-output-tags)
          (call-interactively (local-key-binding (kbd "s")))))
      (should (= (gnosis-get 'suspended 'scheduler-state
                             `(= thema-id ,id)) 1))
      (should (equal
               (aref (cadar (gnosis-dashboard--output-themata (list id))) 5)
               "Suspended"))))))

(ert-deftest gnosis-test-dashboard-output-themata-strips-org-links ()
  "Org-mode links in keimenon are simplified to description only."
  (gnosis-test-with-db
   (gnosis-test-with-dashboard-state
    (let* ((id1 (gnosis-test--add-basic-thema
                 "See [[id:abc-123][My Node]] for details" "A"))
           (entries (gnosis-dashboard--output-themata (list id1)))
           (vec (cadr (car entries))))
      ;; Link syntax removed, description kept
      (should (string-search "My Node" (aref vec 0)))
      (should-not (string-search "[[id:" (aref vec 0)))))))

(ert-deftest gnosis-test-dashboard-output-tag ()
  "Output-tag returns (tag count-string)."
  (gnosis-test-with-db
   (gnosis-test--add-basic-thema "Q1" "A1" '("math"))
   (gnosis-test--add-basic-thema "Q2" "A2" '("math" "geo"))
   (gnosis-test--add-basic-thema "Q3" "A3" '("geo"))
   (let ((result (gnosis-dashboard-output-tag "math")))
     (should (equal (car result) "math"))
     (should (equal (cadr result) "2")))
   (let ((result (gnosis-dashboard-output-tag "geo")))
     (should (equal (cadr result) "2")))))

(ert-deftest gnosis-test-dashboard-get-themata-links ()
  "Get-themata-links returns thema IDs linked to a node."
  (gnosis-test-with-db
   (let* ((id1 (gnosis-test--add-basic-thema "Q1" "A1"))
          (id2 (gnosis-test--add-basic-thema "Q2" "A2"))
          (_id3 (gnosis-test--add-basic-thema "Q3" "A3"))
          (node-id "fake-node-uuid"))
     ;; Link two themata to the node
     (gnosis-test--add-link id1 node-id)
     (gnosis-test--add-link id2 node-id)
     (let ((result (gnosis-dashboard-get-themata-links node-id)))
       (should (= (length result) 2))
       ;; source column is TEXT but returns integers
       (should (member id1 result))
       (should (member id2 result))))))

;; ──────────────────────────────────────────────────────────
;; Entry manipulation tests
;; ──────────────────────────────────────────────────────────

(ert-deftest gnosis-test-dashboard-remove-entries ()
  "Remove-entries removes matching entries and updates thema-ids."
  (gnosis-test-with-db
   (let* ((id1 (gnosis-test--add-basic-thema "Q1" "A1"))
          (id2 (gnosis-test--add-basic-thema "Q2" "A2"))
          (id3 (gnosis-test--add-basic-thema "Q3" "A3")))
     (gnosis-test-with-dashboard-buffer
      (with-current-buffer gnosis-dashboard-buffer-name
        (gnosis-dashboard-themata-mode)
        (setq tabulated-list-format [("Col" 10 t)])
        (tabulated-list-init-header)
        (setq tabulated-list-entries
              (list (list id1 ["Q1"]) (list id2 ["Q2"]) (list id3 ["Q3"])))
        (setq gnosis-dashboard-themata-current-ids (list id1 id2 id3))
        (tabulated-list-print t)
        ;; Remove id2
        (gnosis-dashboard--remove-entries (list id2))
        ;; Two entries remain
        (should (= (length tabulated-list-entries) 2))
        (should-not (cl-find id2 tabulated-list-entries :key #'car))
        ;; Current view state is updated with the rendered entries.
        (should-not (member id2 gnosis-dashboard-themata-current-ids)))))))

(ert-deftest gnosis-test-dashboard-update-entries ()
  "Update-entries refreshes data from DB for specified IDs."
  (gnosis-test-with-db
   (let* ((id1 (gnosis-test--add-basic-thema "Original Q" "A1")))
     (gnosis-test-with-dashboard-buffer
      (with-current-buffer gnosis-dashboard-buffer-name
        (gnosis-dashboard-themata-mode)
        (setq tabulated-list-format [("K" 10 t) ("H" 10 t) ("A" 10 t)
                                     ("T" 10 t) ("Ty" 10 t) ("S" 5 t)])
        (tabulated-list-init-header)
        ;; Initial entries from DB
        (let ((initial (gnosis-dashboard--output-themata (list id1))))
          (setq tabulated-list-entries initial)
          (tabulated-list-print t)
          ;; Modify the thema in DB
          (gnosis-update 'themata '(= keimenon "Updated Q") `(= id ,id1))
          ;; Refresh
          (gnosis-dashboard--update-entries (list id1))
          ;; Entry should reflect the update
          (let* ((entry (cl-find id1 tabulated-list-entries :key #'car))
                 (vec (cadr entry)))
            (should (string-search "Updated Q" (aref vec 0))))))))))

;; ──────────────────────────────────────────────────────────
;; Buffer rendering tests
;; ──────────────────────────────────────────────────────────

;; ──────────────────────────────────────────────────────────
;; Mark/selection tests
;; ──────────────────────────────────────────────────────────

(ert-deftest gnosis-test-dashboard-mark-all-and-unmark ()
  "Mark-all collects all IDs, unmark-all clears them."
  (gnosis-test-with-db
   (let* ((id1 (gnosis-test--add-basic-thema "Q1" "A1"))
          (id2 (gnosis-test--add-basic-thema "Q2" "A2")))
     (gnosis-test-with-dashboard-buffer
      (gnosis-dashboard-output-themata (list id1 id2))
      (with-current-buffer gnosis-dashboard-buffer-name
        ;; Mark all
        (gnosis-dashboard-mark-all)
        (should (= (length gnosis-dashboard--selected-ids) 2))
        ;; Unmark all
        (gnosis-dashboard-unmark-all)
        (should (null gnosis-dashboard--selected-ids)))))))

;; ──────────────────────────────────────────────────────────
;; Review count filter tests
;; ──────────────────────────────────────────────────────────

(defun gnosis-test--set-review-count (id n)
  "Set authoritative review count N for thema ID."
  (gnosis-update 'scheduler-state `(= reps ,n) `(= thema-id ,id)))

(ert-deftest gnosis-test-get-themata-by-reviews-with-subset ()
  "Get themata by review count restricted to a subset."
  (gnosis-test-with-db
   (let* ((id1 (gnosis-test--add-basic-thema "Q1" "A1"))
          (id2 (gnosis-test--add-basic-thema "Q2" "A2"))
          (id3 (gnosis-test--add-basic-thema "Q3" "A3")))
     ;; All at n=0
     (gnosis-test--set-review-count id3 5)
     ;; Restrict to id1 and id3 with max-reviews=0
     (let ((result (gnosis-get-themata-by-reviews 0 (list id1 id3))))
       (should (= (length result) 1))
       (should (member id1 result))))))

(ert-deftest gnosis-test-dashboard-show-new-renders ()
  "Show-new renders matching themata in the dashboard."
  (gnosis-test-with-db
   (let* ((id1 (gnosis-test--add-basic-thema "New Q" "A1"))
          (id2 (gnosis-test--add-basic-thema "Old Q" "A2")))
     (gnosis-test--set-review-count id2 5)
     (gnosis-test-with-dashboard-buffer
      (gnosis-dashboard-themata-show-new 0)
      (with-current-buffer gnosis-dashboard-buffer-name
        (should (eq major-mode 'gnosis-dashboard-themata-mode))
        (should (= (length tabulated-list-entries) 1))
        (should (equal (caar tabulated-list-entries) id1)))))))

(ert-deftest gnosis-test-dashboard-filter-by-reviews ()
  "Filter current themata by review count."
  (gnosis-test-with-db
   (let* ((id1 (gnosis-test--add-basic-thema "Q1" "A1"))
          (id2 (gnosis-test--add-basic-thema "Q2" "A2"))
          (id3 (gnosis-test--add-basic-thema "Q3" "A3")))
     (gnosis-test--set-review-count id2 2)
     (gnosis-test--set-review-count id3 5)
     (gnosis-test-with-dashboard-buffer
      ;; Start with all themata displayed
      (gnosis-dashboard-output-themata (list id1 id2 id3))
      (with-current-buffer gnosis-dashboard-buffer-name
        (should (= (length tabulated-list-entries) 3))
        ;; Filter to max 2 reviews
        (gnosis-dashboard-filter-themata-by-reviews 2)
        (should (= (length tabulated-list-entries) 2))
        (let ((displayed-ids (mapcar #'car tabulated-list-entries)))
          (should (member id1 displayed-ids))
          (should (member id2 displayed-ids))
          (should-not (member id3 displayed-ids))))))))

(ert-deftest gnosis-test-dashboard-themata-back-restores-view-and-point ()
  "Themata Back restores the previous IDs and point."
  (gnosis-test-with-db
    (let* ((id1 (gnosis-test--add-basic-thema "Needle" "A1"))
           (id2 (gnosis-test--add-basic-thema "Other" "A2"))
           (ids (list id1 id2)))
      (gnosis-test-with-dashboard-buffer
        (gnosis-dashboard-output-themata ids)
        (with-current-buffer gnosis-dashboard-buffer-name
          (gnosis-dashboard--goto-id id2)
          (gnosis-dashboard-filter-themata "Needle")
          (should (equal gnosis-dashboard-themata-current-ids (list id1)))
          (gnosis-dashboard-themata-back)
          (should (equal gnosis-dashboard-themata-current-ids ids))
          (should (equal (tabulated-list-get-id) id2)))))))

(ert-deftest gnosis-test-dashboard-themata-back-restores-deferred-point ()
  "Themata Back restores point after progressive rendering finishes."
  (gnosis-test-with-db
    (let* ((id1 (gnosis-test--add-basic-thema "Needle" "A1"))
           (id2 (gnosis-test--add-basic-thema "Other 2" "A2"))
           (id3 (gnosis-test--add-basic-thema "Other 3" "A3"))
           (id4 (gnosis-test--add-basic-thema "Other 4" "A4"))
           (ids (list id1 id2 id3 id4))
           (gnosis-dashboard-render-chunk-size 1)
           timers)
      (gnosis-test-with-dashboard-buffer
        (cl-letf (((symbol-function 'run-with-timer)
                   (lambda (_seconds _repeat function &rest args)
                     (setq timers
                           (append timers (list (cons function args)))))))
          (cl-labels ((drain-timers ()
                        (while timers
                          (pcase-let ((`(,function . ,args) (pop timers)))
                            (apply function args)))))
            (gnosis-dashboard-output-themata ids)
            (drain-timers)
            (with-current-buffer gnosis-dashboard-buffer-name
              (gnosis-dashboard--goto-id id4)
              (gnosis-dashboard-filter-themata "Needle")
              (gnosis-dashboard-themata-back)
              (drain-timers)
              (should (equal (tabulated-list-get-id) id4)))))))))

(ert-deftest gnosis-test-dashboard-filtered-tags-survive-cross-mode-back ()
  "Back from a thema restores the filtered tag view and point."
  (gnosis-test-with-db
    (gnosis-test--add-basic-thema "Q1" "A1" '("alpha"))
    (gnosis-test--add-basic-thema "Q2" "A2" '("alpine"))
    (gnosis-test--add-basic-thema "Q3" "A3" '("beta"))
    (gnosis-test-with-dashboard-buffer
      (gnosis-dashboard-output-tags)
      (with-current-buffer gnosis-dashboard-buffer-name
        (gnosis-dashboard-filter-tags "^a")
        (gnosis-dashboard--goto-id "alpine")
        (gnosis-dashboard-tag-view-themata)
        (should (eq major-mode 'gnosis-dashboard-themata-mode))
        (gnosis-dashboard-themata-back)
        (should (eq major-mode 'gnosis-dashboard-tags-mode))
        (should (equal (sort (copy-sequence gnosis-dashboard-tags-current)
                             #'string<)
                       '("alpha" "alpine")))
        (should (equal (tabulated-list-get-id) "alpine"))))))

(ert-deftest gnosis-test-dashboard-view-by-tags-back-restores-all-tags ()
  "Back from main tag filtering restores the complete tags view."
  (gnosis-test-with-db
    (gnosis-test--add-basic-thema "Q1" "A1" '("alpha"))
    (gnosis-test--add-basic-thema "Q2" "A2" '("beta"))
    (gnosis-test-with-dashboard-buffer
      (cl-letf (((symbol-function 'run-with-timer) #'ignore)
                ((symbol-function 'keymap-popup) #'ignore)
                ((symbol-function 'gnosis-tags-filter-prompt)
                 (lambda () '(("alpha") . nil))))
        (gnosis-dashboard)
        (with-current-buffer gnosis-dashboard-buffer-name
          (should (eq major-mode 'gnosis-dashboard-mode))
          (gnosis-dashboard-view-by-tags)
          (let ((view (car gnosis-dashboard--history)))
            (should (eq (plist-get view :type) 'tags))
            (should-not (plist-get view :id))
            (should (equal (sort (copy-sequence (plist-get view :items))
                                 #'string<)
                           '("alpha" "beta"))))
          (gnosis-dashboard-themata-back)
          (should (eq major-mode 'gnosis-dashboard-tags-mode))
          (should (equal (sort (copy-sequence gnosis-dashboard-tags-current)
                               #'string<)
                         '("alpha" "beta")))
          (should (= (point) (point-min))))))))

(ert-deftest gnosis-test-dashboard-view-by-tags-back-restores-empty-tags ()
  "Back from accepted main filtering restores an empty tags view."
  (gnosis-test-with-db
    (gnosis-test--add-basic-thema "Q1" "A1")
    (gnosis-sqlite-execute gnosis-db "DELETE FROM thema_tag")
    (gnosis-test-with-dashboard-buffer
      (cl-letf (((symbol-function 'run-with-timer) #'ignore)
                ((symbol-function 'keymap-popup) #'ignore)
                ((symbol-function 'gnosis-tags-filter-prompt)
                 (lambda () '(nil . nil))))
        (gnosis-dashboard)
        (with-current-buffer gnosis-dashboard-buffer-name
          (should (eq major-mode 'gnosis-dashboard-mode))
          (gnosis-dashboard-view-by-tags)
          (should (equal (car gnosis-dashboard--history)
                         `(:type tags :database ,gnosis-db :id nil :items nil)))
          (gnosis-test--add-basic-thema "Q2" "A2" '("new"))
          (should (equal (gnosis-select 'tag 'thema-tag) '(("new"))))
          (gnosis-dashboard-themata-back)
          (should (eq major-mode 'gnosis-dashboard-tags-mode))
          (should-not gnosis-dashboard-tags-current)
          (should (= (point) (point-min))))))))

;; ──────────────────────────────────────────────────────────
;; gnosis-dashboard-table geometry tests
;; ──────────────────────────────────────────────────────────

;; ──────────────────────────────────────────────────────────
;; gnosis-dashboard-table entry operation tests
;; ──────────────────────────────────────────────────────────

(ert-deftest gnosis-test-dashboard-table-replace-entry-preserves-point ()
  "Replace-entry preserves cursor position."
  (with-temp-buffer
    (tabulated-list-mode)
    (setq tabulated-list-format [("Name" 20 t)])
    (setq tabulated-list-padding 2)
    (tabulated-list-init-header)
    (setq tabulated-list-entries
          '((1 ["Alice"])
            (2 ["Bob"])
            (3 ["Carol"])))
    (tabulated-list-print)
    ;; Position on Carol (line 3)
    (goto-char (point-min))
    (forward-line 2)
    (should (equal (tabulated-list-get-id) 3))
    ;; Replace Alice (line 1) -- cursor should stay on Carol
    (gnosis-dashboard-table-replace 1 ["Alicia"])
    (should (equal (tabulated-list-get-id) 3))))

(ert-deftest gnosis-test-dashboard-table-delete-entry-preserves-point ()
  "Delete-entry preserves cursor position."
  (with-temp-buffer
    (tabulated-list-mode)
    (setq tabulated-list-format [("Name" 20 t)])
    (setq tabulated-list-padding 2)
    (tabulated-list-init-header)
    (setq tabulated-list-entries
          '((1 ["Alice"])
            (2 ["Bob"])
            (3 ["Carol"])))
    (tabulated-list-print)
    ;; Position on Carol (line 3)
    (goto-char (point-min))
    (forward-line 2)
    (should (equal (tabulated-list-get-id) 3))
    ;; Delete Alice (line 1) -- cursor should stay on Carol
    (gnosis-dashboard-table-delete 1)
    (should (equal (tabulated-list-get-id) 3))))

;; ──────────────────────────────────────────────────────────
;; gnosis-dashboard-table-print tests
;; ──────────────────────────────────────────────────────────

;; ──────────────────────────────────────────────────────────
;; gnosis-dashboard-table-append tests
;; ──────────────────────────────────────────────────────────

;; ──────────────────────────────────────────────────────────
;; tabulated-list--get-sorter tests
;; ──────────────────────────────────────────────────────────

;; ──────────────────────────────────────────────────────────
;; tabulated-list-sort tests
;; ──────────────────────────────────────────────────────────

;; ──────────────────────────────────────────────────────────
;; gnosis-dashboard--compute-column-format tests
;; ──────────────────────────────────────────────────────────

(defun gnosis-test-dashboard--face-in (id column)
  "The face of the first character of COLUMN in the row of ID."
  (save-excursion
    (gnosis-dashboard-table-goto id)
    (get-text-property
     (cl-loop for at from (pos-bol) below (pos-eol)
              when (equal column (get-text-property at 'tabulated-list-column-name))
              return at)
     'face)))

(ert-deftest gnosis-test-dashboard-themata-column-faces ()
  "Secondary columns carry faces; a Due or suspended cell's own face wins."
  (let ((fmt (gnosis-dashboard--compute-column-format 160)))
    (should (equal '(nil gnosis-dashboard-hypothesis gnosis-dashboard-answer
                     gnosis-dashboard-tags gnosis-dashboard-type nil)
                   (mapcar (lambda (column) (plist-get (nthcdr 3 column) :face)) fmt)))
    (with-temp-buffer
      (tabulated-list-mode)
      (setq tabulated-list-format fmt
            tabulated-list-padding 2
            tabulated-list-entries
            (mapcar (lambda (row) (gnosis-dashboard--format-entry row 20261209))
                    '((1 "Line one\nline\ttwo" ("a\tb") ("answer") "(tag)" "basic" 0 20261210 3)
                      (2 "Overdue" ("hint") ("answer") "(tag)" "basic" 0 20261201 3)
                      (3 "Today" ("hint") ("answer") "(tag)" "basic" 0 20261209 3)
                      (4 "Resting" ("hint") ("answer") "(tag)" "basic" 1 20261210 3))))
      (gnosis-dashboard-table-print)
      (should (= 4 (count-lines (point-min) (point-max))))
      (should-not (string-search "\t" (buffer-string)))
      (should-not (gnosis-test-dashboard--face-in 1 "Keimenon"))
      (should (eq 'gnosis-dashboard-hypothesis (gnosis-test-dashboard--face-in 1 "Hypothesis")))
      (should (eq 'gnosis-dashboard-answer (gnosis-test-dashboard--face-in 1 "Answer")))
      (should (eq 'gnosis-dashboard-tags (gnosis-test-dashboard--face-in 1 "Tags")))
      (should (eq 'gnosis-dashboard-type (gnosis-test-dashboard--face-in 1 "Type")))
      (should (eq 'gnosis-dashboard-scheduled (gnosis-test-dashboard--face-in 1 "Due")))
      (should (eq 'gnosis-dashboard-overdue (gnosis-test-dashboard--face-in 2 "Due")))
      (should (eq 'gnosis-dashboard-due (gnosis-test-dashboard--face-in 3 "Due")))
      ;; A suspended row is dimmed over every column's face, its Due set apart.
      (should (eq 'gnosis-dashboard-dim (gnosis-test-dashboard--face-in 4 "Keimenon")))
      (should (eq 'gnosis-dashboard-dim (gnosis-test-dashboard--face-in 4 "Answer")))
      (should (eq 'gnosis-dashboard-suspended (gnosis-test-dashboard--face-in 4 "Due"))))))

(ert-deftest gnosis-test-dashboard-compute-column-format-fills-the-width ()
  "The columns, padding, gaps and Due fill the width: no column goes
unused, the Keimenon takes what is left, Hypothesis fits its heading."
  (dolist (width '(80 120 160))
    (let ((fmt (gnosis-dashboard--compute-column-format width)))
      (should (= width (+ 2 (* 5 2) (cl-loop for column across fmt sum (nth 1 column)))))
      (should (>= (nth 1 (aref fmt 1)) (length "Hypothesis")))
      (should (>= (nth 1 (aref fmt 2)) (length "Bulgarian")))
      (should (= (nth 1 (aref fmt 0)) (cl-loop for column across fmt maximize (nth 1 column))))))
  (with-temp-buffer
    (tabulated-list-mode)
    (setq tabulated-list-format (gnosis-dashboard--compute-column-format 80)
          tabulated-list-padding 2
          tabulated-list-entries
          (list (gnosis-dashboard--format-entry
                 '(1 "Keimenon" ("Hypothesis") ("Bulgarian") "(tag)" "basic" 0 20261210 3) 20261209)))
    (gnosis-dashboard-table-print)
    (goto-char (point-min))
    ;; 10-char Due date inside 11-column Due slot leaves 1 cell of right-edge margin.
    (should (= 79 (- (pos-eol) (pos-bol))))
    (should (string-search "Hypothesis" (buffer-string)))
    (should (string-search "Bulgarian" (buffer-string)))
    (should (string-suffix-p "2026-12-10" (buffer-substring-no-properties (pos-bol) (pos-eol))))))

(ert-deftest gnosis-test-dashboard-compute-column-format-narrow ()
  "compute-column-format enforces minimum widths for narrow windows."
  (let ((fmt (gnosis-dashboard--compute-column-format 30)))
    ;; Minimums enforced
    (should (>= (nth 1 (aref fmt 0)) 10))  ;; Keimenon
    (should (>= (nth 1 (aref fmt 4)) 5))   ;; Type
    (should (>= (nth 1 (aref fmt 5)) 3)))) ;; Due

;; ──────────────────────────────────────────────────────────
;; gnosis-dashboard-table-append tests
;; ──────────────────────────────────────────────────────────

;; ──────────────────────────────────────────────────────────
;; Progressive rendering tests
;; ──────────────────────────────────────────────────────────

(ert-deftest gnosis-test-dashboard-progressive-render-stale-gen ()
  "Progressive render timer no-ops when generation is stale."
  (gnosis-test-with-db
   (let* ((gnosis-dashboard-render-chunk-size 2)
          (id1 (gnosis-test--add-basic-thema "Q1" "A1"))
          (id2 (gnosis-test--add-basic-thema "Q2" "A2"))
          (id3 (gnosis-test--add-basic-thema "Q3" "A3")))
     (gnosis-test-with-dashboard-buffer
      (gnosis-dashboard-output-themata (list id1 id2 id3))
      (with-current-buffer gnosis-dashboard-buffer-name
        ;; First chunk rendered
        (should (= (length tabulated-list-entries) 2))
        ;; Simulate navigation away (bumps generation)
        (cl-incf gnosis-dashboard--load-generation)
        ;; Manually call append-chunk with stale gen — should be no-op
        (let ((old-count (count-lines (point-min) (point-max))))
          (gnosis-dashboard--append-chunk
           (current-buffer) (1- gnosis-dashboard--load-generation))
          (should (= (count-lines (point-min) (point-max)) old-count))))))))

;; ──────────────────────────────────────────────────────────
;; Tag rename tests
;; ──────────────────────────────────────────────────────────

(ert-deftest gnosis-test-tag-rename-simple ()
  "Simple rename with no conflicts."
  (gnosis-test-with-db
   (gnosis-test--add-basic-thema "Q1" "A1" '("old_name"))
   (gnosis-test--add-basic-thema "Q2" "A2" '("old_name" "other"))
   (gnosis-tag-rename "old_name" "new_name")
   (let ((tags (mapcar #'car (gnosis-select 'tag 'thema-tag))))
     (should (member "new_name" tags))
     (should-not (member "old_name" tags))
     (should (member "other" tags)))))

(ert-deftest gnosis-test-tag-rename-merge ()
  "Rename merges when thema already has the target tag."
  (gnosis-test-with-db
   (let ((id1 (gnosis-test--add-basic-thema "Q1" "A1" '("old" "new"))))
     (gnosis-test--add-basic-thema "Q2" "A2" '("old"))
     (gnosis-tag-rename "old" "new")
     ;; old tag gone entirely
     (should-not (member "old" (mapcar #'car (gnosis-select 'tag 'thema-tag))))
     ;; id1 has exactly one "new" row, not two
     (let ((id1-tags (mapcar #'car
			     (gnosis-select 'tag 'thema-tag `(= thema-id ,id1)))))
       (should (equal '("new") (sort id1-tags #'string<)))))))

(ert-deftest gnosis-test-tag-rename-same-name-error ()
  "Renaming a tag to itself signals user-error."
  (gnosis-test-with-db
   (gnosis-test--add-basic-thema "Q1" "A1" '("foo"))
   (should-error (gnosis-tag-rename "foo" "foo") :type 'user-error)))

(ert-deftest gnosis-test-tag-rename-batch-empty-deletes ()
  "Pairs where new tag is empty string delete those tag rows."
  (gnosis-test-with-db
   (let ((id1 (gnosis-test--add-basic-thema "Q1" "A1" '("42" "Math"))))
     (gnosis--tag-rename-batch '(("42" . "")))
     (let ((id1-tags (mapcar #'car
			     (gnosis-select 'tag 'thema-tag
					    `(= thema-id ,id1)))))
       (should (equal '("Math") id1-tags))
       ;; No empty-string tags exist
       (should-not (gnosis-sqlite-select (gnosis--ensure-db)
					 "SELECT * FROM thema_tag WHERE tag = ?" (list "")))))))

(provide 'gnosis-test-dashboard)

;;; gnosis-test-dashboard.el ends here
