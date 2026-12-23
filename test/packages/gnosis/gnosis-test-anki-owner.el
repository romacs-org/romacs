;;; gnosis-test-anki-owner.el --- Import destination tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:

;; Exercise public import prompts against real source and destination databases.

;;; Code:

(require 'ert)
(require 'gnosis-test-anki)

(defmacro gnosis-test-anki-owner--with-databases (&rest body)
  "Run BODY with two disposable destinations and a one-note Anki source."
  (declare (indent 0) (debug t))
  `(let* ((root (make-temp-file "gnosis-anki-owner-" t))
          (gnosis-testing t)
          (gnosis-vc-auto-push nil)
          (gnosis-dir (expand-file-name "a" root))
          (a (gnosis-db--open gnosis-dir))
          (b (gnosis-db--open (expand-file-name "b" root)))
          (gnosis-db a)
          (source (expand-file-name "collection.anki2" root))
          (source-db (sqlite-open source)))
     (unwind-protect
         (progn
           (gnosis-test-anki--create-schema source-db)
           (gnosis-test-anki--insert-notetype source-db 1 "Basic" 'basic)
           (gnosis-test-anki--insert-note
            source-db 1 1 (concat "Question" (string 31) "Answer") " test ")
           (sqlite-close source-db)
           ,@body)
       (ignore-errors (sqlite-close source-db))
       (sqlite-close a)
       (sqlite-close b)
       (delete-directory root t))))

(ert-deftest gnosis-test-anki-owner-prompt-replacement ()
  "Replacement during any public prompt refuses without importing."
  (dolist (phase '(filename tag suspend))
    (gnosis-test-anki-owner--with-databases
      (cl-letf (((symbol-function 'read-file-name)
                 (lambda (&rest _)
                   (when (eq phase 'filename) (setq gnosis-db b)) source))
		((symbol-function 'read-string)
                 (lambda (&rest _)
                   (when (eq phase 'tag) (setq gnosis-db b)) ""))
		((symbol-function 'y-or-n-p)
                 (lambda (&rest _)
                   (when (eq phase 'suspend) (setq gnosis-db b)) nil))
		((symbol-function 'run-with-timer) (lambda (&rest _) nil)))
	(should-error (call-interactively #'gnosis-import-anki) :type 'user-error))
      (should (equal (sqlite-select a "SELECT count(*) FROM themata") '((0))))
      (should (equal (sqlite-select b "SELECT count(*) FROM themata") '((0)))))))

(provide 'gnosis-test-anki-owner)
;;; gnosis-test-anki-owner.el ends here
