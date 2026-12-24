;;; library-rows.el --- scaling probe  -*- lexical-binding: t -*-

;; The keys of a search in a Library of N items (library.el): a word many
;; have, one none has, a common and a rare tag, a tag and type that nothing
;; has both of, a span of years, and the tags offered after `tag:'.  Each
;; reads the search, asks for its first page and makes its rows items, for a
;; budget of no time, so that a page is one stretch of the items in order.
;; An index leads to the rest, so a key costs the same in any Library; held
;; by its slope, instructions an item for all of them together.  Reading
;; every item once is some 1,500 instructions an item.
(scaling-probe library-rows :n 5000 :slope 20
  :setup (progn
           (require 'library)
           (setq library-database (make-temp-file "scaling-library-" nil ".sqlite"))
           (let ((entries nil) (source (list "Shelf" :type 'book)))
             (dotimes (i n)
               (push (library-scan-entry
                      (library-scan--row "/s/" (format "/s/%s/%s/%d-Common_Title_%06d--Ann_Smith.pdf"
                                                       (if (cl-evenp i) "Even" "Odd") (if (< i 40) "Rare" "Plain")
                                                       (+ 1950 (% i 70)) i))
                      source)
                     entries))
             ;; The disk is not what is measured.
             (sqlite-pragma (library--database) "synchronous = OFF")
             (with-sqlite-transaction (library--database)
               (dolist (batch (library-scan--batches entries)) (library--write-batch batch))))
           ;; No file, so that no worker is made to read one.
           (library-add "https://example.org/film" "A film" :type 'film)
           (let ((library--budget 0)) (scaling--library-keys)))
  :body (let ((library--budget 0)) (scaling--library-keys))
  :cleanup (progn (sqlite-close (cdr library--connection)) (delete-file library-database)))

(defun scaling--library-keys ()
  "Search as each key of a few searches does; how many rows each showed."
  (cons (length (nth 2 (library-query-complete "tag:" 4)))
        (mapcar (lambda (text)
                  (let ((page (romacs-rows-ask (library-rows (library-query text)) nil 'first 50 #'ignore)))
                    (length (mapcar #'library-row-item (plist-get page :rows)))))
                '("common" "zqzq" "type:book tag:even" "type:book tag:rare" "type:film tag:rare" "year:2010..2015"))))
