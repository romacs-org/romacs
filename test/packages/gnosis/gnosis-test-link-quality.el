;;; gnosis-test-link-quality.el --- Link and tag preservation -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Public text mutations and bounded SQLite operations on disposable data.

;;; Code:

(require 'ert)
(require 'gnosis-test-draft-ownership)
(require 'gnosis-review)
(require 'gnosis-links)

(defun gnosis-test-link-quality--reopen ()
  "Reopen the current fixture's physical database."
  (gnosis-sqlite-close gnosis-db)
  (setq gnosis-db (gnosis-sqlite-open gnosis-test--db-file)))

(ert-deftest gnosis-test-link-quality-bulk-links-only-outside-text ()
  "Bulk linking changes the string outside links, and nothing else at all."
  (gnosis-test-with-db
    (let ((id 1))
      (gnosis-add-thema-fields "basic" "Neighbor" nil '("N") "Unchanged" '("other") 0 nil nil 99)
      (dolist (case
               (append
                ;; A literal string at every position around an existing link.
                (mapcar (lambda (token)
                          (cons token (list token " [[id:old][Keep]] " token
                                            " [[id:old][Keep]] " token)))
                        '("\\1" "\\alpha" "\\&" "tail\\" "dRuG"))
                ;; The string inside a link's target or description.
                (mapcar (lambda (link)
                          (list "Drug" (propertize link 'face 'bold 'help-echo "retained")
                                " " (propertize "dRuG" 'face 'italic)))
                        (list (org-link-make-string "id:old" "Drug [alpha] δ")
                              (org-link-make-string "id:old" "Drug\nβ")
                              (org-link-make-string "id:Drug")
                              (org-link-make-string "id:old" "Drug \\alpha")))
                ;; Code examples are ordinary outside text.
                '(("Drug" "#+begin_src text\n" "Drug" "\n#+end_src"))))
        (ert-info ((format "%S" case))
          (let* ((token (car case))
                 (text (apply #'concat (cdr case)))
                 (expected (mapconcat (lambda (part)
                                        (if (string-equal-ignore-case part token)
                                            (concat "[[id:target][" part "]]") part))
                                      (cdr case))))
            (gnosis-add-thema-fields "basic" text nil '("A") "P" '("tag") 0 '("old") nil id)
            (let ((before (gnosis-test-draft--rows)))
              (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
                (should (equal (gnosis-bulk-link-themata (list id 99) (downcase token) "target")
                               (list id)))
                (should (gnosis-utils-string-outside-links-p text (downcase token)))
                ;; What is now linked is no longer outside a link.
                (should-not (gnosis-utils-string-outside-links-p expected token))
                (should-not (gnosis-bulk-link-themata (list id 99) token "target")))
              (gnosis-test-link-quality--reopen)
              (should (equal-including-properties
                       (gnosis-get 'keimenon 'themata `(= id ,id)) expected))
              (should (equal (gnosis-select 'dest 'thema-links `(= source ,id) t)
                             '("old" "target")))
              ;; Undo the intended effects, then compare every stored row.
              (gnosis-update 'themata `(= keimenon ,text) `(= id ,id))
              (gnosis-sqlite-execute gnosis-db "DELETE FROM thema_links WHERE dest = ?" '("target"))
              (should (equal before (gnosis-test-draft--rows))))
            (cl-incf id)))))))

(ert-deftest gnosis-test-link-quality-tags-unique-across-batches ()
  "A tag shared by themata of different query batches is offered once."
  (gnosis-test-with-db
    (dolist (id '(1 2 3 4))
      (gnosis-add-thema-fields "basic" "Q" nil '("A") "P"
                               (list (if (= id 4) "other" "shared_α")) 0 nil nil id))
    (let ((gnosis-sqlite--max-vars 2) (gnosis-new-themata-limit nil) candidates)
      (dolist (case '((nil nil) ([] nil) ((1 2) ("shared_α")) ([1 2] ("shared_α"))
                      ((1 2 3 4 1) ("shared_α" "other")) ([1 2 3 4 1] ("shared_α" "other"))))
        (ert-info ((format "%S" case))
          (should (equal (gnosis-get-tags-for-ids (car case)) (cadr case)))))
      (cl-letf (((symbol-function 'completing-read-multiple)
                 (lambda (_prompt values &rest _) (setq candidates values) nil)))
        (gnosis-review--read-selection 'due-tags))
      (should (equal (sort candidates #'string<)
                     '("+other" "+shared_α" "-other" "-shared_α"))))))

(ert-deftest gnosis-test-link-quality-tags-collect-themata ()
  "Collecting by tag keeps the order asked for; filtering removes duplicates."
  (gnosis-test-with-db
    (gnosis-add-thema-fields "basic" "One" nil '("A") "P" '("a" "α") 0 nil nil 1)
    (gnosis-add-thema-fields "basic" "Two" nil '("A") "P" '("b" "a") 0 nil nil 2)
    (gnosis-add-thema-fields "basic" "Three" nil '("A") "P" '("b") 0 nil nil 3)
    (dolist (case '((nil (99 98) (99 98)) (("b" "a") (99 99 98) (99 99 98 2 3 1 2))
                    (("a" "a" "b") nil (1 2 1 2 2 3)) (("α" "missing") nil (1))))
      (ert-info ((format "%S" case))
        (let ((ids (copy-sequence (nth 1 case))))
          (should (equal (gnosis-collect-tag-thema-ids (car case) ids) (nth 2 case)))
          (should (equal ids (nth 1 case))))))
    (should (equal (gnosis-filter-by-tags '("a" "b") '("α")) '(2 3)))
    (should (equal (gnosis-filter-by-tags nil '("a")) '(3)))
    ;; A failed query is no empty answer: it would let excluded themata through.
    (let ((query (symbol-function 'gnosis-get-tag-themata)))
      (cl-letf (((symbol-function 'gnosis-get-tag-themata)
                 (lambda (tag)
                   (if (equal tag "broken") (error "Injected query failure")
                     (funcall query tag)))))
        (dolist (call '((gnosis-collect-tag-thema-ids ("a" "broken" "b"))
                        (gnosis-filter-by-tags ("a" "broken" "b") nil)
                        (gnosis-filter-by-tags ("a") ("α" "broken" "b"))))
          (ert-info ((format "%S" call))
            (should (equal '(error "Injected query failure")
                           (should-error (apply call))))))))))

(provide 'gnosis-test-link-quality)
;;; gnosis-test-link-quality.el ends here
