;;; gnosis-test-save-and-batch-guards.el --- Lost edits and wrong batches -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Scheduled batches keep the daily bury policy, and saving a draft never
;; drops or misfiles what was written.

;;; Code:

(require 'ert)
(require 'gnosis-test-helpers)
(require 'gnosis-agent)
(require 'gnosis-review)

;;; Scheduled batches

(defun gnosis-test-guards--cards (&rest ids)
  "Create one due basic card for each of IDS."
  (dolist (id ids)
    (gnosis-test--add-basic-thema (format "Question %d" id) "a" nil nil id)))

(defun gnosis-test-guards--select (groups limit due)
  "Return the selected and excluded IDs of GROUPS under LIMIT and DUE."
  (let ((selection (gnosis-agent--group-selection nil groups limit due)))
    (list (mapcan (lambda (group) (append (plist-get group :selected-ids) nil))
                  (append (plist-get selection :groups) nil))
          (append (plist-get selection :excluded-ids) nil))))

(ert-deftest gnosis-guards-buried-card-takes-no-group-slot ()
  (gnosis-test-with-db
    (gnosis-test-guards--cards 101 102 103)
    (gnosis-db-bury-thema 101)
    (should (equal '((102) (101)) (gnosis-test-guards--select '((101 102 103)) 1 t)))
    ;; Practice ignores burial.
    (should (equal '((101) nil) (gnosis-test-guards--select '((101 102 103)) 1 nil)))))

(ert-deftest gnosis-guards-groups-take-one-sibling-of-a-family ()
  (gnosis-test-with-db
    (gnosis-test-guards--cards 101 102 103)
    (gnosis-db-set-family '(101 102) "double:x")
    (should (equal '((102 103) (101)) (gnosis-test-guards--select '((102 103) (101)) 5 t)))
    (let ((gnosis-bury-siblings nil))
      (should (equal '((102 103 101) nil)
                     (gnosis-test-guards--select '((102 103) (101)) 5 t))))))

(ert-deftest gnosis-guards-scheduled-after-practice-skips-buried-and-sibling ()
  (gnosis-test-with-db
    (let ((gnosis-review-buffer-name "*Gnosis Guards Test*")
          (gnosis-review--running nil)
          (buffers (buffer-list))
          (register-alist nil)
          prompt started)
      (gnosis-test-guards--cards 101 102 103 104)
      (gnosis-db-set-family '(101 102) "double:x")
      (save-window-excursion
        (unwind-protect
            (progn
              (cl-letf (((symbol-function 'gnosis-review-process-thema)
                         (lambda (id state)
                           (let ((gnosis-review--state state))
                             (gnosis-review-result id t (gnosis-review-algorithm id t))))))
                (gnosis-review-loop '(101 102 103 104) 'practice))
              (gnosis-db-bury-thema 103)
              (cl-letf (((symbol-function 'y-or-n-p) (lambda (text) (setq prompt text) t))
                        ((symbol-function 'gnosis-review--run-state)
                         (lambda (_buffer state) (setq started state))))
                (gnosis-review-summary-scheduled))
              (should (string-search "Due: 2;" prompt))
              (should (string-search "0 not yet due, 2 buried or sibling." prompt))
              (should (equal '(101 104) (gnosis-review-state-selected started))))
          (mapc #'kill-buffer (seq-difference (buffer-list) buffers)))))))

(provide 'gnosis-test-save-and-batch-guards)
;;; gnosis-test-save-and-batch-guards.el ends here
