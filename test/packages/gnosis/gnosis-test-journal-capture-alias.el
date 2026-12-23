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

(ert-deftest gnosis-test-journal-capture-alias-new-date ()
  "Creating today's date uses an already visited canonical journal."
  (dolist (kind '(canonical symlink hardlink))
    (ert-info ((format "kind %S" kind))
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
            (should (equal disk (gnosis-test-journal-selection--read file)))))))))

(ert-deftest gnosis-test-journal-capture-alias-cancel ()
  "Cancellation preserves dirty narrowed owners and never writes to disk."
  (dolist (kind '(canonical symlink hardlink))
    (ert-info ((format "kind %S" kind))
      (dolist (command '(gnosis-journal-capture gnosis-journal-insert-template
                        gnosis-journal-insert-task))
        (ert-info ((format "command %S" command))
          (gnosis-test-journal-selection--with-files
            (let* ((file (gnosis-test-journal-selection--file "journal.org" "2001-02-03" "day"))
                   (alias (gnosis-test-journal-capture-alias--configure kind file))
                   (gnosis-journal-todo-files (list alias))
                   (gnosis-nodes-completing-read-func (lambda (&rest _) (signal 'quit nil)))
                   (disk (gnosis-test-journal-selection--read file))
                   (index (gnosis-nodes-select '* 'journal)))
              (gnosis-test-journal-capture-alias--prepare file)
              (let ((before (gnosis-test-journal-capture-alias--snapshot)))
                (cl-letf (((symbol-function 'read-string-from-buffer)
                           (lambda (&rest _) (signal 'quit nil))))
                  (should (condition-case nil
                              (progn (call-interactively command) nil)
                            (quit t))))
                (should (equal before (gnosis-test-journal-capture-alias--snapshot)))
                (should (equal disk (gnosis-test-journal-selection--read file)))
                (should (equal index (gnosis-nodes-select '* 'journal)))))))))))

(ert-deftest gnosis-test-journal-capture-alias-prompt-ownership ()
  "Input cannot retarget an alias owner, even to another name of its file."
  (dolist (kind '(symlink hardlink))
    (ert-info ((format "kind %S" kind))
      (dolist (command '(gnosis-journal-capture gnosis-journal-insert-template
                        gnosis-journal-insert-task))
        (ert-info ((format "command %S" command))
          (dolist (change '(destination database file mode text target))
            (ert-info ((format "change %S" change))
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
                    (gnosis-sqlite-close foreign-db)))))))))))

(ert-deftest gnosis-test-journal-capture-alias-callbacks ()
  "Template and ID callbacks keep a renamed owner and refuse a retired one."
  (dolist (callback '(template id))
    (ert-info ((format "callback %S" callback))
      (dolist (kind '(canonical symlink hardlink))
        (ert-info ((format "kind %S" kind))
          (dolist (change '(rename file mode))
            (ert-info ((format "%S callback, %S, %S" callback kind change))
              (gnosis-test-journal-selection--with-files
                (let* ((file (gnosis-test-journal-selection--file "journal.org" "2001-02-03" "day"))
                       (alias (gnosis-test-journal-capture-alias--configure kind file))
                       (disk (gnosis-test-journal-selection--read file))
                       (retire
                        (lambda ()
                          (pcase change
                            ('rename (rename-buffer (generate-new-buffer-name "Still owned")))
                            ('file (set-visited-file-name
                                    (if (equal file alias) (concat file ".other") alias) t))
                            ('mode (fundamental-mode)))))
                       (gnosis-journal-templates
                        `(("Callback" . ,(lambda ()
                                           (funcall retire)
                                           "Callback prose\n")))))
                  (gnosis-test-journal-capture-alias--prepare file)
                  (let* ((owner (current-buffer))
                         (before (car (gnosis-test-journal-capture-alias--snapshot)))
                         (org-property-changed-functions
                          (and (eq callback 'id)
                               (list (lambda (property _value)
                                       (when (and (equal property "ID")
                                                  (eq (current-buffer) owner))
                                         (funcall retire))))))
                         (run (lambda ()
                                (if (eq callback 'template)
                                    (gnosis-journal-insert-template "Callback")
                                  (with-temp-buffer
                                    (gnosis-journal-capture "Callback prose"))))))
                    (if (eq change 'rename)
                        (funcall run)
                      (should-error (funcall run) :type 'user-error))
                    (with-current-buffer owner
                      (if (eq change 'rename)
                          (should (string-match-p "Callback prose" (buffer-string)))
                        (should (equal before
                                       (car (gnosis-test-journal-capture-alias--snapshot))))))
                    (should (equal disk (gnosis-test-journal-selection--read file)))))))))))))

(ert-deftest gnosis-test-journal-capture-alias-source-association ()
  "An aliased task source retains its original file and mode during input."
  (dolist (kind '(symlink hardlink))
    (ert-info ((format "kind %S" kind))
      (dolist (change '(rename file mode))
        (ert-info ((format "change %S" change))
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
                               "* TODO Source task\n"))))))))))

(defun gnosis-test-journal-capture-alias--insertion (kind command)
  "Run COMMAND in KIND's physical owner outside the journal directory."
  (gnosis-test-journal-selection--with-files
    (let ((file (expand-file-name "external-journal.org" gnosis-nodes-dir)))
      (with-temp-file file
        (insert "#+title: Journal\n* 2001-02-03\n:PROPERTIES:\n:ID: day\n:END:\nBody\n"))
      (let* ((alias (gnosis-test-journal-capture-alias--configure kind file))
             (gnosis-journal-todo-files (list alias))
             (gnosis-journal-templates '(("Prose" . (lambda () "Template prose\n"))))
             (gnosis-nodes-completing-read-func (lambda (_ choices &rest _) (car choices))))
        (gnosis-test-journal-capture-alias--prepare file)
        (gnosis-nodes-mode 1)
        (let ((owner (current-buffer))
              (disk (gnosis-test-journal-selection--read file))
              (index (gnosis-nodes-select '* 'journal)))
          (should (eq (find-buffer-visiting alias) owner))
          (should (equal (nth 2 (gnosis-journal--unique-entry "2001-02-04")) alias))
          (cl-letf (((symbol-function 'read-string-from-buffer)
                     (lambda (&rest _) "Accepted prose\nSecond line Ελληνικά"))
                    ((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
            (call-interactively command))
          (should (eq (current-buffer) owner))
          (should (equal buffer-file-name file))
          (should (equal (gnosis-journal--date-at-point) "2001-02-04"))
          (should (buffer-modified-p))
          (should-not (gnosis-journal--unique-entry (format-time-string "%Y-%m-%d")))
          (save-excursion
            (goto-char (point-min))
            (search-forward
             (pcase command
               ('gnosis-journal-insert-template "Template prose")
               ('gnosis-journal-insert-task "[[id:")
               ('gnosis-journal-add-todo "[ ] Accepted prose\nSecond line Ελληνικά")
               (_ "Accepted prose\nSecond line Ελληνικά")))
            (should (equal (gnosis-journal--date-at-point) "2001-02-04")))
          (when (eq command 'gnosis-journal-insert-template)
            (insert "Writable after template\n")
            (should (equal (gnosis-journal--date-at-point) "2001-02-04")))
          (when (eq command 'gnosis-journal-insert-task)
            (let ((links (gnosis-test-journal-selection--links)))
              (should (= (length links) 1))
              (should (equal (cadar links) "Source task"))
              (save-excursion
                (goto-char (point-min))
                (search-forward "* TODO Source task")
                (should (equal (org-id-get) (caar links))))))
          (org-with-wide-buffer
           (goto-char (point-min))
           (should (search-forward "** Detail\nUnsaved prose\n" nil t))
           (should (search-forward "* 2001-02-05\nSibling\n" nil t))
           (should (eobp))
           (should (= (how-many "^\\* " (point-min) (point-max)) 3)))
          (should (equal disk (gnosis-test-journal-selection--read file)))
          (should (equal disk (gnosis-test-journal-selection--read alias)))
          (should (equal index (gnosis-nodes-select '* 'journal)))
          (widen)
          (let ((text (buffer-substring-no-properties (point-min) (point-max))))
            (save-buffer)
            (kill-buffer)
            (find-file alias)
            (should (equal text (buffer-substring-no-properties (point-min) (point-max))))
            (should (equal text (gnosis-test-journal-selection--read file)))))))))

(ert-deftest gnosis-test-journal-capture-alias-public-insertion ()
  "Every insertion command writes the dirty physical owner, never disk."
  (dolist (kind '(canonical symlink hardlink))
    (dolist (command '(gnosis-journal-capture gnosis-journal-add-todo
                       gnosis-journal-insert-template gnosis-journal-insert-task))
      (ert-info ((format "%S through %S" command kind))
        (gnosis-test-journal-capture-alias--insertion kind command)))))

(provide 'gnosis-test-journal-capture-alias)
;;; gnosis-test-journal-capture-alias.el ends here
