;;; gnosis-test-sources.el --- Shared Library citations  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Code:

(require 'ert)
(require 'gnosis-test-helpers)
(require 'gnosis-lecture)
(require 'gnosis-inbox)
(require 'gnosis-nodes)
(require 'gnosis-review)

(defmacro gnosis-test-sources--with-item (&rest body)
  "Use a catalogued book and an isolated Gnosis database for BODY."
  (declare (indent 0))
  `(gnosis-test-with-db
     (let* ((features (cons 'library features))
            (item '(:id "book" :path "/books/example.pdf" :title "Example")))
       (cl-letf (((symbol-function 'library-item)
                  (lambda (key) (and (member key '("book" "/books/example.pdf")) item)))
                 ((symbol-function 'library-id) (lambda (_path) "book")))
         ,@body))))

(ert-deftest gnosis-sources-survive-link-maintenance ()
  "Citations have no source note.  Cleaning broken links must keep both indexes."
  (gnosis-test-sources--with-item
    (let* ((gnosis-nodes-dir gnosis-dir)
           (file (expand-file-name "note.org" gnosis-dir))
           (link "[[library:book::page=4&slice=2][Example]]")
           (thema (gnosis-add-thema-fields "basic" "Q" nil '("A") link nil 0
                                           (gnosis-extract-id-links link)))
           (audit (gnosis--link-audit-new)))
      (should (equal (gnosis-extract-id-links link) '("book")))
      (with-temp-file file
        (insert ":PROPERTIES:\n:ID: note\n:END:\n#+title: Example note\n\n"
                "[[library:book]] " link))
      (gnosis-nodes-update-file file)
      (while (not (gnosis--link-audit-page gnosis-db audit)))
      (should (zerop (plist-get audit :count)))
      (should-not (gnosis--orphaned-links))
      (should-not (gnosis--node-links-missing-dest))
      (gnosis--insert-into 'thema-links `([,thema "missing"]))
      (cl-letf (((symbol-function 'y-or-n-p) #'always))
        (gnosis--links-maintain nil)
        (should (equal (gnosis-select 'dest 'thema-links nil t) '("book")))
        (gnosis--delete-stale-links (list (list thema "book")))
        (gnosis--links-maintain t))
      (let ((links (run-hook-with-args-until-success 'library-backlinks-functions "book")))
        (should (equal (plist-get links :nodes) '("note")))
        (should (equal (plist-get links :titles) '("Example note")))
        (should (equal (plist-get links :themata) (list thema)))))))

(ert-deftest gnosis-sources-cleanup-rechecks-item-after-confirmation ()
  "An item restored during confirmation must keep its backlink."
  (gnosis-test-sources--with-item
    (let ((book item))
      (gnosis-add-thema-fields "basic" "Q" nil '("A") "[[library:book]]" nil 0 '("book"))
      (setq item nil)
      (cl-letf (((symbol-function 'y-or-n-p)
                 (lambda (&rest _) (setq item book) t)))
        (should-error (gnosis-links-cleanup) :type 'user-error))
      (should (equal (gnosis-select 'dest 'thema-links nil t) '("book"))))))

(ert-deftest gnosis-sources-inbox-to-review ()
  "Approve a page once and follow it from review with the same fields."
  (gnosis-test-sources--with-item
    (let* ((entry (list :kind "lecture" :source "/books/example.pdf" :page 7
                    :thema (list "NEW" "basic" "Question" '("") '("Answer") "" '("t"))))
           (text (nth 5 (gnosis-inbox--effective-thema entry)))
           (other "[[library:book::page=2]]")
           (thema (gnosis-add-thema-fields "basic" "Question" nil '("Answer") text
                                           nil 0 (gnosis-extract-id-links text)))
           opened)
      (should (string-search "[[library:book::page=7]" text))
      (setf (nth 5 (plist-get entry :thema)) other)
      (should (equal other (nth 5 (gnosis-inbox--effective-thema entry))))
      (should (string-search "[[gnosis-lecture:"
                             (gnosis-lecture--source-citation "/other.pdf" 7)))
      (cl-letf (((symbol-function 'library-open)
                 (lambda (id fields then)
                   (setq opened (list id fields))
                   (run-at-time 0 nil then (current-buffer) nil))))
        (with-temp-buffer
          (gnosis-link-view--cleanup (gnosis-view-linked-node thema))))
      (should (equal opened '("book" "page=7"))))))

(provide 'gnosis-test-sources)
;;; gnosis-test-sources.el ends here
