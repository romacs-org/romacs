;;; gnosis-test-journal-templates.el --- Journal writing tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Templates, quick capture, local todos, role routing and source task links,
;; in both single-file and separate-file journals.

;;; Code:

(require 'gnosis-test-journal-selection)

(defmacro gnosis-test-journal-templates--with-layouts (&rest body)
  "Run BODY with fresh single-file and separate-file journals."
  (declare (indent 0) (debug t))
  `(dolist (layout '(t nil))
     (ert-info ((format "Layout %S" layout))
       (gnosis-test-journal-selection--with-files
         (let ((gnosis-journal-file layout)
               (gnosis-nodes-timestring nil)
               (gnosis-nodes-completing-read-func (lambda (&rest _) "Default")))
           ,@body)))))

(defun gnosis-test-journal-templates--roles (&optional roles title)
  "Return a heading TITLE declaring ROLES, both by default."
  (format "{*} %s\n:PROPERTIES:\n:GNOSIS_JOURNAL_ROLES: %s\n:END:\n"
          (or title "Inbox") (or roles "thoughts todos")))

(defun gnosis-test-journal-templates--command (key &optional note)
  "Press prefix KEY, answering the note reader with NOTE and confirming."
  (cl-letf (((symbol-function 'read-string-from-buffer)
             (lambda (prompt initial)
               (should (equal prompt (if (equal key "c") "Thought " "Todo ")))
               (should (equal initial ""))
               note))
            ((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
    (call-interactively (keymap-lookup gnosis-journal-prefix-map key))))

(defun gnosis-test-journal-templates--expect (text date &optional heading)
  "Require TEXT under entry DATE, and under HEADING when non-nil."
  (save-excursion
    (goto-char (point-min))
    (should (search-forward text nil t))
    (should (equal (gnosis-journal--date-at-point) date))
    (when heading
      (should (equal (if (org-before-first-heading-p) date
                       (org-get-heading t t t t))
                     heading)))))

(defun gnosis-test-journal-templates--recovery (note)
  "Require a displayed recovery buffer holding NOTE, then kill it."
  (let ((buffer (seq-find (lambda (buffer)
                            (and (string-prefix-p "*Gnosis journal recovery*"
                                                  (buffer-name buffer))
                                 (with-current-buffer buffer
                                   (equal (buffer-string) note))))
                          (buffer-list))))
    (should buffer)
    (should (get-buffer-window buffer))
    (with-current-buffer buffer (set-buffer-modified-p nil))
    (kill-buffer buffer)))

;;; Writing

(ert-deftest gnosis-test-journal-templates-free-form-default ()
  "A new date has no generated body or template prompt, even on reopen."
  (gnosis-test-journal-templates--with-layouts
    (let ((gnosis-nodes-completing-read-func
           (lambda (&rest _) (ert-fail "Unexpected template prompt"))))
      (gnosis-journal-date "2001-02-03")
      (should-not (string-match-p "Daily Notes\\|Goals\\|Study" (buffer-string)))
      (gnosis-journal-capture "Free writing Ελληνικά")
      (let ((text (buffer-string)) (file buffer-file-name))
        (save-buffer)
        (kill-buffer)
        (gnosis-journal-date "2001-02-03")
        (should (equal buffer-file-name file))
        (should (equal (buffer-string) text))))))

(ert-deftest gnosis-test-journal-templates-automatic-once-and-date ()
  "The configured template runs once per new date and collects that date's tasks."
  (gnosis-test-journal-templates--with-layouts
    (let* ((tasks (expand-file-name "tasks.org" gnosis-dir))
           (gnosis-journal-todo-files (list tasks))
           (calls 0)
           (gnosis-journal-templates
            (cons (cons "Mine" (lambda ()
                                 (cl-incf calls)
                                 (concat "{*} My section\n" (gnosis-journal-todos))))
                  gnosis-journal-templates))
           (gnosis-journal-new-entry-template "Mine"))
      (with-temp-file tasks
        (insert "* TODO Selected\nSCHEDULED: <2001-02-03 Sat>\n"
                "* TODO Today only\nSCHEDULED: <"
                (format-time-string "%Y-%m-%d") ">\n"))
      (gnosis-journal-date "2001-02-03")
      (should (string-match-p (if layout "^\\*\\* My section\n.*Selected"
                                "^\\* My section\n.*Selected")
                              (buffer-string)))
      (should-not (string-match-p "Today only" (buffer-string)))
      (let ((text (buffer-string)))
        (save-buffer)
        (kill-buffer)
        (gnosis-journal-date "2001-02-03")
        (should (= calls 1))
        (should (equal (buffer-string) text))))))

(ert-deftest gnosis-test-journal-templates-ordinary-writing-keeps-body ()
  "Typing after insertion stays writable, dated and clear of the next date."
  (dolist (template '("Default" "Prose" "Newline" "Blank line"))
    (ert-info ((format "template %S" template))
      (dolist (following '(t nil))
        (ert-info ((format "following %S" following))
          (gnosis-test-journal-templates--with-layouts
            (ert-info ((format "Template %s, following %S" template following))
              (gnosis-journal-date "2001-02-03")
              (when following
                (gnosis-journal-date "2001-02-04")
                (gnosis-journal-capture "Following date")
                (gnosis-journal-date "2001-02-04"))
              (let ((sibling (and following
                                  (buffer-substring-no-properties (point) (point-max))))
                    (gnosis-journal-templates
                     (append gnosis-journal-templates
                             '(("Prose" . (lambda () "{*} Section\nTemplate prose"))
                               ("Newline" . (lambda () "{*} Section\nTemplate prose\n"))
                               ("Blank line" . (lambda () "{*} Section\nTemplate prose\n\n")))))
                    (gnosis-nodes-completing-read-func (lambda (&rest _) template))
                    (heading (if (equal template "Default") "Goals" "Section")))
                (gnosis-journal-date "2001-02-03")
                (call-interactively (keymap-lookup gnosis-journal-prefix-map "i"))
                ;; Type at the returned point: navigating could hide a cursor
                ;; left on a metadata line.
                (mapc (lambda (character)
                        (let ((last-command-event character))
                          (self-insert-command 1)))
                      "Ordinary Ελληνικά")
                (should (equal (buffer-substring-no-properties
                                (line-beginning-position) (line-end-position))
                               "Ordinary Ελληνικά"))
                (should (equal (org-get-heading t t t t) heading))
                (should (equal (gnosis-journal--date-at-point) "2001-02-03"))
                (unless (equal template "Default")
                  (should (string-match-p "Template prose\n+Ordinary" (buffer-string))))
                (gnosis-journal-add-todo "Later local task")
                (gnosis-journal-capture "Later thought")
                (dolist (text '("Ordinary Ελληνικά" "Later local task" "Later thought"))
                  (gnosis-test-journal-templates--expect text "2001-02-03"))
                (when following
                  (gnosis-journal-date "2001-02-04")
                  (should (equal sibling
                                 (buffer-substring-no-properties (point) (point-max)))))))))))))

(ert-deftest gnosis-test-journal-templates-explicit-depth-and-save ()
  "Insertion from a nested section keeps prose, ID and roles unambiguous."
  (gnosis-test-journal-templates--with-layouts
    (gnosis-journal-date "2001-02-03")
    (gnosis-journal-capture "Retain free prose")
    (let ((id (org-entry-get (if layout (point) (point-min)) "ID")))
      (gnosis-journal-insert-template "Goals")
      (goto-char (point-max))
      (insert (if layout "*** Nested\nretained\n" "** Nested\nretained\n"))
      (org-narrow-to-subtree)
      (let ((gnosis-nodes-completing-read-func (lambda (&rest _) "Study")))
        (call-interactively (keymap-lookup gnosis-journal-prefix-map "i")))
      (widen)
      (should (string-match-p (if layout "^\\*\\* Study$" "^\\* Study$")
                              (buffer-string)))
      (should (string-match-p "Retain free prose" (buffer-string)))
      (should (string-match-p "retained" (buffer-string)))
      (gnosis-journal-capture "Inside study")
      (gnosis-test-journal-templates--expect "Inside study" "2001-02-03" "Study")
      (let ((text (buffer-string)))
        (dolist (name '("Day reflection" "Default"))
          (ert-info ((format "name %S" name))
            (should-error (gnosis-journal-insert-template name) :type 'user-error)))
        (should (equal text (buffer-string)))
        (save-buffer)
        (kill-buffer)
        (gnosis-journal-date "2001-02-03")
        (should (equal (org-id-get) id))
        (should (equal text (buffer-string)))))))

(ert-deftest gnosis-test-journal-templates-refused-input-keeps-draft ()
  "A quit, invalid or empty template and note leave dates, text and view alone."
  (gnosis-test-journal-templates--with-layouts
    (cl-letf (((symbol-function 'read-string-from-buffer)
               (lambda (&rest _) (signal 'quit nil))))
      (should (condition-case nil
                  (progn (call-interactively #'gnosis-journal-capture) nil)
                (quit t))))
    (should-not (gnosis-journal--entries))
    (gnosis-journal-date "2001-02-03")
    (goto-char (point-max))
    (insert (if layout "** Existing\nText\n" "* Existing\nText\n"))
    (org-narrow-to-subtree)
    (let ((text (buffer-string))
          (pos (point))
          (buffer (current-buffer))
          (gnosis-journal-templates
           (append gnosis-journal-templates
                   '(("Bad" . ignore)
                     ("Quit" . (lambda () (signal 'quit nil)))))))
      (dolist (name '("Missing" "Bad" "Quit"))
        (ert-info ((format "Template %s" name))
          (dolist (action (list (lambda () (gnosis-journal-insert-template name))
                                (lambda ()
                                  (let ((gnosis-journal-new-entry-template name))
                                    (gnosis-journal-date "2001-02-04")))))
            (ert-info ((format "action %S" action))
              (should (eq (if (equal name "Quit") 'quit 'user-error)
                          (condition-case err (progn (funcall action) nil)
                            ((user-error quit) (car err)))))))))
      (dolist (answer '("   " quit))
        (ert-info ((format "answer %S" answer))
          (cl-letf (((symbol-function 'read-string-from-buffer)
                     (lambda (&rest _)
                       (if (eq answer 'quit) (signal 'quit nil) answer))))
            (should (eq (if (eq answer 'quit) 'quit 'user-error)
                        (condition-case err
                            (progn (call-interactively #'gnosis-journal-capture) nil)
                          ((user-error quit) (car err))))))))
      (let ((gnosis-nodes-completing-read-func
             (lambda (&rest _) (signal 'quit nil))))
        (should (condition-case nil
                    (progn (call-interactively #'gnosis-journal-insert-template) nil)
                  (quit t))))
      (should (eq (current-buffer) buffer))
      (should (buffer-narrowed-p))
      (should (buffer-modified-p))
      (should (= pos (point)))
      (should (equal text (buffer-string)))
      (should-not (gnosis-journal--unique-entry "2001-02-04")))
    (widen)
    (let ((all (buffer-string)))
      (gnosis-journal-insert-template "Empty")
      (should (equal all (buffer-string))))))

(ert-deftest gnosis-test-journal-templates-prompt-owns-entry ()
  "Visiting another date during a prompt cannot retarget the input."
  (gnosis-test-journal-templates--with-layouts
    (gnosis-journal-date "2001-02-03")
    (gnosis-journal-capture "First day")
    (let ((first (current-buffer)))
      (gnosis-journal-date "2001-02-04")
      (gnosis-journal-capture "Second day")
      (gnosis-journal-date "2001-02-03")
      (let ((gnosis-nodes-completing-read-func
             (lambda (&rest _)
               (gnosis-journal-date "2001-02-04") "Study")))
        (call-interactively #'gnosis-journal-insert-template))
      (with-current-buffer first
        (gnosis-test-journal-templates--expect "Study" "2001-02-03"))
      (gnosis-journal-date "2001-02-03")
      (cl-letf (((symbol-function 'read-string-from-buffer)
                 (lambda (&rest _)
                   (gnosis-journal-date "2001-02-04") "Owned note")))
        (call-interactively #'gnosis-journal-capture))
      (gnosis-test-journal-templates--expect "Owned note" "2001-02-03"))))

(ert-deftest gnosis-test-journal-routing-late-changes-retain-input ()
  "Owner or configuration changes during input refuse and keep the draft."
  (dolist (command '(gnosis-journal-capture gnosis-journal-add-todo
                     gnosis-journal-insert-template))
    (ert-info ((format "command %S" command))
      (dolist (change '(text mode file replacement destination config template))
        (ert-info ((format "change %S" change))
          (gnosis-test-journal-templates--with-layouts
            (ert-info ((format "Command %s, change %S" command change))
              (gnosis-journal-date "2001-02-03")
              (let* ((owner (current-buffer))
                     (file buffer-file-name)
                     (note "Retained Ελληνικά\nsecond line")
                     (edit (lambda ()
                             (pcase change
                               ('text (insert "Unrelated edit\n"))
                               ('mode (fundamental-mode))
                               ('file (set-visited-file-name (concat file ".new") t))
                               ('replacement
                                (set-buffer-modified-p nil)
                                (kill-buffer owner)
                                (find-file file)
                                (insert "Replacement draft\n"))
                               ('destination (setq gnosis-journal-file "elsewhere.org"))
                               ('config (setq gnosis-journal-as-gpg t))
                               ('template
                                (setq gnosis-journal-new-entry-template "Empty")))))
                     (gnosis-nodes-completing-read-func
                      (lambda (&rest _) (funcall edit) "Study")))
                (cl-letf (((symbol-function 'read-string-from-buffer)
                           (lambda (&rest _) (funcall edit) note)))
                  (should-error (call-interactively command) :type 'user-error))
                (unless (eq command 'gnosis-journal-insert-template)
                  (gnosis-test-journal-templates--recovery note))
                (when (buffer-live-p owner)
                  (with-current-buffer owner
                    (should-not (string-match-p "Retained\\|Study" (buffer-string)))
                    (when (eq change 'text)
                      (should (string-match-p "Unrelated edit" (buffer-string))))))))))))))

(ert-deftest gnosis-test-journal-routing-mutated-directory-string ()
  "In-place configuration edits cannot redirect a new separate date."
  (gnosis-test-journal-templates--with-layouts
    (let ((original (copy-sequence gnosis-journal-dir)))
      (cl-letf (((symbol-function 'read-string-from-buffer)
                 (lambda (&rest _)
                   (aset gnosis-journal-dir (1- (length gnosis-journal-dir)) ?x)
                   "Accepted draft")))
        (should-error (gnosis-journal-capture) :type 'user-error))
      (should-not (gnosis-journal--entries))
      (let ((gnosis-journal-dir original))
        (should-not (gnosis-journal--entries))))))

(ert-deftest gnosis-test-journal-routing-capture-buffer-input ()
  "Capture and local todo keep multiline input, unsaved and free of source tasks."
  (gnosis-test-journal-templates--with-layouts
    (gnosis-journal-date "2001-02-03")
    (gnosis-journal-insert-template "Goals")
    (let ((gnosis-journal-bullet-point-char "-")
          (note "  Greek Ελληνικά\n  continuation  "))
      (cl-letf (((symbol-function 'read-string)
                 (lambda (&rest _) (ert-fail "Unexpected minibuffer input")))
                ((symbol-function 'gnosis-journal-get-todos)
                 (lambda (&rest _) (ert-fail "Local todo collected source tasks"))))
        (gnosis-test-journal-templates--command "a" note)
        (gnosis-test-journal-templates--command "c" note))
      (gnosis-test-journal-templates--expect (concat "- [ ] " note "\n")
                                             "2001-02-03" "Goals")
      (should (string-suffix-p (concat note "\n") (buffer-string)))
      (should-not (string-match-p "\\[\\[id:" (buffer-string)))
      (should-not (file-exists-p buffer-file-name)))))

(ert-deftest gnosis-test-journal-routing-declared-roles ()
  "Roles come from a heading's own drawer; blocks and titles are opaque."
  (gnosis-test-journal-templates--with-layouts
    (gnosis-journal-date "2001-02-03")
    (let ((gnosis-journal-templates
           `(("Native" . ,(lambda ()
                            (concat
                             (gnosis-test-journal-templates--roles nil "Σκέψεις")
                             ":metaphor:\nOrdinary prose\n"
                             "#+begin_example\n,* Fake\n:GNOSIS_JOURNAL_ROLES: nonsense\n#+end_example\n"
                             "#+begin_verse\n:GNOSIS_JOURNAL_ROLES: nonsense\n#+end_verse\n"
                             ":LOGBOOK:\n:GNOSIS_JOURNAL_ROLES: nonsense\n:END:\n"
                             "{**} Child\nChild text\n{*} Daily Notes\nNot here\n"))))))
      (gnosis-journal-insert-template "Native"))
    (gnosis-journal-capture "Thought")
    (gnosis-journal-add-todo "Todo")
    (dolist (text '("Thought" "+ [ ] Todo"))
      (gnosis-test-journal-templates--expect text "2001-02-03" "Σκέψεις"))
    (should (string-match-p "Todo\n\\*+ Child" (buffer-string)))))

