;;; gnosis-test-journal.el --- Tests for gnosis-journal.el  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Journal files, entry creation and location, navigation, link following
;; and source task collection.  Every journal lives in a disposable vault.

;;; Code:

(require 'gnosis-test-journal-selection)

(defmacro gnosis-test-journal--with (&rest body)
  "Run BODY in a disposable vault whose titled entries need no template."
  (declare (indent 0) (debug t))
  `(gnosis-test-journal-selection--with-files
     (let ((gnosis-journal-templates '(("Empty" . (lambda () "")))))
       ,@body)))

(defun gnosis-test-journal--write (name &rest content)
  "Write CONTENT to NAME, relative to the journal directory; return the path."
  (let ((file (expand-file-name name gnosis-journal-dir)))
    (make-directory (file-name-directory file) t)
    (with-temp-file file (apply #'insert content))
    file))

(defun gnosis-test-journal--entry (title id &rest body)
  "Return a level-1 entry TITLE with ID and BODY."
  (concat (format "* %s\n:PROPERTIES:\n:ID: %s\n:END:\n" title id)
          (apply #'concat body)))

(defun gnosis-test-journal--narrow (heading)
  "Visit HEADING in the current buffer and narrow to its subtree."
  (widen)
  (goto-char (point-min))
  (re-search-forward (concat "^\\*+ " (regexp-quote heading) "$"))
  (org-narrow-to-subtree))

(defun gnosis-test-journal--dates ()
  "Return the current buffer's level-1 titles in order."
  (org-with-wide-buffer
   (org-element-map (org-element-parse-buffer) 'headline
     (lambda (headline)
       (and (= (org-element-property :level headline) 1)
            (org-element-property :raw-value headline))))))

(defmacro gnosis-test-journal--without-epa (&rest body)
  "Evaluate BODY without EPA handlers.
Name-only `.org.gpg' fixtures are not encryption proof."
  (declare (indent 0) (debug t))
  `(let ((file-name-handler-alist
          (rassq-delete-all 'epa-file-handler
                            (copy-sequence file-name-handler-alist))))
     ,@body))

;;; Journal file setting

(ert-deftest gnosis-test-journal-file-setting ()
  "Each setting selects its file under the journal directory, never the cwd."
  (pcase-dolist (`(,setting ,gpg ,expected)
                 `((,(default-value 'gnosis-journal-file) nil "journal.org")
                   (,(default-value 'gnosis-journal-file) t "journal.org.gpg")
                   ("daily.org" nil "daily.org")
                   ("journal.org" t "journal.org")
                   (absolute nil "../outside.org")
                   (nil nil "Topic.org")))
    (ert-info ((format "Setting %S, gpg %S" setting gpg))
      (gnosis-test-journal--with
        (let* ((file (expand-file-name expected gnosis-journal-dir))
               (gnosis-journal-file (if (eq setting 'absolute) file setting))
               (gnosis-journal-as-gpg gpg)
               (gnosis-nodes-timestring nil)
               (default-directory (file-name-as-directory
                                   (expand-file-name "cwd" gnosis-dir)))
               (decoy (expand-file-name (file-name-nondirectory file))))
          (make-directory default-directory t)
          (gnosis-test-journal--without-epa
            (gnosis-journal-find "Topic")
            (should (equal buffer-file-name file))
            (should (org-id-get (point-max)))
            (should (string-match-p (if setting "^\\* Topic$" "#\\+title: Topic")
                                    (buffer-string)))
            (unless (equal expected "journal.org")
              (should-not (get-file-buffer
                           (expand-file-name "journal.org" gnosis-journal-dir))))
            (write-region "#+title: Decoy\n" nil decoy)
            (when setting
              (save-buffer)
              (should (gnosis-nodes--journal-file-p file))
              (should-not (gnosis-nodes--journal-file-p decoy))))))))
  (let ((gnosis-journal-dir "/tmp/literal/")
        (gnosis-journal-file " spaced.org "))
    (should (equal (gnosis-journal--configured-file) "/tmp/literal/ spaced.org "))))

(ert-deftest gnosis-test-journal-file-setting-rejected ()
  "Unusable settings are refused before anything is read, visited or written."
  (dolist (setting '(directory fifo 1 ""))
    (ert-info ((format "setting %S" setting))
      (unless (and (eq setting 'fifo) (not (executable-find "mkfifo")))
        (ert-info ((format "Setting %S" setting))
          (gnosis-test-journal--with
            (let* ((path (expand-file-name "target" gnosis-journal-dir))
                   (gnosis-journal-file
                    (pcase setting
                      ('directory (make-directory path) path)
                      ('fifo (should (zerop (call-process "mkfifo" nil nil nil path)))
                             path)
                      (_ setting)))
                   (files (directory-files gnosis-journal-dir))
                   (buffers (buffer-list)))
              (cl-letf (((symbol-function 'insert-file-contents)
                         (lambda (&rest _) (error "Read a rejected journal"))))
                (should-error (gnosis-journal) :type 'user-error)
                (should-error (gnosis-journal-find "Topic") :type 'user-error)
                (should-error (gnosis-journal-db-sync t) :type 'user-error))
              (should (equal (buffer-list) buffers))
              (should (equal (directory-files gnosis-journal-dir) files)))))))))

;;; Finding and locating entries

(ert-deftest gnosis-test-journal-find-reuses-unsaved-heading ()
  "Finding an unsaved entry again neither duplicates it nor drops its text."
  (gnosis-test-journal--with
    (gnosis-journal-find "Draft")
    (let ((id (org-id-get)))
      (insert "unsaved body\n")
      (gnosis-journal-find "Draft")
      (should (equal (org-id-get) id))
      (should (equal (gnosis-test-journal--dates) '("Draft")))
      (should (string-match-p "unsaved body" (buffer-string)))
      (should (buffer-modified-p)))))

(ert-deftest gnosis-test-journal-find-create-while-narrowed ()
  "A new title from a narrowed subheading is appended at the end of the file."
  (gnosis-test-journal--with
    (find-file (gnosis-test-journal--write
                "journal.org"
                (gnosis-test-journal--entry "2026-01-01" "d1"
                                            "** Goals\nkeep\n** Notes\nkeep\n")
                (gnosis-test-journal--entry "2026-01-05" "d5")))
    (gnosis-test-journal--narrow "Goals")
    (gnosis-journal-find "2026-01-03")
    (should-not (buffer-narrowed-p))
    ;; Existing bytes stay in front: no header, nothing reordered.
    (should (string-prefix-p (gnosis-test-journal-selection--read buffer-file-name)
                             (buffer-string)))
    (should (equal (org-get-heading t t t t) "2026-01-03"))
    (should (org-id-get))
    (should (equal (gnosis-test-journal--dates)
                   '("2026-01-01" "2026-01-05" "2026-01-03")))
    (gnosis-test-journal--narrow "2026-01-01")
    (should (search-forward "** Notes\nkeep" nil t))))

(ert-deftest gnosis-test-journal-open-existing-entry ()
  "The live heading wins over root IDs and stale or renamed index rows."
  (dolist (case '(root-id stale-row renamed))
    (ert-info ((format "Case %S" case))
      (gnosis-test-journal--with
        (let* ((today (format-time-string "%Y-%m-%d"))
               (file (gnosis-test-journal--write
                      "journal.org"
                      (if (eq case 'root-id) ":PROPERTIES:\n:ID: root\n:END:\n" "")
                      "#+title: Journal\n"
                      (gnosis-test-journal--entry today "live" "body\n"))))
          (pcase case
            ('root-id (gnosis-nodes-update-file file t))
            ('stale-row (gnosis--insert-into
                         'journal `(["stale" "missing.org" ,today 1 nil "0" "h"])))
            ('renamed
             (gnosis-nodes-update-file file)
             (find-file file)
             (goto-char (point-min))
             (re-search-forward today)
             (replace-match "2001-02-03")
             (should-error (gnosis-journal--visit-existing-date today)
                           :type 'user-error)))
          (if (eq case 'renamed)
              (gnosis-journal-find "2001-02-03")
            (gnosis-journal))
          (should (equal buffer-file-name file))
          (should (equal (org-entry-get nil "ID") "live"))
          (should (= (length (gnosis-test-journal--dates)) 1)))))))

