;;; romacs-agent-round-tests.el --- When a round began and its threads ended -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)

;; Import the contact fixture without selecting the other file's tests.
(let ((load-path (cons (file-name-directory load-file-name) load-path)))
  (cl-letf (((symbol-function 'ert-set-test) #'ignore))
    (require 'romacs-agent-contact-tests)))
(require 'romacs-agent-kept)
(require 'romacs-agent-tools)

(defmacro romacs-agent-round-tests--at (time &rest body)
  "Run BODY with the clock at TIME."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'float-time) (lambda (&optional of) (or of ,time)))) ,@body))

(defun romacs-agent-round-tests--kept (session)
  "What a restart reads of SESSION: its (CREATED ENDED-AT ROUND-AT)."
  (let* ((dir (romacs-agent-dir session))
         (again (romacs-agent--of-manifest dir (romacs-agent--read-json (expand-file-name "manifest.json" dir)))))
    (list (romacs-agent-created again) (romacs-agent-ended-at again) (romacs-agent-round-at again))))

(ert-deftest romacs-agent-round-begins-with-its-users-message-alone ()
  (romacs-agent-contact-tests--with
    (setf (romacs-agent-created sender) 5.0 (romacs-agent-round-at sender) 5.0)
    (romacs-agent--manifest sender nil)
    (cl-flet ((round-after (time send)
                (romacs-agent-round-tests--at time (funcall send))
                (romacs-agent-contact-tests--done sender)
                (should (equal (romacs-agent-round-tests--kept sender) (list 5.0 nil (romacs-agent-round-at sender))))
                (romacs-agent-round-at sender))
              (from (kind) (list (list :id "m" :kind kind :text "News" :from '(:id "x")))))
      ;; Observers wait for the answers to all who sent: the round does not.
      (should (equal (round-after 90.0 (lambda ()
                                         (romacs-agent-submit (romacs-agent-id sender) (list :draft-id (romacs-agent--uuid) :kind 'send :text "Go")
                                                              #'ignore)
                                         (romacs-agent-round-tests--at 95.0 (romacs-agent--release))))
                     90.0))
      (should (equal (round-after 100.0 (lambda () (romacs-agent-contact-tests--submit sender "Go on"))) 100.0))
      ;; What another session says, a thread's result among it, and Romacs's own prompts.
      (dolist (send (list (lambda () (romacs-agent-send sender "News" nil nil nil (from "sibling")))
                          (lambda () (romacs-agent-send sender "News" nil nil nil (from "child")))
                          (lambda () (romacs-agent-send sender "/compact"))))
        (should (equal (round-after 200.0 send) 100.0)))
      ;; A delegated chat's parent writes in its user's place.
      (should (equal (round-after 300.0 (lambda () (romacs-agent-send sender "Next" nil nil nil (from "parent")))) 300.0))
      ;; What waits in the queue has not been said yet.
      (setf (romacs-agent-state sender) 'running (romacs-agent-input-seq sender) 99)
      (romacs-agent-round-tests--at 400.0
        (romacs-agent-contact-tests--submit sender "Later" 'next))
      (should (equal (romacs-agent-round-at sender) 300.0)))))

(ert-deftest romacs-agent-round-keeps-when-a-thread-ended ()
  (romacs-agent-contact-tests--with
    (setf (romacs-agent-options sender) (list :parent (romacs-agent-id peer))
          (romacs-agent-created sender) 5.0)
    (romacs-agent--manifest sender nil)
    (cl-flet ((run (time)
                (romacs-agent--raise sender (list :type 'input :seq (cl-incf (romacs-agent-seq sender)) :text "Go" :time time)))
              (hear (&rest event) (romacs-agent--raise sender event))
              (ended () (nth 1 (romacs-agent-round-tests--kept sender))))
      (run 10.0)
      (hear :type 'done :seq (cl-incf (romacs-agent-seq sender)) :text "Done" :time 20.0)
      (should (equal (ended) 20.0))
      ;; An idle harness put to sleep or gone later ended no turn.
      (hear :type 'status :text "stopped" :time 30.0)
      (hear :type 'exit :status 0 :seq (cl-incf (romacs-agent-seq sender)) :time 31.0)
      (should (equal (ended) 20.0))
      ;; A relaunch writes the whole manifest again.
      (romacs-agent-round-tests--at 40.0 (romacs-agent--manifest sender ["claude"]))
      (should (equal (seq-take (romacs-agent-round-tests--kept sender) 2) '(5.0 20.0)))
      ;; Cut in its turn, it ended then; one not loaded says the same.
      (run 50.0)
      (hear :type 'status :text "cancelled" :time 60.0)
      (should (equal (ended) 60.0))
      (let ((row (romacs-agent-index-session (romacs-agent-id sender))))
        (should (equal (list (romacs-agent-created row) (romacs-agent-ended-at row)) '(5.0 60.0)))))))

(ert-deftest romacs-agent-round-keeps-when-a-start-failed ()
  "An exit before any input ends the thread's run, and says it failed."
  (romacs-agent-contact-tests--with
    (setf (romacs-agent-options sender) (list :parent (romacs-agent-id peer)) (romacs-agent-state sender) 'starting)
    (romacs-agent--apply-driver-state sender '(:run 5))
    (romacs-agent--raise sender (list :type 'exit :status 1 :seq 6 :time 30.0))
    (should (equal (list (romacs-agent-failed sender) (romacs-agent-ended-at sender)) '(t 30.0)))))

(ert-deftest romacs-agent-round-keeps-when-a-start-was-cancelled ()
  "A thread cancelled before its first input, or that of a later run, ended
then, not as it is stopped.  One with nothing to do had ended before."
  (pcase-dolist (`(,done ,run ,ended) '((0 nil 30.0) (0 5 30.0) (3 5 30.0) (3 nil 10.0)))
    (romacs-agent-contact-tests--with
      (setf (romacs-agent-options sender) (list :parent (romacs-agent-id peer)) (romacs-agent-state sender) 'starting
            (romacs-agent-done-seq sender) done (romacs-agent-ended-at sender) (and (> done 0) 10.0))
      (when run (romacs-agent--apply-driver-state sender (list :run run)))
      (setf (romacs-agent-cancelled sender) t)
      (romacs-agent--raise sender (list :type 'status :text "cancelled" :time 30.0))
      (setf (romacs-agent-state sender) 'ended)
      (romacs-agent--raise sender (list :type 'status :text "stopped" :time 40.0))
      (should (equal (list done run (romacs-agent-ended-at sender)) (list done run ended))))))

(ert-deftest romacs-agent-round-ends-once-when-cancelled ()
  "A thread ends as it is first cancelled, its supervisor's records still
arriving or not.  A retry stops its harness and marks it, and moves no end."
  (pcase-dolist (`(,caught-up ,before ,ended) '((t nil 30.0) (nil nil 30.0)
                                                ;; An earlier build kept no end.
                                                (t t nil)))
    (romacs-agent-contact-tests--with
      (let ((marker (expand-file-name "cancelled" (romacs-agent-dir sender))) (stops 0))
        (setf (romacs-agent-options sender) (list :parent (romacs-agent-id peer)) (romacs-agent-state sender) 'starting
              (romacs-agent-caught-up sender) caught-up (romacs-agent-cancelled sender) before)
        (romacs-agent--manifest sender nil)
        (cl-letf (((symbol-function 'romacs-agent-tools--caller) (lambda () (romacs-agent-id peer)))
                  ((symbol-function 'romacs-agent-stop) (lambda (_) (when (= 1 (cl-incf stops)) (error "Still runs")))))
          (cl-flet ((cancel () (romacs-agent-tools--cancel (romacs-mcp--object "taskId" (romacs-agent-id sender)))))
            (romacs-agent-round-tests--at 30.0 (should-error (cancel)))
            (delete-file marker)
            (romacs-agent-round-tests--at 50.0 (cancel))
            ;; Its supervisor goes: what its replay put off is written.
            (let ((connection (romacs-agent-connection sender)))
              (romacs-agent-round-tests--at 60.0 (romacs-agent--connection-closed sender))
              (setf (romacs-agent-connection sender) connection))))
        (should (equal (list caught-up stops (file-exists-p marker) (romacs-agent-ended-at sender)
                             (nth 1 (romacs-agent-round-tests--kept sender)))
                       (list caught-up 2 t ended ended)))))))

(ert-deftest romacs-agent-round-hears-an-end-from-the-journal ()
  "A record heard again moves no end noted later, and one whose time cannot
be read, or that has none, does not end now."
  (romacs-agent-contact-tests--with
    (setf (romacs-agent-options sender) (list :parent (romacs-agent-id peer)))
    (dolist (case '((:null nil nil) (nil nil nil) ("soon" nil nil) (:null 60.0 60.0) (20.0 60.0 60.0) (70.0 60.0 70.0)))
      (pcase-let ((`(,time ,kept ,ended) case))
        (setf (romacs-agent-ended-at sender) kept (romacs-agent-state sender) 'running (romacs-agent-input-seq sender) 1000)
        (let ((record (romacs-mcp--object "seq" (1+ (romacs-agent-seq sender)) "exit" 1)))
          (when time (puthash "t" time record))
          (romacs-agent--record-from-disk sender record))
        (should (equal (romacs-agent-ended-at sender) ended))))))

(ert-deftest romacs-agent-round-opens-a-chat-whose-times-it-cannot-read ()
  (romacs-agent-contact-tests--with
    (romacs-agent--manifest sender nil)
    (let ((file (expand-file-name "manifest.json" (romacs-agent-dir sender))))
      (dolist (times '(("soon" t [1]) (:null :null :null)
                       ;; An older build writes the first alone, or none did.
                       (12.0 nil nil) (nil nil nil)))
        (let ((manifest (with-temp-buffer (insert-file-contents file) (json-parse-buffer))))
          (cl-loop for key in '("created" "endedAt" "roundAt") for time in times
                   do (if time (puthash key time manifest) (remhash key manifest)))
          (with-temp-file file (insert (json-serialize manifest))))
        (let ((created (and (numberp (car times)) (car times))) (row (romacs-agent-index-session (romacs-agent-id sender))))
          (should (equal (romacs-agent-round-tests--kept sender) (list created nil nil)))
          (should (equal (list (romacs-agent-created row) (romacs-agent-ended-at row)) (list created nil))))))))

(provide 'romacs-agent-round-tests)
;;; romacs-agent-round-tests.el ends here
