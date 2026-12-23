;;; gnosis-test-dashboard-hardening.el --- Dashboard ownership tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Exercise refresh and progressive rendering with disposable SQLite data.

;;; Code:

(require 'ert)
(require 'gnosis-anki)
(require 'gnosis-dashboard)
(require 'gnosis-study)
(require 'gnosis-test-helpers)

(defmacro gnosis-test-dashboard--with-view (&rest body)
  "Run BODY in an isolated dashboard, retaining callbacks for explicit delivery."
  (declare (indent 0) (debug t))
  `(let* ((buffer (generate-new-buffer " *gnosis-dashboard-hardening*"))
          (gnosis-dashboard-buffer-name (buffer-name buffer))
          (gnosis-dashboard-render-chunk-size 2)
          (run-with-timer (symbol-function 'run-with-timer))
          callbacks)
     (unwind-protect
         (save-window-excursion
           (with-current-buffer buffer (gnosis-dashboard-mode))
           (cl-letf (((symbol-function 'run-with-timer)
                      (lambda (delay repeat function &rest args)
                        (if (eq function #'gnosis-dashboard--append-chunk)
                            (progn
                              (setq callbacks
                                    (append callbacks (list (cons function args))))
                              nil)
                          (apply run-with-timer delay repeat function args)))))
             (cl-labels ((drain ()
                           (while callbacks
                             (let ((callback (pop callbacks)))
                               (apply (car callback) (cdr callback))))))
               (ignore #'drain)
               ,@body)))
       (when (buffer-live-p buffer) (kill-buffer buffer)))))

(defun gnosis-test-dashboard--visible-ids ()
  "Return displayed row IDs in order without moving point."
  (save-excursion
    (goto-char (point-min))
    (cl-loop until (eobp)
             collect (tabulated-list-get-id)
             do (forward-line 1))))

(defun gnosis-test-dashboard--visible-entries ()
  "Return displayed IDs and column vectors without moving point."
  (save-excursion
    (goto-char (point-min))
    (cl-loop until (eobp)
             collect (list (tabulated-list-get-id) (tabulated-list-get-entry))
             do (forward-line 1))))

(defun gnosis-test-dashboard--cards (&rest questions)
  "Add a card for each of QUESTIONS, numbered from 1; return their IDs."
  (cl-loop for question in questions for id from 1
           collect (gnosis-test--add-basic-thema question "Answer" nil nil id)))

(defun gnosis-test-dashboard--act (key)
  "Run the command on KEY, answering yes."
  (cl-letf (((symbol-function 'y-or-n-p) #'always))
    (call-interactively (local-key-binding (kbd key)))))

(ert-deftest gnosis-dashboard-hardening-refresh-external-writes ()
  "Refresh shows a card suspended, flagged or deleted outside the dashboard."
  (gnosis-test-with-db
    (gnosis-test-dashboard--cards "Question")
    (gnosis-test-dashboard--with-view
      (gnosis-dashboard-output-themata '(1))
      (pcase-dolist (`(,suspended ,due ,tags) '((1 "Suspended" "needs_work, test") (0 "New" "test")))
        (with-temp-buffer
          (gnosis-toggle-suspend-themata '(1) suspended t)
          (gnosis-study-flag 1 (zerop suspended)))
        (call-interactively (local-key-binding (kbd "g")))
        (should (equal due (aref (tabulated-list-get-entry) 5)))
        (should (equal tags (aref (tabulated-list-get-entry) 3))))
      (with-temp-buffer (gnosis-delete-themata '(1)))
      (call-interactively (local-key-binding (kbd "g")))
      (should-not (gnosis-test-dashboard--visible-ids))
      (should-not tabulated-list-entries)
      (should-not gnosis-dashboard-themata-current-ids))))

(ert-deftest gnosis-dashboard-hardening-append-preserves-snapshots ()
  "Rows added late leave the lists held by anyone else as they were."
  (gnosis-test-with-db
    (let* ((ids (gnosis-test-dashboard--cards "1" "2" "3" "4" "5"))
           (input (gnosis-dashboard--output-themata ids))
           (kept (list (cons input (copy-tree input t)))))
      (gnosis-test-dashboard--with-view
        (with-current-buffer buffer
          (gnosis-dashboard-themata-mode)
          (gnosis-dashboard--set-column-format)
          (setq gnosis-dashboard--database gnosis-db)
          (gnosis-dashboard--progressive-render input gnosis-dashboard--load-generation)
          (dolist (shown '((1 2) (1 2 3 4) (1 2 3 4 5)))
            (should (equal shown (mapcar #'car tabulated-list-entries)))
            (dolist (held (list tabulated-list-entries gnosis-dashboard--pending-entries))
              (push (cons held (copy-tree held t)) kept))
            (when-let* ((callback (pop callbacks))) (apply (car callback) (cdr callback)))
            (pcase-dolist (`(,held . ,copy) kept) (should (equal copy held))))
          (should (equal tabulated-list-entries (gnosis-test-dashboard--visible-entries)))
          (should-not gnosis-dashboard--pending-entries)
          (should-not gnosis-dashboard--timer))))))

(ert-deftest gnosis-dashboard-hardening-delete-during-append ()
  "Deleting while rows load takes the marked rows drawn and loses no other.
With none of the marked rows drawn yet, deleting refuses."
  (pcase-dolist (`(,marked . ,remaining) '(((2) 1 3) ((3) 1 2 3) ((1 2) 3) ((1 2 3) 3)))
    (ert-info ((format "%S" marked))
      (gnosis-test-with-db
        (let ((ids (gnosis-test-dashboard--cards "One" "Two" "Three")))
          (gnosis-test-dashboard--with-view
            (gnosis-dashboard-output-themata ids)
            (should callbacks)
            (setq gnosis-dashboard--selected-ids marked)
            (if (equal marked '(3))
                (should-error (gnosis-test-dashboard--act "d") :type 'user-error)
              (gnosis-test-dashboard--act "d"))
            ;; Deliver canceled work too, as if already queued by the event loop.
            (drain)
            (should (equal remaining (gnosis-test-dashboard--visible-ids)))
            (should (equal remaining (mapcar #'car tabulated-list-entries)))
            (should (equal remaining gnosis-dashboard-themata-current-ids))
            (should (equal remaining (sort (gnosis-select 'id 'themata nil t) #'<)))))))))

(ert-deftest gnosis-dashboard-hardening-update-in-place ()
  "Suspending marked cards redraws their rows alone, point on its card.
A row changed before it loads is loaded as it is now."
  (gnosis-test-with-db
    (gnosis-test-dashboard--cards "One" "Two" "Three" "Four" "Five")
    (gnosis-update 'scheduler-state '(= reps 1) '(> thema-id 0))
    (pcase-dolist (`(,at . ,marked) '((2 2 3 5) (4 1 2) (3 2 3 4)))
      (ert-info ((format "at %d, marked %S" at marked))
        (gnosis-toggle-suspend-themata '(1 2 3 4 5) 0 t)
        (gnosis-test-dashboard--with-view
          (gnosis-dashboard-output-themata '(1 2 3 4 5))
          (gnosis-update 'themata '(= keimenon "Updated") '(= id 5))
          (gnosis-dashboard-update-entry 5)
          (drain)
          (dolist (id marked)
            (gnosis-dashboard--goto-id id)
            (call-interactively (local-key-binding (kbd "m"))))
          (gnosis-dashboard--goto-id at)
          (gnosis-test-dashboard--act "s")
          (should (= at (tabulated-list-get-id)))
          (should (equal tabulated-list-entries (gnosis-test-dashboard--visible-entries)))
          (should (equal (cl-loop for id from 1 to 5
                                  for text in '("One" "Two" "Three" "Four" "Updated")
                                  collect (list id text (and (memq id marked) t)))
                         (mapcar (lambda (row)
                                   (list (car row) (aref (cadr row) 0)
                                         (equal "Suspended" (aref (cadr row) 5))))
                                 tabulated-list-entries))))))))

(ert-deftest gnosis-dashboard-hardening-independent-render-owners ()
  "A second dashboard must not replace or cancel the first buffer's state."
  (gnosis-test-with-db
    (let ((ids (gnosis-test-dashboard--cards "One" "Two" "Three")))
      (gnosis-test-dashboard--with-view
        (gnosis-dashboard-output-themata ids)
        (setq gnosis-dashboard--selected-ids (list (car ids)))
        (let ((other (generate-new-buffer " *gnosis-dashboard-other*")))
          (unwind-protect
              (let ((gnosis-dashboard-buffer-name (buffer-name other)))
                (with-current-buffer other (gnosis-dashboard-mode))
                (gnosis-dashboard-output-themata (list (nth 2 ids)))
                (drain)
                (with-current-buffer buffer
                  (should (equal ids gnosis-dashboard-themata-current-ids))
                  (should (equal ids (gnosis-test-dashboard--visible-ids)))
                  (should (equal (list (car ids)) gnosis-dashboard--selected-ids)))
                (with-current-buffer other
                  (should (equal (list (nth 2 ids))
                                 (gnosis-test-dashboard--visible-ids)))))
            (kill-buffer other)))))))

(ert-deftest gnosis-dashboard-hardening-retired-mode-callback ()
  "A callback cannot regain authority when the same major mode is reentered."
  (gnosis-test-with-db
    (let ((ids (gnosis-test-dashboard--cards "One" "Two" "Three")))
      (gnosis-test-dashboard--with-view
        (gnosis-dashboard-output-themata ids)
        (fundamental-mode)
        (gnosis-dashboard-themata-mode)
        (setq tabulated-list-format [("Question" 12 t)])
        (let ((inhibit-read-only t)) (erase-buffer) (insert "Successor\n"))
        (drain)
        (should (equal "Successor\n" (buffer-string)))
        (should-not tabulated-list-entries)))))

(ert-deftest gnosis-dashboard-hardening-restore-yields-to-point-motion ()
  "Deferred selection restoration must not override subsequent user movement."
  (gnosis-test-with-db
    (let ((ids (gnosis-test-dashboard--cards "Question 1" "Question 2" "Question 3")))
      (gnosis-test-dashboard--with-view
        (gnosis-dashboard-output-themata ids (nth 2 ids))
        (forward-line 1)
        (move-to-column 6)
        (drain)
        (should (equal (nth 1 ids) (tabulated-list-get-id)))
        (should (= 6 (current-column)))))))

(ert-deftest gnosis-dashboard-hardening-visit-selected-node-id ()
  "Visit follows the selected ID even when two native Org nodes share a title."
  (gnosis-test-with-db
    (let ((gnosis-nodes-dir gnosis-dir)
          (org-modules nil)
          (org-id-track-globally nil)
          (org-id-locations nil)
          node-buffers)
      (unwind-protect
          (progn
            (dolist (id '("node-a" "node-b"))
              (let ((file (concat id ".org")))
                (with-temp-file (expand-file-name file gnosis-dir)
                  (insert (format ":PROPERTIES:\n:ID: %s\n:END:\n#+title: Shared\n" id)))
                (gnosis--insert-into 'nodes `([,id ,file "Shared" 0 nil "0" "hash"]))))
            (gnosis-test-dashboard--with-view
              (gnosis-dashboard-output-nodes '("node-a" "node-b"))
              (gnosis-dashboard--goto-id "node-b")
              (call-interactively (local-key-binding (kbd "RET")))
              (push (current-buffer) node-buffers)
              (should (equal (expand-file-name "node-b.org" gnosis-dir)
                             buffer-file-name))
              (should (equal "node-b" (org-id-get)))))
        (dolist (buffer node-buffers)
          (when (buffer-live-p buffer) (kill-buffer buffer)))))))

(ert-deftest gnosis-dashboard-hardening-sorted-bulk-suspend ()
  "The native suspension command preserves the active sort and selected row."
  (gnosis-test-with-db
    (dolist (id '(100 101 102 103))
      (gnosis-test--add-basic-thema
       (format "Question %d" id) "Answer" nil nil id (if (< id 102) 0 1)))
    (gnosis-test-dashboard--with-view
      (let ((gnosis-dashboard-render-chunk-size 4))
        (gnosis-dashboard-output-themata '(100 101 102 103)))
      (tabulated-list-sort 5)
      (dolist (id '(100 102))
        (gnosis-dashboard--goto-id id)
        (call-interactively (local-key-binding (kbd "m"))))
      (gnosis-dashboard--goto-id 100)
      (move-to-column 6)
      (let* ((old-entries tabulated-list-entries)
             (snapshot (copy-tree old-entries t)))
        (gnosis-test-dashboard--act "s")
        (should (equal '("Due") tabulated-list-sort-key))
        (should (equal '(101 100 102 103) (gnosis-test-dashboard--visible-ids)))
        (should (equal '(101 100 102 103) (mapcar #'car tabulated-list-entries)))
        (should (equal '("New" "Suspended" "Suspended" "Suspended")
                       (mapcar (lambda (entry) (aref (cadr entry) 5))
                               tabulated-list-entries)))
        (should (equal tabulated-list-entries
                       (gnosis-test-dashboard--visible-entries)))
        (should (equal 100 (tabulated-list-get-id)))
        (should (= 6 (current-column)))
        (should-not gnosis-dashboard--selected-ids)
        (should (equal snapshot old-entries))))))

(ert-deftest gnosis-dashboard-hardening-sorted-action-during-append ()
  "Acting on a sorted view while rows load settles every row, in order."
  (pcase-dolist (`(,key ,point . ,expected) '(("s" 3 4 2 3 1) ("d" 1 4 2 1)))
    (ert-info (key)
      (gnosis-test-with-db
        (gnosis-test-dashboard--cards "Charlie" "Alice" "Bob" "Aaron")
        (gnosis-test-dashboard--with-view
          (gnosis-dashboard-output-themata '(3 1 2 4))
          (tabulated-list-sort 0)
          (should callbacks)
          (let* ((held (list tabulated-list-entries gnosis-dashboard--pending-entries))
                 (copy (copy-tree held t)))
            ;; Rows still streaming in are their IDs, read as they are drawn.
            (should (equal '(2 4) (cadr held)))
            (gnosis-dashboard--goto-id 3)
            (move-to-column 2)
            (gnosis-test-dashboard--act key)
            (dotimes (_ 2)
              (should (equal '("Keimenon") tabulated-list-sort-key))
              (should (equal expected (mapcar #'car tabulated-list-entries)))
              (should (equal tabulated-list-entries (gnosis-test-dashboard--visible-entries)))
              (should (equal (equal key "s")
                             (equal "Suspended" (aref (tabulated-list-get-entry) 5))))
              (should (= point (tabulated-list-get-id)))
              (should (= (if (equal key "s") 2 0) (current-column)))
              (should-not gnosis-dashboard--pending-entries)
              (should (equal copy held))
              ;; Canceled callbacks, delivered after all, change nothing.
              (drain))))))))

(ert-deftest gnosis-dashboard-hardening-sorted-native-edit-save ()
  "Saving an edited card moves its row to where the sort puts it."
  (require 'gnosis-export-import)
  (gnosis-test-with-db
    (let ((ids (gnosis-test-dashboard--cards "Charlie" "Alice" "Bob" "Aaron"))
          (register-alist nil)
          (org-id-track-globally nil))
      (unwind-protect
          (gnosis-test-dashboard--with-view
            (gnosis-dashboard-output-themata ids)
            (dotimes (_ 2) (tabulated-list-sort 0))
            (gnosis-dashboard--goto-id 1)
            (should callbacks)
            (call-interactively (local-key-binding (kbd "RET")))
            (should (derived-mode-p 'gnosis-edit-mode))
            (goto-char (point-min))
            (search-forward "Charlie")
            (replace-match "Aardvark" t t)
            (call-interactively (local-key-binding (kbd "C-c C-c")))
            (should (eq buffer (current-buffer)))
            (should (equal "Aardvark" (gnosis-get 'keimenon 'themata '(= id 1))))
            (dotimes (_ 2)
              (should (equal '("Keimenon" . t) tabulated-list-sort-key))
              (should (equal '(3 2 4 1) (gnosis-test-dashboard--visible-ids)))
              (should (equal tabulated-list-entries (gnosis-test-dashboard--visible-entries)))
              (should (= 1 (tabulated-list-get-id)))
              (drain)))
        (when-let* ((edit (get-buffer "*Gnosis Edit*")))
          (kill-buffer edit))))))

(ert-deftest gnosis-dashboard-hardening-callback-rejects-replaced-database ()
  "A deferred row from an old database cannot render under its replacement."
  (gnosis-test-with-db
    (let ((ids (gnosis-test-dashboard--cards "One" "Two" "Three")))
      (gnosis-test-dashboard--with-view
        (gnosis-dashboard-output-themata ids)
        (let ((before (buffer-string)))
          (gnosis-test-with-db (drain))
          (should (equal before (buffer-string))))))))

(ert-deftest gnosis-dashboard-hardening-kill-retires-real-timer ()
  "Killing a progressive view cancels its real timer and rejects late delivery."
  (gnosis-test-with-db
    (let* ((buffer (generate-new-buffer " *gnosis-dashboard-timer*"))
           (gnosis-dashboard-buffer-name (buffer-name buffer))
           (gnosis-dashboard-render-chunk-size 1)
           (gnosis-dashboard-timer-delay 60)
           (ids (list (gnosis-test--add-basic-thema "One" "Answer")
                      (gnosis-test--add-basic-thema "Two" "Answer")))
           timer callback args)
      (unwind-protect
          (save-window-excursion
            (with-current-buffer buffer (gnosis-dashboard-mode))
            (gnosis-dashboard-output-themata ids)
            (setq timer (seq-find
                         (lambda (timer)
                           (eq (timer--function timer)
                               #'gnosis-dashboard--append-chunk))
                         timer-list)
                  callback (timer--function timer)
                  args (timer--args timer))
            (should (timerp timer))
            (kill-buffer buffer)
            (should-not (memq timer timer-list))
            (with-temp-buffer
              (rename-buffer gnosis-dashboard-buffer-name)
              (insert "Unrelated replacement")
              (apply callback args)
              (should (equal "Unrelated replacement" (buffer-string)))))
        (when (timerp timer) (cancel-timer timer))
        (when (buffer-live-p buffer) (kill-buffer buffer))))))

(ert-deftest gnosis-dashboard-hardening-failed-refresh-preserves-owner ()
  "A failed row query leaves the previous collection and its pending work intact."
  (gnosis-test-with-db
    (let ((ids (gnosis-test-dashboard--cards "One" "Two" "Three")))
      (gnosis-test-dashboard--with-view
        (gnosis-dashboard-output-themata ids)
        (let ((before (buffer-string))
              (entries tabulated-list-entries))
          (cl-letf (((symbol-function 'gnosis-sqlite-select-batch)
                     (lambda (&rest _) (error "Injected read failure"))))
            (should-error (gnosis-dashboard-output-themata ids)))
          (should (equal before (buffer-string)))
          (should (equal entries tabulated-list-entries))
          (drain)
          (should (equal ids (gnosis-test-dashboard--visible-ids))))))))

(ert-deftest gnosis-dashboard-hardening-multiline-import ()
  "An imported card of several lines is one row, its stored text untouched.
Refreshing, suspending and deleting it act on that row alone."
  (gnosis-test-with-db
    (gnosis-anki--bulk-insert-chunk
     gnosis-db
     (gnosis-anki--parse-cloze-note
      (concat "{{c1::alpha<br>beta::first<br>hint}} and {{c2::gamma}}" "\x1f")
      " test " (make-hash-table :test 'equal) (make-hash-table :test 'equal))
     '(801 802) (gnosis--today-int) "two\nlines")
    (gnosis-test-dashboard--with-view
      (gnosis-dashboard-output-themata '(801 802))
      (pcase-dolist (`(,key . ,due) '(("g" . "New") ("s" . "Suspended") ("s" . "New")))
        (goto-char (point-min))
        (gnosis-test-dashboard--act key)
        (should (equal '(801 802) (gnosis-test-dashboard--visible-ids)))
        (should (equal (vector "alpha beta and gamma" "first hint" "alpha beta"
                               "test, two lines" "Cloze" due)
                       (tabulated-list-get-entry)))
        (should (equal '(("alpha\nbeta") ("first\nhint"))
                       (car (gnosis-select '[answer hypothesis] 'themata '(= id 801)))))
        (should (equal '("test" "two\nlines")
                       (sort (gnosis-select 'tag 'thema-tag '(= thema-id 801) t) #'string<))))
      (gnosis-test-dashboard--act "d")
      (should (equal '(802) (gnosis-select 'id 'themata nil t)))
      (should (equal '(802) (gnosis-test-dashboard--visible-ids))))))

(provide 'gnosis-test-dashboard-hardening)
;;; gnosis-test-dashboard-hardening.el ends here