(ert-deftest gnosis-test-journal-routing-fallback-and-noninheritance ()
  "An unmarked date takes thoughts in its body; roles are not inherited."
  (gnosis-test-journal-templates--with-layouts
    (gnosis-journal-date "2001-02-03")
    (let ((org-use-property-inheritance t)
          messages)
      (goto-char (point-max))
      (insert (if layout "** Daily Notes\nOld\n** Inbox\n" "* Daily Notes\nOld\n* Inbox\n")
              ":PROPERTIES:\n:GNOSIS_JOURNAL_ROLES: todos\n:END:\n"
              (if layout "*** Child\n" "** Child\n"))
      (cl-letf (((symbol-function 'message)
                 (lambda (format-string &rest args)
                   (push (apply #'format format-string args) messages))))
        (gnosis-journal-capture "Fallback thought"))
      (should (member "No thoughts journal role; using the date body" messages))
      (gnosis-test-journal-templates--expect "Fallback thought" "2001-02-03"
                                             "2001-02-03")
      (gnosis-journal-add-todo "Noninherited todo")
      (gnosis-test-journal-templates--expect "Noninherited todo" "2001-02-03"
                                             "Inbox"))))

(ert-deftest gnosis-test-journal-routing-invalid-declarations ()
  "Invalid, duplicate or additive role declarations refuse without edits."
  (dolist (body (list (gnosis-test-journal-templates--roles "")
                      (gnosis-test-journal-templates--roles "thoughts thoughts")
                      (gnosis-test-journal-templates--roles "thoughts nope")
                      "{*} A\n:PROPERTIES:\n:GNOSIS_JOURNAL_ROLES: thoughts\n:GNOSIS_JOURNAL_ROLES: todos\n:END:\n"
                      "{*} A\n:PROPERTIES:\n:GNOSIS_JOURNAL_ROLES: thoughts\n:GNOSIS_JOURNAL_ROLES+: todos\n:END:\n"
                      (concat (gnosis-test-journal-templates--roles "thoughts")
                              (gnosis-test-journal-templates--roles "thoughts" "B"))
                      (concat (gnosis-test-journal-templates--roles "todos")
                              (gnosis-test-journal-templates--roles "todos" "B"))
                      "{*} A\n:PROPERTIES:\n:GNOSIS_JOURNAL_ROLES: thoughts\n"))
    (ert-info ((format "body %S" body))
      (gnosis-test-journal-templates--with-layouts
        (ert-info ((format "Body %S" body))
          (gnosis-journal-date "2001-02-03")
          (let ((gnosis-journal-templates `(("Bad" . ,(lambda () body))))
                (before (buffer-string)))
            (should-error (gnosis-journal-insert-template "Bad") :type 'user-error)
            (should (equal before (buffer-string))))
          (goto-char (point-max))
          (insert (gnosis-org-expand-headings body (if layout 2 1)))
          (let ((text (buffer-string)))
            (dolist (command '(gnosis-journal-capture gnosis-journal-add-todo))
              (ert-info ((format "command %S" command))
                (should-error (funcall command "Rejected") :type 'user-error)
                (should (equal text (buffer-string)))))))))))

(ert-deftest gnosis-test-journal-routing-sibling-root-defense ()
  "The resolver refuses a restriction holding two date siblings."
  (with-temp-buffer
    (org-mode)
    (insert "* 2001-02-03\n* 2001-02-04\n** Inbox\n:PROPERTIES:\n:GNOSIS_JOURNAL_ROLES: thoughts\n:END:\n")
    (should-error (gnosis-journal--role-position 'thoughts t) :type 'user-error)))

;;; Creating a date from a capture

(ert-deftest gnosis-test-journal-routing-new-date-from-capture ()
  "A refused note creates no date; an accepted one runs the template once."
  (dolist (command '(gnosis-journal-capture gnosis-journal-add-todo))
    (ert-info ((format "command %S" command))
      (gnosis-test-journal-templates--with-layouts
        (dolist (answer '("" "   " quit))
          (ert-info ((format "answer %S" answer))
            (cl-letf (((symbol-function 'read-string-from-buffer)
                       (lambda (&rest _)
                         (if (eq answer 'quit) (signal 'quit nil) answer))))
              (should (eq (if (eq answer 'quit) 'quit 'user-error)
                          (condition-case err
                              (progn (call-interactively command) nil)
                            ((user-error quit) (car err))))))
            (should-not (gnosis-journal--entries))))
        (let* ((calls 0)
               (gnosis-journal-new-entry-template "Mine")
               (gnosis-journal-templates
                `(("Mine" . ,(lambda ()
                               (cl-incf calls)
                               (gnosis-test-journal-templates--roles))))))
          (funcall command "Accepted")
          (should (= calls 1))
          (gnosis-test-journal-templates--expect
           "Accepted" (format-time-string "%Y-%m-%d") "Inbox")
          (should-not (file-exists-p buffer-file-name)))))))

(ert-deftest gnosis-test-journal-routing-new-template-refusal ()
  "A bad, quitting or meddling template creates no date and keeps the note.
A bad one is also refused before a source task gets an ID."
  (dolist (change '(invalid additive quit mutation config destination))
    (ert-info ((format "change %S" change))
      (gnosis-test-journal-templates--with-layouts
        (ert-info ((format "Change %S" change))
          (gnosis-journal-date "2001-02-03")
          (let* ((owner (current-buffer))
                 (source (expand-file-name "tasks.org" gnosis-dir))
                 (gnosis-journal-todo-files (list source))
                 (gnosis-nodes-completing-read-func (lambda (_ choices) (car choices)))
                 (gnosis-journal-new-entry-template "Mine")
                 (gnosis-journal-templates
                  `(("Mine"
                     . ,(lambda ()
                          (pcase change
                            ('invalid (gnosis-test-journal-templates--roles "wrong"))
                            ('additive
                             "{*} X\n:PROPERTIES:\n:GNOSIS_JOURNAL_ROLES+: todos\n:END:\n")
                            ('quit (signal 'quit nil))
                            (_ (pcase change
                                 ('mutation (with-current-buffer owner
                                              (insert "Other edit")))
                                 ('config (setq gnosis-journal-new-entry-template "Empty"))
                                 ('destination
                                  (setq gnosis-journal-file "elsewhere.org")))
                               "{*} Section\n")))))))
            (if (and (eq change 'mutation) (not layout))
                ;; An edit in another separate date does not retire this one.
                (with-temp-buffer (gnosis-journal-capture "Accepted"))
              (with-temp-buffer
                (should (eq (if (eq change 'quit) 'quit 'user-error)
                            (condition-case err
                                (progn (gnosis-journal-capture "Accepted") nil)
                              ((user-error quit) (car err))))))
              (gnosis-test-journal-templates--recovery "Accepted")
              (should-not (gnosis-journal--unique-entry
                           (format-time-string "%Y-%m-%d")))
              (when (memq change '(invalid additive))
                (with-temp-file source (insert "* TODO Source\n"))
                (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
                  (with-temp-buffer
                    (should-error (gnosis-journal-insert-task) :type 'user-error)))
                (should-not (get-file-buffer source))
                (should (equal (gnosis-test-journal-selection--read source)
                               "* TODO Source\n"))))))))))

(ert-deftest gnosis-test-journal-routing-initialization-before-date ()
  "Buffer initialization runs once and sees no generated date."
  (dolist (key '("c" "a" "t"))
    (ert-info ((format "key %S" key))
      (gnosis-test-journal-templates--with-layouts
        (let* ((source (expand-file-name "tasks.org" gnosis-dir))
               (gnosis-journal-todo-files (list source))
               (gnosis-nodes-completing-read-func (lambda (_ choices) (car choices)))
               (calls 0)
               (gnosis-nodes-mode-hook
                (list (lambda ()
                        (when (and buffer-file-name
                                   (file-in-directory-p buffer-file-name gnosis-journal-dir))
                          (cl-incf calls)
                          (should-not (gnosis-journal--date-at-point)))))))
          (with-temp-file source (insert "* TODO Source\n"))
          (gnosis-test-journal-templates--command key "Accepted")
          (should (= calls 1))
          (should (gnosis-journal--unique-entry (format-time-string "%Y-%m-%d")))
          (should-not (file-exists-p buffer-file-name)))))))

(ert-deftest gnosis-test-journal-routing-initialization-refusal-and-retry ()
  "Initialization edits survive a refusal, and a retry succeeds."
  (dolist (key '("c" "a" "t"))
    (ert-info ((format "key %S" key))
      (gnosis-test-journal-templates--with-layouts
        (ert-info ((format "Key %s" key))
          (let* ((source (expand-file-name "tasks.org" gnosis-dir))
                 (gnosis-journal-todo-files (list source))
                 (gnosis-nodes-completing-read-func (lambda (_ choices) (car choices)))
                 (gnosis-journal-templates
                  `(("Mine" . ,(lambda () (gnosis-test-journal-templates--roles)))))
                 (gnosis-journal-new-entry-template "Mine")
                 target)
            (with-temp-file source (insert "* TODO Source\n"))
            (let ((gnosis-nodes-mode-hook
                   (list (lambda ()
                           (when (and buffer-file-name
                                      (file-in-directory-p buffer-file-name gnosis-journal-dir))
                             (setq target (current-buffer))
                             (goto-char (point-max))
                             (insert "Unrelated hook edit\n")
                             (setq gnosis-journal-new-entry-template "Empty"))))))
              (should-error (gnosis-test-journal-templates--command key "Draft")
                            :type 'user-error))
            (should-not (gnosis-journal--unique-entry (format-time-string "%Y-%m-%d")))
            (with-current-buffer target
              (should (string-match-p "Unrelated hook edit" (buffer-string)))
              (should-not (string-match-p "Inbox\\|:ID:" (buffer-string)))
              (should-not (file-exists-p buffer-file-name)))
            (if (equal key "t")
                (with-current-buffer (get-file-buffer source)
                  (goto-char (point-min))
                  (should (org-id-get))
                  (should (buffer-modified-p)))
              (gnosis-test-journal-templates--recovery "Draft"))
            (setq gnosis-journal-new-entry-template "Mine")
            ;; A nonempty undated separate file is never written into.
            (unless layout
              (let ((kept (with-current-buffer target (buffer-string))))
                (should-error (gnosis-test-journal-templates--command key "Draft")
                              :type 'user-error)
                (with-current-buffer target
                  (should (equal (buffer-string) kept))
                  (erase-buffer))
                (unless (equal key "t")
                  (gnosis-test-journal-templates--recovery "Draft"))))
            (with-temp-buffer (gnosis-test-journal-templates--command key "Draft"))
            (gnosis-journal)
            (should (string-match-p "Inbox" (buffer-string)))
            (should (string-match-p (if (equal key "t") "\\[\\[id:" "Draft")
                                    (buffer-string)))
            (when layout
              (should (string-match-p "Unrelated hook edit" (buffer-string))))))))))

(ert-deftest gnosis-test-journal-routing-id-callback-owner-refusal ()
  "ID callbacks cannot redirect a new date or lose the accepted draft."
  (dolist (change '(file mode successor))
    (ert-info ((format "change %S" change))
      (dolist (key '("c" "a" "t"))
        (ert-info ((format "key %S" key))
          (gnosis-test-journal-templates--with-layouts
            (ert-info ((format "Callback %s, key %s" change key))
              (let* ((source (expand-file-name "tasks.org" gnosis-dir))
                     (replacement (expand-file-name "replacement.org" gnosis-dir))
                     (gnosis-journal-todo-files (list source))
                     (gnosis-nodes-completing-read-func (lambda (_ choices) (car choices)))
                     (gnosis-journal-new-entry-template "Mine")
                     (gnosis-journal-templates
                      `(("Mine" . ,(lambda () (gnosis-test-journal-templates--roles)))))
                     (note "Recovered Ελληνικά\nsecond line")
                     target file successor)
                (with-temp-file source (insert "* TODO Source\nBody\n"))
                (let ((org-property-changed-functions
                       (list (lambda (property _value)
                               (when (and (equal property "ID") buffer-file-name
                                          (file-in-directory-p buffer-file-name gnosis-journal-dir))
                                 (setq target (current-buffer) file buffer-file-name)
                                 (if (eq change 'mode)
                                     (fundamental-mode)
                                   (set-visited-file-name replacement t))
                                 (when (eq change 'successor)
                                   (setq successor (find-file-noselect file))
                                   (with-current-buffer successor
                                     (insert "Successor draft\n"))))))))
                  (should-error (gnosis-test-journal-templates--command key note)
                                :type 'user-error))
                (with-current-buffer target
                  (should (equal (buffer-string) ""))
                  (should (equal buffer-file-name (if (eq change 'mode) file replacement))))
                (when successor
                  (with-current-buffer successor
                    (should (equal (buffer-string) "Successor draft\n"))))
                (should-not (file-exists-p file))
                (should-not (file-exists-p replacement))
                (should-not (gnosis-journal--unique-entry (format-time-string "%Y-%m-%d")))
                (if (equal key "t")
                    (with-current-buffer (get-file-buffer source)
                      (goto-char (point-min))
                      (should (org-id-get))
                      (should (buffer-modified-p))
                      (should (equal "* TODO Source\nBody\n"
                                     (gnosis-test-journal-selection--read source))))
                  (gnosis-test-journal-templates--recovery note))))))))))

;;; Source tasks

(ert-deftest gnosis-test-journal-routing-chained-source-tasks ()
  "Linked tasks and notes stay under their own dates and complete nothing."
  (dolist (narrow '(nil t))
    (ert-info ((format "narrow %S" narrow))
      (gnosis-test-journal-templates--with-layouts
        (ert-info ((format "Narrow %S" narrow))
          (let* ((source (expand-file-name "tasks.org" gnosis-dir))
                 (source-text "* TODO Source task\n:PROPERTIES:\n:ID: source-task\n:END:\n")
                 (gnosis-nodes-completing-read-func (lambda (_ choices) (car choices)))
                 (dates '("2001-02-03" "2001-02-04" "2001-02-05")))
            (with-temp-file source (insert source-text))
            (dolist (date dates)
              (gnosis-journal-date date)
              (goto-char (point-max))
              (insert (if layout "** Kept\n" "* Kept\n") "Existing prose\n"))
            (dolist (date dates)
              (ert-info ((format "date %S" date))
                (gnosis-journal-date date)
                (let ((id (org-id-get)))
                  (when narrow
                    (search-forward "Existing prose")
                    (org-narrow-to-subtree))
                  (gnosis-journal-insert-template "Default")
                  (let ((gnosis-journal-todo-files (list source)))
                    ;; No navigation between commands: each uses the returned point.
                    (dolist (key '("c" "a" "t" "t" "c"))
                      (ert-info ((format "key %S" key))
                        (gnosis-test-journal-templates--command
                         key (format "Local %s on %s" key date))
                        (should (equal (gnosis-journal--date-at-point) date)))))
                  (gnosis-test-journal-templates--expect
                   (concat "Local c on " date) date "Daily Notes")
                  (gnosis-test-journal-templates--expect
                   (concat "+ [ ] Local a on " date) date "Goals")
                  (gnosis-journal-date date)
                  (should (equal (org-id-get) id))
                  (save-restriction
                    (when layout (org-narrow-to-subtree))
                    (should (= (how-many (regexp-quote "[[id:source-task][Source task]]")
                                         (point-min) (point-max))
                               2))
                    (should (string-match-p "Kept\nExisting prose\n" (buffer-string))))
                  ;; Checking a box and saving must not touch the external task.
                  (goto-char (point-min))
                  (search-forward "+ [ ] [[id:source-task]")
                  (org-toggle-checkbox)
                  (save-buffer))))
            (should (equal (gnosis-test-journal-selection--read source) source-text))
            (with-current-buffer (find-file-noselect source)
              (should (equal (buffer-string) source-text)))))))))

(ert-deftest gnosis-test-journal-routing-source-id-created ()
  "A confirmed ID on a journal, external or date-root task is left unsaved."
  (dolist (where '(same foreign root))
    (ert-info ((format "where %S" where))
      (gnosis-test-journal-templates--with-layouts
        (unless (and (eq where 'root) (not layout))
          (ert-info ((format "Source %S" where))
            (gnosis-journal-date "2001-02-03")
            (gnosis-journal-insert-template "Goals")
            (let* ((owner (current-buffer))
                   (source (if (eq where 'foreign)
                               (expand-file-name "tasks.org" gnosis-dir)
                             buffer-file-name))
                   (gnosis-journal-todo-files (list source)))
              (pcase where
                ('same (goto-char (point-max))
                       (insert "*** TODO Source\n" (if layout "" "\n"))
                       (save-buffer))
                ('root (goto-char (point-min))
                       (re-search-forward "^\\* ")
                       (insert "TODO ")
                       (save-buffer))
                ('foreign (with-temp-file source (insert "Intro\n* TODO Source\n"))))
              (let ((before (gnosis-test-journal-selection--read source))
                    (gnosis-nodes-completing-read-func
                     (lambda (_ choices) (car choices))))
                (gnosis-journal-date "2001-02-03")
                (gnosis-test-journal-templates--command "t")
                (should (eq (current-buffer) owner))
                (goto-char (point-min))
                (search-forward "+ [ ] [[id:")
                (should (equal (org-get-heading t t t t) "Goals"))
                (let ((id (gnosis-journal--task-id-at-point)))
                  (with-current-buffer (get-file-buffer source)
                    (org-with-wide-buffer
                     (should (gnosis-journal--goto-id id))
                     (should (equal (org-get-todo-state) "TODO")))
                    (should (buffer-modified-p))
                    (when (eq where 'foreign) (should (= (point) 1)))))
                (should (equal before
                               (gnosis-test-journal-selection--read source)))))))))))

(ert-deftest gnosis-test-journal-routing-source-id-refused ()
  "Mode changes and failing hooks leave source and journal without a partial ID."
  (dolist (change '(org fundamental derived hook))
    (ert-info ((format "change %S" change))
      (gnosis-test-journal-templates--with-layouts
        (ert-info ((format "Change %S" change))
          (gnosis-journal-date "2001-02-03")
          (let* ((owner (current-buffer))
                 (before (buffer-string))
                 (source (expand-file-name "tasks.org" gnosis-dir))
                 (gnosis-journal-todo-files (list source))
                 (gnosis-nodes-completing-read-func (lambda (_ choices) (car choices))))
            (with-temp-file source (insert "* TODO Source\nBody\n"))
            (let* ((buffer (find-file-noselect source))
                   (text (with-current-buffer buffer
                           (when (eq change 'fundamental) (fundamental-mode))
                           (buffer-string)))
                   (org-property-changed-functions
                    (and (eq change 'hook)
                         (list (lambda (&rest _) (user-error "Refuse ID property"))))))
              (cl-letf (((symbol-function 'y-or-n-p)
                         (lambda (&rest _)
                           (with-current-buffer buffer
                             (pcase change
                               ((or 'org 'fundamental) (fundamental-mode))
                               ('derived (gnosis-test-journal-org-mode))))
                           t)))
                (should-error (gnosis-journal-insert-task) :type 'user-error))
              (with-current-buffer buffer (should (equal text (buffer-string))))
              (with-current-buffer owner (should (equal before (buffer-string)))))))))))

(define-derived-mode gnosis-test-journal-org-mode org-mode "Journal test")

(ert-deftest gnosis-test-journal-routing-source-id-delta-only ()
  "Accepting a new source ID blesses no other edit made while creating it."
  (gnosis-test-journal-templates--with-layouts
    (gnosis-journal-date "2001-02-03")
    (gnosis-journal-insert-template "Goals")
    (goto-char (point-max))
    (insert (if layout "** TODO Source\n" "* TODO Source\n"))
    (save-buffer)
    (let ((gnosis-journal-todo-files (list buffer-file-name))
          (gnosis-nodes-completing-read-func (lambda (_ choices) (car choices)))
          (create (symbol-function 'org-id-get-create)))
      (cl-letf (((symbol-function 'org-id-get-create)
                 (lambda (&rest args)
                   (prog1 (apply create args)
                     (save-excursion (goto-char (point-max))
                                     (insert "Unrelated edit\n"))))))
        (should-error (gnosis-test-journal-templates--command "t") :type 'user-error))
      (should (string-match-p "Unrelated edit" (buffer-string)))
      (should-not (string-match-p (regexp-quote "+ [ ] [[id:") (buffer-string))))))

(ert-deftest gnosis-test-journal-routing-unvisited-owner-and-last-prompt ()
  "An unvisited destination is owned before the last source-ID prompt."
  (gnosis-test-journal-templates--with-layouts
    (gnosis-journal)
    (save-buffer)
    (let ((target buffer-file-name)
          (source (expand-file-name "tasks.org" gnosis-dir)))
      (kill-buffer)
      (with-temp-file source (insert "* TODO Source\n"))
      (let ((gnosis-journal-todo-files (list source))
            (gnosis-nodes-completing-read-func (lambda (_ choices) (car choices))))
        (with-temp-buffer
          (cl-letf (((symbol-function 'y-or-n-p)
                     (lambda (&rest _)
                       (should (get-file-buffer target))
                       (with-current-buffer (get-file-buffer target)
                         (goto-char (point-max)) (insert "Late edit\n"))
                       t)))
            (should-error (gnosis-journal-insert-task) :type 'user-error)))
        (with-current-buffer (get-file-buffer target)
          (should (string-match-p "Late edit" (buffer-string)))
          (should-not (string-match-p "\\[\\[id:" (buffer-string))))
        (should-not (get-file-buffer source))))))

(provide 'gnosis-test-journal-templates)
;;; gnosis-test-journal-templates.el ends here
