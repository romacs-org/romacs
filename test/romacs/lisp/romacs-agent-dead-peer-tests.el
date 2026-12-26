;;; romacs-agent-dead-peer-tests.el --- A host dead as it is connected to -*- lexical-binding: t; -*-

;;; Commentary:

;; A host can die after its socket took a connection and before the first
;; write to it.  Run: tools/test-ert --file FILE.

;;; Code:

(require 'romacs-agent-dead-host-tests)

;; Called as each connection is made, before a word is sent on it.
(defun romacs-agent-dead-peer-tests--dying (run seen fn)
  "Call FN, RUN's host killed once it is connected to, its end SEEN or not."
  (let ((frame (symbol-function 'romacs-agent--frame)) (host (romacs-agent-dead-host-tests--host run)))
    (cl-letf (((symbol-function 'romacs-agent--frame)
               (lambda (process)
                 (prog1 (funcall frame process)
                   (when (process-live-p host)
                     (signal-process host 'SIGKILL)
                     (if seen (romacs-agent-dead-host-tests--wait "end" (lambda () (not (process-live-p process))))
                       ;; Nothing read, or its end would be.
                       (let ((end (+ (float-time) 15)))
                         (while (not (member (alist-get 'state (process-attributes (process-id host))) '(nil "Z")))
                           (when (> (float-time) end) (ert-fail "the host lives on"))))))))))
      (funcall fn))))

(ert-deftest romacs-agent-dead-peer-between-connection-and-first-write ()
  "A host that dies once connected to, before it is asked to attach, is
one not reached: no error leaves the attempt, and its turn ends once."
  (dolist (seen '(nil t))
    (romacs-agent-dead-host-tests--with
     'claude "exec sleep 600"
     (lambda (run)
       (let ((session (romacs-agent-dead-host-tests--session run)))
         (romacs-agent-dead-host-tests--prompt run 'claude)
         (delete-process (romacs-agent-connection session))
         (romacs-agent-dead-peer-tests--dying run seen (lambda () (romacs-agent--attach session 0)))
         (should-not (process-live-p (romacs-agent-connection session)))
         (romacs-agent-dead-host-tests--settle)
         (should (= (romacs-agent-dead-host-tests--exits run) 1))
         (should (= (romacs-agent-dead-host-tests--told run) 1)))))))

(ert-deftest romacs-agent-dead-peer-between-notes-connection-and-first-write ()
  "A notes-only host that dies so is let go, and the notes go to another."
  (romacs-agent-dead-host-tests--with
   'claude "exec sleep 600"
   (lambda (run)
     (let* ((session (romacs-agent-dead-host-tests--session run)) (id (romacs-agent-id session)) (again 0)
            (romacs-agent--note-hosts (make-hash-table :test #'equal)))
       (puthash id t romacs-agent--note-hosts)
       (cl-letf (((symbol-function 'romacs-agent--notes-again) (lambda (&rest _) (cl-incf again))))
         (romacs-agent-dead-peer-tests--dying run nil (lambda () (romacs-agent--notes-connect session 0)))
         (should-not (gethash id romacs-agent--note-hosts))
         (should (= again 1)))))))

(ert-deftest romacs-agent-dead-peer-resumed-ring-exits-before-replay ()
  "An accepted follow-up survives a ring exit reported only by status."
  (romacs-agent-dead-host-tests--with
   'claude (format "while read -r line; do case $line in *'\"go\"'*) echo '%s';; esac; done"
                   (cdar romacs-agent-dead-host-tests--done))
   (lambda (run)
     (romacs-agent-dead-host-tests--resuming
      run
      (lambda (session)
        (romacs-agent-dead-host-tests--prompt run 'claude)
        (romacs-agent-dead-host-tests--wait "answer" (lambda () (romacs-agent-dead-host-tests--wakes run)))
        (setf (romacs-agent-dead-host-tests--wakes run) nil)
        (romacs-agent-stop session 'reaped)
        (delete-process (romacs-agent-dead-host-tests--host run))
        (romacs-agent-dead-host-tests--settle)
        (with-temp-file romacs-agent-claude-program (insert "#!/bin/sh\nread -r line\nexit 1\n"))
        ;; Lose the reply to attach, leaving the real sentinel and status file.
        (cl-letf* ((parent (romacs-agent-get (plist-get (romacs-agent-options session) :parent)))
                   (frame (symbol-function 'romacs-agent--frame))
                   ((symbol-function 'romacs-agent--frame)
                    (lambda (conn) (prog1 (funcall frame conn) (set-process-filter conn #'ignore)))))
          (should (equal "queued" (gethash "delivery" (romacs-agent-tools--message-to parent session "one more" "auto"))))
          (romacs-agent-dead-host-tests--wait "connection" (lambda () (process-live-p (romacs-agent-connection session))))
          (romacs-agent--line session (romacs-mcp--object "type" "finish")))
        (romacs-agent-dead-host-tests--wait "exit" (lambda () (eq (romacs-agent-state session) 'ended)))
        (romacs-agent-dead-host-tests--settle)
        (should (romacs-agent--ring-host-p session))
        (should (romacs-agent-failed session))
        (should (equal (mapcar #'romacs-agent-item-text (romacs-agent-queue session)) '("one more")))
        (should (= (romacs-agent-dead-host-tests--told run) 1))
        (should (string-search "harness exited" (car (romacs-agent-dead-host-tests--wakes run))))
        (let ((seq (gethash "seq" (romacs-agent--read-status session))))
          (should (= seq (romacs-agent-done-seq session)))
          (romacs-agent--record session (romacs-mcp--object "seq" seq "exit" 1))
          (romacs-agent--caught-up-p session))
        (should (= (romacs-agent-dead-host-tests--exits run) 1))
        (setq session (romacs-agent-dead-host-tests--load run))
        (romacs-agent-dead-host-tests--settle)
        (should (= (romacs-agent-dead-host-tests--told run) 1))
        (should (equal (mapcar #'romacs-agent-item-text (romacs-agent-queue session)) '("one more"))))))))

(provide 'romacs-agent-dead-peer-tests)
;;; romacs-agent-dead-peer-tests.el ends here
