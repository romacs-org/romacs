;;; romacs-agent-task-pages-tests.el --- Task continuations -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'romacs-agent-task-read-tests)

(ert-deftest romacs-agent-task-pages-moving-log ()
  (romacs-agent-task-read-tests--claude-session session '("c1a0de00-0000-4000-8000-000000000001")
    (let ((romacs-agent-history-view-bytes 65536) (n 0))
      (cl-labels ((append-turns (k)
                    (dotimes (_ k)
                      (cl-incf n)
                      (write-region
                       (romacs-agent-task-read-tests--claude-turn
                        (format "P%d" n) (format "u%d" n) (format "tool-%d" n) (make-string 1500 ?x))
                       nil log t 'silent)))
                  (page (&rest args)
                    (apply #'romacs-agent-task-read-tests--read session "limit" 2 args)))
        (append-turns 20)
        (let ((first (page)))
          (should (eq :false (gethash "historyCut" first)))
          (dolist (old (list first nil))
            (let* ((cursor (or old (page))) (end n))
              (append-turns (if old 12 3))
              (let ((new (page "afterItemId" (gethash "nextItemId" cursor)))
                    (older (page "beforeItemId" (gethash "earlierItemId" cursor))))
                (should (eq t (gethash "historyCut" new)))
                (should (equal (format "P%d" (1+ end)) (gethash "text" (aref (gethash "items" new) 0))))
                (should (equal (format "P%d" (1- end)) (gethash "text" (aref (gethash "items" older) 0)))))))
          (append-turns 40)
          (should-error (page "afterItemId" (gethash "nextItemId" first)) :type 'user-error))))))

(provide 'romacs-agent-task-pages-tests)
