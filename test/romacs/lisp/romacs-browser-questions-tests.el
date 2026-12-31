;;; romacs-browser-questions-tests.el --- Questions and reservations  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-browser)
(require 'romacs-browser-dialogs)
(require 'romacs-browser-downloads)
(require 'romacs-browser-questions)
(require 'romacs-agent-browser)

(defmacro romacs-browser-questions-tests--isolated (&rest body)
  "Run BODY with independent page, prompt and download stores."
  (declare (indent 0))
  `(let ((romacs-browser--buffers (make-hash-table))
         (romacs-browser--worlds (make-hash-table :test #'equal))
         (romacs-browser-page-functions nil)
         (romacs-browser-opened-functions nil)
         (romacs-browser-dispatched-hook nil)
         (romacs-browser--dispatching nil)
         (romacs-browser--events nil)
         (romacs-browser--due nil)
         (romacs-browser-event-handlers '((prompt . romacs-browser-dialogs-handle)
                                          (prompt-gone . romacs-browser-dialogs-forget)
                                          (download . romacs-browser-downloads-update)))
         (romacs-browser-dialogs-claim-functions nil)
         (romacs-browser-dialogs--queue nil)
         (romacs-browser-dialogs--asking nil)
         (romacs-browser-dialogs--timer nil)
         (romacs-browser-download-prompt nil)
         (romacs-browser-downloads nil)
         (romacs-browser-downloads--order 0)
         (romacs-browser-downloads--by-id (make-hash-table))
         (romacs-browser-downloads--live (make-hash-table)))
     (unwind-protect (progn ,@body)
       (when romacs-browser-dialogs--timer (cancel-timer romacs-browser-dialogs--timer)))))

(ert-deftest romacs-browser-questions-ownership-and-nested-arrival ()
  "Claims see privacy before ownership.  A replacement cannot answer for its predecessor."
  (skip-unless noninteractive)
  (romacs-browser-questions-tests--isolated
    (with-temp-buffer
      (setq-local romacs-browser-private-p t)
      (romacs-browser-own-page 3 (current-buffer))
      (let* ((claims nil)
             (romacs-browser-dialogs-claim-functions
              (list (lambda (_ question) (push question claims) nil))))
        (dolist (id '(1 2 3))
          (romacs-browser-dialogs-handle id (list :prompt id :type 'confirm)))
        (should (plist-get (car claims) :private))
        (should-not (plist-get (car claims) :owner))
        (let ((original romacs-browser-dialogs--queue))
          (romacs-browser-dialogs-forget 2 '(:prompt 2))
          (should (equal (mapcar #'car original) '(1 2 3))))
        (with-temp-buffer
          (romacs-browser-own-page 3 (current-buffer))
          (let* ((noninteractive nil)
                 (asked nil)
                 (romacs-browser-dialogs-ask-function
                  (lambda (page _)
                    (push page asked)
                    (when (= page 1)
                      (romacs-browser-dialogs-handle 4 '(:prompt 4 :type confirm))
                      (push romacs-browser-dialogs--timer asked)
                      (romacs-browser-dialogs--next))
                    (list t))))
            (dotimes (_ 3)
              (should (timerp romacs-browser-dialogs--timer))
              (cancel-timer romacs-browser-dialogs--timer)
              (romacs-browser-dialogs--next))
            (should (equal (reverse asked) '(1 nil 4)))
            (should-not romacs-browser-dialogs--queue)
            (should-not romacs-browser-dialogs--timer)))))))

(ert-deftest romacs-browser-questions-private-and-failed-answers ()
  "No unattended private save, and only a failed download answer frees its ID."
  (let* ((question '(:type download :prompt 9 :download 5))
         (private (romacs-browser-dialogs--admit nil t question)))
    (should-not (romacs-browser-dialogs--admit t nil question))
    (should (eq (romacs-browser-dialogs--route private t nil t) 'ask-private))
    (should (eq (romacs-browser-dialogs--route private t t t) 'deny))
    (should (eq (romacs-browser-dialogs--route question nil t nil) 'deny))
    (should (eq (romacs-browser-dialogs--route question t t nil) 'save))
    (should-not (romacs-browser-dialogs--release-id question nil))
    (should (= (romacs-browser-dialogs--release-id question t) 5))
    (should-not (romacs-browser-dialogs--release-id '(:type confirm) t))))

(ert-deftest romacs-browser-questions-announcements-follow-edges ()
  "Announce one start and end, including an interruption before any progress."
  (dolist (quiet '(nil t))
    (let ((known nil) (actions nil))
      (dolist (status '(progress paused progress complete complete))
        (pcase-let ((`(,record ,action ,announce)
                     (romacs-browser-downloads--plan 1 (list :status status) known nil quiet)))
          (push (list action announce) actions)
          (setq known record)))
      (should (equal (reverse actions)
                     (list (list 'start (not quiet)) '(update nil) '(update nil)
                           (list 'release (not quiet)) '(release nil)))))
    (should (equal (cdr (romacs-browser-downloads--plan 1 '(:status interrupted :url "") nil nil quiet))
                   (list 'release (not quiet))))))

(ert-deftest romacs-browser-questions-mixed-reservations-and-private-history ()
  "The newest job owns the badge.  Two IDs can explicitly share a destination."
  (romacs-browser-questions-tests--isolated
    (let ((file (make-temp-name (expand-file-name "same" temporary-file-directory)))
          (event '(:download 4 :status progress :received 1 :total 4 :url "private")))
      (dolist (id '(4 -1))
        (romacs-browser-downloads--note id :file file)
        (romacs-browser-downloads-quietly id))
      (with-temp-buffer
        (setq-local romacs-browser-private-p t)
        (romacs-browser-own-page 1 (current-buffer))
        (romacs-browser-downloads-update 1 event))
      (let ((first (car romacs-browser-downloads)))
        (should (equal (plist-get event :url) "private"))
        (romacs-browser-downloads-update 2 '(:download -1 :status progress :received 3 :total 4))
        (romacs-browser-downloads-update 1 '(:download 4 :status paused :received 2 :total 4 :url "private"))
        (should (equal (romacs-browser-downloads-badge) " ↓2 75%"))
        (should (eq first (gethash 4 romacs-browser-downloads--by-id)))
        (should (eq first (cadr romacs-browser-downloads)))
        (should (equal (plist-get first :url) ""))
        (romacs-browser-downloads-update 2 '(:download -1 :status canceled))
        (should (romacs-browser-downloads--taken-p file))
        (should (equal (romacs-browser-downloads-badge) " ↓1 50%"))
        (romacs-browser-downloads-update 1 '(:download 4 :status interrupted :url "private"))
        (should (equal (plist-get first :url) ""))
        (should-not (romacs-browser-downloads--taken-p file))
        (should (equal (romacs-browser-downloads-badge) ""))))))

(defconst romacs-browser-questions-tests--stub
  (expand-file-name "romacs-browser-resources/stub-helper.py"
                    (file-name-directory (or load-file-name buffer-file-name))))

(defmacro romacs-browser-questions-tests--wire (&rest body)
  "Run BODY in an isolated batch session with the stand-in's answer LOG."
  (declare (indent 0))
  `(romacs-browser-questions-tests--isolated
     (skip-unless noninteractive)
     (let* ((dir (make-temp-file "browser-questions" t))
            (log (expand-file-name "requests" dir))
            (romacs-browser-helper-program romacs-browser-questions-tests--stub)
            (romacs-browser-cef-path (list dir))
            (romacs-browser-download-directory (expand-file-name "saved" dir))
            (romacs-agent-browser--opened (make-hash-table))
            (romacs-agent-browser--watches nil))
       (unwind-protect
           (progn
             (dolist (name '("libcef.so" "icudtl.dat"))
               (write-region "" nil (expand-file-name name dir) nil 'silent))
             (write-region log nil (expand-file-name "STUB-LOG" dir) nil 'silent)
             ,@body)
         (romacs-browser-shutdown)
         (romacs-browser--take-events)
         (delete-directory dir t)))))

(defun romacs-browser-questions-tests--barrier (page)
  "Wait for the helper to process all prior messages on PAGE."
  (let ((reply (romacs-browser-call page "Runtime.evaluate" '(:expression "1+1") 10)))
    (should (= (plist-get (plist-get reply :result) :value) 2))))

(defun romacs-browser-questions-tests--download (agent)
  "Return the terminal session ID for one wire download, claimed early if AGENT."
  (let ((page (romacs-browser-open-page "about:blank")))
    (unwind-protect
        (progn
          (romacs-browser-wait-load page 30)
          (when agent
            (puthash page (cons (current-buffer) (float-time)) romacs-agent-browser--opened)
            (setq romacs-browser-dialogs-claim-functions '(romacs-agent-browser--claim-question)))
          (let ((romacs-browser-dialogs--asking t))
            (romacs-browser-call page "Stub.download" nil 10)
            (romacs-browser-questions-tests--barrier page)
            (romacs--browser-dispatch))
          (let* ((record (car romacs-browser-downloads))
                 (id (plist-get record :download)))
            (should (eq (plist-get record :status) 'complete))
            (should (eql page (plist-get record :page)))
            (unless agent
              (should (eql id (plist-get (cdar romacs-browser-dialogs--queue) :download)))
              (romacs-browser-dialogs--next))
            (should-not romacs-browser-dialogs--queue)
            (romacs-browser-questions-tests--barrier page)
            id))
      (romacs-browser-shutdown)
      (ignore-errors (romacs-browser-close-page page))
      (romacs--browser-dispatch))))

(defun romacs-browser-questions-tests--answers (log)
  "The wire answers in LOG, oldest first."
  (with-temp-buffer
    (insert-file-contents log)
    (cl-loop for line in (split-string (buffer-string) "\n" t)
             when (string-prefix-p "answer " line) collect line)))

(ert-deftest romacs-browser-questions-agent-claim-before-terminal ()
  "The agent answers once before completion.  A restarted helper can reuse its wire ID."
  (romacs-browser-questions-tests--wire
    (let ((first (romacs-browser-questions-tests--download t))
          (answer (concat "answer 1 1 " (expand-file-name "data.bin" romacs-browser-download-directory))))
      (should-not (gethash first romacs-browser-downloads--live))
      (should-not (eql first (romacs-browser-questions-tests--download t)))
      (should (zerop (hash-table-count romacs-browser-downloads--live)))
      (should (equal (romacs-browser-questions-tests--answers log) (list answer answer))))))

(ert-deftest romacs-browser-questions-agent-refuses-a-failed-download ()
  "A bad destination must not leave the hidden page waiting for an answer."
  (romacs-browser-questions-tests--isolated
    (let* ((romacs-browser-download-directory (make-temp-file "not-a-directory"))
           (romacs-browser-dialogs-claim-functions '(romacs-agent-browser--claim-question))
           (romacs-agent-browser--opened (make-hash-table))
           (romacs-agent-browser--last (make-hash-table))
           (romacs-agent-browser--late (make-hash-table))
           (romacs-agent-browser--watches nil)
           (watch (romacs-agent-browser--watch 3 'act 1 :requested t))
           answers)
      (unwind-protect
          (cl-letf (((symbol-function 'romacs-browser-answer)
                     (lambda (&rest args) (push args answers))))
            (puthash 3 (cons (current-buffer) (float-time)) romacs-agent-browser--opened)
            (romacs-browser--deliver 3 'prompt '(:prompt 9 :type download :download 5 :name "a.txt"))
            (should (equal answers '((9 nil))))
            (should-not (plist-get (cdr watch) :requested))
            (should (plist-get (gethash 5 romacs-browser-downloads--live) :quiet))
            (romacs-browser--deliver 3 'download '(:download 5 :status canceled :path ""))
            (should-not (gethash 5 romacs-browser-downloads--live))
            (let ((answer (romacs-agent-browser--reply watch nil nil nil nil)))
              (should-not (gethash "downloads" answer))
              (should (string-search romacs-browser-download-directory (gethash "dialogs" answer))))
            (let ((romacs-browser-download-directory (file-name-directory romacs-browser-download-directory)))
              (romacs-browser--deliver 3 'prompt '(:prompt 10 :type download :download 6 :name "b.txt"))
              (should (equal (caar answers) 10))
              (should (plist-get (cdr watch) :requested))))
        (delete-file romacs-browser-download-directory)))))

(ert-deftest romacs-browser-questions-answer-after-helper-exit ()
  "A prompt already being answered outlives its helper, but its file must not."
  (romacs-browser-questions-tests--wire
    (let ((page (romacs-browser-open-page "about:blank")))
      (unwind-protect
          (progn
            (romacs-browser-wait-load page 30)
            (romacs-browser-call page "Stub.download" nil 10)
            (romacs-browser-questions-tests--barrier page)
            ;; Hold the question as an ask in progress, before delivering completion.
            (let* ((question (cl-loop for event in (romacs-browser--take-events)
                                      when (eq (cadr event) 'prompt) return (cddr event)))
                   (id (plist-get question :download)))
              (should id)
              (romacs-browser-downloads-quietly id)
              (should (gethash id romacs-browser-downloads--live))
              (should-error (romacs-browser-call page "Stub.exit" nil 10))
              (romacs-browser-dialogs--settle page question)
              (should-not (gethash id romacs-browser-downloads--live))))
        (ignore-errors (romacs-browser-close-page page))))))

(ert-deftest romacs-browser-questions-terminal-before-answer-frees-the-name ()
  "Completion arrives before settlement.  A restarted helper gets the same unused name."
  (romacs-browser-questions-tests--wire
    (let ((first (romacs-browser-questions-tests--download nil))
          (answer (concat "answer 1 1 " (expand-file-name "data.bin" romacs-browser-download-directory))))
      (should-not (eql first (romacs-browser-questions-tests--download nil)))
      (should (equal (romacs-browser-questions-tests--answers log) (list answer answer)))
      (should (zerop (hash-table-count romacs-browser-downloads--live))))))

(ert-deftest romacs-browser-questions-late-quiet-cannot-revive-a-download ()
  "An agent marking a finished download quiet must not recreate its live entry."
  (dolist (status '(interrupted canceled complete))
    (romacs-browser-questions-tests--isolated
      (romacs-browser-downloads-update 1 (list :download 7 :status status :url ""))
      (romacs-browser-downloads-quietly 7)
      (should-not (gethash 7 romacs-browser-downloads--live)))))

(provide 'romacs-browser-questions-tests)
;;; romacs-browser-questions-tests.el ends here
