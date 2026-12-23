;;; gnosis-test-inbox.el --- Agent draft inbox -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Draft schema validation, dedupe, native accept/edit/reject paths, the
;; one-at-a-time review commands and the no-Emacs batch producer.

;;; Code:

(require 'ert)
(require 'gnosis-test-helpers)
(require 'gnosis-inbox)

(defun gnosis-test-inbox--pdf ()
  "Return a stand-in lecture file in the disposable directory."
  (let ((file (expand-file-name "Heme lecture.pdf" gnosis-dir)))
    (unless (file-exists-p file) (write-region "%PDF-1.4\n" nil file nil 'silent))
    file))

(defun gnosis-test-inbox--draft (&rest overrides)
  "Return a valid lecture cloze draft with OVERRIDES applied."
  (let ((draft (list :type "cloze"
                     :keimenon "ALA synthase condenses glycine with succinyl-CoA in the mitochondria."
                     :answer '("glycine" "mitochondria")
                     :parathema "Rate-limiting step of heme synthesis."
                     :tags '("biochemistry")
                     :kind "lecture" :source (gnosis-test-inbox--pdf) :page 13
                     :agent "claude/test" :reason "slide 13 step 1")))
    (cl-loop for (key value) on overrides by #'cddr
             do (setq draft (plist-put draft key value)))
    draft))

(defun gnosis-test-inbox--mcq ()
  "Return a valid lecture MCQ draft."
  (gnosis-test-inbox--draft
   :type "mcq" :keimenon "Which zinc enzyme of heme synthesis is most sensitive to lead?"
   :hypothesis '("ALA dehydratase" "ALA synthase" "Ferrochelatase")
   :answer '("ALA dehydratase") :page 18 :reason "slide 18"))

(defun gnosis-test-inbox--statuses (results)
  "Return the status symbols of RESULTS."
  (mapcar (lambda (r) (plist-get r :status)) results))

(defun gnosis-test-inbox--rows ()
  "Return a snapshot of every content and scheduling table."
  (mapcar (lambda (table) (sqlite-select gnosis-db (format "SELECT * FROM %s ORDER BY 1" table)))
          '("themata" "extras" "thema_tag" "thema_links" "scheduler_state")))

(defun gnosis-test-inbox--entries ()
  "Return parsed inbox entries."
  (gnosis-inbox-parse (gnosis-inbox--read (gnosis-inbox-file))))

(defmacro gnosis-test-inbox--ui (&rest body)
  "Run BODY in an inbox review buffer."
  (declare (indent 0) (debug t))
  `(save-window-excursion
     (gnosis-inbox)
     (let ((inbox (current-buffer)))
       (unwind-protect (progn ,@body)
         (when (get-buffer "*Gnosis Inbox Draft*") (kill-buffer "*Gnosis Inbox Draft*"))
         (with-current-buffer inbox
           (set-visited-file-name nil)
           (set-buffer-modified-p nil))
         (kill-buffer inbox)))))

(defun gnosis-test-inbox--text ()
  "Return the inbox file's text."
  (gnosis-inbox--read (gnosis-inbox-file)))

(defun gnosis-test-inbox--states ()
  "Return the state of every inbox entry, in file order."
  (mapcar (lambda (entry) (plist-get entry :state)) (gnosis-test-inbox--entries)))

(defun gnosis-test-inbox--ids ()
  "Return every stored thema ID."
  (gnosis-select 'id 'themata nil t))

(defun gnosis-test-inbox--associate (&optional detach)
  "Give the inbox buffer a visited file and successor text.
With DETACH, drop the file association again afterwards."
  (with-current-buffer "*Gnosis Inbox*"
    (set-visited-file-name (expand-file-name "unrelated.org" gnosis-dir) t)
    (auto-save-mode -1)
    (when detach (set-visited-file-name nil))
    (rename-buffer "*Gnosis Inbox*")
    (let ((inhibit-read-only t)) (erase-buffer) (insert "SUCCESSOR DRAFT"))))

;;; Producer

(ert-deftest gnosis-inbox-add-stores-each-proposal-once-without-the-db ()
  (let* ((gnosis-dir (file-name-as-directory (make-temp-file "gnosis-inbox-test-" t)))
         (gnosis-db nil)
         (one (expand-file-name "one.pdf" gnosis-dir))
         (two (expand-file-name "two/one.pdf" gnosis-dir))
         (moved (expand-file-name "moved.pdf" gnosis-dir))
         (add (lambda (&rest drafts) (gnosis-test-inbox--statuses (gnosis-inbox-add drafts)))))
    (unwind-protect
        (progn
          (make-directory (file-name-directory two))
          (write-region "%PDF-1.4 first" nil one nil 'silent)
          (write-region "%PDF-1.4 other" nil two nil 'silent)
          (copy-file one moved)
          (should (equal (funcall add (gnosis-test-inbox--draft) (gnosis-test-inbox--mcq)
                                  (gnosis-test-inbox--mcq))
                         '(added added duplicate)))
          (pcase-let ((`(,cloze ,mcq) (gnosis-test-inbox--entries)))
            (should (equal (seq-take (plist-get cloze :thema) 7)
                           (list "NEW" "cloze"
                                 "ALA synthase condenses glycine with succinyl-CoA in the mitochondria."
                                 '("") '("glycine" "mitochondria")
                                 "Rate-limiting step of heme synthesis." '("biochemistry"))))
            (should (equal (nth 3 (plist-get mcq :thema))
                           '("ALA dehydratase" "ALA synthase" "Ferrochelatase")))
            (should (equal (mapcar (lambda (key) (plist-get mcq key))
                                   '(:state :error :kind :source :page :agent :reason))
                           (list 'pending nil "lecture" (gnosis-test-inbox--pdf) 18
                                 "claude/test" "slide 18"))))
          ;; The same answers on the same page are one proposal however worded.
          ;; Another page, span or file content is another; a moved file is not.
          (should (equal (funcall add
                                  (gnosis-test-inbox--draft
                                   :keimenon "In the mitochondria, ALA synthase uses glycine.")
                                  (gnosis-test-inbox--draft :page 16)
                                  (gnosis-test-inbox--draft :span "second card")
                                  (gnosis-test-inbox--draft :source one)
                                  (gnosis-test-inbox--draft :source two)
                                  (gnosis-test-inbox--draft :source moved))
                         '(duplicate added added added added duplicate)))
          ;; New bytes are seen even when size and modification time are not new.
          (let ((stamp (file-attribute-modification-time (file-attributes one)))
                (key (gnosis-inbox-key one 1 "span")))
            (write-region "%PDF-1.4 FIRST" nil one nil 'silent)
            (set-file-times one stamp)
            (should-not (equal key (gnosis-inbox-key one 1 "span"))))
          (let ((gnosis-inbox-max-per-source 2))
            (should (equal (funcall add (gnosis-test-inbox--draft :source one :span "1")
                                    (gnosis-test-inbox--draft :source one :span "2"))
                           '(added capped))))
          (let ((all (gnosis-inbox-entries)))
            (should (equal (plist-get all :counts)
                           '(:pending 7 :applied 0 :rejected 0 :duplicate 0)))
            (should (equal (plist-get all :entries) (gnosis-test-inbox--entries)))
            (should (equal (plist-get (gnosis-inbox-entries 'pending 2) :entries)
                           (seq-take (gnosis-test-inbox--entries) 2)))
            (should-error (gnosis-inbox-entries 'bogus) :type 'user-error))
          (should (= 7 (gnosis-inbox-count)))
          (should-not gnosis-db)
          (should-not (file-exists-p (expand-file-name "gnosis.db" gnosis-dir))))
      (delete-directory gnosis-dir t))))

(ert-deftest gnosis-inbox-add-refuses-bad-drafts ()
  (gnosis-test-with-db
    (pcase-dolist (`(,reason . ,overrides)
                   `(("disjoint occurrences" :answer ("glucose"))
                     ("GNOSIS_PAGE" :page nil)
                     ("GNOSIS_PAGE" :page 0)
                     ("absolute local" :source "relative.pdf")
                     ("absolute local" :source "/ssh:host:/lecture.pdf")
                     ("readable" :source ,(expand-file-name "absent.pdf" gnosis-dir))
                     ("GNOSIS_AGENT" :agent nil)
                     ("GNOSIS_REASON" :reason " ")
                     ("GNOSIS_PROPOSAL" :kind "free-for-all")
                     ("GNOSIS_TARGET" :kind "rework-replace")
                     ("Only rework" :target 7)
                     ("type must be" :type "model")
                     ("nswer" :type "mcq" :hypothesis ("A" "B") :answer ("C"))
                     ("nswer" :type "basic" :answer ("A" "B"))
                     ("codec" :type "basic" :answer ("first\n- second"))))
      (ert-info ((format "%S" overrides))
        (let ((result (car (gnosis-inbox-add
                            (list (apply #'gnosis-test-inbox--draft overrides))))))
          (should (eq (plist-get result :status) 'invalid))
          (should (string-match-p reason (plist-get result :error))))))
    (should-not (file-exists-p (gnosis-inbox-file)))))

(defun gnosis-test-inbox--batch (dir &rest args)
  "Run the batch producer here with GNOSIS_DIR set to DIR and ARGS.
Return its exit status and JSON object."
  (let* ((process-environment (cons (if dir (concat "GNOSIS_DIR=" dir) "GNOSIS_DIR")
                                    process-environment))
         (command-line-args-left args)
         exit
         (output (with-output-to-string
                   (cl-letf (((symbol-function 'kill-emacs)
                              (lambda (&optional code) (throw 'exit code))))
                     (setq exit (catch 'exit (gnosis-inbox-batch-add)))))))
    (list exit (json-parse-string output :object-type 'plist))))

(ert-deftest gnosis-inbox-batch-refuses-bad-invocations ()
  (gnosis-test-with-db
    (let ((drafts (expand-file-name "drafts.org" gnosis-dir))
          (empty (expand-file-name "empty.org" gnosis-dir)))
      (write-region (gnosis-inbox--draft-text (gnosis-test-inbox--draft)) nil drafts nil 'silent)
      (write-region "#+title: nothing\n" nil empty nil 'silent)
      (pcase-dolist (`(,reason ,dir . ,args)
                     `(("not a readable" ,gnosis-dir "/nonexistent/DRAFTS.org")
                       ("Usage" ,gnosis-dir)
                       ("Usage" ,gnosis-dir ,drafts ,drafts)
                       ("No drafts" ,gnosis-dir ,empty)
                       ("GNOSIS_DIR" nil ,drafts)
                       ("GNOSIS_DIR" "" ,drafts)))
        (ert-info ((format "%s %S" reason args))
          (pcase-let ((`(,exit ,json) (apply #'gnosis-test-inbox--batch dir args)))
            (should (= exit 2))
            (should (string-match-p reason (plist-get json :error))))))
      (should-not (file-exists-p (gnosis-inbox-file))))))

(ert-deftest gnosis-inbox-batch-process-adds-drafts ()
  (gnosis-test-with-db
    (let ((drafts (expand-file-name "drafts.org" gnosis-dir)))
      (write-region (concat (gnosis-inbox--draft-text (gnosis-test-inbox--draft)) "\n\n"
                            (gnosis-inbox--draft-text (gnosis-test-inbox--mcq)) "\n\n"
                            "* Thema\n:PROPERTIES:\n:GNOSIS_ID: NEW\n:END:\n")
                    nil drafts nil 'silent)
      (let* ((dirs (delete-dups
                    (delq nil (mapcar (lambda (lib)
                                        (when-let* ((file (locate-library lib)))
                                          (file-name-directory file)))
                                      '("gnosis-inbox" "keymap-popup" "compat")))))
             (process-environment (cons (concat "GNOSIS_DIR=" gnosis-dir) process-environment)))
        (with-temp-buffer
          (should (= 1 (apply #'call-process
                              (expand-file-name invocation-name invocation-directory)
                              nil (list t nil) nil "-Q" "--batch"
                              (append (mapcan (lambda (d) (list "-L" d)) dirs)
                                      (list "-l" "gnosis-inbox" "-f" "gnosis-inbox-batch-add"
                                            drafts)))))
          (let ((json (json-parse-string (buffer-string) :object-type 'plist)))
            (should (equal (plist-get json :inbox) (gnosis-inbox-file)))
            (should (equal (mapcar (lambda (r) (plist-get r :status)) (plist-get json :results))
                           '("invalid" "added" "added"))))))
      (should (equal (mapcar (lambda (e) (plist-get e :page)) (gnosis-test-inbox--entries))
                     '(13 18)))
      (should (equal (gnosis-test-inbox--statuses (gnosis-inbox-add-file drafts))
                     '(invalid duplicate duplicate))))))

;;; Review

(ert-deftest gnosis-inbox-review-journey ()
  (gnosis-test-with-db
    (gnosis-inbox-add (list (gnosis-test-inbox--draft) (gnosis-test-inbox--mcq)
                            (gnosis-test-inbox--draft :page 20 :answer '("iron")
                                                      :keimenon "Ferrochelatase inserts iron.")))
    (let* ((hooked nil)
           (gnosis-save-hook (list (lambda (id) (push id hooked)))))
      (gnosis-test-inbox--ui
        (let ((first gnosis-inbox--current))
          (should (string-match-p "1/3" (format "%s" header-line-format)))
          (gnosis-inbox-skip)
          (gnosis-inbox-previous)
          (should (equal first gnosis-inbox--current))
          (gnosis-inbox-skip)
          (should (string-match-p "Which zinc enzyme" (buffer-string)))
          ;; Rejecting writes nothing to the database and shows the next draft.
          (let ((changes (sqlite-select gnosis-db "SELECT total_changes()")))
            (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "too easy")))
              (let ((current-prefix-arg '(4)))
                (call-interactively #'gnosis-inbox-reject)))
            (should (equal changes (sqlite-select gnosis-db "SELECT total_changes()"))))
          (should (string-match-p "p\\.20" (buffer-string)))
          (gnosis-inbox-accept)
          (should (equal first gnosis-inbox--current))
          (gnosis-inbox-skip)
          (should (equal first gnosis-inbox--current))
          (gnosis-inbox-accept)
          (should (string-match-p "Inbox empty" (buffer-string)))
          (should (string-match-p "2 applied  ·  1 rejected" (buffer-string)))))
      (pcase-let ((`(,glycine ,iron) hooked))
        (should (equal (sort (copy-sequence hooked) #'<) (sort (gnosis-test-inbox--ids) #'<)))
        (should (equal (gnosis-select '[keimenon answer] 'themata `(= id ,glycine))
                       '(("ALA synthase condenses glycine with succinyl-CoA in the mitochondria."
                          ("glycine" "mitochondria")))))
        (should (equal (gnosis-get-tags-for-ids (list glycine)) '("biochemistry")))
        ;; The lecture page is cited after the explanation.
        (should (string-match-p "\\`Rate-limiting step of heme synthesis\\.\n\n.*gnosis-lecture:13:"
                                (gnosis-get 'parathema 'extras `(= id ,glycine))))
        ;; The ledger keeps no content, and blocks proposing the same again.
        (should (equal (mapcar (lambda (e) (list (plist-get e :state) (plist-get e :themata)
                                                 (plist-get e :thema) (plist-get e :reject-reason)))
                               (gnosis-test-inbox--entries))
                       `((applied (,glycine) nil nil) (rejected nil nil "too easy")
                         (applied (,iron) nil nil)))))
      (should-not (string-match-p "Keimenon" (gnosis-test-inbox--text)))
      (should (equal (gnosis-test-inbox--statuses
                      (gnosis-inbox-add (list (gnosis-test-inbox--draft) (gnosis-test-inbox--mcq))))
                     '(duplicate duplicate))))))

(ert-deftest gnosis-inbox-refuses-bad-file-entries ()
  (gnosis-test-with-db
    (gnosis-inbox-add (list (gnosis-test-inbox--draft)))
    (let ((good (gnosis-test-inbox--text))
          (rows (gnosis-test-inbox--rows)))
      ;; An agent wrote the file directly, bypassing validation.
      (pcase-dolist (`(,from . ,to)
                     '(("^:GNOSIS_AGENT:.*\n" . "")
                       ("^:GNOSIS_REASON:.*\n" . "")
                       ("^:GNOSIS_PROPOSAL: lecture" . ":GNOSIS_PROPOSAL: anything")
                       ("^:GNOSIS_PROPOSAL: lecture" . ":GNOSIS_PROPOSAL: rework-replace")
                       ("^:GNOSIS_PAGE:.*\n" . "")
                       ("^:GNOSIS_REASON:" . ":GNOSIS_TARGET: 1\n:GNOSIS_REASON:")
                       ("^:GNOSIS_ID: NEW" . ":GNOSIS_ID: 12")
                       ("^:GNOSIS_TYPE: cloze" . ":GNOSIS_TYPE: model")
                       ;; Only the native writer refuses this one.
                       ("^- glycine" . "- absent")))
        (ert-info ((format "%s -> %s" from to))
          (let ((text (replace-regexp-in-string from to good t t)))
            (should-not (equal text good))
            (write-region text nil (gnosis-inbox-file) nil 'silent)
            (gnosis-test-inbox--ui
              (should-error (gnosis-inbox-accept) :type 'user-error)
              (when (plist-get (car (gnosis-test-inbox--entries)) :error)
                (should-error (gnosis-inbox-edit) :type 'user-error)))
            (should-error (gnosis-inbox-apply (car (gnosis-test-inbox--entries)))
                          :type 'user-error)
            (should (equal rows (gnosis-test-inbox--rows)))
            (should (equal text (gnosis-test-inbox--text)))))))))

(ert-deftest gnosis-inbox-accept-refuses-stale-view ()
  (gnosis-test-with-db
    (let ((other gnosis-db))
      (gnosis-test-with-db
        (gnosis-inbox-add (list (gnosis-test-inbox--draft)))
        (gnosis-test-inbox--ui
          (let ((gnosis-db other))
            (should-error (gnosis-inbox-accept) :type 'user-error)
            (should-not (gnosis-test-inbox--ids)))
          (gnosis-inbox-add (list (gnosis-test-inbox--mcq)))
          (should-error (gnosis-inbox-accept) :type 'user-error)
          (should-not (gnosis-test-inbox--ids))
          ;; The refusal reloaded the view; acting again now works.
          (gnosis-inbox-accept))
        (should (equal '(applied pending) (gnosis-test-inbox--states)))))))

(ert-deftest gnosis-inbox-reject-refuses-changes-during-the-prompt ()
  (gnosis-test-with-db
    (let ((other-db gnosis-db) (other-dir gnosis-dir))
      (gnosis-inbox-add (list (gnosis-test-inbox--mcq)))
      (pcase-dolist (`(,name ,during ,signal)
                     `(("quit" ,(lambda () (signal 'quit nil)) quit)
                       ("draft added"
                        ,(lambda () (gnosis-inbox-add (list (gnosis-test-inbox--mcq)))) user-error)
                       ("buffer visits a file" ,#'gnosis-test-inbox--associate user-error)
                       ("buffer visited a file" ,(lambda () (gnosis-test-inbox--associate t))
                        user-error)
                       ("another collection's inbox"
                        ,(lambda () (setq gnosis-db other-db gnosis-dir other-dir) (gnosis-inbox))
                        user-error)))
        (ert-info (name)
          (gnosis-test-with-db
            (gnosis-inbox-add (list (gnosis-test-inbox--draft)))
            (let* ((db gnosis-db) (dir gnosis-dir) after
                   (state (lambda ()
                            (list (gnosis-inbox--read (expand-file-name "inbox.org" dir))
                                  (gnosis-inbox--read (expand-file-name "inbox.org" other-dir))
                                  (buffer-string)))))
              (gnosis-test-inbox--ui
                (cl-letf (((symbol-function 'read-string)
                           (lambda (&rest _)
                             (unwind-protect (funcall during) (setq after (funcall state)))
                             "reason for the original")))
                  (let ((current-prefix-arg '(4)))
                    (should (eq signal (condition-case err
                                           (call-interactively #'gnosis-inbox-reject)
                                         ((quit error) (car err)))))))
                (should (equal after (funcall state)))
                (setq gnosis-db db gnosis-dir dir)))))))))

(ert-deftest gnosis-inbox-retired-view-refuses-every-command ()
  (dolist (detach '(nil t))
    (gnosis-test-with-db
      (gnosis-inbox-add (list (gnosis-test-inbox--draft) (gnosis-test-inbox--mcq)))
      (let ((text (gnosis-test-inbox--text)))
        (gnosis-test-inbox--ui
          (gnosis-test-inbox--associate detach)
          (dolist (command '(gnosis-inbox-accept gnosis-inbox-edit gnosis-inbox-reject
                             gnosis-inbox-skip gnosis-inbox-previous gnosis-inbox-reload))
            (ert-info ((format "%s detach=%s" command detach))
              (should-error (funcall command) :type 'user-error)))
          (should-not (get-buffer "*Gnosis Inbox Draft*"))
          ;; Window resizing does not render over the successor text.
          (gnosis-inbox--resize (selected-window))
          ;; Reopening uses a fresh buffer, never the retired one.
          (gnosis-test-inbox--ui
            (should (= 2 (length (gnosis-inbox--pending)))))
          (should (equal "SUCCESSOR DRAFT" (with-current-buffer inbox (buffer-string)))))
        (should-not (gnosis-test-inbox--ids))
        (should (equal text (gnosis-test-inbox--text)))))))

(ert-deftest gnosis-inbox-refuses-open-db-of-another-directory ()
  (gnosis-test-with-db
    (let ((other-dir gnosis-dir))
      (gnosis-test-with-db
        (let ((gnosis-dir other-dir))
          (gnosis-inbox-add (list (gnosis-test-inbox--draft)))
          (should-error (gnosis-inbox) :type 'user-error)
          (should-not (get-buffer "*Gnosis Inbox*"))
          (with-temp-buffer
            (gnosis-inbox--restore-buffer (current-buffer) (gnosis-inbox-file) nil
                                          (gnosis-inbox--canonical-db-path other-dir))
            (should-not (gnosis-inbox--live-p))
            (should (string-match-p "not restored" (buffer-string)))))))))

;;; Editing before approval

(ert-deftest gnosis-inbox-edited-draft-journey ()
  (gnosis-test-with-db
    (gnosis-inbox-add (list (gnosis-test-inbox--draft) (gnosis-test-inbox--mcq)))
    (gnosis-test-inbox--ui
      (gnosis-inbox-edit)
      (gnosis-edit-quit)
      (should-not (gnosis-test-inbox--ids))
      (should (equal '(pending pending) (gnosis-test-inbox--states)))
      (gnosis-inbox-edit)
      (search-forward "condenses glycine")
      (replace-match "joins glycine")
      ;; Neither renaming the view nor appending a draft revokes approval.
      (with-current-buffer inbox (rename-buffer "renamed inbox"))
      (gnosis-inbox-add (list (gnosis-test-inbox--draft :page 16)))
      (execute-kbd-macro (kbd "C-c C-c"))
      (should-not (get-buffer "*Gnosis Inbox Draft*"))
      (with-current-buffer inbox
        (should (string-match-p "Saved edited" (buffer-string)))
        (should (string-match-p "Which zinc enzyme" (buffer-string)))
        (gnosis-inbox-reject)))
    (should (equal (gnosis-select '[keimenon answer] 'themata nil)
                   '(("ALA synthase joins glycine with succinyl-CoA in the mitochondria."
                      ("glycine" "mitochondria")))))
    (should (equal (mapcar (lambda (e) (list (plist-get e :state) (plist-get e :page)
                                             (plist-get e :themata)))
                           (gnosis-test-inbox--entries))
                   `((applied 13 ,(gnosis-test-inbox--ids)) (rejected 18 nil) (pending 16 nil))))
    (should (string-match-p ":GNOSIS_EDITED: t" (gnosis-test-inbox--text)))))

(ert-deftest gnosis-inbox-edited-save-refusals-keep-everything ()
  (pcase-dolist
      (`(,name ,change)
       `(("proposal rewritten"
          ,(lambda (_)
             (write-region (string-replace "New card" "DIFFERENT card" (gnosis-test-inbox--text))
                           nil (gnosis-inbox-file) nil 'silent)))
         ("closed elsewhere"
          ,(lambda (_) (with-current-buffer "*Gnosis Inbox*" (gnosis-inbox-reject))))
         ("inbox reopened" ,(lambda (_) (save-window-excursion (gnosis-inbox))))
         ("buffer visits a file" ,(lambda (_) (gnosis-test-inbox--associate)))
         ("buffer visited a file" ,(lambda (_) (gnosis-test-inbox--associate t)))
         ("mode re-entered" ,(lambda (_) (with-current-buffer "*Gnosis Inbox*"
                                           (text-mode) (gnosis-inbox-mode))))
         ("target changed" ,(lambda (target)
                              (gnosis-update-thema target "Changed" '("") '("old") "" nil nil)))
         ("suspending fails" suspend)))
    (ert-info (name)
      (gnosis-test-with-db
        (let ((target (gnosis-test--add-basic-thema "Old card" "old"))
              (suspend (symbol-function 'gnosis-toggle-suspend-themata)))
          (gnosis-inbox-propose-rework
           target (list (list :type "basic" :keimenon "New card" :answer '("new")))
           :agent "test" :reason "rework")
          (gnosis-test-inbox--ui
            (gnosis-inbox-edit)
            (when (functionp change) (save-current-buffer (funcall change target)))
            (let* ((state (lambda ()
                            (list (gnosis-test-inbox--rows) (gnosis-test-inbox--text)
                                  (with-current-buffer inbox (buffer-string))
                                  (with-current-buffer "*Gnosis Inbox Draft*"
                                    (list (buffer-string) gnosis--draft-saved-p)))))
                   (before (funcall state)))
              (cl-letf (((symbol-function 'gnosis-toggle-suspend-themata)
                         (if (functionp change) suspend
                           (lambda (&rest _) (user-error "Injected suspend fault")))))
                (should-error (call-interactively #'gnosis-inbox-draft-save) :type 'user-error))
              (should (equal before (funcall state))))))))))

(ert-deftest gnosis-inbox-edited-save-settles-without-rendering-retired-view ()
  (gnosis-test-with-db
    (gnosis-inbox-add (list (gnosis-test-inbox--draft)))
    (gnosis-test-inbox--ui
      (gnosis-inbox-edit)
      (let ((commit (symbol-function 'gnosis-inbox--commit)))
        (cl-letf (((symbol-function 'gnosis-inbox--commit)
                   (lambda (&rest args)
                     (prog1 (apply commit args) (gnosis-test-inbox--associate)))))
          (call-interactively #'gnosis-inbox-draft-save)))
      (should (= 1 (length (gnosis-test-inbox--ids))))
      (should (equal '(applied) (gnosis-test-inbox--states)))
      (should (equal "SUCCESSOR DRAFT" (with-current-buffer inbox (buffer-string)))))))

;;; Rework and recovery

(ert-deftest gnosis-inbox-rework-replaces-and-suspends ()
  (gnosis-test-with-db
    (let* ((target (gnosis-test--add-basic-thema "Long confusing card" "answer"))
           (other (gnosis-test--add-basic-thema "Other card" "other"))
           (propose (lambda (target &rest drafts)
                      (gnosis-test-inbox--statuses
                       (gnosis-inbox-propose-rework target drafts :kind "rework-split"
                                                    :agent "claude/tutor" :reason "5 lapses"))))
           (one (list :type "basic" :keimenon "Short card 1" :answer '("a")))
           (two (list :type "basic" :keimenon "Short card 2" :answer '("b")))
           (suspended (lambda (id) (gnosis-get 'suspended 'scheduler-state `(= thema-id ,id)))))
      (should (equal (funcall propose target one two) '(added added)))
      (should (equal (funcall propose target one two) '(duplicate duplicate)))
      (gnosis-test-inbox--ui (gnosis-inbox-accept))
      (should (equal '(1 0) (mapcar suspended (list target other))))
      (should (equal '("Long confusing card" "Other card" "Short card 1")
                     (sort (gnosis-select 'keimenon 'themata nil t) #'string<)))
      ;; The target changed after drafting: the second card is refused.
      (gnosis-update-thema target "Edited meanwhile" '("") '("answer") "" nil nil)
      (let ((rows (gnosis-test-inbox--rows)))
        (gnosis-test-inbox--ui
          (should-error (gnosis-inbox-accept) :type 'user-error)
          (gnosis-inbox-reject))
        (should (equal rows (gnosis-test-inbox--rows))))
      ;; Approving an edited rework suspends its target too.
      (should (equal (funcall propose other one) '(added)))
      (gnosis-test-inbox--ui
        (gnosis-inbox-edit)
        (gnosis-inbox-draft-save))
      (should (equal '(1 1) (mapcar suspended (list target other))))
      (should (equal '(applied rejected applied) (gnosis-test-inbox--states)))
      ;; The changed target may be proposed again.
      (should (equal (funcall propose target one) '(added))))))

(ert-deftest gnosis-inbox-crash-after-commit-reconciles ()
  "A save whose inbox rewrite never happened is recorded, not repeated."
  (gnosis-test-with-db
    (let ((target (gnosis-test--add-basic-thema "Rate-limiting enzyme?" "ALA synthase"
                                                '("test") "Base note.")))
      (gnosis-inbox-add (list (gnosis-test-inbox--draft) (gnosis-test-inbox--mcq)
                              (gnosis-test-inbox--draft :page 20)))
      (gnosis-inbox-propose-rework
       target (list (list :type "basic" :keimenon "Rate-limiting enzyme?" :answer '("ALA synthase")
                          :parathema "Base note.\n\nMnemonic: ALA leads the way." :tags '("test")))
       :kind "rework-annotate" :agent "claude/tutor" :reason "mnemonic")
      (pcase-let* ((`(,plain ,mcq ,split ,annotation) (gnosis-test-inbox--entries))
                   (plain-ids (gnosis-inbox-apply plain))
                   ;; The same card saved by hand is a duplicate, not this proposal.
                   (mcq-ids (gnosis-save-thema (gnosis-inbox--effective-thema mcq) t))
                   (before (gnosis-test-inbox--ids)))
        (should (equal (gnosis-inbox-apply annotation) (list target)))
        (should (equal (gnosis-get 'parathema 'extras `(= id ,target))
                       "Base note.\n\nMnemonic: ALA leads the way."))
        ;; Edited into two cards, so only the proposal key can recognize it.
        (gnosis-test-inbox--ui
          (gnosis-inbox-skip)
          (gnosis-inbox-skip)
          (gnosis-inbox-edit)
          (search-forward "condenses glycine")
          (replace-match "joins glycine")
          (goto-char (point-max))
          (insert "\n" (gnosis-inbox--draft-text
                        (gnosis-test-inbox--draft :type "basic" :keimenon "Part two"
                                                  :answer '("b"))))
          (cl-letf (((symbol-function 'gnosis-inbox--settle)
                     (lambda (&rest _) (error "Simulated crash before inbox rewrite"))))
            (gnosis-inbox-draft-save)))
        (let ((edited-ids (sort (seq-difference (gnosis-test-inbox--ids) before) #'<))
              (rows (gnosis-test-inbox--rows)))
          (should (= 2 (length edited-ids)))
          ;; Saving an entry read before the crash finds its own cards again.
          (should (equal plain-ids (gnosis-inbox-apply plain)))
          (should (equal edited-ids (gnosis-inbox-apply split)))
          (should (equal (list target) (gnosis-inbox-apply annotation)))
          (should (= 4 (gnosis-inbox-count)))
          (gnosis-test-inbox--ui
            (dotimes (_ 4)
              (should (string-match-p "already in collection" (buffer-string)))
              (gnosis-inbox-accept)))
          (should (equal rows (gnosis-test-inbox--rows)))
          (should (equal (mapcar (lambda (e) (cons (plist-get e :state) (plist-get e :themata)))
                                 (gnosis-test-inbox--entries))
                         `((applied ,@plain-ids) (duplicate ,@mcq-ids)
                           (applied ,@edited-ids) (applied ,target))))
          (should (equal (plist-get (gnosis-inbox-entries) :counts)
                         '(:pending 0 :applied 3 :rejected 0 :duplicate 1))))))))

(ert-deftest gnosis-inbox-existing-requires-full-content ()
  (gnosis-test-with-db
    (gnosis-inbox-add (list (gnosis-test-inbox--mcq)))
    (let* ((entry (car (gnosis-test-inbox--entries)))
           (id (car (gnosis-inbox-apply entry))))
      (pcase-dolist (`(,field ,value ,existing ,similar)
                     `((0 "NEW" ,id ,id)
                       (2 "Another question?" nil nil)
                       (3 ("ALA dehydratase" "Uroporphyrinogen decarboxylase") nil ,id)
                       (4 ("ALA synthase") nil nil)
                       (5 "Other explanation" nil ,id)
                       (6 ("other-tag") nil ,id)
                       (8 ("porphobilinogen synthase") nil ,id)
                       (9 "Other rubric" nil ,id)))
        (ert-info ((format "field %d" field))
          (let ((thema (append (seq-take (gnosis-inbox--effective-thema entry) 8)
                               (list nil nil))))
            (setf (nth field thema) value)
            (should (equal (list existing similar)
                           (list (gnosis-inbox--existing-id thema)
                                 (gnosis-inbox--similar-id thema))))))))))

(provide 'gnosis-test-inbox)
;;; gnosis-test-inbox.el ends here
