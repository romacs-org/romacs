;;; gnosis-test-review-seams.el --- Presentation seams -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; The review presentation seams default to the classic review exactly and
;; never change grading, acceptance or ownership when bound.

;;; Code:

(require 'ert)
(require 'gnosis-review-test-support)

(defconst gnosis-test-review-seams--label
  (if (featurep 'romacs) "\n\n── Parathema  " "")
  "What an explanation starts under after a line of text: under Romacs its
labelled rule (`gnosis-romacs-parathema'), elsewhere nothing.")

(defmacro gnosis-test-seams (&rest body)
  "Run BODY with isolated data, two basic themata and owned buffers."
  (declare (indent 0) (debug t))
  `(gnosis-test-with-db
     (let ((buffers (buffer-list))
           (gnosis-review-buffer-name "*Gnosis Seams Test*")
           (gnosis-review--running nil)
           (gnosis-new-themata-limit nil)
           (gnosis-center-content nil)
           (gnosis-monkeytype-enable nil)
           (register-alist nil))
       (save-window-excursion
         (unwind-protect
             (progn
               (gnosis-test--add-basic-thema "Alpha question" "alpha" nil "Alpha note" 101)
               (gnosis-test--add-basic-thema "Beta question" "beta" nil nil 102)
               ,@body)
           (dolist (buffer (seq-difference (buffer-list) buffers))
             (when (buffer-live-p buffer) (kill-buffer buffer))))))))

(defun gnosis-test-seams--ratings ()
  "Return accepted scheduled ratings by thema."
  (sqlite-select gnosis-db "SELECT thema_id, rating FROM review_events ORDER BY rowid"))

(ert-deftest gnosis-test-review-seams-verdict-slot-and-replace ()
  "Custom lines replace labels; schedules fill the slot and repaint in place."
  (with-temp-buffer
    (gnosis-mode)
    (let* ((gnosis-review-buffer-name (buffer-name))
           (gnosis-center-content nil)
           parts
           (gnosis-review-verdict-function
            (lambda (plist)
              (push plist parts)
              (pcase (plist-get plist :part)
                ('answer (concat "\n\nA:" (plist-get plist :answer)
                                 (propertize " " 'gnosis-review-status-slot t)))
                ('schedule (format "[%s %s]" (if (plist-get plist :success) "ok" "no")
                                   (gnosis-review--date-string (plist-get plist :date))))))))
      (gnosis-display-basic-answer "alpha" nil "beta")
      (gnosis-display-parathema "Note")
      (gnosis-display-next-review '(2026 10 13) nil)
      (should (equal (buffer-string) (concat "\n\nA:alpha[no 2026-10-13] " gnosis-test-review-seams--label "\nNote\n")))
      (gnosis-display-next-review '(2026 10 21) t)
      (should (equal (buffer-string) (concat "\n\nA:alpha[ok 2026-10-21] " gnosis-test-review-seams--label "\nNote\n")))
      (should (plist-get (car parts) :replace))
      (should (equal '(schedule schedule parathema answer)
                     (mapcar (lambda (p) (plist-get p :part)) parts)))
      (should-not (string-match-p "Answer:" (buffer-string))))))

(ert-deftest gnosis-test-review-seams-parathema-slot ()
  "A parathema prefix places the schedule before the explanation."
  (with-temp-buffer
    (gnosis-mode)
    (let ((gnosis-review-buffer-name (buffer-name))
          (gnosis-center-content nil)
          (gnosis-review-verdict-function
           (lambda (plist)
             (pcase (plist-get plist :part)
               ('parathema (concat "\n" (propertize " " 'gnosis-review-status-slot t)))
               ('schedule "S")))))
      (insert "Q")
      (gnosis-display-parathema "Note")
      (gnosis-display-next-review '(2026 10 13) t)
      (should (equal (buffer-string) "Q\nS \nNote\n")))))

(ert-deftest gnosis-test-review-seams-picture-reserve ()
  "On-demand menus reserve two lines instead of the popup's height."
  (with-temp-buffer
    (insert (propertize "P" 'gnosis-model-picture t) "\ntext")
    (cl-letf (((symbol-function 'window-text-pixel-size)
               (lambda (_window from to &rest _)
                 (cons 0 (if (and (= from 1) (= to 2)) 50 100))))
              ((symbol-function 'window-body-height) (lambda (&rest _) 1000))
              ((symbol-function 'window-body-width) (lambda (&rest _) 2000))
              ((symbol-function 'frame-char-height) (lambda (&rest _) 10)))
      (let ((gnosis-review--feedback-popup-height nil))
        (should (= 810 (gnosis-review--feedback-picture-size (selected-window))))
        (let ((gnosis-review-feedback-menu-style 'on-demand))
          (should (= 920 (gnosis-review--feedback-picture-size (selected-window)))))))))

(defun gnosis-test-seams--run (style answers keys)
  "Review both themata with menu STYLE, ANSWERS and KEYS.
Return (POPUPS EVENTS STATE)."
  (let* ((popups 0) events
         (gnosis-review-feedback-menu-style style)
         (gnosis-review-event-functions
          (list (lambda (_event) (error "Subscriber failure"))
                (lambda (_event) (signal 'quit nil))
                (lambda (event) (aset (plist-get event :session-id) 0 ?X))
                (lambda (event) (push event events)))))
    (cl-letf (((symbol-function 'gnosis-review--feedback-show)
               (lambda () (cl-incf popups))))
      (let ((state (gnosis-test-drive answers keys
                                      (lambda () (gnosis-review-loop '(101 102) 'due)))))
        (list popups (nreverse events) state)))))

(ert-deftest gnosis-test-review-seams-menu-style ()
  "On-demand feedback opens no popup and accepts only chosen actions."
  (gnosis-test-seams
    (pcase-let ((`(,popups ,_ ,_) (gnosis-test-seams--run 'popup '("alpha" "beta") '("n" "n"))))
      (should (= 2 popups)))
    (should (equal '((101 3) (102 3)) (gnosis-test-seams--ratings))))
  (gnosis-test-seams
    (pcase-let ((`(,popups ,_ ,_) (gnosis-test-seams--run 'on-demand '("alpha" "beta") '("?" "n" "n"))))
      ;; Only the explicit request opened the menu.
      (should (= 1 popups)))
    (should (equal '((101 3) (102 3)) (gnosis-test-seams--ratings)))))

(ert-deftest gnosis-test-review-seams-events ()
  "Events are typed, ordered, contained and carry no answer text.
A subscriber that fails, quits or edits its event disturbs nobody."
  (gnosis-test-seams
    (pcase-let ((`(,_ ,events ,state) (gnosis-test-seams--run 'popup '("wrong" "beta") '("o" "n" "n"))))
      (should (equal '((presented 101 0) (answered 101 0) (overridden 101 0) (accepted 101 0)
                       (presented 102 1) (answered 102 1) (accepted 102 1))
                     (mapcar (lambda (e) (list (plist-get e :type) (plist-get e :thema-id)
                                               (plist-get e :index)))
                             events)))
      (dolist (event events)
        (should (equal 1 (plist-get event :api)))
        (should (equal (gnosis-review-state-session-id state) (plist-get event :session-id)))
        (should (equal gnosis-test--db-file (plist-get event :database)))
        (should (eq 'due (plist-get event :mode)))
        (should (equal "basic" (plist-get event :kind)))
        (should (integerp (plist-get event :t-ms)))
        (should-not (string-match-p "alpha\\|beta\\|wrong\\|question"
                                    (prin1-to-string event))))
      (should (eq :false (or (plist-get (nth 1 events) :success) :false)))
      (should (integerp (plist-get (nth 1 events) :latency-ms)))
      (should (eq t (plist-get (nth 2 events) :success)))
      ;; The override was accepted as the current outcome.
      (should (eq t (plist-get (nth 3 events) :success)))
      (should (equal '((101 3) (102 3)) (gnosis-test-seams--ratings))))))

(ert-deftest gnosis-test-review-seams-header-and-summary ()
  "Header and summary functions are installed by the shared runner."
  (gnosis-test-seams
    (let* ((summaries nil) header
           (gnosis-review-header-function (lambda () "custom header"))
           (gnosis-review-summary-function (lambda (state) (push state summaries))))
      (gnosis-test-drive '("alpha" "beta")
                         (list (lambda () (with-current-buffer gnosis-review-buffer-name (setq header (eval (cadr header-line-format) t))))
                               "n" "n")
                         (lambda () (gnosis-review-loop '(101 102) 'due)))
      (should (equal "custom header" header))
      (should (= 1 (length summaries)))
      (should (= 2 (gnosis-review-state-reviewed (car summaries))))
      (should-not (get-buffer "*Gnosis Study Summary*")))))

(ert-deftest gnosis-test-review-seams-snapshot ()
  "Snapshots describe the feedback reader without answer text."
  (gnosis-test-seams
    (should (equal "idle" (plist-get (gnosis-review-snapshot) :state)))
    (let (seen)
      (gnosis-test-drive
       '("wrong" "beta" "alpha")
       (list (lambda () (setq seen (gnosis-review-snapshot)))
             "n" "n" "n")
       (lambda () (gnosis-review-loop '(101 102) 'due)))
      (should (equal "feedback" (plist-get seen :state)))
      (should (equal 101 (plist-get seen :thema-id)))
      (should (eq :false (plist-get seen :success)))
      (should (stringp (plist-get seen :date)))
      (should (equal "basic" (plist-get seen :kind)))
      (should-not (string-match-p "alpha" (prin1-to-string seen))))))

(ert-deftest gnosis-test-review-seams-standalone-validator-first ()
  "A standalone formatter that repurposes the buffer gets no stale insert."
  (with-temp-buffer
    (gnosis-mode)
    (let ((gnosis-review-buffer-name (buffer-name))
          (gnosis-review-verdict-function
           (lambda (_) (text-mode) (insert "successor") "OLD-FEEDBACK")))
      (should-error (gnosis-display-basic-answer "answer" t nil))
      (should (equal "successor" (buffer-string))))))

(ert-deftest gnosis-test-review-seams-snapshot-owned ()
  "Snapshots use only the retained owner and never open a database."
  (gnosis-test-seams
    (let* ((buf (gnosis-review--setup-buffer '(101)))
           (state (buffer-local-value 'gnosis-review--state buf))
           (session (gnosis-review-state-session-id state)))
      ;; Another session running does not make this buffer current.
      (let* ((gnosis-review--running "OTHER-SESSION")
             (snap (gnosis-review-snapshot buf)))
        (should (equal "idle" (plist-get snap :state)))
        (should-not (plist-get snap :running)))
      ;; The kind comes from the owner's connection, not a colliding database.
      (let ((gnosis-review--running session))
        (gnosis-test-with-db
          (gnosis-add-thema-fields "cloze" "New {answer}" nil '("answer") "" nil 0 nil nil 101)
          (let ((snap (gnosis-review-snapshot buf)))
            (should (equal "question" (plist-get snap :state)))
            (should (equal "basic" (plist-get snap :kind)))
            ;; The session identity is a copy.
            (aset (plist-get snap :session-id) 0 ?X)
            (should (equal session (gnosis-review-state-session-id state))))))
      ;; No current connection: nothing is created or opened.
      (let* ((dir (make-temp-file "gnosis-snapshot-" t))
             (gnosis-dir (file-name-as-directory dir))
             (gnosis-db nil)
             (gnosis-review--running session))
        (unwind-protect
            (progn
              (gnosis-review-snapshot buf)
              (gnosis-review-snapshot)
              (should-not (file-exists-p (expand-file-name "gnosis.db" dir)))
              (should-not gnosis-db))
          (delete-directory dir t)))
      ;; A retired owner is idle and not running.
      (let ((gnosis-review--running session))
        (with-current-buffer buf
          (set-visited-file-name (expand-file-name "successor.txt" gnosis-dir) t)
          (let ((snap (gnosis-review-snapshot buf)))
            (should (equal "idle" (plist-get snap :state)))
            (should-not (plist-get snap :running)))
          (set-buffer-modified-p nil)))
      ;; A closed owner connection yields an unknown kind, not another database.
      (let* ((buf (gnosis-review--setup-buffer '(101)))
             (state (buffer-local-value 'gnosis-review--state buf))
             (gnosis-review--running (gnosis-review-state-session-id state))
             (other (sqlite-open)))
        (setf (gnosis-review-state-database state) other)
        (sqlite-close other)
        (let ((snap (gnosis-review-snapshot buf)))
          (should (equal 101 (plist-get snap :thema-id)))
          (should-not (plist-get snap :kind)))))))

(provide 'gnosis-test-review-seams)
;;; gnosis-test-review-seams.el ends here
