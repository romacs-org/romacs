;;; library-results-tests.el --- Highlighting and truncating Library results  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'library-query)
(require 'library-ui-results)

(ert-deftest library-results-spare-place ()
  "A missing place must not shorten the title, and a saved page must remain legible."
  (let* ((title "The anatomy of the kidney and its blood supply")
         (item (list :title title :type 'book :year 2024))
         (layout (library-ui-results--layout nil 100))
         (line (library-ui-results-line item layout))
         (placed (library-ui-results-line (append item '(:place ((page . 412)))) layout)))
    (should (string-search title line))
    (should (string-match-p "  p\\. 412   2024" placed))))

(ert-deftest library-results-picker-columns ()
  "A drawer must not cut a title just to leave room for unused tags."
  (let* ((library-ui-picking t)
         (title "Glomerular filtration in health and disease")
         (item (list :type 'paper :title title :tags '("kidney" "study") :year 2016))
         (line (library-ui-results-line item (library-ui-results--layout nil 84))))
    (should (string-search title line))
    (should (eq (get-text-property (string-search title line) 'face line) 'romacs-complete-name))
    (should (string-search "study" line))
    (should (<= (string-width line) 84))
    (let ((narrow (library-ui-results-line item (library-ui-results--layout nil 74))))
      (should (string-search title narrow))
      (should (string-search "kidney" narrow))
      (should-not (string-search "study" narrow)))))

(ert-deftest library-results-combining-mark-word-is-unknown-and-does-not-hang ()
  "A standalone combining mark folds to nothing and must not enter `:words'."
  (let* ((query (library-query-parse "book \u0301"))
         (words (plist-get query :words)))
    (should (equal words '("book")))
    (should (equal (plist-get query :unknown) '((5 . 6))))
    (let* ((layout (library-ui-results--layout words 80))
           (shown (library-ui-results--title "Book Title" 30 (plist-get layout :words))))
      (should (eq (get-text-property 0 'face shown) 'library-ui-match))
      (should (equal (library-ui-results--matches "Book Title" "") "Book Title")))))

(ert-deftest library-results-long-match-near-start-and-nfd-title-highlight ()
  "A long match near a truncated title's start and NFD titles highlight cleanly."
  (let* ((title "The Architecture of Open Source Applications Volume Two")
         (phrase (plist-get (library-ui-results--layout '("architecture of open source applications") 80) :words))
         (shown (library-ui-results--title title 35 phrase)))
    (should (<= (string-width shown) 35))
    (should (eq (get-text-property 4 'face shown) 'library-ui-match)))
  (let* ((narrow-re (plist-get (library-ui-results--layout '("klmnop") 40) :words))
         (narrow (library-ui-results--title "abcdefghij klmnopqrstuvwxyz" 14 narrow-re)))
    (should (<= (string-width narrow) 14)))
  (let* ((nfd (concat "Cafe" (string ?\u0301) ": A Guide"))
         (re (plist-get (library-ui-results--layout '("cafe" "guide") 80) :words))
         (shown (library-ui-results--title nfd 40 re)))
    (should (eq (get-text-property 0 'face shown) 'library-ui-match))
    (should (eq (get-text-property 4 'face shown) 'library-ui-match))
    (should (eq (get-text-property 9 'face shown) 'library-ui-match))))

(ert-deftest library-results-a-vanished-path-has-no-numbered-row ()
  "An item can disappear between counting paths and looking up the id."
  (let ((library-database (make-temp-file "library-results-")) (library--connection nil))
    (unwind-protect
        (let* ((id (library-add "demo:book" "Book" :type 'book))
               (nth (romacs-rows-source-nth (library-ui-results-source (library-query ""))))
               (item (symbol-function 'library-item)))
          (should (equal id (car (funcall nth nil 1))))
          (cl-letf (((symbol-function 'library-item)
                     (lambda (path)
                       (sqlite-execute (library--database) "DELETE FROM items WHERE path = ?" (list path))
                       (funcall item path))))
            (should-not (funcall nth nil 1))))
      (when library--connection (sqlite-close (cdr library--connection)))
      (delete-file library-database))))

(provide 'library-results-tests)
;;; library-results-tests.el ends here
