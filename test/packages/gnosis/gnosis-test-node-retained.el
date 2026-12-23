;;; gnosis-test-node-retained.el --- Retained node owners -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Exercise pre-rebuild basename rows through the former native save hook.

;;; Code:

(require 'gnosis-test-node-paths)

(defun gnosis-test-node-retained--save (file)
  "Save FILE natively under the released policy of basename index rows."
  (cl-letf (((symbol-function 'gnosis-nodes--file-key)
             (lambda (name journal)
               (if journal
                   (file-relative-name (expand-file-name name)
                                       (gnosis-nodes--journal-dir))
                 (file-name-nondirectory name))))
            ;; The released writer predates the compatibility guard.
            ((symbol-function 'gnosis-nodes--check-node-ownership) #'ignore))
    (gnosis-test-node-retained--native-save file)))

(defun gnosis-test-node-retained--native-save (file)
  "Visit FILE and index it via the real mode's save hook."
  (with-current-buffer (find-file-noselect file)
    (should gnosis-nodes-mode)
    (goto-char (point-max))
    (insert "Native saved.\n")
    (call-interactively #'save-buffer)))

(defun gnosis-test-node-retained--refused (action)
  "Assert ACTION refuses with explicit index-only rebuild guidance."
  (let ((err (should-error (funcall action) :type 'user-error)))
    (should (string-match-p "gnosis-nodes-db-force-sync"
                            (error-message-string err)))))

(ert-deftest gnosis-test-node-retained-save-sync-navigation ()
  "Retained descendants refuse safely before rebuild, then work normally."
  (dolist (namesake '(nil root descendant))
    (gnosis-test-node-paths--with-vault
      (delete-file j)
      (unless (eq namesake 'root) (delete-file a))
      (when (eq namesake 'descendant)
        (setq a (expand-file-name "other/same.org" gnosis-nodes-dir))
        (make-directory (file-name-directory a) t)
        (with-temp-file a
          (insert ":PROPERTIES:\n:ID: other\n:END:\n#+title: Other\n")))
      (gnosis-test-node-retained--save b)
      (should (equal '(("nested" "same.org")) (gnosis-select '[id file] 'nodes)))
      (let ((before (gnosis-test-node-paths--index))
            (origin (current-buffer)))
        (gnosis-test-node-retained--refused
         (lambda () (gnosis-test-node-retained--native-save b)))
        (should (string-suffix-p "Native saved.\nNative saved.\n"
                                (gnosis-test-node-paths--bytes b)))
        (gnosis-test-node-retained--refused #'gnosis-nodes-db-sync)
        (should (member "nested" (gnosis-nodes-search-content "Needle nested")))
        (gnosis-test-node-retained--refused
         (lambda () (gnosis-nodes-goto-id "nested")))
        (should (eq origin (current-buffer)))
        (should (equal before (gnosis-test-node-paths--index))))
      (let ((bytes (gnosis-test-node-paths--bytes b)))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
          (call-interactively #'gnosis-nodes-db-force-sync))
        (should (equal bytes (gnosis-test-node-paths--bytes b)))
        (gnosis-test-node-retained--native-save b)
        (gnosis-nodes-db-sync)
        (gnosis-nodes-goto-id "nested")
        (should (equal buffer-file-name b))))))

(ert-deftest gnosis-test-node-retained-delete-refusal-and-recovery ()
  "Deletion must refuse before removing bytes or consuming another owner."
  (gnosis-test-node-paths--with-vault
    (delete-file j)
    (gnosis-test-node-retained--save b)
    (let ((before (gnosis-test-node-paths--index))
          (bytes (mapcar #'gnosis-test-node-paths--bytes (list a b))))
      (dolist (file (list a b))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) nil)))
          (gnosis-nodes-delete-file file))
        (let ((quit (catch 'cancel
                      (cl-letf (((symbol-function 'y-or-n-p)
                                 (lambda (&rest _) (signal 'quit nil))))
                        (condition-case nil (gnosis-nodes-delete-file file)
                          (quit (throw 'cancel t)))))))
          (should quit))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
                  ((symbol-function 'delete-file)
                   (lambda (&rest _) (ert-fail "Deletion preceded ownership check"))))
          (gnosis-test-node-retained--refused
           (lambda () (gnosis-nodes-delete-file file)))))
      (should (equal before (gnosis-test-node-paths--index)))
      (should (equal bytes (mapcar #'gnosis-test-node-paths--bytes (list a b)))))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
      (gnosis-nodes-db-force-sync)
      (gnosis-nodes-delete-file b)
      (gnosis-nodes-delete-file b))
    (should-not (file-exists-p b))
    (should (equal '("root") (gnosis-select 'id 'nodes nil t)))
    (should (equal '(("root" "kept")) (gnosis-select '* 'node-tag)))))

(ert-deftest gnosis-test-node-retained-unidentified-owner ()
  "Old rows no surviving ID identifies refuse every writer until rebuilt."
  (dolist (case '((b replaced) (b missing) (a replaced)))
    (ert-info ((format "%S" case))
      (gnosis-test-node-paths--with-vault
        (delete-file j)
        (let ((file (if (eq (car case) 'a) a b))
              (old (if (eq (car case) 'a) "root" "nested")))
          (with-temp-file file
            (insert ":PROPERTIES:\n:ID: " old "\n:END:\n#+title: Old\n#+filetags: :kept:\n"
                    "[[id:elsewhere]]\n* Old\n:PROPERTIES:\n:ID: removed\n:END:\n"))
          (gnosis-test-node-retained--save file)
          (let ((before (gnosis-test-node-paths--index)))
            (with-current-buffer (find-file-noselect file)
              (if (eq (cadr case) 'missing)
                  (progn (set-buffer-modified-p nil) (kill-buffer) (delete-file file))
                (erase-buffer)
                (insert ":PROPERTIES:\n:ID: replacement\n:END:\n#+title: New\n")
                (gnosis-test-node-retained--refused
                 (lambda () (call-interactively #'save-buffer)))
                (gnosis-test-node-retained--refused #'gnosis-nodes-db-sync)))
            (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
              (gnosis-test-node-retained--refused
               (lambda () (gnosis-nodes-delete-file file))))
            (should (eq (file-exists-p file) (eq (cadr case) 'replaced)))
            (should (equal before (gnosis-test-node-paths--index))))
          (gnosis-nodes-db-sync t)
          (should (equal (gnosis-select 'dest 'node-links nil t) nil))
          (should (equal (sort (gnosis-select 'id 'nodes nil t) #'string<)
                         (pcase case
                           ('(b replaced) '("replacement" "root"))
                           ('(b missing) '("root"))
                           (_ '("nested" "replacement")))))
          (should-not (gnosis-select '* 'node-tag '(= node-id "removed")))
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
            (gnosis-nodes-delete-file file))
          (should (equal (gnosis-select 'id 'nodes nil t)
                         (if (eq (car case) 'a) '("nested") '("root")))))))))

(ert-deftest gnosis-test-node-retained-root-save-preserves-snapshots ()
  "Recognized old root snapshots remain usable without a forced rebuild."
  (gnosis-test-node-paths--with-vault
    (with-temp-file a
      (insert ":PROPERTIES:\n:ID: root\n:END:\n#+title: Root\n#+filetags: :kept:\n* Old\n:PROPERTIES:\n:ID: removed\n:END:\n"))
    (gnosis-test-node-retained--save a)
    (gnosis-nodes-update-file b)
    (let* ((c (expand-file-name "unrelated.org" gnosis-nodes-dir))
           (nested (gnosis-select '* 'nodes '(= id "nested"))))
      (with-temp-file c
        (insert ":PROPERTIES:\n:ID: source\n:END:\n#+title: Source\n#+filetags: :source:\n[[id:root]] [[id:nested]]\n"))
      (gnosis-nodes-update-file c)
      (let ((source (gnosis-select '* 'nodes '(= id "source")))
            (incoming (gnosis-select '* 'node-links '(= source "source"))))
        (with-current-buffer (find-file-noselect a)
          (goto-char (point-min))
          (search-forward "* Old")
          (beginning-of-line)
          (delete-region (point) (point-max))
          (call-interactively #'save-buffer))
        (should-not (gnosis-select '* 'nodes '(= id "removed")))
        (should (equal nested (gnosis-select '* 'nodes '(= id "nested"))))
        (should (equal source (gnosis-select '* 'nodes '(= id "source"))))
        (should (equal incoming (gnosis-select '* 'node-links '(= source "source"))))
        (gnosis-nodes-db-sync)
        (gnosis-nodes-goto-id "root")
        (should (equal buffer-file-name a))))))

(defmacro gnosis-test-node-retained--with-journal (relative &rest body)
  "Run BODY with retained journal B and ordinary namesake C at RELATIVE.
Keep unrelated source D, its tags, incoming/outgoing links, and TODO bytes."
  (declare (indent 1) (debug t))
  `(gnosis-test-node-paths--with-vault
     (delete-file a)
     (delete-file j)
     (let* ((c (expand-file-name ,relative gnosis-nodes-dir))
            (d (expand-file-name "source.org" gnosis-nodes-dir))
            (gnosis-journal-todo-files (list d)))
       (with-temp-file b
         (insert ":PROPERTIES:\n:ID: nested\n:END:\n#+title: Journal\n#+filetags: :kept:\n[[id:source]]\n* Goals\n+ [X] Exercise\n"))
       (with-temp-file d
         (insert ":PROPERTIES:\n:ID: source\n:END:\n#+title: Source\n#+filetags: :source:\n[[id:nested]]\n* TODO Exercise\n"))
       (gnosis-test-node-retained--save b)
       (gnosis-test-node-retained--save d)
       (should (equal "same.org" (gnosis-get 'file 'nodes '(= id "nested"))))
       ;; Change configuration only after the real former native save.  Do not
       ;; sync/rebuild first: that would hide the retained-owner transition.
       (setq gnosis-journal-file b)
       (make-directory (file-name-directory c) t)
       (with-temp-file c
         (insert ":PROPERTIES:\n:ID: other\n:END:\n#+title: Other\n#+filetags: :ordinary:\n[[id:nested]]\n"))
       (let ((journal-bytes (gnosis-test-node-paths--bytes b))
             (source-bytes (gnosis-test-node-paths--bytes d))
             (source-row (gnosis-select '* 'nodes '(= id "source")))
             (source-tags (gnosis-select '* 'node-tag '(= node-id "source")))
             (links (gnosis-select '* 'node-links '(= source "source"))))
         ,@body
         (should (equal journal-bytes (gnosis-test-node-paths--bytes b)))
         (should (equal source-bytes (gnosis-test-node-paths--bytes d)))
         (should (equal source-row (gnosis-select '* 'nodes '(= id "source"))))
         (should (equal source-tags (gnosis-select '* 'node-tag '(= node-id "source"))))
         (dolist (link links) (should (member link (gnosis-select '* 'node-links))))))))

(defun gnosis-test-node-retained--journal-adopted ()
  "Assert the retained journal is adopted with its tags, not ordinary rows."
  (should-not (gnosis-select 'id 'nodes '(= id "nested")))
  (should (equal '(("nested" "../sub/same.org"))
                 (gnosis-select '[id file] 'journal)))
  ;; Journal tags live in the row, not the nodes-only junction table.
  (should (equal '("kept")
                 (read (gnosis-get 'tags 'journal '(= id "nested"))))))

(ert-deftest gnosis-test-node-retained-journal-namesake ()
  "Saving or deleting a namesake adopts the journal's old rows as journal rows.
Cancelling, or a failed adoption, leaves the index alone for another try.
Nothing runs the journal's own TODO hook."
  (dolist (relative '("same.org" "other/same.org"))
    (dolist (case '((save nil) (delete nil) (save t) (delete t)))
      (ert-info ((format "%s: %S" relative case))
        (gnosis-test-node-retained--with-journal relative
          (switch-to-buffer (find-file-noselect c))
          (let* ((before (gnosis-test-node-paths--index))
                 (bytes (gnosis-test-node-paths--bytes c))
                 (buffer (current-buffer))
                 (answer nil)
                 (act (lambda ()
                        (if (eq (car case) 'save)
                            (gnosis-test-node-retained--native-save c)
                          (call-interactively #'gnosis-nodes-delete-file)))))
            (cl-letf (((symbol-function 'y-or-n-p)
                       (lambda (&rest _) (if (eq answer 'quit) (signal 'quit nil) answer)))
                      ((symbol-function 'gnosis-journal--update-todos)
                       (lambda (&rest _) (ert-fail "Index adoption ran TODO hook"))))
              (when (eq (car case) 'delete)
                (funcall act)
                (setq answer 'quit)
                (should (eq 'quit (condition-case nil (funcall act) (quit 'quit))))
                (should (equal before (gnosis-test-node-paths--index)))
                (should (equal bytes (gnosis-test-node-paths--bytes c)))
                (should (equal c buffer-file-name)))
              (setq answer t)
              (when (cadr case)
                (sqlite-execute gnosis-db
                                "CREATE TRIGGER fail_adoption AFTER INSERT ON journal BEGIN SELECT RAISE(ABORT, 'journal adoption fault'); END")
                (should (string-match-p "journal adoption fault"
                                        (error-message-string (should-error (funcall act)))))
                (should (equal before (gnosis-test-node-paths--index)))
                (if (eq (car case) 'save)
                    (should (equal (concat bytes "Native saved.\n") (gnosis-test-node-paths--bytes c)))
                  (should-not (file-exists-p c))
                  (should-not buffer-file-name)
                  (should (string-match-p "ID: other" (buffer-string))))
                (sqlite-execute gnosis-db "DROP TRIGGER fail_adoption"))
              (funcall act))
            (if (eq (car case) 'save)
                (should (equal relative (gnosis-get 'file 'nodes '(= id "other"))))
              (should-not (file-exists-p c))
              (should-not (buffer-live-p buffer))
              (should (equal '("source") (gnosis-select 'id 'nodes nil t))))
            (gnosis-test-node-retained--journal-adopted)))))))

(provide 'gnosis-test-node-retained)
;;; gnosis-test-node-retained.el ends here