(ert-deftest gnosis-test-journal-ambiguous-entry-refused ()
  "Duplicate IDs or dates, and non-calendar dates, are refused without edits."
  (pcase-dolist (`(,date . ,text)
                 `(("2026-01-01" . ,(concat (gnosis-test-journal--entry "2026-01-01" "dup")
                                            (gnosis-test-journal--entry "2026-01-02" "dup")))
                   ("2026-01-01" . "* 2026-01-01\nfirst\n* 2026-01-01\nsecond\n")
                   ("2026-02-31" . "")
                   ("nope" . "")))
    (ert-info ((format "Date %S in %S" date text))
      (gnosis-test-journal--with
        (let ((file (gnosis-test-journal--write "journal.org" text)))
          (should-error (gnosis-journal-date date) :type 'user-error)
          (find-file file)
          (should (equal (buffer-string) text)))))))

(ert-deftest gnosis-test-journal-failed-creation-leaves-no-half-entry ()
  "A cancelled, invalid or failing template writes and inserts nothing."
  (dolist (layout '(t nil))
    (ert-info ((format "layout %S" layout))
      (dolist (failure '(cancel result expand destination database))
        (ert-info ((format "Layout %S, failure %S" layout failure))
          (gnosis-test-journal--with
            (let* ((gnosis-journal-file layout)
                   (gnosis-journal-dir gnosis-journal-dir)
                   (gnosis-db gnosis-db)
                   (gnosis-nodes-timestring nil)
                   (target (expand-file-name (if layout "journal.org" "Half.org")
                                             gnosis-journal-dir))
                   (journal gnosis-journal-dir)
                   (other (expand-file-name "other/" gnosis-dir))
                   (draft (and layout (find-file-noselect target)))
                   (decoy (generate-new-buffer " *decoy*"))
                   (gnosis-journal-templates
                    (list (cons "T" (lambda ()
                                      (pcase failure
                                        ('result 7)
                                        ('expand "{*} Notes\n")
                                        ;; One change each: either one
                                        ;; alone must refuse the write.
                                        (_ (cond ((eq failure 'database)
                                                  (setq gnosis-db nil))
                                                 (layout (setq gnosis-journal-file
                                                               "other.org"))
                                                 (t (setq gnosis-journal-dir other)))
                                           (set-buffer decoy)
                                           ""))))))
                   (expand (symbol-function 'gnosis-org-expand-headings)))
              (make-directory other t)
              (when draft (with-current-buffer draft (insert "unsaved draft\n")))
              (unwind-protect
                  (cl-letf (((symbol-function 'gnosis-nodes-select-template)
                             (if (eq failure 'cancel)
                                 (lambda (&rest _) (user-error "Canceled"))
                               (lambda (templates) (funcall (cdar templates)))))
                            ((symbol-function 'gnosis-org-expand-headings)
                             (if (eq failure 'expand)
                                 (lambda (&rest _) (error "Expand failed"))
                               expand)))
                    (should-error (gnosis-journal-find "Half")
                                  :type (if (eq failure 'expand) 'error 'user-error))
                    (should-not (directory-files journal nil "org\\'"))
                    (should-not (directory-files other nil "org\\'"))
                    (should (equal (with-current-buffer decoy (buffer-string)) ""))
                    (if draft
                        (with-current-buffer draft
                          (should (equal (buffer-string) "unsaved draft\n"))
                          (should (buffer-modified-p)))
                      (should-not (get-file-buffer target))))
                (kill-buffer decoy)))))))))

;;; Inserting links

(ert-deftest gnosis-test-journal-insert-new-entry ()
  "Inserting a link to a new title creates a followable, unsaved entry."
  (dolist (layout '(t nil))
    (ert-info ((format "Layout %S" layout))
      (gnosis-test-journal--with
        (let ((gnosis-journal-file layout)
              (gnosis-nodes-timestring nil)
              (gnosis-nodes-completing-read-func (lambda (&rest _) "Linked")))
          (with-temp-buffer
            (org-mode)
            (gnosis-journal-insert nil)
            (should-not (directory-files gnosis-journal-dir nil "org\\'"))
            (let ((id (caar (gnosis-test-journal-selection--links))))
              (should id)
              (dolist (follow '(org-open-at-point gnosis-nodes-goto-id))
                (ert-info ((format "follow %S" follow))
                  (save-window-excursion
                    (save-current-buffer
                      (goto-char (point-min))
                      (funcall follow)
                      (should (equal (org-id-get) id))
                      (should (buffer-modified-p))
                      (should (string-match-p (if layout "^\\* Linked$" "#\\+title: Linked")
                                              (buffer-string))))))))))))))

(ert-deftest gnosis-test-journal-insert-into-same-journal ()
  "Inserting from inside the journal keeps point, narrowing and other entries."
  (dolist (narrow '(nil "Goals"))
    (ert-info ((format "narrow %S" narrow))
      (dolist (title '("2026-01-01" "Linked"))
        (ert-info ((format "Narrow %S, target %S" narrow title))
          (gnosis-test-journal--with
            (let ((block (gnosis-test-journal--entry "2026-01-01" "d1" "alpha\n"))
                  (gnosis-nodes-completing-read-func (lambda (&rest _) title)))
              (find-file (gnosis-test-journal--write
                          "journal.org" block
                          (gnosis-test-journal--entry
                           "2026-01-05" "d5"
                           (concat "** Goals\n:PROPERTIES:\n:ID: goals\n:END:\n"
                                   "HERE\n** Notes\nkeep\n"))))
              (when narrow (gnosis-test-journal--narrow narrow))
              (goto-char (point-min))
              (search-forward "HERE")
              (let ((start (point-min)))
                (gnosis-journal-insert nil)
                (should (equal (point-min) start))
                (should (equal (org-get-heading t t t t) "Goals"))
                (let ((id (if (equal title "Linked")
                              (org-with-wide-buffer
                               (goto-char (point-min))
                               (re-search-forward "^\\* Linked$")
                               (org-id-get))
                            "d1")))
                  (should (stringp id))
                  (should-not (member id '("d5" "goals")))
                  (should (string-search (format "HERE[[id:%s][%s]]" id title)
                                         (buffer-string)))))
              (should (equal (gnosis-test-journal--dates)
                             (append '("2026-01-01" "2026-01-05")
                                     (and (equal title "Linked") '("Linked")))))
              (org-with-wide-buffer
               (goto-char (point-min))
               (should (search-forward block nil t))
               (should (search-forward "** Notes\nkeep\n" nil t))))))))))

(ert-deftest gnosis-test-journal-follow-id-widens ()
  "Following a journal or source task ID reaches it inside a narrowed buffer."
  (dolist (kind '(journal task))
    (ert-info ((format "Target %S" kind))
      (gnosis-test-journal--with
        (let* ((tasks (expand-file-name "tasks.org" gnosis-dir))
               (gnosis-journal-todo-files (list tasks))
               (journal (gnosis-test-journal--write
                         "journal.org" "* 2026-01-01\n** Goals\nkeep\n"
                         (gnosis-test-journal--entry "2026-02-05" "feb")))
               (file (if (eq kind 'task) tasks journal))
               (id (if (eq kind 'task) "task-one" "feb")))
          (with-temp-file tasks
            (insert "* Other\nkeep\n"
                    (gnosis-test-journal--entry "TODO Target" "task-one")))
          (find-file file)
          (gnosis-test-journal--narrow (if (eq kind 'task) "Other" "Goals"))
          (if (eq kind 'task)
              (find-file journal)
            (switch-to-buffer (generate-new-buffer " *origin*"))
            (org-mode))
          (goto-char (point-max))
          (insert "[[id:" id "][link]]\n")
          (forward-line -1)
          (org-open-at-point)
          (should (equal buffer-file-name file))
          (should-not (buffer-narrowed-p))
          (should (equal (org-entry-get nil "ID") id)))))))

(ert-deftest gnosis-test-journal-missing-id-leaves-journal-unopened ()
  "Resolving an unknown ID never visits, and so never decrypts, the journal."
  (gnosis-test-journal--with
    (let ((journal (gnosis-test-journal--write
                    "journal.org" (gnosis-test-journal--entry "2026-01-01" "d1"))))
      (with-temp-buffer
        (org-mode)
        (insert "[[id:not-a-journal-id][x]]\n")
        (goto-char (point-min))
        (should-error (org-open-at-point))
        (should-error (gnosis-nodes-goto-id "not-a-journal-id")))
      (should-not (find-buffer-visiting journal)))))

;;; Navigation and archives

(ert-deftest gnosis-test-journal-previous-next ()
  "Previous and next visit the enclosing day's neighbours and create nothing."
  (gnosis-test-journal--with
    (find-file (gnosis-test-journal--write
                "journal.org"
                (gnosis-test-journal--entry "2026-01-05" "d5")
                (gnosis-test-journal--entry "2025-12-30" "d0")
                (gnosis-test-journal--entry "2026-01-03" "d3" "** Goals\nFocus.\n")
                (gnosis-test-journal--entry "2026-01-09" "d9")
                (gnosis-test-journal--entry "2026-01-01" "d1")))
    (pcase-dolist (`(,key . ,ids) '(("p" "d1" "d0") ("n" "d5" "d9")))
      (ert-info ((format "key %S, ids %S" key ids))
        (gnosis-test-journal--narrow "Goals")
        (dolist (id ids)
          (ert-info ((format "id %S" id))
            (call-interactively (keymap-lookup gnosis-journal-prefix-map key))
            (should (equal (org-entry-get nil "ID") id))))
        (should-error (call-interactively
                       (keymap-lookup gnosis-journal-prefix-map key))
                      :type 'user-error)))
    (should (= (length (gnosis-test-journal--dates)) 5))))

(ert-deftest gnosis-test-journal-indexed-archive-navigates ()
  "An archive indexed under a root-ID title is found and navigated to."
  (gnosis-test-journal--with
    (let ((current (gnosis-test-journal--write
                    "journal.org" "#+title: Daily\n"
                    (gnosis-test-journal--entry "2001-02-03" "d3")))
          (archive (gnosis-test-journal--write
                    "old.org" ":PROPERTIES:\n:ID: root\n:END:\n#+title: Journal\n"
                    (gnosis-test-journal--entry "2001-02-01" "d1"))))
      (gnosis-nodes-update-file current)
      (gnosis-nodes-update-file archive)
      (when-let* ((buffer (get-file-buffer archive))) (kill-buffer buffer))
      (string-match "\\(kept\\)" "kept")
      (should (equal (gnosis-journal--title-date "Journal:2001-02-01") "2001-02-01"))
      (should-not (gnosis-journal--title-date "Journal:2001-02-31"))
      (should (equal (match-string 1 "kept") "kept"))
      (gnosis-journal-find "2001-02-01")
      (should (equal buffer-file-name archive))
      (should (equal (org-entry-get nil "ID") "d1"))
      (gnosis-journal-find "2001-02-03")
      (gnosis-journal-previous)
      (should (equal (org-entry-get nil "ID") "d1"))
      (gnosis-journal-next)
      (should (equal (org-entry-get nil "ID") "d3"))
      (should (equal (gnosis-test-journal--dates) '("2001-02-03"))))))

(ert-deftest gnosis-test-journal-creation-does-not-read-archives ()
  "Creating a date reads no unrelated retained file."
  (gnosis-test-journal--with
    (dotimes (i 8)
      (gnosis-test-journal--write (format "old-%d.org" i)
                                  (format "#+title: 2000-01-%02d\n" (1+ i))))
    (let ((read (symbol-function 'insert-file-contents)))
      (cl-letf (((symbol-function 'insert-file-contents)
                 (lambda (file &rest args)
                   (should-not (string-match-p "old-" file))
                   (apply read file args))))
        (gnosis-journal-find "2026-02-02")
        (should (equal (gnosis-journal--date-at-point) "2026-02-02"))))))

(ert-deftest gnosis-test-journal-retained-daily-file-keeps-identity ()
  "A dated file not yet indexed owns its day: no second entry, no rewrite."
  (pcase-dolist (`(,name ,id)
                 '(("2026-01-01.org" "legacy-root")
                   ("202601011200--2026-01-01.org" "legacy-root")
                   ("2026-01-01.org" nil)
                   ("202601011200--2026-01-01.org" nil)
                   ("2026-01-01.org.gpg" nil)
                   (today nil)))
    (ert-info ((format "File %S, ID %S" name id))
      (gnosis-test-journal--with
        (let* ((date (if (eq name 'today) (format-time-string "%Y-%m-%d")
                       "2026-01-01"))
               (text (concat (and id (format ":PROPERTIES:\n:ID: %s\n:END:\n" id))
                             "#+title: " date "\n* Reflection\nKeep.\n"))
               (gnosis-nodes-completing-read-func (lambda (&rest _) "Empty")))
          (gnosis-test-journal--without-epa
            (let ((file (gnosis-test-journal--write
                         (if (eq name 'today) (concat date ".org") name) text)))
              (dolist (synced '(nil t))
                (ert-info ((format "synced %S" synced))
                  (when synced
                    (gnosis-journal-db-sync t)
                    (kill-buffer (current-buffer)))
                  (if (eq name 'today) (gnosis-journal) (gnosis-journal-date date))
                  (should (equal buffer-file-name file))
                  (should (org-before-first-heading-p))
                  (should (equal (org-entry-get nil "ID") id))
                  (should (equal (gnosis-journal--date-at-point) date))
                  (should-not (buffer-modified-p))
                  (should (equal (buffer-string) text))
                  (should (equal (directory-files gnosis-journal-dir nil "org")
                                 (list (file-name-nondirectory file)))))))))))))

(ert-deftest gnosis-test-journal-separate-files-keep-root-identity ()
  "A separate file with ordinary sections keeps its root ID across commands."
  (gnosis-test-journal--with
    (let ((gnosis-journal-file nil)
          (gnosis-nodes-completing-read-func (lambda (&rest _) "Empty")))
      (gnosis-journal-date "2003-04-05")
      (let ((file buffer-file-name)
            (id (org-entry-get (point-min) "ID")))
        (goto-char (point-max))
        (insert "* Reflection\nAn unsaved section.\n")
        (gnosis-journal-capture "A later reflection.")
        (should (equal buffer-file-name file))
        (should (string-match-p "An unsaved section" (buffer-string)))
        (save-buffer)
        (gnosis-journal-date "2003-04-08")
        (gnosis-journal-previous)
        (should (equal buffer-file-name file))
        (should (equal (org-entry-get (point-min) "ID") id)))
      (gnosis-journal-find "A named journal")
      (let ((file buffer-file-name)
            (id (org-entry-get (point-min) "ID")))
        (save-buffer)
        (kill-buffer (current-buffer))
        (gnosis-journal-find "A named journal")
        (should (equal buffer-file-name file))
        (should (equal (org-entry-get nil "ID") id))))))

(ert-deftest gnosis-test-journal-narrowed-study-date ()
  "Study from a narrowed section uses the enclosing date and keeps the view."
  (require 'gnosis-study)
  (pcase-dolist (`(,text . ,section)
                 '(("* 2026-01-03\n** Goals\nFocus.\n* 2026-01-05\n" . "Goals")
                   ("#+title: 2026-01-03\n* Reflection\nKeep.\n" . "Reflection")))
    (ert-info ((format "text %S, section %S" text section))
      (with-temp-buffer
        (org-mode)
        (insert text)
        (gnosis-test-journal--narrow section)
        (let ((start (point-min)) seen)
          (cl-letf (((symbol-function 'gnosis-study-day)
                     (lambda (date &rest _) (setq seen date))))
            (call-interactively (keymap-lookup gnosis-journal-prefix-map "s")))
          (should (equal seen 20260103))
          (should (equal (point-min) start)))))))

(ert-deftest gnosis-test-journal-sync-reads-each-source-once ()
  "A forced sync covers retained files and counts a symlinked journal once."
  (gnosis-test-journal--with
    (let ((old (gnosis-test-journal--write "old.org" "#+title: 2000-01-01\n"))
          (other (gnosis-test-journal--write "other.org" "#+title: 2000-01-02\n"))
          (gnosis-journal-file (expand-file-name "journal.org" gnosis-journal-dir))
          seen)
      (make-symbolic-link old gnosis-journal-file)
      (cl-letf (((symbol-function 'gnosis-nodes-update-file)
                 (lambda (file &rest _) (push (file-truename file) seen))))
        (gnosis-journal-db-sync t))
      (should (equal (sort seen #'string<)
                     (mapcar #'file-truename (list old other)))))))

;;; Source tasks

(ert-deftest gnosis-test-journal-todos-collection ()
  "Tasks for a date come from files and directories once, as checkboxes."
  (gnosis-test-journal--with
    (let* ((tasks (gnosis-test-journal--write
                   "../tasks/tasks.org"
                   "#+todo: TODO NEXT | DONE\n"
                   "* TODO Selected\nSCHEDULED: <2001-02-03 Sat>\n"
                   "* TODO Other day\nSCHEDULED: <2001-02-04 Sun>\n"
                   (gnosis-test-journal--entry "TODO Linked" "task-id")
                   "* NEXT Second keyword\n* DONE Finished\n"))
           (more (gnosis-test-journal--write "../more.org" "* TODO Elsewhere\n"))
           (gnosis-journal-todo-files
            (list (file-name-directory tasks) (concat more ".gone") tasks more))
           (gnosis-journal-bullet-point-char "-"))
      (pcase-dolist (`(,keywords . ,extra)
                     '((("TODO")) (("TODO" "NEXT") "- [ ] Second keyword")))
        (ert-info ((format "keywords %S, extra %S" keywords extra))
          (let ((gnosis-journal-todo-keywords keywords))
            (should (equal (sort (split-string (gnosis-journal-todos "2001-02-03")
                                               "\n" t)
                                 #'string<)
                           (append '("- [ ] Elsewhere") extra '("- [ ] Selected"
                                           "- [ ] [[id:task-id][Linked]]")))))))
      (let ((gnosis-journal-todo-keywords '("WAIT")))
        (should (equal (gnosis-journal-todos) ""))
        (should (equal (gnosis-journal-get-todos '()) nil))))))

(ert-deftest gnosis-test-journal-checked-items ()
  "Checked items, nested ones included, are listed in order."
  (with-temp-buffer
    (org-mode)
    (insert "* H\n+ [X] First\n  + [X] Child\n+ [ ] Open\n+ [X] Last\n")
    (should (equal (mapcar (lambda (item) (car (split-string item "\n")))
                           (gnosis-journal-get-checked-items
                            (org-element-parse-buffer)))
                   '("First" "Child" "Last")))))

(ert-deftest gnosis-test-journal-obsolete-completion-writes-nothing ()
  "Old title-based completion entry points never touch a task file."
  (gnosis-test-journal--with
    (let* ((text "* TODO Exercise\n")
           (tasks (gnosis-test-journal--write "../tasks.org" text))
           (gnosis-journal-todo-files (list tasks)))
      (with-suppressed-warnings ((obsolete gnosis-journal-mark-todo-as-done
                                           gnosis-journal--update-todos))
        (should-error (gnosis-journal-mark-todo-as-done "Exercise")
                      :type 'user-error)
        (gnosis-journal--update-todos
         (gnosis-test-journal--write
          "journal.org" "* " (format-time-string "%Y-%m-%d")
          "\n+ [X] Exercise\n")))
      (should-not (find-buffer-visiting tasks))
      (should (equal (gnosis-test-journal-selection--read tasks) text)))))

(ert-deftest gnosis-test-journal-insert-task-source-edited-during-prompt ()
  "A source edited while choosing or confirming a task receives no ID."
  (dolist (prompt '(select confirm))
    (ert-info ((format "Edited at %S" prompt))
      (gnosis-test-journal--with
        (let* ((tasks (gnosis-test-journal--write "../tasks.org"
                                                  "* TODO Alpha\n* TODO Beta\n"))
               (gnosis-journal-todo-files (list tasks))
               (source (find-file-noselect tasks))
               (edit (lambda () (with-current-buffer source
                                  (erase-buffer)
                                  (insert "* TODO Alpha\n"))))
               (gnosis-nodes-completing-read-func
                (lambda (_ choices &rest _)
                  (when (eq prompt 'select) (funcall edit))
                  (car choices))))
          (cl-letf (((symbol-function 'y-or-n-p)
                     (lambda (&rest _)
                       (when (eq prompt 'confirm) (funcall edit))
                       t)))
            (with-temp-buffer
              (should-error (gnosis-journal-insert-task) :type 'user-error)))
          (with-current-buffer source
            (should (equal (buffer-string) "* TODO Alpha\n"))))))))

(provide 'gnosis-test-journal)

;;; gnosis-test-journal.el ends here
