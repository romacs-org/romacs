;;; romacs-agent-session-tests.el --- Session transitions -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent-test-attached)
(require 'romacs-test-notes)

(defmacro romacs-agent-session-tests--with (harness &rest body)
  "Run BODY with an idle SESSION of HARNESS, collecting WRITTEN requests."
  (declare (indent 1))
  `(let* ((root (make-temp-file "session-" t))
          (process-environment (cons (concat "XDG_STATE_HOME=" root) process-environment))
          (romacs-agent--sessions (make-hash-table :test #'equal))
          (romacs-agent--held-notes (make-hash-table :test #'equal))
          (romacs-agent-providers '(("claude") ("codex") ("agy")))
          (timer-list nil)
          (written nil)
          (session (romacs-agent--create :id (romacs-agent--uuid) :harness ,harness
                                         :provider (symbol-name ,harness) :cwd root :title "test"
                                         :state 'idle :caught-up t :turns 2 :harness-session "original")))
     (unwind-protect
         (cl-letf (((symbol-function 'romacs-agent--line)
                    (lambda (_ object &optional record &rest _) (push (cons object record) written)))
                   ((symbol-function 'romacs-agent--launch) (lambda (&rest _) (ert-fail "unexpected launch")))
                   ((symbol-function 'romacs-agent--attach) #'ignore)
                   ((symbol-function 'romacs-agent--check-companions) #'ignore)
                   ((symbol-function 'romacs-agent-renew--read)
                    (lambda (_ then _fail) (funcall then nil '((:role user :text "original task"))))))
           (romacs-agent--manifest session nil)
           ,@body)
       (when (process-live-p (romacs-agent-connection session))
         (delete-process (romacs-agent-connection session)))
       (delete-directory root t))))

(defun romacs-agent-session-tests--wait (predicate)
  (let ((end (+ (float-time) 10)))
    (while (and (not (funcall predicate)) (< (float-time) end))
      (accept-process-output nil 0.02))
    (should (funcall predicate))))

(ert-deftest romacs-agent-session-limit-keeps-the-conversation ()
  (dolist (move '(t nil))
    (romacs-agent-session-tests--with 'claude
      (setf (romacs-agent-context-window session) 100 (romacs-agent-context-used session) 85)
      (cl-letf (((symbol-function 'romacs-agent-tools--lossless-p) (lambda (_) move))
                ((symbol-function 'romacs-agent--earliest-reset) (lambda (&rest _) (+ 600 (float-time)))))
        (romacs-agent--raise session '(:type done :seq 20 :error t :limit (:provider "claude")))
        (should (if move (romacs-agent-tools--moving-p session) (romacs-agent-resume-time session)))
        (should-not (romacs-agent-renew--holder session))
        (should (equal (romacs-agent--native-id session) "original"))
        (setf (romacs-agent-limited session) nil)
        (romacs-agent-renew--at-end session '(:type done))
        (should (romacs-agent-renew--holder session))))))

(ert-deftest romacs-agent-session-brief-on-first-work-only ()
  (dolist (driver '(claude codex agy))
    (dolist (own (list romacs-agent--limit-continue romacs-agent--renew-continuation nil))
      (romacs-agent-session-tests--with driver
        (let ((romacs-agent-renew-summary 'selection) outcome)
          (setf (romacs-agent-limited session) '(:provider "spent"))
          (cl-letf (((symbol-function 'romacs-agent--relaunch) #'ignore))
            (romacs-agent-renew session "explicit" (lambda (result) (setq outcome result)))
            (romacs-agent-session-tests--wait (lambda () outcome)))
          (should (eq (car outcome) :done))
          (romacs-agent--raise session '(:type run :seq 22))
          (should (romacs-agent-brief session))
          (dolist (owner (list "renew-note" own nil))
            (setf (romacs-agent-state session) 'idle)
            (romacs-agent--input session "next" nil nil owner))
          (should (equal (mapcar (lambda (write) (gethash "romacsBrief" (cdr write))) written)
                         '(nil t nil)))
          (should (equal (mapcar (lambda (write) (and (string-search "original task" (json-serialize (car write))) t))
                                 written)
                         '(nil t nil)))
          (should-not (romacs-agent-brief session)))))))

;;; romacs-agent-session-tests.el ends here
