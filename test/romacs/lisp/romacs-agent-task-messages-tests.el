;;; romacs-agent-task-messages-tests.el --- A parent's messages to its tasks -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What a parent's messages to a task carry and say: each numbered
;; (romacs#169), and which of them a result's turn had.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-mcp)

;; Loading romacs-agent installs romacs-agent-tools: the endpoint's
;; registrations are left as they were.
(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent)
  (require 'romacs-agent-tools))
;; By its path beside this file: a lint loads it alone, off the tests' load-path.
(require 'romacs-agent-test-attached
         (expand-file-name "romacs-agent-test-attached" (file-name-directory (or (macroexp-file-name) buffer-file-name))))

(defvar romacs-agent-task-messages-tests--written nil
  "What reached a task's harness, newest first: (TASK . MESSAGES).")

(defvar romacs-agent-task-messages-tests--woken nil
  "The wakes the parent was given, newest first.")

(defconst romacs-agent-task-messages-tests--parent "pppppppp-0000-4000-8000-000000000000"
  "The parent's id.")

(defun romacs-agent-task-messages-tests--task (root name n)
  "Task N of the parent, NAME, running with a ready harness, recorded under ROOT."
  (let ((task (romacs-agent--make :id (format "%08d-0000-4000-8000-000000000000" n) :harness 'claude
                                  :title name :state 'running :dir (make-temp-file (expand-file-name name root) t)
                                  :options (list :parent romacs-agent-task-messages-tests--parent))))
    (puthash (romacs-agent-id task) task romacs-agent--sessions)
    (romacs-agent--index task)
    (romacs-agent-test-attach task t)))

(defun romacs-agent-task-messages-tests--write (task _text &optional _images messages &rest _)
  "TASK's harness takes a text and its MESSAGES, its turn under way from its write."
  (unless (romacs-agent--turn-under-way-p task) (setf (romacs-agent-state task) 'running))
  (push (cons task messages) romacs-agent-task-messages-tests--written))

(defun romacs-agent-task-messages-tests--with (body)
  "Call BODY with the parent, idle, and its tasks A and B, running, the
parent the caller of each tool; nothing outside the test is touched."
  (let* ((romacs-agent--sessions (make-hash-table :test #'equal))
         (romacs-agent--children (make-hash-table :test #'equal))
         (romacs-agent-tools--pending (make-hash-table :test #'equal))
         (romacs-agent-tools--waking (make-hash-table :test #'equal))
         (romacs-agent-tools--answered (make-hash-table :test #'equal))
         (romacs-agent-tools--copies (make-hash-table :test #'equal))
         (romacs-agent-task-messages-tests--written nil)
         (romacs-agent-task-messages-tests--woken nil)
         (root (make-temp-file "romacs-task-messages-" t))
         (parent (romacs-agent--make :id romacs-agent-task-messages-tests--parent :harness 'claude
                                     :state 'idle :dir (make-temp-file (expand-file-name "p-" root) t))))
    (puthash (romacs-agent-id parent) parent romacs-agent--sessions)
    (romacs-agent-test-attach parent)
    (cl-letf (((symbol-function 'romacs-agent-tools--deliver)
               (lambda (_session text done &rest _) (push text romacs-agent-task-messages-tests--woken) (funcall done)))
              ((symbol-function 'run-at-time) #'ignore)
              ((symbol-function 'romacs-agent--marks-dir) (lambda () (expand-file-name "marks" root)))
              ((symbol-function 'romacs-agent-tools--caller) (lambda () romacs-agent-task-messages-tests--parent))
              ((symbol-function 'romacs-agent--input) #'romacs-agent-task-messages-tests--write)
              ((symbol-function 'romacs-agent--continue) #'ignore))
      (unwind-protect
          (funcall body parent (romacs-agent-task-messages-tests--task root "a" 1)
                   (romacs-agent-task-messages-tests--task root "b" 2))
        (delete-directory root t)))))

(defun romacs-agent-task-messages-tests--send (task text &optional mode)
  "Send TEXT to TASK by MODE (default queue), as romacs_task_send does."
  (romacs-agent-tools--send (romacs-mcp--object "taskId" (romacs-agent-id task) "message" text "mode" (or mode "queue"))))

(defun romacs-agent-task-messages-tests--take (task seq)
  "TASK's turn ended: what waits for it goes, and its harness's journal
then says, at SEQ, it took what was written last."
  (setf (romacs-agent-state task) 'idle (romacs-agent-completed-seq task) (romacs-agent-done-seq task))
  (romacs-agent--dispatch task)
  (romacs-agent--raise task (list :type 'input :text "taken" :seq seq
                                  :messages (cdar romacs-agent-task-messages-tests--written))))

(defun romacs-agent-task-messages-tests--end (task parent seq result)
  "TASK's turn ends at SEQ with RESULT, its wake given to PARENT."
  (setf (romacs-agent-state task) 'idle (romacs-agent-turns task) (1+ (romacs-agent-turns task))
        (romacs-agent-done-seq task) seq)
  (romacs-agent--summary-stale (romacs-agent-id task))
  (push (list seq result nil) (romacs-agent-ends task))
  (romacs-agent-tools--wake task)
  (setf (romacs-agent-state parent) 'idle)
  (romacs-agent-tools--flush parent))

(defun romacs-agent-task-messages-tests--read (task)
  "What romacs_task_status says TASK's last result had of its parent's
messages: (LAST-READ UNREAD)."
  (let ((record (romacs-agent-tools--status-of (romacs-mcp--object "taskId" (romacs-agent-id task)))))
    (list (gethash "lastMessageRead" record) (gethash "unreadMessages" record))))

(defun romacs-agent-task-messages-tests--note ()
  "The note on its parent's messages the latest wake's result ends with."
  (let ((result (plist-get (car (romacs-agent-tools--wakes-parse (car romacs-agent-task-messages-tests--woken)))
                           :result)))
    (and (string-match "\\[Its turn had [^]]*\\]\\'" result) (match-string 0 result))))

(ert-deftest romacs-agent-task-messages-a-result-names-the-messages-it-had ()
  ;; Message 1 starts a turn; message 2 waits behind it.  That turn's
  ;; result and wake name 1 as had and 2 as unread; 2 taken by the next
  ;; turn, the result still predates it until that turn ends.
  (romacs-agent-task-messages-tests--with
   (lambda (parent a _b)
     (setf (romacs-agent-state a) 'idle)
     (should (eql (gethash "messageNumber" (romacs-agent-task-messages-tests--send a "one")) 1))
     (let ((one (cadr (car romacs-agent-task-messages-tests--written))))
       (should (eql (plist-get one :number) 1))
       (should (string-match-p "<romacs-message [^>]* number=\"1\" sent=\"[-0-9]+ [:0-9]+\">"
                               (romacs-agent--message-envelope one "one" a)))
       (romacs-agent--raise a (list :type 'input :text "one" :seq 40 :messages (list one))))
     (should (eql (gethash "messageNumber" (romacs-agent-task-messages-tests--send a "two")) 2))
     (should (equal (romacs-agent-task-messages-tests--read a) '(:null [1 2])))
     (romacs-agent-task-messages-tests--end a parent 50 "first result")
     (should (equal (romacs-agent-task-messages-tests--read a) '(1 [2])))
     (should (equal (romacs-agent-task-messages-tests--note)
                    "[Its turn had your messages up to 1; this result predates your message 2.]"))
     (romacs-agent-task-messages-tests--take a 60)
     (should (eql (plist-get (cadr (car romacs-agent-task-messages-tests--written)) :number) 2))
     (should (equal (romacs-agent-task-messages-tests--read a) '(1 [2])))
     (romacs-agent-task-messages-tests--end a parent 70 "second result")
     (should (equal (romacs-agent-task-messages-tests--read a) '(2 [])))
     (should (equal (romacs-agent-task-messages-tests--note) "[Its turn had your messages up to 2.]")))))

(ert-deftest romacs-agent-task-messages-numbers-never-go-back ()
  ;; A replaced message keeps its number, and so does one dropped: the
  ;; next is numbered past them, by a restarted Romacs too, as the task's
  ;; directory keeps the last.  Neither counts as unread.
  (romacs-agent-task-messages-tests--with
   (lambda (_parent a _b)
     (romacs-agent-task-messages-tests--send a "one")
     (should (eql (gethash "messageNumber" (romacs-agent-task-messages-tests--send a "two" "replace")) 2))
     (should (equal (romacs-agent-task-messages-tests--read a) '(:null [2])))
     (cl-letf (((symbol-function 'romacs-agent-store-queued-clear) #'ignore))
       (romacs-agent--clear-queue a))
     (should (eql (gethash "messageNumber" (romacs-agent-task-messages-tests--send a "three")) 3))
     (should (equal (romacs-agent-task-messages-tests--read a) '(:null [3])))
     (let ((restarted (romacs-agent--make :id (romacs-agent-id a) :harness 'claude :dir (romacs-agent-dir a)
                                          :options (romacs-agent-options a))))
       (should (eql (plist-get (romacs-agent-sent-numbered restarted (romacs-agent-make-message "m-4" "parent" nil))
                               :number)
                    4))))))

(ert-deftest romacs-agent-task-messages-an-unknown-start-claims-nothing ()
  ;; A restart reading a long journal's tail, or more messages than are
  ;; kept, leaves the earliest unknown: a turn that had none of those known
  ;; is not said to have had none, only what its result predates.
  (let ((late (list (list :number 7 :state 'queued) (list :number 6 :state 'delivered :at 90))))
    (should (equal (romacs-agent-sent-read late 80) '(nil 6 7)))
    (should (equal (romacs-agent-sent-read-note late 80) "\n[This result predates your messages 6, 7.]"))
    (should (equal (romacs-agent-sent-read-note late 95)
                   "\n[Its turn had your messages up to 6; this result predates your message 7.]")))
  ;; Message 1 known: none had is said.
  (should (equal (romacs-agent-sent-read-note (list (list :number 1 :state 'queued)) 10)
                 "\n[Its turn had none of your messages; this result predates your message 1.]")))

(ert-deftest romacs-agent-task-messages-the-journal-keeps-a-number ()
  ;; A journal record and a kept queue keep a message's number and time.
  (let* ((message (list :id "m-5" :kind "parent" :from '(:session "p" :name "lead") :number 5 :sent 1000.5))
         (back (romacs-agent--message-of (romacs-agent--message-json message))))
    (should (equal (list (plist-get back :number) (plist-get back :sent)) '(5 1000.5)))))

(ert-deftest romacs-agent-task-messages-a-broken-count-goes-on ()
  ;; A lost or broken `numbered' file: numbering goes on past what the
  ;; task's queue and turns have, and is written whole.
  (romacs-agent-task-messages-tests--with
   (lambda (_parent a _b)
     (let ((file (romacs-agent-sent--number-file a)))
       (romacs-agent-task-messages-tests--send a "one")
       (pcase-dolist (`(,number . ,break) `((2 . ,(lambda () (write-region "" nil file)))
                                            (3 . ,(lambda () (write-region "3x{" nil file)))
                                            (4 . ,(lambda () (delete-file file)))))
         (funcall break)
         (remhash a romacs-agent-sent--numbers)
         (should (eql (gethash "messageNumber" (romacs-agent-task-messages-tests--send a "next")) number))
         (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string)) (number-to-string number))))
       (should (equal (directory-files (romacs-agent-dir a) nil "\\`numbered") '("numbered")))))))

(ert-deftest romacs-agent-task-messages-others-never-hide-the-last-read ()
  ;; However many others' messages come after, the last of its parent's a
  ;; turn had stays known.
  (romacs-agent-task-messages-tests--with
   (lambda (parent a _b)
     (setf (romacs-agent-state a) 'idle)
     (romacs-agent-task-messages-tests--send a "one")
     (romacs-agent--raise a (list :type 'input :text "one" :seq 40
                                  :messages (cdar romacs-agent-task-messages-tests--written)))
     (romacs-agent-task-messages-tests--end a parent 50 "first result")
     (should (equal (romacs-agent-task-messages-tests--read a) '(1 [])))
     (dotimes (i 65)
       (romacs-agent--raise a (list :type 'input :text "theirs" :seq (+ 60 i)
                                    :messages (list (romacs-agent-make-message (format "s-%d" i) "sibling" nil)))))
     (romacs-agent-task-messages-tests--end a parent 200 "second result")
     (should (equal (romacs-agent-task-messages-tests--read a) '(1 []))))))

(ert-deftest romacs-agent-task-messages-only-a-parent-s-are-numbered ()
  ;; A sibling's message is no parent's: no number, nothing said of it.
  (romacs-agent-task-messages-tests--with
   (lambda (_parent a b)
     (let ((theirs (cl-letf (((symbol-function 'romacs-agent-tools--caller) (lambda () (romacs-agent-id b))))
                     (romacs-agent-task-messages-tests--send a "from b"))))
       (should-not (gethash "messageNumber" theirs))
       (should (equal (romacs-agent-task-messages-tests--read a) '(nil nil)))
       (should (eql (gethash "messageNumber" (romacs-agent-task-messages-tests--send a "from the parent")) 1))))))

(provide 'romacs-agent-task-messages-tests)
;;; romacs-agent-task-messages-tests.el ends here
