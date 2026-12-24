;;; romacs-agent-turns-tests.el --- What another turn does while a kept file is saved -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;; Each test runs another turn's work where a state file is prepared
;; (`romacs-mcp-private-temporary') and checks both hold.
(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-queue-tests)
  (require 'romacs-agent-watch-tests))

;; A change made while the temporary file is made is kept.
(ert-deftest romacs-agent-turns-queue-keeps-a-change-made-during-its-write ()
  (dolist (existing '(nil t))
    (romacs-agent-test-with-store
      (let* ((id "8a716a0b-0000-4000-8000-000000000002")
             (make (symbol-function 'romacs-mcp-private-temporary)) (nested nil)
             (put (lambda (name n)
                    (should (equal (romacs-agent-store-queued-put id (romacs-agent-item name :position n :id name))
                                   '(ok t))))))
        (when existing (funcall put "zero" 0))
        (cl-letf (((symbol-function 'romacs-mcp-private-temporary)
                   (lambda (&rest args)
                     (unless nested (setq nested t) (funcall put "peer" 2))
                     (apply make args))))
          (funcall put "first" 1))
        (should (equal (mapcar #'car (romacs-agent-store-queued id))
                       (append (and existing '("zero")) '("first" "peer"))))))))

(ert-deftest romacs-agent-turns-queue-migration-keeps-a-peer-s-queue ()
  (romacs-agent-test-with-store
    (let* ((id "8a716a0b-0000-4000-8000-000000000004")
           (file (romacs-agent-store--queued-file id))
           (item (lambda (name n) (romacs-agent-item name :position n :id name))))
      (make-directory (file-name-directory file) t)
      (romacs-agent-store--queued-write-file file (list (funcall item "legacy" 1) (funcall item "peer" 2)))
      (should (equal (mapcar #'car (romacs-agent-store--queued-migrate id file (list (funcall item "legacy" 1))))
                     '("legacy" "peer")))
      (should (equal (mapcar #'car (romacs-agent-store-queued id)) '("legacy" "peer"))))))

(ert-deftest romacs-agent-turns-queue-clearing-no-queue-makes-none ()
  (romacs-agent-test-with-store
    (let ((id "8a716a0b-0000-4000-8000-000000000003"))
      (make-directory (romacs-agent--state-root) t)
      (should (equal (romacs-agent-store-queued-clear id) '(ok t)))
      (should (equal (romacs-agent-store-queued-delete id "gone") '(ok t)))
      (should-not (file-exists-p (file-name-directory (romacs-agent-store--queued-file id)))))))

(defmacro romacs-agent-turns-tests--stopping (key name &rest body)
  "Run BODY; the first temporary file it makes lets a turn run that stops
the child's watch KEY NAME."
  (declare (indent 2))
  `(let ((make (symbol-function 'romacs-mcp-private-temporary)) (stopped nil))
     (cl-letf (((symbol-function 'romacs-mcp-private-temporary)
                (lambda (&rest args)
                  (unless stopped
                    (setq stopped t)
                    (romacs-agent-watch-tests--watch "taskId" "child" ,key ,name "stop" t))
                  (apply make args))))
       ,@body)
     (should stopped)))

(ert-deftest romacs-agent-turns-watch-two-adds-at-once-keep-one ()
  (romacs-agent-watch-tests--with
    (let ((make (symbol-function 'romacs-mcp-private-temporary)) (nested nil)
          (add (lambda () (romacs-agent-watch--add child (list :unit "check.service" :invocation "one")))))
      (cl-letf (((symbol-function 'romacs-mcp-private-temporary)
                 (lambda (&rest args)
                   (unless nested (setq nested t) (funcall add))
                   (apply make args))))
        (funcall add))
      (should (= 1 (length (gethash "child" romacs-agent-watch--watches)))))))

(ert-deftest romacs-agent-turns-watch-a-task-stopped-while-adding-watches-nothing ()
  ;; Stopped during any of the calls that can wait, and resumed before it
  ;; ends or not: nothing is added, and the caller is told so.
  (dolist (resumed '(nil t))
    (dolist (case '((romacs-mcp-private-temporary unit) (romacs-mcp-private-temporary file) (romacs-mcp-private-temporary interval)
                    (romacs-agent-watch--file-version file)))
      (romacs-agent-watch-tests--with
        (with-temp-file (expand-file-name "notes" root) (insert "one\n"))
        (let* ((waits (car case)) (real (symbol-function waits)) (stopped nil))
          (cl-letf (((symbol-function waits)
                     (lambda (&rest args)
                       (unless stopped
                         (setq stopped t)
                         (setf (romacs-agent-cancelled child) t)
                         (romacs-agent-watch-stop child)
                         (when resumed (setf (romacs-agent-cancelled child) nil)))
                       (apply real args))))
            (pcase (cadr case)
              ('unit (setq caller "child")
                     (should-not (romacs-agent-watch--dev-check "check" nil "one")))
              ('file (should-error (romacs-agent-watch-tests--watch "taskId" "child" "file" "notes")
                                   :type 'user-error))
              ('interval (should-error (romacs-agent-watch-tests--watch
                                        "taskId" "child" "interval" "o" "everySeconds" 600 "prompt" "p")
                                       :type 'user-error))))
          (should stopped))
        (should-not (gethash "child" romacs-agent-watch--watches))
        (should-not (file-exists-p (romacs-agent-watch--file child)))
        (should (zerop (hash-table-count romacs-agent-watch--checking)))))))

(ert-deftest romacs-agent-turns-watch-a-stopped-task-s-unit-can-be-watched-once-resumed ()
  ;; Its registration is refused when systemd answers, and leaves no key.
  (romacs-agent-watch-tests--with
    (setf (romacs-agent-cancelled child) t)
    (should-error (romacs-agent-watch-tests--watch "taskId" "child" "unit" "check") :type 'user-error)
    (should (zerop (hash-table-count romacs-agent-watch--checking)))
    (setf (romacs-agent-cancelled child) nil)
    (romacs-agent-watch-tests--watch "taskId" "child" "unit" "check")
    (should (= 1 (length (gethash "child" romacs-agent-watch--watches))))))

(ert-deftest romacs-agent-turns-watch-a-replaced-watch-reports-nothing ()
  ;; Reading the ended unit's output lets a turn watch its next run.
  (romacs-agent-watch-tests--with
    (let ((old (list :unit "check.service" :invocation "one" :output "check.log")))
      (romacs-agent-watch--add child old)
      (cl-letf (((symbol-function 'romacs-agent-watch--tail)
                 (lambda (_)
                   (romacs-agent-watch--add child (list :unit "check.service" :invocation "two"))
                   "old")))
        (romacs-agent-watch--report "child" old))
      (should-not told)
      (should (equal (mapcar (lambda (w) (plist-get w :invocation)) (gethash "child" romacs-agent-watch--watches))
                     '("two"))))))

(ert-deftest romacs-agent-turns-watch-a-stop-during-a-tick-tells-nothing ()
  (dolist (ticks '(1 2))
    (romacs-agent-watch-tests--with
      (romacs-agent-watch-tests--watch "taskId" "child" "interval" "o" "everySeconds" 600 "prompt" "p" "maxTicks" ticks)
      (romacs-agent-watch-tests--watch "taskId" "child" "interval" "kept" "everySeconds" 3600 "prompt" "p")
      (romacs-agent-turns-tests--stopping "interval" "o" (romacs-agent-watch-tests--due "child"))
      (should-not told)
      (should (equal (mapcar (lambda (w) (plist-get w :interval)) (gethash "child" romacs-agent-watch--watches))
                     '("kept"))))))

(ert-deftest romacs-agent-turns-watch-a-stop-while-adding-installs-nothing ()
  (romacs-agent-watch-tests--with
    (let (complete)
      (cl-letf (((symbol-function 'romacs-agent-watch--output)
                 (lambda (_program _args then) (setq complete then))))
        (let ((reply (romacs-agent-watch--watch (romacs-mcp--object "taskId" "child" "unit" "check"))))
          (funcall complete "Id=check.service\nActiveState=active\n" 0)
          (romacs-agent-turns-tests--stopping "unit" "check"
            (should-error (funcall (nth 1 reply)) :type 'user-error))
          (should-not (gethash "child" romacs-agent-watch--watches))
          (should-not (file-exists-p (romacs-agent-watch--file child)))
          (should (zerop (hash-table-count romacs-agent-watch--checking))))))))

;; A stop made while the temporary file is made holds.
(ert-deftest romacs-agent-turns-watch-a-stop-during-a-tick-s-write-holds ()
  (romacs-agent-watch-tests--with
    (dolist (other '(nil t))
      (romacs-agent-watch-tests--watch "taskId" "child" "interval" "o" "everySeconds" 600 "prompt" "p")
      (when other
        (romacs-agent-watch-tests--watch "taskId" "child" "interval" "kept" "everySeconds" 600 "prompt" "p"))
      (let ((w (car (romacs-agent-watch-tests--intervals "child"))))
        (romacs-agent-turns-tests--stopping "interval" "o"
          (romacs-agent-watch--replace child w (plist-put (copy-sequence w) :next-at 1.0))))
      (should (equal (mapcar (lambda (w) (plist-get w :interval)) (gethash "child" romacs-agent-watch--watches))
                     (and other '("kept"))))
      (should (eq (file-exists-p (romacs-agent-watch--file child)) other)))))

(provide 'romacs-agent-turns-tests)
;;; romacs-agent-turns-tests.el ends here
