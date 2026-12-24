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

(ert-deftest romacs-agent-round-opens-a-chat-whose-times-it-cannot-read ()
  (romacs-agent-contact-tests--with
    (romacs-agent--manifest sender nil)
    (romacs-agent--manifest-put sender "created" "soon" "endedAt" t "roundAt" [1])
    (should (equal (romacs-agent-round-tests--kept sender) '(nil nil nil)))
    (let ((row (romacs-agent-index-session (romacs-agent-id sender))))
      (should-not (or (romacs-agent-created row) (romacs-agent-ended-at row))))))

(provide 'romacs-agent-round-tests)
;;; romacs-agent-round-tests.el ends here
