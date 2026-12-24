;;; gnosis-test-journal-capture-alias.el --- Physical journal owners -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Public capture, template and source-task insertion through file aliases.

;;; Code:

(require 'gnosis-test-journal-selection)

(defun gnosis-test-journal-capture-alias--configure (kind file)
  "Configure KIND of alias to FILE and return its name."
  (let ((alias (expand-file-name "configured.org" gnosis-journal-dir)))
    (setq gnosis-journal-file
          (pcase kind
            ('symlink (make-symbolic-link file alias) alias)
            ('hardlink (add-name-to-file file alias) alias)
            (_ file)))))

(defun gnosis-test-journal-capture-alias--prepare (file)
  "Visit FILE, rename its date in a dirty buffer, and narrow within it."
  (find-file file)
  (rename-buffer (generate-new-buffer-name "Journal owner"))
  (goto-char (point-min))
  (search-forward "2001-02-03")
  (replace-match "2001-02-04")
  (goto-char (point-max))
  (insert "** Detail\nUnsaved prose\n* TODO Source task\n* 2001-02-05\nSibling\n")
  (goto-char (point-min))
  (search-forward "** Detail")
  (beginning-of-line)
  (org-narrow-to-subtree))

(defun gnosis-test-journal-capture-alias--snapshot ()
  "Return full text and the current buffer's edit and view state."
  (list (save-restriction (widen) (buffer-string))
        buffer-file-name major-mode (point) (point-min) (point-max)
        (buffer-modified-p) (buffer-chars-modified-tick)))

(ert-deftest gnosis-test-journal-capture-alias-public-insertion ()
  "All public insertion routes use the dirty physical owner, not disk text."
  (dolist (kind '(canonical symlink hardlink))
    (dolist (command '(gnosis-journal-capture gnosis-journal-add-todo
                      gnosis-journal-insert-template gnosis-journal-insert-task))
      (gnosis-test-journal-selection--with-files
        (let* ((file (gnosis-test-journal-selection--file "journal.org" "2001-02-03" "day"))
               (alias (gnosis-test-journal-capture-alias--configure kind file))
               (disk (gnosis-test-journal-selection--read file))
               (index (gnosis-nodes-select '* 'journal))
               (gnosis-journal-todo-files (list alias))
               (gnosis-journal-templates '(("Prose" . (lambda () "Template prose\n"))))
               (gnosis-nodes-completing-read-func (lambda (_ choices &rest _) (car choices))))
          (gnosis-test-journal-capture-alias--prepare file)
          (let ((owner (current-buffer)))
            (should (equal (nth 2 (gnosis-journal--unique-entry "2001-02-04")) alias))
            (cl-letf (((symbol-function 'read-string-from-buffer)
                       (lambda (&rest _) "Accepted prose\nSecond line Ελληνικά"))
                      ((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
              (call-interactively command))
            (should (eq (current-buffer) owner))
            (should (equal buffer-file-name file))
            (should (equal (gnosis-journal--date-at-point) "2001-02-04"))
            (should (buffer-modified-p))
            (should (string-match-p "Unsaved prose" (buffer-string)))
            (pcase command
              ('gnosis-journal-insert-template
               (insert "Writable after template\n")
               (should (equal (gnosis-journal--date-at-point) "2001-02-04")))
              ('gnosis-journal-insert-task
               (let ((id (caar (gnosis-test-journal-selection--links))))
                 (should id)
                 (save-excursion
                   (goto-char (point-min))
                   (search-forward "* TODO Source task")
                   (should (equal (org-id-get) id)))))
              (_ (should (string-match-p "Accepted prose\nSecond line Ελληνικά" (buffer-string)))))
            (should (equal disk (gnosis-test-journal-selection--read file)))
            (should (equal disk (gnosis-test-journal-selection--read alias)))
            (should (equal index (gnosis-nodes-select '* 'journal)))
            (let ((text (buffer-string)))
              (save-buffer)
              (kill-buffer)
              (find-file file)
              (should (equal text (buffer-string))))))))))

(ert-deftest gnosis-test-journal-capture-alias-new-date ()
  "Creating today's date uses an already visited canonical journal."
  (dolist (kind '(canonical symlink hardlink))
    (gnosis-test-journal-selection--with-files
      (let* ((file (gnosis-test-journal-selection--file "journal.org" "2001-02-03" "day"))
             (alias (gnosis-test-journal-capture-alias--configure kind file))
             (gnosis-journal-new-entry-template "Prose")
             (gnosis-journal-templates '(("Prose" . (lambda () "Template prose\n")))))
        (gnosis-test-journal-capture-alias--prepare file)
        (let ((owner (current-buffer))
              (disk (gnosis-test-journal-selection--read file)))
          (with-temp-buffer (gnosis-journal-capture "New date prose"))
          (with-current-buffer owner
            (should (equal buffer-file-name file))
            (should (string-match-p "New date prose" (buffer-string)))
            (should (string-match-p "Template prose" (buffer-string)))
            (should (string-match-p "Unsaved prose" (buffer-string))))
          (should (equal (nth 2 (gnosis-journal--unique-entry
                                (format-time-string "%Y-%m-%d"))) alias))
          (should (equal disk (gnosis-test-journal-selection--read file))))))))

(ert-deftest gnosis-test-journal-capture-alias-prompt-ownership ()
  "Input cannot retarget an alias owner, even to another name of its file."
  (dolist (kind '(symlink hardlink))
    (dolist (command '(gnosis-journal-capture gnosis-journal-insert-template
                      gnosis-journal-insert-task))
      (dolist (change '(destination database file mode text target))
        (gnosis-test-journal-selection--with-files
          (let* ((file (gnosis-test-journal-selection--file "journal.org" "2001-02-03" "day"))
                 (alias (gnosis-test-journal-capture-alias--configure kind file))
                 (gnosis-journal-todo-files (list alias))
                 (disk (gnosis-test-journal-selection--read file))
                 (index (gnosis-nodes-select '* 'journal))
                 (original-db gnosis-db)
                 (foreign-db (gnosis-sqlite-open (expand-file-name "other.db" gnosis-dir))))
            (unwind-protect
                (progn
                  (let ((gnosis-db foreign-db)) (gnosis-db-init))
                  (gnosis-test-journal-capture-alias--prepare file)
                  (let* ((owner (current-buffer))
                         after
                         (change-owner
                          (lambda ()
                            (with-current-buffer owner
                              (pcase change
                                ('destination (setq gnosis-journal-file "other.org"))
                                ('database (setq gnosis-db foreign-db))
                                ('file (set-visited-file-name alias t))
                                ('mode (fundamental-mode))
                                ('text (insert "Successor prose\n"))
                                ('target
                                 (let ((replacement (expand-file-name "replacement.org" gnosis-nodes-dir))
                                       (text (car (gnosis-test-journal-capture-alias--snapshot))))
                                   (with-temp-file replacement (insert text))
                                   (delete-file alias)
                                   (if (eq kind 'symlink)
                                       (make-symbolic-link replacement alias)
                                     (add-name-to-file replacement alias)))))
                              (setq after (gnosis-test-journal-capture-alias--snapshot)))))
                         (gnosis-nodes-completing-read-func
                          (lambda (_ choices &rest _)
                            (funcall change-owner)
                            (car choices))))
                    (cl-letf (((symbol-function 'read-string-from-buffer)
                               (lambda (&rest _) (funcall change-owner) "Refused prose")))
                      (should-error (call-interactively command) :type 'user-error))
                    (with-current-buffer owner
                      (should (equal after (gnosis-test-journal-capture-alias--snapshot))))
                    (when (eq change 'target)
                      (should (equal (car after) (gnosis-test-journal-selection--read alias)))))
                  (should (equal disk (gnosis-test-journal-selection--read file)))
                  (let ((gnosis-db original-db))
                    (should (equal index (gnosis-nodes-select '* 'journal))))
                  (let ((gnosis-db foreign-db))
                    (should-not (gnosis-nodes-select '* 'journal))))
              (setq gnosis-db original-db)
              (gnosis-sqlite-close foreign-db))))))))

(ert-deftest gnosis-test-journal-capture-alias-template-callback ()
  "Template callbacks keep unchanged owners and refuse retired owners."
  (dolist (kind '(canonical symlink hardlink))
    (dolist (change '(rename file mode))
      (gnosis-test-journal-selection--with-files
        (let* ((file (gnosis-test-journal-selection--file "journal.org" "2001-02-03" "day"))
               (alias (gnosis-test-journal-capture-alias--configure kind file))
               (disk (gnosis-test-journal-selection--read file))
               (gnosis-journal-templates
                (list (cons "Callback"
                            (lambda ()
                              (pcase change
                                ('rename (rename-buffer (generate-new-buffer-name "Still owned")))
                                ('file (set-visited-file-name (if (equal file alias)
                                                                 (concat file ".other") alias) t))
                                ('mode (fundamental-mode)))
                              "Template callback prose\n")))))
          (gnosis-test-journal-capture-alias--prepare file)
          (if (eq change 'rename)
              (progn
                (gnosis-journal-insert-template "Callback")
                (should (string-match-p "Template callback prose" (buffer-string))))
            (let ((before (car (gnosis-test-journal-capture-alias--snapshot))))
              (should-error (gnosis-journal-insert-template "Callback") :type 'user-error)
              (should (equal before (car (gnosis-test-journal-capture-alias--snapshot))))))
          (should (equal disk (gnosis-test-journal-selection--read file))))))))

(ert-deftest gnosis-test-journal-capture-alias-id-callback ()
  "New-date ID callbacks preserve exact file association and mode checks."
  (dolist (kind '(canonical symlink hardlink))
    (dolist (change '(rename file mode))
      (gnosis-test-journal-selection--with-files
        (let* ((file (gnosis-test-journal-selection--file "journal.org" "2001-02-03" "day"))
               (alias (gnosis-test-journal-capture-alias--configure kind file))
               (disk (gnosis-test-journal-selection--read file)))
          (gnosis-test-journal-capture-alias--prepare file)
          (let* ((owner (current-buffer))
                 (before (car (gnosis-test-journal-capture-alias--snapshot)))
                 (org-property-changed-functions
                  (list (lambda (property _value)
                          (when (and (equal property "ID") (eq (current-buffer) owner))
                            (pcase change
                              ('rename (rename-buffer (generate-new-buffer-name "Still owned")))
                              ('file (set-visited-file-name (if (equal file alias)
                                                               (concat file ".other") alias) t))
                              ('mode (fundamental-mode))))))))
            (with-temp-buffer
              (if (eq change 'rename)
                  (gnosis-journal-capture "ID callback prose")
                (should-error (gnosis-journal-capture "ID callback prose") :type 'user-error)))
            (with-current-buffer owner
              (if (eq change 'rename)
                  (should (string-match-p "ID callback prose" (buffer-string)))
                (should (equal before (car (gnosis-test-journal-capture-alias--snapshot))))))
            (should (equal disk (gnosis-test-journal-selection--read file)))))))))

(ert-deftest gnosis-test-journal-capture-alias-source-association ()
  "An aliased task source retains its original file and mode during input."
  (dolist (kind '(symlink hardlink))
    (dolist (change '(rename file mode))
      (gnosis-test-journal-selection--with-files
        (let* ((file (gnosis-test-journal-selection--file "journal.org" "2001-02-03" "day"))
               (tasks (expand-file-name "tasks.org" gnosis-nodes-dir))
               (alias (expand-file-name "tasks-alias.org" gnosis-nodes-dir))
               (gnosis-journal-todo-files (list alias)))
          (with-temp-file tasks (insert "* TODO Source task\n"))
          (if (eq kind 'symlink) (make-symbolic-link tasks alias)
            (add-name-to-file tasks alias))
          (let* ((source (find-file-noselect tasks))
                 (gnosis-nodes-completing-read-func
                  (lambda (_ choices &rest _)
                    (with-current-buffer source
                      (pcase change
                        ('rename (rename-buffer (generate-new-buffer-name "Source owner")))
                        ('file (set-visited-file-name alias t))
                        ('mode (fundamental-mode))))
                    (car choices))))
            (gnosis-test-journal-capture-alias--prepare file)
            (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
              (if (eq change 'rename)
                  (progn
                    (call-interactively #'gnosis-journal-insert-task)
                    (should (caar (gnosis-test-journal-selection--links))))
                (should-error (call-interactively #'gnosis-journal-insert-task) :type 'user-error)
                (with-current-buffer source
                  (should (equal (buffer-string) "* TODO Source task\n")))))
            (should (equal (gnosis-test-journal-selection--read tasks)
                           "* TODO Source task\n"))))))))

(provide 'gnosis-test-journal-capture-alias)
;;; gnosis-test-journal-capture-alias.el ends here
