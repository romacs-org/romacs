;;; gnosis-test-nodes.el --- Tests for gnosis-nodes.el  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Tests for node/journal sync logic.
;; Uses a temporary SQLite database and temp files.

;;; Code:

(require 'ert)
(require 'org)
(require 'gnosis)
(require 'gnosis-nodes)

(require 'gnosis-test-helpers)

;;; Test helpers

(defvar gnosis-test-nodes--temp-dir nil
  "Temporary directory for test files.")

(defun gnosis-test-nodes--setup-dirs ()
  "Create temp directories for nodes and journal."
  (setq gnosis-test-nodes--temp-dir (make-temp-file "gnosis-test-nodes-" t))
  (make-directory (expand-file-name "journal" gnosis-test-nodes--temp-dir) t))

(defun gnosis-test-nodes--teardown-dirs ()
  "Remove temp directories."
  (when (and gnosis-test-nodes--temp-dir
             (file-directory-p gnosis-test-nodes--temp-dir))
    (delete-directory gnosis-test-nodes--temp-dir t)))

(defun gnosis-test-nodes--create-file (dir name content)
  "Create file NAME with CONTENT in DIR.  Return full path."
  (let ((path (expand-file-name name dir)))
    (with-temp-file path (insert content))
    path))

(ert-deftest gnosis-test-nodes-search-content-returns-enclosing-node ()
  "Content search returns only the ID-bearing node enclosing a match."
  (gnosis-test-nodes--setup-dirs)
  (unwind-protect
      (let ((gnosis-nodes-dir gnosis-test-nodes--temp-dir))
        (gnosis-test-nodes--create-file
         gnosis-nodes-dir "multi-node.org"
         ":PROPERTIES:\n:ID: root-id\n:END:\n#+title: Root\n\n* Alpha\n:PROPERTIES:\n:ID: alpha-id\n:END:\nAlpha body.\n\n* Beta\n:PROPERTIES:\n:ID: beta-id\n:END:\nUnique beta needle.\n")
        (should (equal (gnosis-nodes-search-content "Unique beta needle")
                       '("beta-id"))))
    (gnosis-test-nodes--teardown-dirs)))

(ert-deftest gnosis-test-nodes-search-content-does-not-reattribute-filtered-node ()
  "Filtering out the enclosing node does not attribute its match to an ancestor."
  (gnosis-test-nodes--setup-dirs)
  (unwind-protect
      (let ((gnosis-nodes-dir gnosis-test-nodes--temp-dir))
        (gnosis-test-nodes--create-file
         gnosis-nodes-dir "multi-node.org"
         ":PROPERTIES:\n:ID: root-id\n:END:\n#+title: Root\n\n* Child\n:PROPERTIES:\n:ID: child-id\n:END:\nChild-only needle.\n")
        (should-not (gnosis-nodes-search-content
                     "Child-only needle" '("root-id"))))
    (gnosis-test-nodes--teardown-dirs)))

;;; ---- Group 1: Journal file sync ----

(ert-deftest gnosis-test-nodes-journal-all-entries-inserted ()
  "All journal entries are inserted, even when some have master-child links."
  (gnosis-test-nodes--setup-dirs)
  (unwind-protect
      (let* ((gnosis-nodes-dir gnosis-test-nodes--temp-dir)
             (gnosis-journal-dir (expand-file-name "journal"
                                                   gnosis-test-nodes--temp-dir))
             (file (gnosis-test-nodes--create-file
                    gnosis-journal-dir "journal.org"
                    ":PROPERTIES:
:ID: topic-id
:END:
#+title: Journal
#+filetags:

* 2026-03-01
:PROPERTIES:
:ID: day-01
:END:
** Daily Notes

* 2026-03-02
:PROPERTIES:
:ID: day-02
:END:
** Notes
*** Nested Entry
:PROPERTIES:
:ID: nested-01
:END:
Some content with [[id:external-ref][a link]].

* 2026-03-03
:PROPERTIES:
:ID: day-03
:END:
** Notes
")))
        (gnosis-test-with-db
          (gnosis-nodes--update-file file 'journal)
          ;; All 4 entries (topic + 3 days + 1 nested) should be in journal table
          (let ((rows (gnosis-nodes-select 'id 'journal nil t)))
            (should (= 5 (length rows)))
            (should (member "topic-id" rows))
            (should (member "day-01" rows))
            (should (member "day-02" rows))
            (should (member "nested-01" rows))
            (should (member "day-03" rows)))))
    (gnosis-test-nodes--teardown-dirs)))

(ert-deftest gnosis-test-nodes-regular-file-has-links ()
  "Regular node file inserts master and content links into node-links."
  (gnosis-test-nodes--setup-dirs)
  (unwind-protect
      (let* ((gnosis-nodes-dir gnosis-test-nodes--temp-dir)
             (gnosis-journal-dir (expand-file-name "journal"
                                                   gnosis-test-nodes--temp-dir))
             (file (gnosis-test-nodes--create-file
                    gnosis-test-nodes--temp-dir "20260306--test.org"
                    ":PROPERTIES:
:ID: node-root
:END:
#+title: Test Node

* Section
:PROPERTIES:
:ID: node-sec
:END:
Content with [[id:other-node][a link]].
")))
        (gnosis-test-with-db
          (gnosis-nodes--update-file file nil)
          ;; node-links should have master link (node-sec -> node-root)
          ;; and content link (node-sec -> other-node)
          (let ((links (gnosis-nodes-select '* 'node-links nil)))
            (should (= 2 (length links))))))
    (gnosis-test-nodes--teardown-dirs)))

(ert-deftest gnosis-test-nodes-refresh-preserves-incoming-links ()
  "Refreshing a destination node preserves links from other files."
  (gnosis-test-nodes--setup-dirs)
  (unwind-protect
      (let* ((gnosis-nodes-dir gnosis-test-nodes--temp-dir)
             (gnosis-journal-dir (expand-file-name
                                  "journal" gnosis-test-nodes--temp-dir))
             (file (gnosis-test-nodes--create-file
                    gnosis-nodes-dir "dest.org"
                    ":PROPERTIES:\n:ID: dest\n:END:\n#+title: Destination\n")))
        (gnosis-test-with-db
          (gnosis--insert-into
           'nodes '(["source" "source.org" "Source" 0 nil "0" "hash"]))
          (gnosis--insert-into
           'nodes '(["dest" "dest.org" "Destination" 0 nil "0" "hash"]))
          (gnosis--insert-into 'node-links '(["source" "dest"]))
          (gnosis-nodes-update-file file)
          (should (equal (gnosis-select '[source dest] 'node-links)
                         '(("source" "dest"))))))
    (gnosis-test-nodes--teardown-dirs)))

(ert-deftest gnosis-test-nodes-refresh-rolls-back-failed-replacement ()
  "Keep the old node index intact when parsing or insertion fails."
  (gnosis-test-with-db
    (let* ((gnosis-nodes-dir gnosis-dir)
           (gnosis-journal-dir (expand-file-name "journal" gnosis-dir))
           (file (gnosis-test-nodes--create-file
                  gnosis-dir "node.org"
                  ":PROPERTIES:\n:ID: root\n:END:\n#+title: Old\n#+filetags: :old:\n[[id:target][Target]]\n")))
      (gnosis-nodes-update-file file)
      (let ((before (mapcar (lambda (table) (gnosis-select '* table))
                           '(nodes node-tag node-links))))
        (dolist (failure '(parse insert))
          (with-temp-file file
            (insert ":PROPERTIES:\n:ID: root\n:END:\n"
                    (if (eq failure 'parse) "" "#+title: New\n* Added\n:PROPERTIES:\n:ID: new\n:END:\n")))
          (when (eq failure 'insert)
            (gnosis-sqlite-execute
             gnosis-db
             "CREATE TRIGGER reject_node BEFORE INSERT ON nodes
                BEGIN SELECT RAISE(ABORT, 'Controlled insertion failure'); END"))
          (let ((caught (condition-case err
                            (progn (gnosis-nodes-update-file file) nil)
                          (error err))))
            (should (equal before
                           (mapcar (lambda (table) (gnosis-select '* table))
                                   '(nodes node-tag node-links))))
            (should caught)))))))

(ert-deftest gnosis-test-nodes-refresh-replaces-owned-index ()
  "Replace removed headings, tags and outgoing links without losing backlinks."
  (gnosis-test-with-db
    (let* ((gnosis-nodes-dir gnosis-dir)
           (gnosis-journal-dir (expand-file-name "journal" gnosis-dir))
           (file (gnosis-test-nodes--create-file
                  gnosis-dir "node.org"
                  ":PROPERTIES:\n:ID: root\n:END:\n#+title: Old\n#+filetags: :old:\n* Child\n:PROPERTIES:\n:ID: child\n:END:\n[[id:target][Target]]\n")))
      (gnosis-nodes-update-file file)
      (gnosis--insert-into
       'nodes '(["source" "source.org" "Source" 0 nil "0" "hash"]))
      (gnosis--insert-into 'node-links '(["source" "root"]))
      (with-temp-file file
        (insert ":PROPERTIES:\n:ID: root\n:END:\n#+title: New\n#+filetags: :new:\n"))
      (gnosis-nodes-update-file file)
      (should (equal '(("root" "New"))
                     (gnosis-select '[id title] 'nodes '(= file "node.org"))))
      (should (equal '(("root" "new"))
                     (gnosis-select '* 'node-tag)))
      (should (equal '(("source" "root"))
                     (gnosis-select '* 'node-links))))))

(ert-deftest gnosis-test-nodes-force-sync-isolates-journal-failure ()
  "A bad journal retains its rows alongside new notes and titleless daily headings."
  (gnosis-test-with-db
    (let ((gnosis-nodes-dir gnosis-dir)
          (gnosis-journal-dir (expand-file-name "journal" gnosis-dir))
          (gnosis-journal-file "journal.org"))
      (make-directory gnosis-journal-dir t)
      (gnosis-test-nodes--create-file
       gnosis-dir "node.org"
       ":PROPERTIES:\n:ID: node\n:END:\n#+title: Replacement\n")
      (gnosis-test-nodes--create-file
       gnosis-journal-dir "journal.org" "* 2026-12-30\n:PROPERTIES:\n:ID: day\n:END:\n")
      (gnosis-test-nodes--create-file
       gnosis-journal-dir "bad.org" ":PROPERTIES:\n:ID: entry\n:END:\nMissing title\n")
      (gnosis--insert-into
       'journal '(["entry" "bad.org" "Old journal" 0 nil "0" "hash"]))
      (let* ((before (gnosis-select '* 'journal))
             (report (gnosis-nodes-db-sync t)))
        (should (assoc "bad.org" (plist-get report :problems)))
        (should (equal before (gnosis-select '* 'journal '(= file "bad.org"))))
        (should (equal "2026-12-30" (gnosis-get 'title 'journal '(= id "day"))))
        (should (equal "Replacement" (gnosis-get 'title 'nodes '(= id "node"))))))))

;;; ---- Group 2: Owners of a saved note's IDs ----

(defmacro gnosis-test-nodes--with-vault (&rest body)
  "Run BODY with an empty vault and its journal in a temporary database."
  (declare (indent 0) (debug t))
  `(gnosis-test-with-db
     (let ((gnosis-nodes-dir gnosis-dir)
           (gnosis-journal-dir (expand-file-name "journal/" gnosis-dir))
           (gnosis-journal-file "journal.org"))
       (make-directory gnosis-journal-dir)
       ,@body)))

(defun gnosis-test-nodes--note (root &rest ids)
  "Return the text of a note with ID ROOT and a heading for each of IDS."
  (concat (format ":PROPERTIES:\n:ID: %s\n:END:\n#+title: %s\n" root root)
          (mapconcat (lambda (id)
                       (format "* %s\n:PROPERTIES:\n:ID: %s\n:END:\n" id id))
                     ids)))

(defun gnosis-test-nodes--save (name content)
  "Write CONTENT to note NAME and index it.
Return how many (ID FILE) rows each query that found any decoded."
  (let ((decode (symbol-function 'gnosis-sqlite--decode-rows)) reads)
    (gnosis-test-nodes--create-file gnosis-nodes-dir name content)
    (cl-letf (((symbol-function 'gnosis-sqlite--decode-rows)
               (lambda (rows)
                 (let ((decoded (funcall decode rows)))
                   (pcase (car decoded)
                     (`(,_ ,(and (pred stringp) (pred (string-suffix-p ".org"))))
                      (push (length decoded) reads)))
                   decoded))))
      (gnosis-nodes-update-file (expand-file-name name gnosis-nodes-dir)))
    (nreverse reads)))

(defun gnosis-test-nodes--owners (&optional where)
  "Return the (ID FILE) rows of the notes, or those WHERE selects, by ID."
  (gnosis-sqlite-select
   gnosis-db (format "SELECT id, file FROM nodes %s ORDER BY id" (or where ""))))

(ert-deftest gnosis-test-nodes-save-reads-only-its-own-owners ()
  "A save decodes an owner for each ID of the note, however large the vault."
  (dolist (size '(5 200))
    (gnosis-test-nodes--with-vault
      (gnosis-nodes--add-rows
       'nodes (cl-loop for i below size
                       collect (vector (format "old-%d" i) (format "old-%d.org" i)
                                       "Old" 0 nil "0" "hash")))
      (make-directory (expand-file-name "sub" gnosis-nodes-dir))
      (let ((note (gnosis-test-nodes--note "root" "one" "two"))
            (others (gnosis-test-nodes--owners)))
        (should-not (gnosis-test-nodes--save "sub/note.org" note))
        (should (equal '(3) (gnosis-test-nodes--save "sub/note.org" note)))
        ;; Without an ID there is nothing to look up, and the old rows go.
        (should-not (gnosis-test-nodes--save "sub/note.org" "#+title: Root\n* One\n"))
        (should (equal others (gnosis-test-nodes--owners)))))))

(ert-deftest gnosis-test-nodes-save-leaves-taken-ids-in-every-batch ()
  "IDs of another note stay there, whichever batch of the lookup has them."
  (gnosis-test-nodes--with-vault
    (let* ((gnosis-sqlite--max-vars 7)
           (own (cl-loop for i below 14 collect (format "own-%02d" i)))
           (note (concat (apply #'gnosis-test-nodes--note "root" "taken"
                                (append own '("own-03" "πάρθηκε")))
                         "[[id:away]]\n"))
           (other (gnosis-test-nodes--note "other" "taken" "πάρθηκε"))
           said)
      (gnosis-test-nodes--save "other.org" other)
      (cl-letf (((symbol-function 'message)
                 (lambda (format &rest args)
                   (when format (push (apply #'format format args) said)))))
        (gnosis-test-nodes--save "note.org" note)
        (should (equal '(7 7 3) (gnosis-test-nodes--save "note.org" note))))
      (dolist (id '("taken" "πάρθηκε"))
        (should (string-search (format "ID %s is already in other.org" id) (car said))))
      (should (equal (mapcar (lambda (id) (list id "note.org")) (append own '("root")))
                     (gnosis-test-nodes--owners "WHERE file = '\"note.org\"'")))
      (should (= 3 (length (gnosis-test-nodes--owners "WHERE file = '\"other.org\"'"))))
      ;; The link under the other note's heading is not this note's to make.
      (should-not (gnosis-select '* 'node-links '(= dest "away")))
      ;; Once the other note lets go, the next save takes them.
      (gnosis-test-nodes--save "other.org" (gnosis-test-nodes--note "other"))
      (gnosis-test-nodes--save "note.org" note)
      (should (= 17 (length (gnosis-test-nodes--owners "WHERE file = '\"note.org\"'")))))))

(ert-deftest gnosis-test-nodes-save-keeps-first-indexed-alias ()
  "Of two indexed names now one file, the first by name owns what is saved.
So it does for a name the index does not have."
  (dolist (link '(make-symbolic-link add-name-to-file))
    (pcase-dolist (`(,replaced ,target ,saved)
                   '(("a.org" "z.org" "z.org") ("z.org" "a.org" "z.org")
                     ("m.org" "a.org" "m.org")))
      (ert-info ((format "%s %s to %s" link replaced target))
        (gnosis-test-nodes--with-vault
          (gnosis-test-nodes--save "a.org" (gnosis-test-nodes--note "a"))
          (gnosis-test-nodes--save "z.org" (gnosis-test-nodes--note "z"))
          (let ((name (expand-file-name replaced gnosis-nodes-dir)))
            (when (file-exists-p name) (delete-file name))
            (funcall link (expand-file-name target gnosis-nodes-dir) name))
          (gnosis-test-nodes--save saved (gnosis-test-nodes--note "a" "new" "z"))
          (should (equal '(("a" "a.org") ("new" "a.org") ("z" "z.org"))
                         (gnosis-test-nodes--owners))))))))

(ert-deftest gnosis-test-nodes-save-takes-id-its-journal-namesake-had ()
  "Saving a note moves its journal namesake's rows before it looks for owners."
  (gnosis-test-nodes--with-vault
    (gnosis-test-nodes--create-file
     gnosis-journal-dir "journal.org" (gnosis-test-nodes--note "day" "shared"))
    (gnosis--insert-into
     'nodes '(["shared" "journal/journal.org" "Shared" 1 nil "0" "hash"]))
    (gnosis-test-nodes--save "journal.org" (gnosis-test-nodes--note "root" "shared"))
    (should (equal '(("root" "journal.org") ("shared" "journal.org"))
                   (gnosis-test-nodes--owners)))
    (should (equal '("day" "shared")
                   (sort (gnosis-select 'id 'journal nil t) #'string<)))))

(provide 'gnosis-test-nodes)

;;; gnosis-test-nodes.el ends here
