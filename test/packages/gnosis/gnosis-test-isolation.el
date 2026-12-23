;;; gnosis-test-isolation.el --- Test isolation for Gnosis  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Prove that test fixtures cannot mutate the user's Gnosis directory or Git
;; repository.

;;; Code:

(require 'ert)
(require 'gnosis-anki)
(require 'gnosis-review)
(require 'gnosis-test-helpers)

(ert-deftest gnosis-test-with-db-isolates-filesystem-and-vc ()
  "Keep database, filesystem, and version-control effects inside the fixture."
  (let ((user-dir gnosis-dir)
        fixture-dir
        vc-called)
    (gnosis-test-with-db
      (setq fixture-dir gnosis-dir)
      (cl-letf (((symbol-function 'gnosis--ensure-git-repo)
                 (lambda () (setq vc-called t)))
                ((symbol-function 'gnosis--git-chain)
                 (lambda (&rest _) (setq vc-called t))))
        (gnosis-anki--commit-import 1 "fixture.db")
        (should gnosis-testing)
        (should-not (equal gnosis-dir user-dir))
        (should (file-in-directory-p gnosis-test--db-file gnosis-dir))
        (should-not vc-called)))
    (should-not (file-exists-p fixture-dir))))

(ert-deftest gnosis-test-with-db-isolates-nested-writes-and-errors ()
  "Keep rows, version, connection settings and caches private to each case."
  (gnosis-test-with-db
    (gnosis-test--add-basic-thema "Question" "Answer" nil nil 5)
    (gnosis--db-set-version 1)
    (setq gnosis--id-cache (make-hash-table))
    (puthash "outer" t gnosis-db--failed-integrity)
    (let ((outer gnosis-test--db-file) inner)
      (gnosis-test-with-db
        (setq inner gnosis-dir)
        (should-not (equal gnosis-test--db-file outer))
        (should-not gnosis--id-cache)
        (should-not (gethash "outer" gnosis-db--failed-integrity))
        (should (= gnosis-db-version (gnosis--db-version)))
        (should (equal '((1)) (sqlite-select gnosis-db "PRAGMA foreign_keys")))
        (should-not (sqlite-select gnosis-db "SELECT id FROM themata"))
        (should (gnosis-db-verify)))
      (should-not (file-exists-p inner))
      (should-error
       (gnosis-test-with-db
         (setq inner gnosis-dir)
         (gnosis--db-set-version 2)
         (user-error "Abort fixture"))
       :type 'user-error)
      (should-not (file-exists-p inner)))
    (should (= 1 (gnosis--db-version)))
    (should (equal '((5)) (sqlite-select gnosis-db "SELECT id FROM themata"))))
  (gnosis-test-with-db
    (should (= gnosis-db-version (gnosis--db-version)))
    (should-not (sqlite-select gnosis-db "SELECT id FROM themata"))))

(ert-deftest gnosis-test-with-db-reuses-image-only-in-batch ()
  "Warm the image, then check that interactive setup bypasses it."
  (let ((noninteractive t)
        (init (symbol-function 'gnosis-db-init))
        (calls 0))
    (gnosis-test-with-db
      (should (= gnosis-db-version (gnosis--db-version))))
    (cl-letf (((symbol-function 'gnosis-db-init)
               (lambda ()
                 (cl-incf calls)
                 (funcall init))))
      (cl-flet ((check-fixture (expected-calls)
                  (gnosis-test-with-db
                    (should (= gnosis-db-version (gnosis--db-version)))
                    (should (= calls expected-calls)))))
        (check-fixture 0)
        (let ((noninteractive nil))
          (check-fixture 1))
        (check-fixture 1)))))

(ert-deftest gnosis-test-with-db-respects-bound-version ()
  (gnosis-test-with-db
    (should (= gnosis-db-version (gnosis--db-version))))
  (let ((gnosis-db-version (1+ gnosis-db-version)))
    (gnosis-test-with-db
      (should (= gnosis-db-version (gnosis--db-version)))))
  (gnosis-test-with-db
    (should (= gnosis-db-version (gnosis--db-version)))))

(ert-deftest gnosis-test-review-commit-skips-vc-when-testing ()
  "Keep review commits free of version-control effects while testing."
  (let (vc-calls)
    (cl-letf (((symbol-function 'gnosis--ensure-git-repo)
               (lambda () (push 'ensure vc-calls)))
              ((symbol-function 'gnosis--git-chain)
               (lambda (&rest _) (push 'chain vc-calls))))
      (let ((gnosis-testing t))
        (gnosis-review-commit 1))
      (should-not vc-calls))))

(provide 'gnosis-test-isolation)
;;; gnosis-test-isolation.el ends here
