;;; romacs-thread-hints-tests.el --- Thread advice without agent tools -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:
(require 'ert)
(require 'romacs-lint-snippet)
(require 'romacs-dev-guide)

(defun romacs-thread-hints-tests--file (body)
  "Return trusted lint findings for a function with BODY."
  (let ((file (make-temp-file "thread-hints-" nil ".el"
                              (concat ";;; -*- lexical-binding: t -*-\n"
                                      "(defun trial--worker (job) " body ")\n"))))
    (unwind-protect (cdar (romacs-lint-files (list file)))
      (delete-file file))))

(ert-deftest romacs-thread-hints-tests-cold ()
  (dolist (name '("make-thread" "thread-join"))
    (let* ((body (format "(%s job)" name))
           (items (plist-get (romacs-lint-code body) :findings))
           (errors (romacs-thread-hints-tests--file body))
           (message (plist-get (aref items 0) :message)))
      (should (= (length items) 1))
      (should (equal (plist-get (aref items 0) :rule) "undefined"))
      (should (= (length errors) 1))
      (should (eq (cadar errors) 'error))
      (should-not (romacs-dev-guide-search-p name))
      (dolist (text (list message (nth 2 (car errors)) (romacs-dev-guide name)))
        (dolist (word (list name "VM2-THREAD1" "VM2-ISOLATE" "isolate-spawn"
                            "isolate-on-done" "isolate-await" "pure" "data" "main VM"))
          (should (string-search word text))))))
  (should (equal [] (plist-get (romacs-lint-code "(sleep-for 1) (accept-process-output)") :findings))))

(ert-deftest romacs-thread-hints-tests-guards ()
  (should (romacs-thread-hints-tests--file
           "(let ((main-thread job)) (when main-thread (make-thread #'ignore)))"))
  (should-not (romacs-thread-hints-tests--file "(if main-thread (current-thread) job)"))
  (dolist (name '("make-thread" "thread-join"))
    (let* ((guarded (format "(when (fboundp '%s) (%s job))" name name))
           (both (concat guarded (format " (%s job)" name))))
      (should (equal [] (plist-get (romacs-lint-code guarded) :findings)))
      (should-not (romacs-thread-hints-tests--file guarded))
      (should (= 1 (length (plist-get (romacs-lint-code both) :findings))))
      (should (= 1 (length (romacs-thread-hints-tests--file both)))))))

(ert-deftest romacs-thread-hints-tests-shadowing ()
  (should (equal [] (plist-get (romacs-lint-sources
                                '(("caller.el" . "(make-thread job)"))
                                '(("api.el" . "(defun make-thread (job) job)")))
                               :findings)))
  (should (equal [] (plist-get (romacs-lint-code
                                "(defun make-thread (f) f) (defun thread-join (job) job)
                                 (thread-join (make-thread #'ignore))")
                               :findings)))
  (should-not (romacs-thread-hints-tests--file
               "(cl-flet ((make-thread (f) f) (thread-join (x) x))
                  (thread-join (make-thread job)))")))

(ert-deftest romacs-thread-hints-tests-loaded ()
  (dolist (name '(make-thread thread-join))
    (cl-letf (((symbol-function name) #'identity))
      (let ((body (format "(when (fboundp '%s) (%s job))" name name)))
        (should (equal [] (plist-get (romacs-lint-code body) :findings)))
        (should-not (romacs-thread-hints-tests--file body))
        (should-not (string-search "VM2-THREAD1" (romacs-dev-guide (symbol-name name))))))))

(provide 'romacs-thread-hints-tests)
;;; romacs-thread-hints-tests.el ends here
