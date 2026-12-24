;;; gnosis-test-campaign-nodes.el --- Node ownership regressions -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Exercise confirmation, physical aliases, narrowed owners and exact selection.

;;; Code:

(require 'gnosis-test-node-selection)
(require 'gnosis-test-journal-index-alias)

(ert-deftest gnosis-test-campaign-nodes-delete-replacement ()
  "A confirmation never authorizes replacement bytes at the same pathname."
  (dolist (journal '(nil t))
    (dolist (replacement '(rename rewrite))
      (gnosis-test-node-selection--with-vault
        (let* ((file (if journal
                         (gnosis-test-journal-selection--file
                          "journal.org" "2001-02-03" "old")
                       (gnosis-test-node-selection--file "node.org" "old" "Old")))
               (table (if journal 'journal 'nodes))
               (rows (gnosis-select '* table))
               (bytes ":PROPERTIES:\n:ID: replacement\n:END:\n#+title: Replacement\n"))
          (when-let* ((buffer (get-file-buffer file))) (kill-buffer buffer))
          (cl-letf (((symbol-function 'y-or-n-p)
                     (lambda (&rest _)
                       (if (eq replacement 'rename)
                           (let ((other (concat file ".new")))
                             (with-temp-file other (insert bytes))
                             (rename-file other file t))
                         (with-temp-file file (insert bytes)))
                       t)))
            (should-error (gnosis-nodes-delete-file file) :type 'user-error))
          (should (equal rows (gnosis-select '* table)))
          (should (equal bytes (with-temp-buffer
                                 (insert-file-contents file) (buffer-string)))))))))

(ert-deftest gnosis-test-campaign-nodes-delete-missing-replacement ()
  "Index-only confirmation cannot unlink a file that appears during input."
  (dolist (journal '(nil t))
    (gnosis-test-node-selection--with-vault
      (let* ((file (if journal
                       (gnosis-test-journal-selection--file
                        "journal.org" "2001-02-03" "old")
                     (gnosis-test-node-selection--file "node.org" "old" "Old")))
             (table (if journal 'journal 'nodes))
             (rows (gnosis-select '* table))
             (bytes ":PROPERTIES:\n:ID: replacement\n:END:\n#+title: Replacement\n"))
        (when-let* ((buffer (get-file-buffer file))) (kill-buffer buffer))
        (delete-file file)
        (cl-letf (((symbol-function 'y-or-n-p)
                   (lambda (&rest _)
                     (with-temp-file file (insert bytes))
                     t)))
          (should-error (gnosis-nodes-delete-file file) :type 'user-error))
        (should (equal rows (gnosis-select '* table)))
        (should (equal bytes (with-temp-buffer
                              (insert-file-contents file) (buffer-string))))))))

(ert-deftest gnosis-test-campaign-nodes-delete-visit-replacement ()
  "File-visiting hooks cannot substitute an unconfirmed same-content file."
  (gnosis-test-node-selection--with-vault
    (let* ((file (gnosis-test-journal-selection--file
                  "journal.org" "2001-02-03" "old"))
           (rows (gnosis-select '* 'journal))
           (bytes (with-temp-buffer
                    (insert-file-contents file) (buffer-string)))
           (changed nil))
      (when-let* ((buffer (get-file-buffer file))) (kill-buffer buffer))
      (let ((find-file-hook
             (list (lambda ()
                     (when (equal buffer-file-name file)
                       (let ((other (concat file ".new")))
                         (with-temp-file other (insert bytes))
                         (rename-file other file t)
                         (setq changed t)))))))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
          (should-error (gnosis-nodes-delete-file file) :type 'user-error)))
      (should changed)
      (should (equal rows (gnosis-select '* 'journal)))
      (should (equal bytes (with-temp-buffer
                            (insert-file-contents file) (buffer-string)))))))

(ert-deftest gnosis-test-campaign-nodes-delete-controls ()
  "Unchanged confirmation deletes; decline and quit retain file and rows."
  (dolist (answer '(yes no quit))
    (gnosis-test-node-selection--with-vault
      (let* ((file (gnosis-test-node-selection--file "node.org" "old" "Old"))
             (rows (gnosis-select '* 'nodes)))
        (cl-letf (((symbol-function 'y-or-n-p)
                   (lambda (&rest _)
                     (if (eq answer 'quit) (signal 'quit nil) (eq answer 'yes)))))
          (if (eq answer 'quit)
              (should (eq 'quit (condition-case nil
                                   (gnosis-nodes-delete-file file)
                                 (quit 'quit))))
            (gnosis-nodes-delete-file file)))
        (if (eq answer 'yes)
            (progn (should-not (file-exists-p file))
                   (should-not (gnosis-select '* 'nodes)))
          (should (file-exists-p file))
          (should (equal rows (gnosis-select '* 'nodes))))))))

(ert-deftest gnosis-test-campaign-nodes-ambiguous-title ()
  "Raw duplicate titles cannot navigate, create or insert an arbitrary ID."
  (gnosis-test-node-selection--with-vault
    (gnosis-test-node-selection--file "one.org" "one" "Shared")
    (gnosis-test-node-selection--file "two.org" "two" "Shared")
    (with-temp-buffer
      (org-mode) (insert "Origin")
      (let ((gnosis-nodes-completing-read-func (lambda (&rest _) "Shared"))
            (origin (current-buffer)))
        (should-error (gnosis-nodes-find) :type 'user-error)
        (should (eq origin (current-buffer)))
        (should-error (gnosis-nodes-find "Shared") :type 'user-error)
        (should-error (gnosis-nodes-insert nil) :type 'user-error)
        (should (equal "Origin" (buffer-string)))
        (should (= 2 (length (gnosis-nodes--files))))))
    (dolist (id '("one" "two"))
      (let ((gnosis-nodes-completing-read-func
             (lambda (_prompt choices)
               (seq-find (lambda (label) (string-match-p (concat id ".org") label))
                         choices))))
        (gnosis-nodes-find)
        (should (equal id (org-id-get)))))))

(provide 'gnosis-test-campaign-nodes)
;;; gnosis-test-campaign-nodes.el ends here
