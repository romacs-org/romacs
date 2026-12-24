;;; gnosis-test-demo.el --- Bundled demo regression tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Exercise the shipped SQLite collection, not a reconstruction of its rows.

;;; Code:

(require 'ert)
(require 'gnosis-test-helpers)
(require 'gnosis-export-import)
(require 'gnosis-review)

(defconst gnosis-test-demo--file
  (expand-file-name "collections/demo.gnosis"
                    (file-name-directory (or load-file-name buffer-file-name)))
  "Repository fixture resolved independently of the working directory.")

(defconst gnosis-test-demo--content
  '((1 "basic" "Translate into English: repetitio est mater memoriae."
       ("Use the literal translation.") ("repetition is the mother of memory")
       "The Latin words repetitio, mater, and memoriae mean repetition, mother, and of memory."
       nil)
    (2 "cloze" "Richard Stallman began developing GNU Emacs in 1984."
       ("year") ("1984")
       "Development began in 1984; the first public release followed in 1985."
       nil)
    (3 "cloze" "Richard Stallman began developing GNU Emacs in 1984."
       ("first name" "surname") ("Richard" "Stallman")
       "Richard Stallman started GNU Emacs.  GNU Emacs is distinct from the earlier TECO-based Emacs."
       nil)
    (4 "mcq" "Which route delivers vancomycin for a systemic infection, rather than an intestinal infection?"
       ("Intramuscular (IM)" "Intravenous (IV)" "Oral") ("Intravenous (IV)")
       "Oral vancomycin is poorly absorbed and acts in the intestine, for example in C. difficile infection.  Intravenous vancomycin reaches the bloodstream."
       nil)
    (5 "mc-cloze" "Thiazide diuretics may cause hyponatremia as an adverse effect."
       ("hyponatremia" "hypernatremia") ("hyponatremia")
       "Thiazides impair urinary dilution, reducing the kidney's ability to excrete free water.  Hyponatremia means a low blood sodium concentration."
       nil))
  "Expected ID, type, question, hints/choices, answers, explanation and image.")

(defmacro gnosis-test-demo--with-fixture (&rest body)
  "Run BODY with a private copy of the shipped demo and a fresh database."
  (declare (indent 0) (debug t))
  `(gnosis-test-with-db
     (let* ((before (gnosis-import--file-sha256 gnosis-test-demo--file))
            (file (expand-file-name "demo.gnosis" gnosis-dir))
            (buffers (buffer-list))
            (default-directory gnosis-dir)
            (register-alist nil)
            (gnosis-review-buffer-name "*Gnosis Demo Test*")
            (gnosis-review-basic-input 'typed))
       (copy-file gnosis-test-demo--file file)
       (unwind-protect
           (save-window-excursion ,@body)
         (dolist (buffer (seq-difference (buffer-list) buffers))
           (when (string-prefix-p "*Gnosis" (buffer-name buffer))
             (kill-buffer buffer)))
         (should (equal before (gnosis-import--file-sha256
                                gnosis-test-demo--file)))))))

(defun gnosis-test-demo--import (file)
  "Preview FILE through the public command and apply its native binding."
  (cl-letf (((symbol-function 'read-file-name) (lambda (&rest _) file)))
    (call-interactively #'gnosis-import-db))
  (should (derived-mode-p 'gnosis-import-diff-mode))
  (should (equal '(1 2 3 4 5) (sort (copy-sequence gnosis-import--new-ids) #'<)))
  (should-not gnosis-import--changed-ids)
  (should (eq (key-binding (kbd "a")) #'gnosis-import-apply))
  (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
    (call-interactively (key-binding (kbd "a")))))

(defun gnosis-test-demo--rows ()
  "Return decoded portable content in stable ID order."
  (gnosis-sqlite-select
   gnosis-db "SELECT t.id, t.type, t.keimenon, t.hypothesis, t.answer,
                     e.parathema, e.review_image
                FROM themata t JOIN extras e ON e.id = t.id ORDER BY t.id"))

(ert-deftest gnosis-test-demo-content-and-roundtrip ()
  "Import the exact demo, reopen it, and round-trip only its portable content."
  (gnosis-test-demo--with-fixture
    (gnosis-test-demo--import file)
    (should (equal gnosis-test-demo--content (gnosis-test-demo--rows)))
    (should (equal '((1 nil) (2 nil) (3 nil) (4 nil) (5 nil))
                   (gnosis-sqlite-select gnosis-db
                     "SELECT id, accepted_aliases FROM themata ORDER BY id")))
    (dolist (row (gnosis-test-demo--rows))
      (should-not (string-search "\\" (nth 5 row))))
    (let ((today (gnosis--today-int))
          (content (gnosis-test-demo--rows))
          (tags (gnosis-sqlite-select gnosis-db
                  "SELECT * FROM thema_tag ORDER BY thema_id, tag"))
          (export (expand-file-name "roundtrip.gnosis" gnosis-dir)))
      (should (equal (mapcar (lambda (id) (list id today 0 0)) '(1 2 3 4 5))
                     (gnosis-sqlite-select gnosis-db
                       "SELECT * FROM scheduler_baseline ORDER BY thema_id")))
      (should (equal (mapcar (lambda (id) (list id 0 0 0 today)) '(1 2 3 4 5))
                     (gnosis-sqlite-select gnosis-db
                       "SELECT thema_id, reps, lapses, suspended, due_day
                          FROM scheduler_state ORDER BY thema_id")))
      (gnosis-sqlite-close gnosis-db)
      (setq gnosis-db (gnosis-sqlite-open gnosis-test--db-file))
      (gnosis-db-init)
      (should (equal content (gnosis-test-demo--rows)))
      (should (equal '(("ok")) (sqlite-select gnosis-db "PRAGMA integrity_check")))
      (should-not (sqlite-select gnosis-db "PRAGMA foreign_key_check"))
      (gnosis-export-db export)
      (gnosis-test-with-db
        (gnosis-test-demo--import export)
        (should (equal content (gnosis-test-demo--rows)))
        (should (equal tags (gnosis-sqlite-select gnosis-db
                             "SELECT * FROM thema_tag ORDER BY thema_id, tag")))))))

(provide 'gnosis-test-demo)
;;; gnosis-test-demo.el ends here
