;;; gnosis-test-anki-models.el --- Anki model and route tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:

;; Exercise both schema readers and public imports with standalone collections.

;;; Code:

(require 'gnosis-test-anki)
(require 'json)

(defun gnosis-test-anki-models--source (file schema fields values kind templates)
  "Write FILE in SCHEMA with FIELDS, VALUES, KIND and TEMPLATES.
TEMPLATES contains (QFMT . AFMT) pairs or the symbol `malformed'."
  (let ((db (sqlite-open file)))
    (unwind-protect
        (progn
          (gnosis-test-anki--create-schema db)
          (if (eq schema 'modern)
              (progn
                (sqlite-execute db "INSERT INTO notetypes VALUES (10,'Note',0,0,?)"
                                (list (if (= kind 1) (unibyte-string 8 1) "")))
                (cl-loop for name in fields for ord from 0 do
                         (sqlite-execute db "INSERT INTO fields VALUES (10,?,?,'')"
                                         (list ord name)))
                (cl-loop for template in templates for ord from 0 do
                         (sqlite-execute
                          db "INSERT INTO templates VALUES (10,?,'Card',0,0,?)"
                          (list ord (if (eq template 'malformed)
                                        (unibyte-string 10 100 97)
                                      (gnosis-test-anki--make-template-config
                                       (car template) (cdr template)))))))
            (sqlite-execute db "DROP TABLE notetypes")
            (sqlite-execute db "CREATE TABLE col (models TEXT)")
            (sqlite-execute
             db "INSERT INTO col VALUES (?)"
             (list (json-serialize
                    (list :10
                          (list :id 10 :name "Note" :type kind
                                :flds (vconcat (mapcar (lambda (f) (list :name f)) fields))
                                :tmpls (vconcat
                                        (mapcar (lambda (pair)
                                                  (if (eq pair 'malformed)
                                                      '(:qfmt "" :afmt "")
                                                    (list :qfmt (car pair) :afmt (cdr pair))))
                                                templates))))))))
          (gnosis-test-anki--insert-note db 7 10 (mapconcat #'identity values "\x1f")
                                         " lesson::heart ")
          (gethash "10" (gnosis-anki--build-model-info db)))
      (sqlite-close db))))

(defun gnosis-test-anki-models--hash (file)
  "Return the literal byte digest of FILE."
  (with-temp-buffer
    (insert-file-contents-literally file)
    (secure-hash 'sha256 (current-buffer))))

(defun gnosis-test-anki-models--public (file tag suspend)
  "Interactively import FILE with TAG and SUSPEND, draining delayed writes."
  (let (pending)
    (cl-letf (((symbol-function 'read-file-name) (lambda (&rest _) file))
              ((symbol-function 'read-string) (lambda (&rest _) tag))
              ((symbol-function 'y-or-n-p) (lambda (&rest _) suspend))
              ((symbol-function 'run-with-timer)
               (lambda (_delay _repeat fn &rest args)
                 (push (lambda () (apply fn args)) pending))))
      (call-interactively #'gnosis-import-anki)
      (while pending (funcall (pop pending))))))

(ert-deftest gnosis-test-anki-models-cloze-mapping ()
  "Persist selected cloze fields, complete groups, hints and GUIDs in either schema."
  (dolist (schema '(modern legacy))
    (dolist (fields '(("Extra" "Text") ("Text" "Extra") ("Other" "Extra" "Text")))
      (dolist (extra '("<u>Details</u>" ""))
        (dolist (back '("{{cloze:Text}}{{Extra}}" "{{cloze:Text}}"))
          (ert-info ((format "%S %S %S %S" schema fields extra back))
            (gnosis-test-with-db
              (let* ((file (expand-file-name "source.anki2" gnosis-dir))
                     (text "The {{c1::<b>heart</b>::organ}} has {{c2::four::number}} chambers")
                     (values (mapcar (lambda (field)
                                       (pcase field ("Text" text) ("Extra" extra)
                                         (_ "{{c3::Unrelated::wrong}}")))
                                     fields))
                     (_ (gnosis-test-anki-models--source
                         file schema fields values 1 (list (cons "{{cloze:Text}}" back))))
                     (hash (gnosis-test-anki-models--hash file))
                     (parathema (if (string-search "Extra" back)
                                    (gnosis-anki--html-to-org extra) ""))
                     pending)
                ;; Test parsing/persistence independently of the public-route repair.
                (cl-letf (((symbol-function 'run-with-timer)
                           (lambda (_delay _repeat fn &rest args)
                             (push (lambda () (apply fn args)) pending))))
                  (dotimes (_ 2)
                    (gnosis-anki--import-db file nil "imported" t)
                    (while pending (funcall (pop pending)))
                    (should
                     (equal (gnosis-sqlite--decode-rows
                             (sqlite-select
                              gnosis-db "SELECT t.type,t.keimenon,t.hypothesis,t.answer,e.parathema
                                         FROM themata t JOIN extras e USING(id) ORDER BY t.answer"))
                            (list (list "cloze" "The *heart* has four chambers" '("number") '("four") parathema)
                                  (list "cloze" "The *heart* has four chambers" '("organ") '("heart") parathema))))
                    (should (equal (sqlite-select gnosis-db "SELECT source_guid FROM themata")
                                   '(("guid7") ("guid7"))))
                    (dolist (id (gnosis-select 'id 'themata nil t))
                      (should (equal (sort (gnosis-select 'tag 'thema-tag `(= thema-id ,id) t) #'string<)
                                     '("heart" "imported" "lesson")))
                      (should (= 1 (gnosis-get 'suspended 'scheduler-state `(= thema-id ,id)))))))
                (should (equal hash (gnosis-test-anki-models--hash file)))))))))))

(defun gnosis-test-anki-models--archive (source archive)
  "Package SOURCE as ARCHIVE with the native archive tool."
  (let ((default-directory (file-name-directory source))
        (7z (or (executable-find "7z") (executable-find "7za"))))
    (should (zerop (call-process 7z nil nil nil "a" "-tzip" archive
                                (file-name-nondirectory source))))))

(ert-deftest gnosis-test-anki-models-public-atomic-retry ()
  "A delayed sibling failure rolls back its note and preserves import sources."
  (dolist (extension '("anki2" "anki21" "apkg"))
    (when (equal extension "apkg")
      (skip-unless (or (executable-find "7z") (executable-find "7za"))))
    (dolist (schema '(modern legacy))
      (dolist (fault '(error quit))
        (gnosis-test-with-db
          (let* ((root (make-temp-file "anki-atomic-" t))
                 (temporary-file-directory (file-name-as-directory root))
                 (collection (expand-file-name "collection.anki21" root))
                 (file (expand-file-name (concat "import." extension) root))
                 (gnosis-anki--chunk-size 1)
                 (writer (symbol-function 'gnosis-anki--bulk-insert-chunk))
                 (writes 0))
            (unwind-protect
                (progn
                  (gnosis-test-anki-models--source
                   collection schema '("Extra" "Text")
                   '("Details" "{{c1::heart::organ}} {{c2::four::number}}") 1
                   '(("{{cloze:Text}}" . "{{cloze:Text}}{{Extra}}")))
                  (let ((db (sqlite-open collection)))
                    (unwind-protect
                        (gnosis-test-anki--insert-note
                         db 6 10 (concat "Prelude" "\x1f" "{{c1::first}}") "before")
                      (sqlite-close db)))
                  (if (equal extension "apkg")
                      (gnosis-test-anki-models--archive collection file)
                    (copy-file collection file))
                  (let ((hash (gnosis-test-anki-models--hash file))
                        (contents (directory-files root)))
                    (cl-letf (((symbol-function 'gnosis-anki--bulk-insert-chunk)
                               (lambda (&rest args)
                                 ;; Extraction is retired even before the first write.
                                 (should (equal contents (directory-files root)))
                                 (apply writer args)
                                 (when (= (cl-incf writes) 3)
                                   (signal fault '("Controlled sibling failure"))))))
                      (let ((outcome (condition-case err
                                         (gnosis-test-anki-models--public file "" nil)
                                       (quit err))))
                        (when (eq fault 'quit)
                          (should (equal outcome '(quit "Controlled sibling failure"))))))
                    (should (= writes 3))
                    (should (equal (sqlite-select gnosis-db "SELECT source_guid FROM themata")
                                   '(("guid6"))))
                    (dotimes (_ 2)
                      (gnosis-test-anki-models--public file "imported" t)
                      (should (equal (sqlite-select gnosis-db
                                                    "SELECT source_guid, COUNT(*) FROM themata
                                                     GROUP BY source_guid ORDER BY source_guid")
                                     '(("guid6" 1) ("guid7" 2)))))
                    (should-not (sqlite-select gnosis-db "PRAGMA foreign_key_check"))
                    (dolist (table '(extras scheduler_baseline scheduler_state))
                      (should (= 3 (caar (sqlite-select
                                         gnosis-db (format "SELECT COUNT(*) FROM %s" table))))))
                    (should (equal contents (directory-files root)))
                    (should (equal hash (gnosis-test-anki-models--hash file)))))
              (delete-directory root t))))))))

(provide 'gnosis-test-anki-models)
;;; gnosis-test-anki-models.el ends here
