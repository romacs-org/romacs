;;; gnosis-test-agent-review-provider.el --- Bound tutor ownership -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

(require 'ert)
(require 'gnosis-agent-review)
(require 'gnosis-test-helpers)

(defun gnosis-test-provider--question ()
  "Return one synthetic local question."
  '(:id "valve" :question "What opens?" :reference-answer "The valve."
    :rubric "Name the valve." :hints [] :parathema nil :tags [] :source "Synthetic valve"))

(defun gnosis-test-provider--start (&optional provider legacy)
  "Reserve with PROVIDER without deferred launch; LEGACY retains format 2."
  (cl-letf (((symbol-function 'gnosis-agent--schedule)
             (lambda (state)
               (when legacy
                 (let ((data (gnosis-agent-review--copy (gnosis-agent-review--data state))))
                   (cl-remf data :protocol)
                   (cl-remf data :proposal)
                   (gnosis-agent-review--commit state data (gnosis-review-state-remaining state)))))))
    (gnosis-agent-start-review-session
     :questions (vector (gnosis-test-provider--question)) :goal "Recall" :source "Synthetic"
     :provider provider)))

(defmacro gnosis-test-provider--with-review (&rest body)
  "Run BODY with an isolated native REVIEW and STATE."
  (declare (indent 0) (debug t))
  `(gnosis-test-with-db
     (let* ((gnosis-agent-review--providers nil)
            (gnosis-review-buffer-name (generate-new-buffer-name "*bound provider*"))
            (gnosis-review-centered nil)
            (buffers (buffer-list))
            (_status (gnosis-test-provider--start nil t))
            (state (gnosis-review--read-session))
            (review (gnosis-review--setup-buffer nil 'practice)))
       (unwind-protect
           (with-current-buffer review
             (setq gnosis-review--state state)
             ,@body)
         (dolist (buffer (seq-difference (buffer-list) buffers))
           (when (and (buffer-live-p buffer)
                      (or (eq buffer review)
                          (string-prefix-p "*Gnosis " (buffer-name buffer))))
             (kill-buffer buffer)))))))

(defun gnosis-test-provider--finish (request resolve _reject)
  "Resolve REQUEST through RESOLVE with a finite synthetic result."
  (funcall resolve
           (if (equal (plist-get request :phase) "evaluate")
               '(:verdict "fail" :explanation "The valve opens.")
             '(:agent-note "Finished." :context nil :remaining [] :done t)))
  #'ignore)

(ert-deftest gnosis-provider-completion-after-true-done-and-summary ()
  (gnosis-test-provider--with-review
   (let* (events observations requests
          (gnosis-agent-review-function (lambda (&rest _) (ert-fail "Wrong default")))
          (gnosis-practice-completed-hook
           (list (lambda (event)
                   ;; Keep assertions outside the subscriber's error boundary.
                   (push (list gnosis-review--running
                               (recursion-depth)
                               (derived-mode-p 'gnosis-agent-review-summary-mode)
                               (plist-get (gnosis-agent-results (plist-get event :session-id)) :status))
                         observations)
                   (push event events)))))
     (gnosis-agent-review-bind-provider
      (gnosis-review-state-session-id state) gnosis-db
      (lambda (request resolve reject)
        (push request requests)
        (gnosis-test-provider--finish request resolve reject)))
     (cl-letf (((symbol-function 'recursive-edit)
                (lambda () (insert "The valve α\nopens") (gnosis-agent-eval-submit)))
               ((symbol-function 'gnosis-review--read-action)
                (let ((actions '(?o ?n))) (lambda (_) (pop actions)))))
       (gnosis-review--run-state review state))
     (should (equal observations '((nil 0 gnosis-agent-review-summary-mode "completed"))))
     (should (= 1 (length events)))
     (should (equal (plist-get (car events) :mode) "agent-review"))
     (should (eq (plist-get (car events) :connection) gnosis-db))
     (should (equal (mapcar (lambda (r) (plist-get r :phase)) (reverse requests))
                    '("evaluate" "adapt")))
     (let ((accepted (plist-get (car requests) :accepted)))
       (should (eq (plist-get accepted :override) t))
       (should (equal (plist-get accepted :outcome) "success"))
       (should (equal (plist-get (plist-get accepted :evaluation) :verdict) "fail")))
     (dolist (table '(themata extras scheduler-state review-events practice-events practice-encounters))
       (should-not (gnosis-select '* table)))
     (gnosis-review--show-summary state)
     (should (= 1 (length events))))))

(ert-deftest gnosis-provider-replacement-retirement-and-late-delivery ()
  (gnosis-test-provider--with-review
   (let* ((id (gnosis-review-state-session-id state))
          (gnosis-agent-review-function (lambda (&rest _) (ert-fail "Fallback after loss")))
          resolve reject unbind cancel values failures replacement-refused
          (cancelled 0))
     (setq unbind
           (gnosis-agent-review-bind-provider
            id gnosis-db
            (lambda (_request done fail)
              (setq resolve done reject fail)
              (setq replacement-refused
                    (condition-case nil
                        (progn (gnosis-agent-review-bind-provider id gnosis-db #'ignore) nil)
                      (user-error t)))
              (lambda ()
                (cl-incf cancelled)
                (funcall done 'stale)
                (funcall fail "Late cancellation error")))))
     (setq cancel (gnosis-agent-review--call-provider
                   state nil (lambda (v) (push v values)) (lambda (v) (push v failures))))
     (should replacement-refused)
     (should-error (gnosis-agent-review-bind-provider id gnosis-db #'ignore) :type 'user-error)
     (funcall unbind)
     (funcall unbind)
     (funcall cancel)
     (funcall resolve 'late)
     (funcall reject "Late")
     (should (= cancelled 1))
     (should-not values)
     (should (equal failures '("Session provider was unbound")))
     (should-error (gnosis-agent-review--call-provider state nil #'ignore #'ignore) :type 'user-error)
     (let ((successor (gnosis-agent-review-bind-provider
                       id gnosis-db (lambda (_ done _reject) (funcall done 'successor) #'ignore))))
       (funcall unbind)
       (funcall (gnosis-agent-review--call-provider state nil (lambda (v) (push v values)) #'ignore))
       (should (equal values '(successor)))
       (funcall successor)))))

(ert-deftest gnosis-provider-exact-connection-session-and-default-isolation ()
  (gnosis-test-provider--with-review
   (let* ((id (gnosis-review-state-session-id state))
          (first-db gnosis-db) (first state) values unbind
          (gnosis-agent-review-function (lambda (&rest _) (ert-fail "Global default used"))))
     (setq unbind (gnosis-agent-review-bind-provider
                   id gnosis-db (lambda (_ done _fail) (funcall done 'first) #'ignore)))
     (gnosis-test-with-db
      (should-error (gnosis-agent-review-bind-provider id gnosis-db #'ignore) :type 'user-error)
      (gnosis-test-provider--start
       (lambda (_ done _fail) (funcall done 'second) #'ignore))
      (let ((second (gnosis-review--read-session)))
        (should-error (gnosis-agent-review--call-provider first nil #'ignore #'ignore) :type 'user-error)
        (funcall (gnosis-agent-review--call-provider second nil (lambda (v) (push v values)) #'ignore))
        (let ((gnosis-db first-db))
          (funcall (gnosis-agent-review--call-provider first nil (lambda (v) (push v values)) #'ignore)))
        (funcall (gnosis-agent-review--call-provider second nil (lambda (v) (push v values)) #'ignore))))
     (should (equal values '(second first second)))
     (gnosis-test-provider--start)
     (should-error (gnosis-agent-review-bind-provider id gnosis-db #'ignore) :type 'user-error)
     (funcall unbind)
     (gnosis-sqlite-close gnosis-db)
     (should-error (gnosis-agent-review-bind-provider id first-db #'ignore))
     (setq gnosis-db (gnosis-sqlite-open gnosis-test--db-file))
     (gnosis-db-init)
     (let* ((current (gnosis-review--read-session))
            (new-id (gnosis-review-state-session-id current)))
       (gnosis-agent-review-bind-provider
        new-id gnosis-db (lambda (_ done _fail) (funcall done 'reopened) #'ignore))
       (funcall unbind)
       (funcall (gnosis-agent-review--call-provider current nil (lambda (v) (push v values)) #'ignore))
       (should (eq (car values) 'reopened))))))

(ert-deftest gnosis-provider-paused-empty-adaptation-completes-only-on-resume ()
  (gnosis-test-provider--with-review
   (let (events
         (gnosis-practice-completed-hook nil))
     (setq gnosis-practice-completed-hook (list (lambda (event) (push event events))))
     (gnosis-agent-review-bind-provider (gnosis-review-state-session-id state) gnosis-db
                                        #'gnosis-test-provider--finish)
     (cl-letf (((symbol-function 'recursive-edit)
                (lambda () (insert "Valve") (gnosis-agent-eval-submit)))
               ((symbol-function 'gnosis-review--read-action) (lambda (_) ?q)))
       (gnosis-review--run-state review state))
     (should-not events)
     (should-not (gnosis-review-state-remaining state))
     (should (equal (plist-get (gnosis-agent-review--data state) :phase) "adapt"))
     (cl-letf (((symbol-function 'read-multiple-choice) (lambda (&rest _) '(?p))))
       (gnosis-review--resume (gnosis-review--session-target)))
     (should-not events)
     (cl-letf (((symbol-function 'read-multiple-choice) (lambda (&rest _) '(?r))))
       (gnosis-review--resume (gnosis-review--session-target)))
     (should (= (length events) 1))
     (should (equal "agent-review" (plist-get (car events) :mode)))
     (should (equal "completed" (plist-get (gnosis-agent-status (gnosis-review-state-session-id state)) :status))))))

(provide 'gnosis-test-agent-review-provider)
;;; gnosis-test-agent-review-provider.el ends here
