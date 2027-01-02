;;; documents-places-tests.el --- Saving while a document opens  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'bookmark)
(require 'register)
(require 'documents)
(require 'documents-places)
(require 'documents-test-fixture)

(defmacro documents-places-tests--opening (page top &rest body)
  "Run BODY while the view is opening at PAGE and TOP."
  (declare (indent 2))
  `(with-temp-buffer
     (let* ((dir (make-temp-file "document-place-" t))
            (documents-database (expand-file-name "documents.sqlite" dir))
            (documents-store--connection nil)
            (buffer-file-name (expand-file-name "book.pdf" dir))
            (documents--identity "book") (documents--title "Book")
            (documents--id 23) (documents--views nil) (documents--place-timer t))
       (unwind-protect
           (cl-letf (((symbol-function 'romacs-document--goto) #'ignore)
                     ((symbol-function 'romacs-surface-destroy) #'ignore)
                     ((symbol-function 'documents--paint-marks) #'ignore))
             (setq-local bookmark-make-record-function #'documents-bookmark-record)
             (when-let* ((start ,page)) (documents-goto-page start ,top))
             ,@body)
         (when documents-store--connection (sqlite-close (cdr documents-store--connection)))
         (delete-directory dir t)))))

(defun documents-places-tests--bookmark ()
  "The page and top saved for the Library."
  (let ((record (cdr (bookmark-make-record))))
    (cons (alist-get 'page record) (alist-get 'top record))))

(ert-deftest documents-places-keep-the-first-page-offset ()
  (documents-places-tests--opening 1 123
    (documents--ready 50)
    (documents--moved '(:page 1 :top 0 :goto 0))
    (should (equal '(1 . 123) (documents-places-tests--bookmark)))
    (should (equal '(:page 1 :top 123) (documents--desktop-data nil)))))

;; The Library asks for a record as soon as a book shows.  Its title is known
;; once all of it is laid out, which takes seconds for a long EPUB.
(ert-deftest documents-places-a-record-waits-for-no-title ()
  (documents-places-tests--opening 42 17
    (setq documents--title nil)
    (let ((waited nil))
      (cl-letf (((symbol-function 'documents-query) (lambda (&rest _) (setq waited t) nil)))
        (should (equal "book, p. 42" (car (documents-bookmark-record))))
        (should-not waited)))))

(ert-deftest documents-places-ready-resumes-history-alone ()
  (documents-places-tests--opening nil nil
    (documents-store-visit documents--identity buffer-file-name documents--title 42)
    (let ((register-alist nil))
      (documents-point-to-register ?q)
      (should-not (documents-register-page (get-register ?q))))
    (should-not (assq 'page (cdr (bookmark-make-record))))
    (should-not (documents--desktop-data nil))
    (documents--restore-place nil nil)
    (should-not documents--pending)
    (documents--ready 50)
    (documents--moved '(:page 1 :top 0 :goto 0))
    (should (equal '(42 . 0) (documents-places-tests--bookmark)))
    (should-not (member "book" (bookmark-prop-get (bookmark-make-record) 'defaults)))
    (documents--leave)
    (should (= 42 (documents-store-page documents--identity)))))

(ert-deftest documents-places-retry-after-a-failed-store-read ()
  (documents-places-tests--opening nil nil
    (documents-tests--pdf buffer-file-name)
    (let ((id (documents-store-identity buffer-file-name)))
      (documents-store-visit id buffer-file-name documents--title 42)
      (documents-store-add-note id 42 :note "Read again")
      (setq documents--identity nil documents--generation (documents--generation buffer-file-name nil))
      (cl-letf (((symbol-function 'documents-store-notes)
                 (lambda (_) (error "Database locked"))))
        (should-error (documents--ready 50)))
      (documents--leave)
      (should (= 42 (documents-store-page id)))
      (should (equal "Read again" (plist-get (car (documents-kept-notes)) :note)))
      (should (= 42 (documents-current-page))))))

(ert-deftest documents-places-a-retry-respects-a-scroll-after-a-locked-read ()
  (documents-places-tests--opening nil nil
    (documents-tests--pdf buffer-file-name)
    (let ((id (documents-store-identity buffer-file-name)))
      (documents-store-visit id buffer-file-name documents--title 2)
      (setq documents--identity nil documents--generation (documents--generation buffer-file-name nil))
      (cl-letf (((symbol-function 'documents-store-notes) (lambda (_) (error "Database locked"))))
        (should-error (documents--ready 3)))
      (documents--moved '(:page 3 :top 17))
      (documents-keep-note (documents-current-page) :note "here")
      (should (equal '(3 . 17) (documents--place)))
      (should (= 3 (plist-get (car (documents-kept-notes)) :page))))))

(ert-deftest documents-places-leave-before-the-jump-lands ()
  (documents-places-tests--opening 42 17
    (documents--ready 50)
    (documents--moved '(:page 1 :top 0 :goto 0))
    (documents--forget)
    (should (= 42 (documents-store-page "book")))))

(ert-deftest documents-places-accept-a-landing-on-another-page ()
  (documents-places-tests--opening 42 17
    (documents--ready 50)
    (documents--moved '(:page 1 :top 0 :goto 0))
    (documents--moved '(:page 1 :top 45 :goto 1))
    (should (equal '(1 . 45) (documents-places-tests--bookmark)))))

(ert-deftest documents-places-scroll-supersedes-a-jump ()
  (documents-places-tests--opening 42 17
    (documents--ready 50)
    (documents--moved '(:page 1 :top 0 :goto 0))
    (documents--moved '(:page 1 :top 45 :goto nil))
    (should (equal '(1 . 45) (documents-places-tests--bookmark)))))

(ert-deftest documents-places-only-the-latest-request-settles ()
  (documents-places-tests--opening 2 17
    (documents--ready 50)
    (documents-goto-page 99 80)
    (documents--moved '(:page 2 :top 17 :goto 1))
    (should (equal '(50 . 80) (documents-places-tests--bookmark)))
    (documents--moved '(:page 49 :top 100 :goto 2))
    (should (equal '(49 . 100) (documents-places-tests--bookmark)))))

(ert-deftest documents-places-a-requested-place-survives-a-lost-view ()
  (documents-places-tests--opening 42 17
    (documents--forget)
    (should (equal '(42 . 17) (documents--place)))
    (should-not documents-store--connection))
  (documents-places-tests--opening 42 17
    (documents--failed '(:error "Cannot open document"))
    (should (equal '(42 . 17) (documents--place)))
    (should-not documents--id)
    (should-error (bookmark-make-record) :type 'user-error)
    (should-not documents-store--connection)))

(ert-deftest documents-places-header-without-a-page ()
  (documents-places-tests--opening nil nil
    (should (string-search "book.pdf" (documents--header)))
    (dolist (failure '((:password t) (:error "Cannot open")))
      (documents--failed failure)
      (should (string-search documents--problem (documents--header))))))

(ert-deftest documents-places-wait-for-a-password ()
  "A document that needs one opens where it was to open, after a wrong one too."
  (documents-places-tests--opening 42 17
    (documents-tests--pdf buffer-file-name)
    (cl-letf (((symbol-function 'display-graphic-p) #'always)
              ((symbol-function 'romacs-document--create) (lambda (&rest _) 23))
              ((symbol-function 'romacs-document--background) #'ignore)
              ((symbol-function 'romacs-document--fit) #'ignore))
      (dotimes (_ 2)
        (documents--failed '(:password t))
        (should-error (bookmark-make-record) :type 'user-error)
        (documents-password "guess"))
      (documents--ready 50)
      (should (equal '(42 . 17) (documents-places-tests--bookmark))))))

(provide 'documents-places-tests)
;;; documents-places-tests.el ends here
