;;; gnosis-test-library-catalog.el --- Library catalog as Gnosis nodes  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Adding, listing, editing, relocating and opening library sources, each
;; an ordinary Gnosis node in a temporary vault.

;;; Code:

(require 'ert)
(require 'gnosis-test-helpers)
(require 'gnosis-nodes)
(require 'gnosis-journal)
(require 'gnosis-library)

(defmacro gnosis-test-library--with-vault (&rest body)
  "Run BODY in a fresh vault, with a directory of documents DOCS."
  (declare (indent 0) (debug t))
  `(gnosis-test-with-db
     (let* ((gnosis-nodes-dir (expand-file-name "nodes/" gnosis-dir))
            (gnosis-journal-dir (expand-file-name "journal/" gnosis-nodes-dir))
            (gnosis-journal-file nil)
            (org-id-track-globally nil)
            (make-backup-files nil)
            (create-lockfiles nil)
            (docs (expand-file-name "docs/" gnosis-dir)))
       (make-directory docs t)
       (make-directory gnosis-journal-dir t)
       (unwind-protect
           (save-window-excursion ,@body)
         (dolist (buffer (buffer-list))
           (with-current-buffer buffer
             (when (and buffer-file-name
                        (file-in-directory-p buffer-file-name gnosis-dir))
               (set-buffer-modified-p nil)
               (let ((kill-buffer-query-functions nil))
                 (kill-buffer buffer)))))))))

(defun gnosis-test-library--doc (docs name)
  "Create document NAME in DOCS and return its absolute path."
  (let ((file (expand-file-name name docs)))
    (make-directory (file-name-directory file) t)
    (with-temp-file file (insert "document " name "\n"))
    file))

(defun gnosis-test-library--text (file)
  "Return FILE's text."
  (with-temp-buffer (insert-file-contents file) (buffer-string)))

(defun gnosis-test-library--replace (file from to)
  "Replace the text FROM with TO in FILE on disk."
  (let ((text (gnosis-test-library--text file)))
    (should (string-search from text))
    (with-temp-file file (insert (string-replace from to text)))))

(ert-deftest gnosis-test-library-add ()
  "Adding a document writes one tagged node, indexes it and returns its plist."
  (gnosis-test-library--with-vault
    (let* ((doc (gnosis-test-library--doc docs "anatomy.pdf"))
           (source (gnosis-library-add
                    doc '(:title "Gray's Anatomy" :author "Henry Gray" :year 1858
                          :edition "41st" :identifier "isbn-1" :tags ("anatomy" "usmle"))))
           (id (plist-get source :id))
           (node-file (plist-get source :node-file)))
      (should (equal (cl-loop for (key value) on source by #'cddr
                              unless (memq key '(:id :node-file)) nconc (list key value))
                     (list :file doc :title "Gray's Anatomy" :author "Henry Gray"
                           :year 1858 :edition "41st" :identifier "isbn-1"
                           :tags '("anatomy" "usmle"))))
      (should (equal (gnosis-select 'title 'nodes `(= id ,id) t) '("Gray's Anatomy")))
      (should (member "library" (gnosis-select 'tag 'node-tag `(= node-id ,id) t)))
      (should (equal (gnosis-library-source id) source))
      ;; Only the node is written: the document is not copied.
      (should (equal (directory-files docs nil "\\`[^.]") '("anatomy.pdf")))
      (should (equal (directory-files (expand-file-name "library" gnosis-nodes-dir) t "\\`[^.]")
                     (list node-file)))
      ;; A second source of the same title gets its own node.
      (let ((second (gnosis-library-add (gnosis-test-library--doc docs "Robbins.pdf")
                                        '(:title "Gray's Anatomy" :tags ("library" "path")))))
        (should (equal (gnosis-library-source id) source))
        (should-not (equal node-file (plist-get second :node-file)))
        (should (equal '(("path") nil) (list (plist-get second :tags)
                                             (plist-get second :author)))))
      (should (equal "Untitled Notes"
                     (plist-get (gnosis-library-add
                                 (gnosis-test-library--doc docs "Untitled Notes.pdf"))
                                :title)))
      (dolist (unknown '(nil "" "no-such-id"))
        (should-not (gnosis-library-source unknown))))))

(ert-deftest gnosis-test-library-add-refusals ()
  "Bad metadata and files, and anything already catalogued, are refused."
  (gnosis-test-library--with-vault
    (let* ((doc (gnosis-test-library--doc docs "a.pdf"))
           (other (gnosis-test-library--doc docs "b.pdf"))
           (alias (expand-file-name "alias.pdf" docs))
           (held (gnosis-library-add doc '(:identifier "doi:1"))))
      (make-symbolic-link doc alias)
      (pcase-dolist (`(,file ,metadata)
                     `((,(expand-file-name "absent.pdf" docs)) (,docs)
                       (,other (:titel "x")) (,other (:tags ("two words")))
                       (,other (:author "a\nb")) (,other (:identifier "doi:1"))
                       (,doc) (,alias)))
        (ert-info ((format "%s %S" file metadata))
          (should-error (gnosis-library-add file metadata) :type 'user-error)))
      (should (equal (list held) (gnosis-library-sources)))
      (should (= 1 (length (directory-files (file-name-directory (plist-get held :node-file))
                                            nil "\\`[^.]")))))))

(ert-deftest gnosis-test-library-sources-are-tagged-root-nodes ()
  "Only root nodes tagged library are sources, sorted by title."
  (gnosis-test-library--with-vault
    (let* ((b (gnosis-library-add (gnosis-test-library--doc docs "b.pdf") '(:title "Beta")))
           (a (gnosis-library-add (gnosis-test-library--doc docs "a.pdf") '(:title "Alpha")))
           (plain (expand-file-name "plain.org" gnosis-nodes-dir)))
      (with-temp-file plain
        (insert ":PROPERTIES:\n:ID: plain-id\n:END:\n#+title: Plain\n#+filetags: :library:\n"))
      ;; A heading with an ID inherits the library file tag but is a note, not a source.
      (write-region "* Chapter one\n:PROPERTIES:\n:ID: chapter-id\n:END:\n"
                    nil (plist-get b :node-file) t 'silent)
      (mapc #'gnosis-nodes-update-file (list plain (plist-get b :node-file)))
      (should (member "library" (gnosis-select 'tag 'node-tag '(= node-id "chapter-id") t)))
      (should (equal (mapcar (lambda (s) (plist-get s :id)) (gnosis-library-sources))
                     (list (plist-get a :id) (plist-get b :id))))
      (should-not (gnosis-library-source "plain-id"))
      (should-not (gnosis-library-source "chapter-id")))))

(ert-deftest gnosis-test-library-org-text-is-the-catalog ()
  "Metadata edited in the node's Org text is what the catalog returns."
  (gnosis-test-library--with-vault
    (let* ((doc (gnosis-test-library--doc docs "a.pdf"))
           (source (gnosis-library-add doc '(:title "Old" :author "Ann" :year "2001"
                                             :identifier "isbn")))
           (id (plist-get source :id))
           (node-file (plist-get source :node-file))
           (link (expand-file-name "note.org" docs))
           (author (lambda () (cdr (assoc "AUTHOR" (gnosis-library--file-properties link)))))
           (default-directory temporary-file-directory))
      (should (eql (plist-get source :year) 2001))
      (make-symbolic-link node-file link)
      (should (equal "Ann" (funcall author)))
      ;; An edit that keeps the size is still a change.
      (gnosis-test-library--replace node-file ":AUTHOR: Ann" ":AUTHOR: Eve")
      (should (equal "Eve" (funcall author)))
      (pcase-dolist (`(,from ,to)
                     `((":AUTHOR: Eve" ":AUTHOR: Bob\n:EDITION: 2nd")
                       (":YEAR: 2001" ":YEAR: c. 1900")
                       (":IDENTIFIER: isbn" ":IDENTIFIER:  ")
                       ("#+title: Old" "#+title: New")
                       (":library:" ":library:exam_step1:")
                       ;; A relative path is the node's.
                       (,(concat ":LIBRARY_FILE: " (abbreviate-file-name doc))
                        ,(concat ":LIBRARY_FILE: "
                                 (file-relative-name doc (file-name-directory node-file))))))
        (gnosis-test-library--replace node-file from to))
      (gnosis-nodes-update-file node-file)
      ;; A changed note is read again, also through a link to it.
      (should (equal "Bob" (funcall author)))
      (let ((edited (list :id id :file doc :title "New" :author "Bob" :year "c. 1900"
                          :edition "2nd" :identifier nil :tags '("exam_step1")
                          :node-file node-file)))
        (should (equal edited (gnosis-library-source id)))
        (gnosis-nodes-db-sync 'force)
        (should (equal (list edited) (gnosis-library-sources)))))))

(ert-deftest gnosis-test-library-relocate-keeps-notes ()
  "Relocating changes only the document path, and refuses what it cannot hold."
  (gnosis-test-library--with-vault
    (let* ((source (gnosis-library-add (gnosis-test-library--doc docs "a.pdf")
                                       '(:author "Ann" :tags ("anatomy"))))
           (other (gnosis-library-add (gnosis-test-library--doc docs "b.pdf")))
           (id (plist-get source :id))
           (node-file (plist-get source :node-file))
           (moved (gnosis-test-library--doc docs "moved/a.pdf"))
           before)
      (write-region (concat "* Notes\nSee [[id:" id "][itself]].\n:LIBRARY_FILE: mine\n")
                    nil node-file t 'silent)
      (gnosis-nodes-update-file node-file)
      (setq before (gnosis-test-library--text node-file))
      (pcase-dolist (`(,id ,file) `((,id ,(expand-file-name "x.pdf" docs))
                                    (,id ,(plist-get other :file))
                                    ("no-such-id" ,moved)))
        (ert-info ((format "%s %s" id file))
          (should-error (gnosis-library-relocate id file) :type 'user-error)))
      (with-current-buffer (find-file-noselect node-file)
        (goto-char (point-max))
        (insert "unsaved note\n")
        (should-error (gnosis-library-relocate id moved) :type 'user-error)
        (should (string-suffix-p "unsaved note\n" (buffer-string)))
        (should (equal before (gnosis-test-library--text node-file)))
        ;; Once saved, the visiting buffer follows the relocation.
        (save-buffer)
        (let ((relocated (gnosis-library-relocate id moved)))
          (should (equal relocated (plist-put (copy-sequence source) :file moved)))
          (should (equal relocated (gnosis-library-source id))))
        (should-not (buffer-modified-p))
        (should (equal (buffer-string) (gnosis-test-library--text node-file)))
        (should (equal (string-replace (abbreviate-file-name moved)
                                       (abbreviate-file-name (plist-get source :file))
                                       (buffer-string))
                       (concat before "unsaved note\n")))))))

(defun gnosis-test-library--pdf (file pages)
  "Write a minimal PDF of PAGES blank pages to FILE and return FILE."
  (let* ((kids (mapconcat (lambda (n) (format "%d 0 R" (+ n 3))) (number-sequence 0 (1- pages)) " "))
         (objects (append (list "<< /Type /Catalog /Pages 2 0 R >>"
                                (format "<< /Type /Pages /Kids [%s] /Count %d >>" kids pages))
                          (make-list pages "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] >>")))
         (out "%PDF-1.4\n") offsets)
    (cl-loop for object in objects for n from 1
             do (push (length out) offsets)
             (setq out (concat out (format "%d 0 obj\n%s\nendobj\n" n object))))
    (let ((xref (length out)))
      (setq out (concat out (format "xref\n0 %d\n0000000000 65535 f \n" (+ pages 3))
                        (mapconcat (lambda (o) (format "%010d 00000 n \n" o)) (reverse offsets) "")
                        (format "trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n"
                                (+ pages 3) xref))))
    (let ((coding-system-for-write 'binary)) (write-region out nil file nil 'silent))
    file))

(defvar documents--pending)
(defvar documents--page)

(ert-deftest gnosis-test-library-open ()
  "Opening shows the document at its page; a missing one or a bad page is refused."
  (gnosis-test-library--with-vault
    (let* ((doc (gnosis-test-library--doc docs "notes.txt"))
           (pdf (gnosis-test-library--pdf (expand-file-name "three.pdf" docs) 3))
           (text-id (plist-get (gnosis-library-add doc) :id))
           (pdf-id (plist-get (gnosis-library-add pdf) :id)))
      (should (equal doc (buffer-file-name (gnosis-library-open text-id))))
      (delete-file doc)
      (pcase-dolist (`(,id ,page) `((,text-id nil) (,pdf-id 0) (,pdf-id 4) ("no-such-id" nil)))
        (ert-info ((format "%s page %s" id page))
          (should-error (gnosis-library-open id page) :type 'user-error)))
      (should-not (get-file-buffer pdf))
      (with-current-buffer (gnosis-library-open pdf-id 3)
        (should (derived-mode-p 'documents-mode))
        (should (equal buffer-file-name pdf))
        ;; The page is shown once the view opens, or queued until it does.
        (should (or (eql documents--page 3) (equal documents--pending '(3 . 0))))))))

(provide 'gnosis-test-library-catalog)
;;; gnosis-test-library-catalog.el ends here
