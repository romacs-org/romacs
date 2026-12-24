;;; gnosis-test-note-guards.el --- Notes keep what was written -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Journal entries, tags, the note index and library notes: nothing written is
;; lost, doubled or put into another note, and a no changes nothing.

;;; Code:

(require 'ert)
(require 'gnosis-test-helpers)
(require 'gnosis-journal)
(require 'gnosis-library)
(require 'gnosis-library-cite)

(defmacro gnosis-test-notes--with-vault (&rest body)
  "Run BODY in a fresh vault, killing only the buffers of its files."
  (declare (indent 0) (debug t))
  `(gnosis-test-with-db
     (let* ((gnosis-nodes-dir (expand-file-name "nodes/" gnosis-dir))
            (gnosis-journal-dir (expand-file-name "journal/" gnosis-nodes-dir))
            (gnosis-journal-file t) (gnosis-journal-todo-files nil)
            (gnosis-journal-new-entry-template nil)
            (gnosis-nodes-timestring nil) (org-id-track-globally nil)
            (make-backup-files nil) (create-lockfiles nil))
       (make-directory gnosis-journal-dir t)
       (save-window-excursion
         (unwind-protect (progn ,@body)
           (dolist (buffer (buffer-list))
             (when-let* ((file (buffer-file-name buffer))
                         ((file-in-directory-p file gnosis-dir)))
               (with-current-buffer buffer (set-buffer-modified-p nil))
               (kill-buffer buffer))))))))

(defun gnosis-test-notes--write (name text)
  "Write TEXT into the vault's file NAME and return its path."
  (let ((file (expand-file-name name gnosis-nodes-dir)))
    (make-directory (file-name-directory file) t)
    (write-region text nil file nil 'silent)
    file))

(defun gnosis-test-notes--node (id title &rest body)
  "Return the text of a note with ID, TITLE and BODY."
  (concat ":PROPERTIES:\n:ID: " id "\n:END:\n#+title: " title "\n" (apply #'concat body)))

(defun gnosis-test-notes--text (file)
  "Return FILE's text on disk."
  (with-temp-buffer (insert-file-contents file) (buffer-string)))

;;; Journal

(ert-deftest gnosis-notes-journal-entry-synced-during-the-template-is-not-doubled ()
  (gnosis-test-notes--with-vault
    (cl-letf (((symbol-function 'gnosis-nodes-select-template)
               (lambda (&rest _)
                 (write-region "#+title: Journal\n* Ward round\nFrom the laptop\n" nil
                               (gnosis-journal--file) nil 'silent)
                 "Template")))
      (gnosis-journal-find "Ward round"))
    (should (equal "#+title: Journal\n* Ward round\nFrom the laptop\n" (buffer-string)))
    (should (looking-at-p "\\* Ward round"))))

(ert-deftest gnosis-notes-template-stays-out-of-the-journal-when-another-file-shows-the-date ()
  (gnosis-test-notes--with-vault
    (let ((gnosis-journal-templates '(("Plan" . (lambda () "Plan text\n")))))
      (gnosis-journal-date "2026-09-13")
      (let ((journal (current-buffer)) (before (buffer-string)))
        (find-file (gnosis-test-notes--write "../agenda.org" "* 2026-09-13\nExam\n"))
        (should (equal '(user-error "Not in the selected journal entry")
                       (should-error (gnosis-journal-insert-template "Plan"))))
        (should (equal "* 2026-09-13\nExam\n" (buffer-string)))
        (should (equal before (with-current-buffer journal (buffer-string))))))))

(ert-deftest gnosis-notes-quit-capture-keeps-the-draft ()
  (gnosis-test-notes--with-vault
    (let ((gnosis-journal-templates '(("Ask" . (lambda () (signal 'quit nil)))))
          (gnosis-journal-new-entry-template "Ask")
          draft)
      (unwind-protect
          (progn
            (cl-letf (((symbol-function 'display-buffer) (lambda (buffer &rest _) (setq draft buffer))))
              (should (eq 'quit (condition-case nil (gnosis-journal-capture "A long thought")
                                  (quit 'quit)))))
            (should (equal "A long thought" (with-current-buffer draft (buffer-string)))))
        (when draft (kill-buffer draft)))
      (should-not (file-exists-p (gnosis-journal--file))))))

(ert-deftest gnosis-notes-declined-task-id-changes-nothing ()
  (gnosis-test-notes--with-vault
    (let* ((file (gnosis-test-notes--write "../tasks.org" "* TODO Read chapter 3\n"))
           (gnosis-journal-todo-files (list file))
           (gnosis-journal-todo-keywords '("TODO"))
           (gnosis-nodes-completing-read-func (lambda (_prompt tasks) (car tasks)))
           (source (find-file-noselect file)))
      (gnosis-journal-date "2026-09-13")
      (let ((before (buffer-string)))
        (cl-letf (((symbol-function 'y-or-n-p) #'ignore))
          (should (equal '(user-error "Canceled") (should-error (gnosis-journal-insert-task)))))
        (should (equal before (buffer-string)))
        (should (equal "* TODO Read chapter 3\n"
                       (with-current-buffer source (buffer-string))))))))

;;; Tags

(ert-deftest gnosis-notes-tags-join-the-note-or-heading-they-are-added-to ()
  (gnosis-test-notes--with-vault
    (find-file (gnosis-test-notes--write
                "heart.org"
                (gnosis-test-notes--node
                 "heart" "Heart" "#+filetags: :organ:\n#+filetags: :chest:\n"
                 "* Valves :part:\n** Mitral :left:\n:PROPERTIES:\n:ID: mitral\n:END:\nText\n")))
    (search-forward "Text")
    (gnosis-nodes-insert-tags '("exam"))
    (org-back-to-heading t)
    (gnosis-nodes-insert-filetag "hard")
    (should (equal '("exam" "hard" "left") (sort (copy-sequence (org-get-tags nil t)) #'string<)))
    ;; A narrowed view adds to the note's own line.
    (org-narrow-to-subtree)
    (goto-char (point-max))
    (gnosis-nodes-insert-filetag "week-1")
    (widen)
    (should (string-prefix-p
             (gnosis-test-notes--node "heart" "Heart" "#+filetags: :organ:chest:week-1:\n* Valves ")
             (buffer-string)))
    (goto-char (point-min))
    (should (= 1 (how-many "#\\+filetags:")))))

;;; The index

(ert-deftest gnosis-notes-forced-rebuild-asks-first-and-reads-unsaved-notes ()
  (gnosis-test-notes--with-vault
    (let ((file (gnosis-test-notes--write "heart.org" (gnosis-test-notes--node "heart" "Heart")))
          (answer nil))
      (gnosis-nodes-update-file file)
      (find-file file)
      (search-forward "title: Heart")
      (insert " and vessels")
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) answer)))
        (gnosis-nodes-db-force-sync)
        (should (equal '("Heart") (gnosis-select 'title 'nodes nil t)))
        (setq answer t)
        (gnosis-nodes-db-force-sync)
        (should (equal '("Heart and vessels") (gnosis-select 'title 'nodes nil t)))))))

(ert-deftest gnosis-notes-moved-note-is-not-dropped-from-the-index ()
  (gnosis-test-notes--with-vault
    (let ((file (gnosis-test-notes--write "heart.org" (gnosis-test-notes--node "heart" "Heart"))))
      (gnosis-nodes-update-file file)
      (make-directory (expand-file-name "organs" gnosis-nodes-dir))
      (rename-file file (expand-file-name "organs/" gnosis-nodes-dir))
      (cl-letf (((symbol-function 'y-or-n-p) #'always))
        (should (string-prefix-p "Unresolved basename node index"
                                 (cadr (should-error (gnosis-nodes-delete-file file)
                                                     :type 'user-error)))))
      (should (equal '("heart") (gnosis-select 'id 'nodes nil t))))))

(ert-deftest gnosis-notes-declined-duplicate-note-links-nothing ()
  (gnosis-test-notes--with-vault
    (gnosis-test-notes--write "Heart.org" (gnosis-test-notes--node "other" "Another heart"))
    (let ((gnosis-nodes-completing-read-func (lambda (&rest _) "Heart")))
      (with-temp-buffer
        (org-mode)
        (cl-letf (((symbol-function 'y-or-n-p) #'ignore))
          (should (equal '(user-error "Aborted: duplicate filename")
                         (should-error (gnosis-nodes-insert nil)))))
        (should (equal "" (buffer-string)))))))

;;; Library notes

(ert-deftest gnosis-notes-library-note-survives-moving-and-relocating ()
  (gnosis-test-notes--with-vault
    (let* ((first (gnosis-test-notes--write "../a.pdf" "a"))
           (moved (gnosis-test-notes--write "../odd\\1name.pdf" "b"))
           (source (gnosis-library-add first '(:title "Καρδιά")))
           (id (plist-get source :id))
           (note (expand-file-name "heart.org" gnosis-nodes-dir)))
      (rename-file (plist-get source :node-file) note)
      (gnosis-nodes-db-sync t)
      (let ((text (gnosis-test-notes--text note)))
        (gnosis-library-relocate id moved)
        (should (equal moved (plist-get (gnosis-library-source id) :file)))
        (should (equal text (string-replace (abbreviate-file-name moved)
                                            (abbreviate-file-name first)
                                            (gnosis-test-notes--text note))))))))

(ert-deftest gnosis-notes-two-sources-with-one-name-are-cited-apart ()
  (gnosis-test-notes--with-vault
    (let ((ids (mapcar (lambda (name)
                         (plist-get (gnosis-library-add
                                     (gnosis-test-notes--write (concat "../" name) name)
                                     '(:title "Anatomy"))
                                    :id))
                       '("a.pdf" "b.pdf"))))
      (dolist (id ids)
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (_prompt labels &rest _)
                     (seq-find (lambda (label) (string-search id label))
                               (mapcar #'car labels) "Anatomy")))
                  ((symbol-function 'read-number) (lambda (&rest _) 3)))
          (should (equal (list id 3) (gnosis-library-cite-read))))))))

(provide 'gnosis-test-note-guards)
;;; gnosis-test-note-guards.el ends here
