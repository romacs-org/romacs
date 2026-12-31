;;; romacs-agent-supervisor-tests.el --- How a supervisor starts, stops and is let go -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The decisions of romacs-agent-supervisor.el and the end of a contact as
;; tables, and what a session's shell does around them.  It loads the modules
;; it asks of alone, never romacs-agent.el, so the editor's tools stay as they
;; are for whoever loads this first.

;;; Code:

(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-test-state))
(require 'romacs-agent-supervisor)
(require 'romacs-agent-run-state)
(require 'romacs-agent-state)
(require 'romacs-agent-claude)
(require 'romacs-agent-idle)
(require 'romacs-agent-rollback)

;;; Decisions

(ert-deftest romacs-agent-supervisor-a-pending-stop-acts-on-its-own-target ()
  ;; A is the live connection, B another or a dead one.
  (let ((checks '((nil nil) (nil "unit") (t nil) (t "unit") (success nil) (success "unit"))) (asked 0))
    (pcase-dolist (`(,live ,target . ,steps)
                   '((A wait attached unit retry retry retry retry)
                     (A A target unit retry retry retry retry)
                     (A B nil nil nil nil nil nil)
                     (A nil nil nil nil nil nil nil)
                     (nil wait detached unit retry retry nil nil)
                     (nil A target nil nil nil nil nil)
                     (nil B target nil nil nil nil nil)
                     (nil nil target nil nil nil nil nil)))
      (cl-loop for (check unit) in checks for step in steps
               do (cl-incf asked)
               (ert-info ((format "live %s, target %s, check %s, unit %s" live target check unit))
                 (should (eq (romacs-agent--stop-step target live check unit) step)))))
    (should (= asked 48))))

(ert-deftest romacs-agent-supervisor-a-stop-gives-up-after-its-tries ()
  "A supervisor that never answers is tried LIMIT times, and what attaches
in its place meanwhile is left alone at every one."
  (dolist (limit '(1 3 50))
    (let ((tries nil) (scheduled 0))
      (while (progn (should (eq (romacs-agent--stop-step 'wait nil t nil) 'retry))
                    (should (eq (romacs-agent--stop-step 'original 'original t nil) 'retry))
                    (dolist (check '(nil t success))
                      (should-not (romacs-agent--stop-step 'original 'replacement check nil)))
                    (integerp (setq tries (romacs-agent--next-stop-retry tries t limit))))
        (should (<= (cl-incf scheduled) limit)))
      (should (eq tries 'exhausted))
      (should (= scheduled limit)))))

(ert-deftest romacs-agent-supervisor-an-overdue-launch-is-lost-or-silent ()
  (pcase-dolist (`(,state ,without ,ran)
                 '((starting lost silent) (detached lost nil) (running nil nil) (waiting-approval nil nil)
                   (idle nil nil) (ended nil nil) (unstarted nil nil) (nil nil nil)))
    (ert-info ((format "%s" state))
      (should (eq (romacs-agent--overdue-launch state nil) without))
      (should (eq (romacs-agent--overdue-launch state t) ran)))))

(ert-deftest romacs-agent-supervisor-a-contact-ends-with-other-work ()
  (cl-flet ((over (event &optional settled) (and (romacs-agent--contact-over-p event "draft" settled) t)))
    (dolist (type '(exit unstarted renewed reparented rolled-back))
      (ert-info ((format "%s" type)) (should (over (list :type type)))))
    ;; What goes on in the turn it was granted for.
    (dolist (type '(delta tool approval answered status done run title nil))
      (ert-info ((format "%s" type)) (should-not (over (list :type type) t))))
    (should (over '(:type settled) t))
    (should-not (over '(:type settled) nil))
    (pcase-dolist (`(,request ,steer ,queued ,over)
                   '((7 nil "other" t) (7 nil nil t) (7 nil "draft" nil)
                     ;; A steer joins the turn.  One the driver retries asks nothing new.
                     (7 t "other" nil) (nil nil "other" nil) (nil nil nil nil) (nil t "other" nil)))
      (ert-info ((format "request %s, steer %s, queued %s" request steer queued))
        (should (eq (over (list :type 'input :request request :steer steer :queued queued)) over))))))

;;; A session under test

(defun romacs-agent-supervisor-tests--call (function &rest fields)
  "Call FUNCTION with a session of FIELDS, its files, tables and timers its own.
It is a root chat, idle and caught up, unless FIELDS say otherwise.
A timer asked for is dropped."
  (let* ((dir (make-temp-file "romacs-supervisor-" t))
         (session (apply #'romacs-agent--make
                         (append fields (list :id "supervisor" :harness 'claude :provider "claude" :title "t"
                                              :dir dir :cwd dir :host-socket (expand-file-name "host.sock" dir)
                                              :state 'idle :caught-up t))))
         (romacs-agent--sessions (make-hash-table :test #'equal))
         (romacs-agent--summaries (make-hash-table :test #'equal))
         (romacs-agent--children (make-hash-table :test #'equal))
         (romacs-agent--contacts (make-hash-table :test #'eq :weakness 'key))
         (romacs-agent--pending-stops (make-hash-table :test #'eq :weakness 'key))
         (romacs-agent--attempts (make-hash-table :test #'eq :weakness 'key))
         (romacs-agent--resuming (make-hash-table :test #'equal))
         (romacs-agent--launched (make-hash-table :test #'equal))
         (romacs-agent--copies (make-hash-table :test #'eq :weakness 'key))
         (romacs-agent-tools--woken-seqs (make-hash-table :test #'eq :weakness 'key))
         (romacs-agent-ui--unloaded-waiting (make-hash-table :test #'equal))
         (romacs-agent-diff--queues (make-hash-table :test #'equal))
         (romacs-agent-event-functions nil) (romacs-agent-hold-functions nil)
         (romacs-agent--record-before-function nil) (romacs-agent--advance-function nil)
         (romacs-agent--forget-ask-function nil) (romacs-agent--settle-function nil)
         (romacs-agent--held nil) (romacs-agent--write-group nil)
         (romacs-agent-idle--timer nil))
    (puthash (romacs-agent-id session) session romacs-agent--sessions)
    (unwind-protect
        (cl-letf (((symbol-function 'run-at-time) #'ignore))
          (funcall function session))
      (when (processp (romacs-agent-connection session)) (delete-process (romacs-agent-connection session)))
      (delete-directory dir t))))

;;; A contact's end

(defun romacs-agent-supervisor-tests--grants (session event wait)
  "Raise EVENT in SESSION, granted a contact.
Return where WAIT, a function EVENT is applied through, and the observers
ran, in order, each with the grant they found."
  (let* ((seen nil) (real (symbol-function wait))
         (look (lambda (where) (push (cons where (gethash session romacs-agent--contacts)) seen)))
         (romacs-agent-event-functions (list (lambda (&rest _) (funcall look 'observer)))))
    (puthash session '("draft" . "peer") romacs-agent--contacts)
    (cl-letf (((symbol-function wait) (lambda (&rest args) (funcall look 'wait) (apply real args))))
      (romacs-agent--raise session event))
    (nreverse seen)))

(ert-deftest romacs-agent-supervisor-a-contact-is-gone-before-another-turn-runs ()
  "A file read or write lets a peer's turn run, as an observer is one: none
finds a permission the event took back."
  ;; A root chat, as every one with a contact is: its title is written as its prompt comes.
  (romacs-agent-supervisor-tests--call
   (lambda (session)
     (should (equal (romacs-agent-supervisor-tests--grants
                     session '(:type input :request 2 :queued "other" :user t :text "go" :seq 1)
                     'romacs-agent--manifest-soon)
                    '((wait) (observer)))))
   :title-auto t)
  ;; Its stop marker is read as it exits.
  (romacs-agent-supervisor-tests--call
   (lambda (session)
     (should (equal (romacs-agent-supervisor-tests--grants session '(:type exit :status 0 :seq 1)
                                                           'romacs-agent--stopped-state)
                    '((wait) (observer))))))
  ;; Its own turn keeps it.
  (romacs-agent-supervisor-tests--call
   (lambda (session)
     (should (equal (romacs-agent-supervisor-tests--grants
                     session '(:type input :request 2 :queued "draft" :user t :text "go" :seq 1)
                     'romacs-agent--manifest-soon)
                    '((wait "draft" . "peer") (observer "draft" . "peer")))))
   :title-auto t))

(ert-deftest romacs-agent-supervisor-a-contact-ends-before-the-round-is-kept ()
  "The order of `romacs-agent--raise' alone: only a delegated session's round
is kept, and none is granted a contact."
  (romacs-agent-supervisor-tests--call
   (lambda (session)
     (should (equal (romacs-agent-supervisor-tests--grants session '(:type unstarted :text "no host" :seq 1)
                                                           'romacs-agent--keep-round)
                    '((wait) (observer)))))
   :options '(:parent "p")))

;;; What waits on an idle thread

(ert-deftest romacs-agent-supervisor-an-idle-thread-with-work-is-not-compacted ()
  (romacs-agent-supervisor-tests--call
   (lambda (session)
     (let ((child (romacs-agent--make :id "child" :harness 'claude :state 'idle :options '(:parent "supervisor")))
           (romacs-agent-idle-compaction t))
       (setf (romacs-agent-connection session) (make-pipe-process :name "supervisor" :noquery t :buffer nil))
       (puthash "child" child romacs-agent--sessions)
       (puthash "supervisor" (list child) romacs-agent--children)
       (should (romacs-agent-idle-due-p session 4550))
       (dolist (state '(starting running waiting-approval))
         (setf (romacs-agent-state child) state)
         (ert-info ((format "%s" state)) (should-not (romacs-agent-idle-due-p session 4550))))
       (setf (romacs-agent-state child) 'ended)
       (should (romacs-agent-idle-due-p session 4550))
       (setf (romacs-agent-queue session) (list (romacs-agent-item "next")))
       (should-not (romacs-agent-idle-due-p session 4550))))
   :context-used 300000 :done-seq 7 :driver-state (list :ready t :initialized t :cache-expires 4600.0)))

;;; A rollback the session moved on from

(defun romacs-agent-supervisor-tests--journal (session &rest records)
  "Add RECORDS, JSON objects as text, to SESSION's journal."
  (write-region (concat (string-join records "\n") "\n") nil
                (expand-file-name "journal.jsonl" (romacs-agent-dir session)) t 'silent))

(ert-deftest romacs-agent-supervisor-a-rollback-stops-if-the-session-moved-on ()
  "A prompt recorded while its files are read is not rolled back unasked."
  (romacs-agent-supervisor-tests--call
   (lambda (session)
     (romacs-agent-supervisor-tests--journal
      session "{\"seq\":1,\"t\":1,\"in\":{\"type\":\"user\",\"romacsRequest\":1,\"message\":{\"content\":\"one\"}}}")
     (let ((outcomes nil) (released nil))
       ;; SMELL(test-stub): no git project here, and the snapshot is what another turn runs in.
       (cl-letf (((symbol-function 'romacs-agent-diff--snapshot)
                  (lambda (_session _turn _edge then)
                    (should (romacs-agent-rollback--holder session))
                    (romacs-agent-supervisor-tests--journal session "{\"seq\":2,\"t\":2,\"out\":{\"type\":\"system\"}}")
                    (funcall then "tree" "/")))
                 ;; SMELL(test-stub): the start checkpoint is pending still.
                 ((symbol-function 'romacs-agent-diff--settled-p) #'ignore)
                 ;; SMELL(test-stub): what waited is let go once.
                 ((symbol-function 'romacs-agent--dispatch) (lambda (one) (push one released))))
         (romacs-agent-rollback session 1 (lambda (outcome) (push outcome outcomes)) :files t))
       (should (equal outcomes '((:error "The session moved on meanwhile: roll it back again"))))
       (should-not (romacs-agent-rollback--holder session))
       (should (equal released (list session)))
       (should (= (length (romacs-agent--journal-records session)) 2))))))

(provide 'romacs-agent-supervisor-tests)
;;; romacs-agent-supervisor-tests.el ends here
