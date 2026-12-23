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

(defun romacs-agent-task-pages-tests--wire (value)
  (should (cdr (romacs-mcp--wire (romacs-agent-rpc-result 1 (romacs-mcp--result value nil t)) t)))
  value)

(ert-deftest romacs-agent-task-pages-wide-items ()
  (let ((items (romacs-agent-task-read-tests--items 100)))
    (dolist (item items) (plist-put item :text (make-string 4000 ?界)))
    (cl-labels ((page (&rest args)
                  (romacs-agent-task-pages-tests--wire
                   (apply #'romacs-agent-task-read-tests--page items "limit" 100 args))))
      (let* ((latest (page)) (older (page "beforeItemId" (gethash "earlierItemId" latest)))
             (first (page "after" -1)) (next (page "afterItemId" (gethash "nextItemId" first))))
        (should (= (gethash "nextPosition" latest) 99))
        (should (= (gethash "earlierPosition" latest) (1+ (gethash "nextPosition" older))))
        (should (= (gethash "earlierPosition" next) (1+ (gethash "nextPosition" first)))))
      (plist-put (car items) :text (make-string 20000 1))
      (let* ((item (aref (gethash "items" (page "after" -1 "maxCharsPerItem" 20000)) 0)))
        (should (= (gethash "nextTextOffset" item) (length (gethash "text" item))))))))

(ert-deftest romacs-agent-task-pages-list ()
  (romacs-agent-task-read-tests--with
    (dotimes (i 200)
      (setf (romacs-agent-reply
             (romacs-agent-task-read-tests--session
              (format "7a5c0000-0000-4000-8000-%012d" i) :options (list :parent romacs-agent-task-read-tests--lead)))
            (make-string 500 ?界)))
    (let ((offset 0))
      (while (integerp offset)
        (let ((page (romacs-agent-task-pages-tests--wire
                     (romacs-agent-task-read-tests--call "romacs_task_list" "limit" 200 "offset" offset))))
          (should (> (length (gethash "tasks" page)) 0))
          (cl-incf offset (length (gethash "tasks" page)))
          (should (equal (gethash "nextOffset" page) (if (= offset 200) :null offset)))
          (setq offset (gethash "nextOffset" page)))))))

(ert-deftest romacs-agent-task-pages-status ()
  (romacs-agent-task-read-tests--with
    (let* ((id "7a5c0000-0000-4000-8000-0000000000bb")
           (session (romacs-agent-task-read-tests--session id :options '(:wake none)))
           (reply (make-string 140000 ?\")) (offset 0) pieces)
      (setf (romacs-agent-reply session) reply)
      (cl-labels ((status (&rest args)
                    (romacs-agent-task-pages-tests--wire
                     (apply #'romacs-agent-task-read-tests--call "romacs_task_status" "taskId" id args))))
        (let ((brief (status "result" :false)))
          (should-not (gethash "result" brief))
          (should (= (length reply) (gethash "resultChars" brief))))
        (while (integerp offset)
          (let ((page (if (zerop offset) (status) (status "resultOffset" offset))))
            (push (gethash "result" page) pieces)
            (setq offset (gethash "nextResultOffset" page))))
        (should (equal reply (apply #'concat (nreverse pieces))))))))

(provide 'romacs-agent-task-pages-tests)
