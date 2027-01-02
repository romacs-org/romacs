;;; documents-reader-tests.el --- One edition per read  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'documents-test-fixture)
(require 'romacs-agent-test-state)
(require 'romacs-agent-documents)

(ert-deftest documents-edition-digest-preserves-the-store-at-both-boundaries ()
  (documents-tests--with-pdf file
    (let ((size (file-attribute-size (file-attributes file))))
      (dolist (length '(65535 65536 65537 98304 131071 131072 131073 262145))
        (documents-tests--write file (documents-tests--objects) (make-string (- length size) 32))
        (should (= length (file-attribute-size (file-attributes file))))
        (let ((opened (romacs-document-query file nil '(edition))))
          (should (equal (documents-store-identity file) (plist-get opened :identity)))
          (romacs-document-release (plist-get opened :edition)))))))

(ert-deftest documents-reader-identity-reads-only-the-ends ()
  (skip-unless (executable-find "truncate"))
  (documents-tests--with-pdf file
    ;; Keep the trailer at the end so MuPDF needn't repair a 300 MiB PDF.
    (with-temp-buffer
      (insert-file-contents-literally file)
      (should (= 0 (call-process "truncate" nil nil nil "-s" "300M" file)))
      (search-forward "startxref")
      (write-region (match-beginning 0) (point-max) file t 'silent))
    (let* ((start (float-time))
           (identity (documents-store-identity file)))
      (documents-call-with-reader
       file (lambda (reader)
              (delete-file file)
              (should (equal identity (documents-reader-identity reader)))))
      (should (< (- (float-time) start) 5)))))

(defun documents-tests--epub (file)
  "Write a two-chapter EPUB to FILE."
  (let ((script "import sys, zipfile
with zipfile.ZipFile(sys.argv[1], 'w') as z:
    z.writestr('mimetype', 'application/epub+zip')
    z.writestr('META-INF/container.xml', '''<container xmlns='urn:oasis:names:tc:opendocument:xmlns:container'>
      <rootfiles><rootfile full-path='book.opf' media-type='application/oebps-package+xml'/></rootfiles></container>''')
    z.writestr('book.opf', '''<package xmlns='http://www.idpf.org/2007/opf' version='2.0'>
      <manifest><item id='a' href='a.xhtml' media-type='application/xhtml+xml'/>
      <item id='b' href='b.xhtml' media-type='application/xhtml+xml'/></manifest>
      <spine><itemref idref='a'/><itemref idref='b'/></spine></package>''')
    for page in ['a', 'b']:
        z.writestr(page+'.xhtml', f'''<html xmlns='http://www.w3.org/1999/xhtml'>
          <body><p>Chapter {page}</p></body></html>''')"))
    (should (zerop (call-process "python3" nil nil nil "-c" script file)))))

(ert-deftest documents-an-unseen-page-survives-renaming-the-open-file ()
  (documents-tests--with-pdf file
    (let ((book (expand-file-name "book.epub" directory)))
      (documents-tests--epub book)
      ;; A padded PDF opens without a private clone, even on a cloning volume.
      (write-region (make-string 4097 32) nil file t 'silent)
      (dolist (path (list file book))
        (dolist (action '(chmod move replace))
          (let ((other (concat path ".other")))
            (documents-call-with-reader
             path
             (lambda (reader)
               (should-not (plist-get (documents-reader-generation reader) :private))
               (pcase action
                 ('chmod (set-file-modes path (logxor (file-modes path) #o100)))
                 ('move (rename-file path other))
                 ('replace (copy-file path other) (rename-file (documents-tests--pdf (concat path ".new") t) path t)))
               (should (string-search (if (equal path book) "Chapter b" "Second")
                                      (documents-query-file reader '(text 2))))))
            (when (file-exists-p other) (rename-file other path t))))))))

(ert-deftest documents-public-reader-rejects-a-rebuild-during-its-query ()
  (documents-tests--with-pdf file
    (write-region (make-string 4097 32) nil file t 'silent)
    (documents-call-with-reader
     file
     (lambda (reader)
       (let ((query (symbol-function 'romacs-document-query)))
         (should (string-search "First page" (documents-query-file reader '(text 1))))
         (cl-letf (((symbol-function 'romacs-document-query)
                    (lambda (&rest args)
                      (prog1 (apply query args) (documents-tests--pdf file t)))))
           (should-error (documents-query-file reader '(text 2)) :type 'document-error)))))))

(ert-deftest documents-agent-never-paints-a-hit-after-a-replacement ()
  (documents-tests--with-pdf file
    (let ((buffer (find-file-noselect file))
          (query (symbol-function 'romacs-agent-documents--query)) painted)
      (unwind-protect
          (with-current-buffer buffer
            ;; SMELL(test-stub): Deliver a replacement between the real search result and painting its hits.
            (cl-letf (((symbol-function 'romacs-agent-documents--query)
                       (lambda (source request)
                         (prog1 (funcall query source request)
                           (setq documents--generation (documents--generation file nil)))))
                      ((symbol-function 'documents-mark) (lambda (hits) (setq painted hits))))
              (should-error (romacs-agent-documents--point-at (documents-reader file) 2 "kidney")
                            :type 'document-error)
              (should-not painted)))
        (kill-buffer buffer)))))

(ert-deftest documents-agent-view-reads-text-only-from-the-edition-it-described ()
  (documents-tests--with-pdf file
    (let ((buffer (find-file-noselect file)) (state (symbol-function 'romacs-agent-documents--state)))
      (unwind-protect
          (save-window-excursion
            (switch-to-buffer buffer)
            ;; SMELL(test-stub): Replace the edition after the real state call and before the text read.
            (cl-letf (((symbol-function 'romacs-agent-documents--state)
                       (lambda (&rest args)
                         (prog1 (apply state args)
                           (with-current-buffer buffer
                             (setq documents--generation (documents--generation file nil)))))))
              (should-error (romacs-agent-documents--view nil) :type 'document-error)))
        (kill-buffer buffer)))))

(defun documents-tests--await-release (file)
  "Allow a worker checking idle files to finish releasing FILE."
  (when file
    (let ((deadline (+ (float-time) 0.5)))
      (while (and (file-exists-p file) (< (float-time) deadline))
        (sleep-for 0.005)))
    (should-not (file-exists-p file))))

(ert-deftest documents-agent-search-releases-each-edition-before-gc ()
  (documents-tests--with-pdf file
    (let ((args (make-hash-table :test 'equal))
          (query (symbol-function 'romacs-document-query))
          (gc-cons-threshold most-positive-fixnum)
          copies answer)
      (puthash "text" "kidney" args)
      (dotimes (i 12)
        (let ((path (expand-file-name (format "%d.pdf" i) directory)))
          (copy-file file path)
          (puthash "file" path args)
          (cl-letf (((symbol-function 'romacs-document-query)
                     (lambda (source password request)
                       (let ((value (funcall query source password request)))
                         (when (eq (car request) 'edition) (setq answer value))
                         value))))
            (should (= 1 (length (gethash "hits" (romacs-agent-documents--search args))))))
          (should-error (funcall query (plist-get answer :edition) nil '(info)) :type 'document-error)
          (when (plist-get answer :private) (push (plist-get answer :file) copies))
          (documents-tests--await-release (nth 8 copies))
          (should (<= (cl-count-if #'file-exists-p copies) 8)))))))

(ert-deftest documents-opening-reader-releases-an-answer-overtaken-by-reopen ()
  (documents-tests--with-pdf file
    (with-temp-buffer
      (setq buffer-file-name file)
      (documents--open)
      (let ((reader (documents-reader nil (current-buffer)))
            (query (symbol-function 'romacs-document-query)) answer)
        (cl-letf (((symbol-function 'romacs-document-query)
                   (lambda (&rest args)
                     (prog1 (setq answer (apply query args)) (documents--open)))))
          (should-error (documents-reader-identity reader) :type 'document-error))
        (should-error (funcall query (plist-get answer :edition) nil '(info)) :type 'document-error)))))

(ert-deftest documents-quit-as-the-snapshot-returns-releases-it ()
  (documents-tests--with-pdf file
    (let ((query (symbol-function 'romacs-document-query)) answer)
      (cl-letf (((symbol-function 'romacs-document-query)
                 (lambda (&rest args)
                   (setq answer (apply query args))
                   (signal 'quit nil))))
        (condition-case nil (documents-make-generation file) (quit nil)))
      (should (plist-get answer :private))
      (should-error (funcall query (plist-get answer :edition) nil '(info)) :type 'document-error)
      (documents-tests--await-release (plist-get answer :file)))))

(ert-deftest documents-note-views-in-distinct-databases-are-independent ()
  (documents-tests--with-pdf file
    (let ((id (documents-store-identity file)))
      (documents-store-know id file "Test")
      (documents-store-add-note id 2 :note "local")
      (let ((local (documents--read-notes id))
            (documents-database (expand-file-name "other.sqlite" directory)))
        (should-not (cdr (documents--read-notes id)))
        (should (equal "local" (plist-get (cadr local) :note)))))))

(ert-deftest documents-legacy-adoption-checks-the-edition-after-reading ()
  (documents-tests--with-pdf file
    (write-region (make-string 4097 32) nil file t 'silent)
    (let ((link (expand-file-name "link.pdf" directory)))
      (make-symbolic-link file link)
      (with-temp-buffer
        (setq buffer-file-name link documents--generation (documents--generation link nil))
        (let* ((digest (symbol-function 'documents-store--digest))
               (old (funcall digest file (file-attribute-size (file-attributes link)))))
          (documents-store-visit old link "Before" 2)
          (unwind-protect
              ;; SMELL(test-stub): Rewrite the file between the real legacy digest read and the move.
              (cl-letf (((symbol-function 'documents-store--digest)
                         (lambda (&rest args) (prog1 (apply digest args) (documents-tests--pdf file t)))))
                (should-error (documents--store-id) :type 'document-error)
                (should (= 2 (documents-store-page old))))
            (documents--drop documents--generation)))))))

;;; documents-reader-tests.el ends here
