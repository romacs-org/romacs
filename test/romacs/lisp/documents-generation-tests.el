;;; documents-generation-tests.el --- Replacing a viewed PDF  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'documents-test-fixture)
(require 'romacs-agent-test-state)
(require 'romacs-agent-documents)

(ert-deftest documents-reload-rejects-late-draws-and-close-during-staging ()
  (documents-tests--with-pdf file
    (let ((buffer (find-file-noselect file))
          (documents--views nil) (next 10) freed
          (documents--accepted (make-hash-table :test 'equal)))
      (unwind-protect
          (save-window-excursion
            (switch-to-buffer buffer)
            (cl-letf (((symbol-function 'romacs-document--create) (lambda (&rest _) (cl-incf next)))
                      ((symbol-function 'romacs-document--stage) #'ignore)
                      ((symbol-function 'romacs-document--publish) #'ignore)
                      ((symbol-function 'romacs-document--marks) #'ignore)
                      ((symbol-function 'romacs-surface-destroy) (lambda (id) (push id freed))))
              (setq documents--id 10 documents--pages 3 documents--size '(600 . 800))
              (documents--draw)
              (let ((first (documents-make-generation file))
                    (second (documents-make-generation file :paper "/paper"))
                    (draw '(:revision 1 :pages 3 :page 2 :top 10)))
                (documents-show-generation buffer first)
                (documents-show-generation buffer second)
                (should-error (documents-show-generation buffer first) :type 'user-error)
                (documents--event (list 'romacs-document 11 'staged draw))
                (should (= 10 documents--id))
                (documents--retarget)
                (documents--event (list 'romacs-document 12 'staged draw))
                (should (= 10 documents--id))
                (documents--event (list 'romacs-document 12 'staged (plist-put (copy-sequence draw) :revision 2)))
                (should (eq second (documents-generation)))
                (should-error (documents--revert) :type 'user-error)
                (should (equal '(2 . 10) (documents--place)))
                (should (equal freed '(11)))
                (documents--event '(romacs-document 12 presented nil))
                (should (equal freed '(10 11)))
                (documents-show-generation buffer (documents-make-generation file :paper "/paper"))
                (documents--event '(romacs-document 13 failed (:error "upload failed")))
                (should (eq second (documents-generation)))
                (should-not documents--candidate)
                (documents-show-generation buffer (documents-make-generation file :paper "/paper"))
                (documents--close)
                (documents--event (list 'romacs-document 14 'staged draw))
                (should-not documents--id)
                (should-not documents--views)
                (should (eq second (documents-accepted-generation "/paper" file)))
                (should (equal freed '(14 12 13 10 11))))))
        (when (buffer-live-p buffer) (kill-buffer buffer))))))

(defun documents-tests--note-on-surface (surfaces)
  "Check a new note goes to the digest recorded at creation in SURFACES."
  (let* ((drawn (plist-get (cdr (get-text-property 1 'display)) :id))
         (seen (cdr (assq drawn surfaces)))
         (note (documents-keep-note (documents-current-page) :note "seen")))
    (should (= drawn documents--id))
    (should (eq (cdr (assq drawn documents--views)) (current-buffer)))
    (should (equal seen (documents-store-identity (documents--file))))
    (should (cl-find note (documents-store-notes seen) :key (lambda (n) (plist-get n :id))))))

(defmacro documents-tests--with-surfaces (&rest body)
  "Run BODY on a real PDF, recording which bytes each simulated surface shows."
  (declare (indent 0))
  `(documents-tests--with-pdf file
     (let ((buffer (find-file-noselect file)) (documents--views nil) (next 0) surfaces)
       (cl-letf (((symbol-function 'display-graphic-p) #'always)
                 ((symbol-function 'romacs-document--create)
                  (lambda (path &rest _)
                    (push (cons (cl-incf next) (documents-store-identity path)) surfaces)
                    next))
                 ((symbol-function 'romacs-document--background) #'ignore)
                 ((symbol-function 'romacs-document--fit) #'ignore)
                 ((symbol-function 'romacs-document--goto) #'ignore)
                 ((symbol-function 'romacs-document--marks) #'ignore)
                 ((symbol-function 'romacs-document--stage) #'ignore)
                 ((symbol-function 'romacs-document--publish) #'ignore)
                 ((symbol-function 'romacs-surface-destroy) #'ignore))
         (unwind-protect (with-current-buffer buffer ,@body)
           (kill-buffer buffer))))))

(ert-deftest documents-password-after-a-rejected-reload-changes-edition ()
  (documents-tests--with-surfaces
    (documents-tests--encrypted file)
    (documents-password "old")
    (let ((clone (concat file ".clone")))
      (copy-file file clone)
      (documents--opened (list :file clone :pages 5)))
    (should (= 5 (plist-get (documents-query '(info)) :pages)))
    (documents-tests--note-on-surface surfaces)
    (documents--report-place '(:page 5 :top 17))
    (documents-tests--encrypted file t)
    (should-error (revert-buffer t t) :type 'document-error)
    (documents-tests--note-on-surface surfaces)
    (documents-password "new")
    (should (= 5 (plist-get (documents-query '(info)) :pages)))
    (documents--opened '(:pages 5))
    (documents--report-place '(:page 1 :top 0 :goto 0))
    (should (equal (documents--place) '(5 . 17)))
    (documents-tests--note-on-surface surfaces)))

(ert-deftest documents-rename-unpinned-view-changes-edition-before-ready ()
  (documents-tests--with-surfaces
    (documents--open)
    (documents--opened '(:pages 3))
    (documents-tests--note-on-surface surfaces)
    (set-visited-file-name (documents-tests--pdf (concat file ".new.pdf") t) t)
    (documents-tests--note-on-surface surfaces)
    (documents--opened '(:pages 3))
    (documents-tests--note-on-surface surfaces)))

(ert-deftest documents-published-surface-survives-a-late-error ()
  (dolist (operation '(documents-cache-notes set-visited-file-modtime))
    (documents-tests--with-surfaces
      (documents--open)
      (documents--opened '(:pages 3))
      (documents-tests--pdf file t)
      (revert-buffer t t)
      (cl-letf (((symbol-function operation) (lambda (&rest _) (error "Late failure"))))
        (documents--event '(romacs-document 2 staged (:revision 1 :pages 3 :page 2 :top 0))))
      (should (= documents--id 2))
      (documents-tests--note-on-surface surfaces))))

(ert-deftest documents-cleared-cache-recovers-only-the-displayed-revision ()
  (documents-tests--with-surfaces
    (setq next 10)
    (setq documents--id 10 documents--pages 3 documents--size '(600 . 800)
          documents--generation (documents-make-generation file) documents--problem nil)
    (push (cons 10 buffer) documents--views)
    (delete-file (documents--file))
    (documents--event '(romacs-document 10 failed (:error "private name")))
    (should documents--candidate)
    (should (string-search "Third page" (documents-query '(text 3))))
    (documents--event '(romacs-document 11 staged (:revision 1 :pages 3 :page 2 :top 0)))
    (should (= 11 documents--id))
    (should (file-exists-p (documents--file)))
    (documents-tests--pdf file t)
    (let ((private (documents--file)))
      (delete-file private)
      (let ((err (should-error (documents-query '(text 1)) :type 'document-error)))
        (should-not (string-search private (error-message-string err))))
      (should (string-search "changed" (buffer-string)))
      (should-not documents--candidate))
    (revert-buffer t t)
    (documents--event '(romacs-document 12 staged (:revision 1 :pages 3 :page 2 :top 0)))
    (documents-tests--note-on-surface surfaces)
    (should (equal documents--identity (documents-store-identity file)))))

(ert-deftest documents-revert-rejects-truncation-and-reads-the-displayed-generation ()
  (documents-tests--with-pdf file
    (let ((buffer (find-file-noselect file))
          (copy (concat file ".copy")))
      (unwind-protect
          (with-current-buffer buffer
            (setq documents--generation (documents-make-generation file)
                  documents--id 23 documents--size '(600 . 800) documents--pages 3 documents--problem nil)
            (documents--draw)
            (set-file-modes file #o644)
            (let ((before (visited-file-modtime))
                  (identity (documents-store-identity file)))
              (with-temp-file file (insert "%PDF-1.7\n"))
              (should-error (revert-buffer t t) :type 'document-error)
              (should (= documents--id 23))
              (should (equal before (visited-file-modtime)))
              (should (equal (get-text-property 1 'display) '(surface :id 23 :width 600 :height 800)))
              (should (string-search "Third page" (documents-query '(text 3))))
              (should (equal '(2) (documents-query-file file '(search-pages 1 3 "kidney"))))
              (documents-save-copy copy)
              (should (equal (file-modes file) (file-modes copy)))
              (should (equal identity (documents-store-identity copy)))
              (documents--identify)
              (should (equal identity documents--identity))))
        (with-current-buffer buffer (setq documents--id nil))
        (kill-buffer buffer)))))

(ert-deftest documents-opening-queries-retry-the-title-and-adopt-the-renderers-file ()
  (documents-tests--with-pdf file
    (with-temp-buffer
      (setq buffer-file-name file documents--id 23 documents--generation (documents--public file))
      (let ((documents--views (list (cons 23 (current-buffer)))))
        (cl-letf (((symbol-function 'romacs-document-query) (lambda (&rest _) (signal 'document-error '("retry")))))
          (should (equal (documents--title) (file-name-base file)))
          (should-not documents--title))
        (should (string-search "Third page" (documents-query '(text 3))))
        (cl-letf (((symbol-function 'documents-make-generation) (lambda (&rest _) (signal 'quit nil)))
                  ((symbol-function 'romacs-document--marks) #'ignore)
                  ((symbol-function 'romacs-surface-destroy) #'ignore))
          (documents--event (list 'romacs-document 23 'ready (list :file file :pages 3)))
          (should (= documents--pages 3))
          (should (equal file (plist-get (documents-generation) :file)))
          (documents--close)
          (should-not documents--views)
          (documents--event (list 'romacs-document 23 'ready (list :file file :pages 3)))
          (should-not (documents-generation)))))))

(ert-deftest documents-opening-queries-survive-the-first-clone-but-not-a-reload ()
  (documents-tests--with-pdf file
    (with-temp-buffer
      (setq buffer-file-name file documents--id 23 documents--generation (documents--public file))
      (let ((reader (documents-reader file (current-buffer)))
            (clone (documents-make-generation file))
            (query (symbol-function 'romacs-document-query)))
        (unwind-protect
            (cl-letf (((symbol-function 'romacs-document--goto) #'ignore)
                      ((symbol-function 'romacs-document--marks) #'ignore)
                      ((symbol-function 'romacs-document-query)
                       (lambda (path password request)
                         (prog1 (funcall query path password request)
                           (documents--opened (list :file (plist-get clone :file) :pages 3))))))
              (should (string-search "Third page" (documents-query '(text 3))))
              (should (string-search "Second" (documents-query-file reader '(text 2))))
              (setq documents--generation (documents--public file))
              (should-error (documents-query-file reader '(text 1)) :type 'document-error))
          (documents--drop clone))))))

(ert-deftest documents-query-rejects-a-result-after-publication ()
  (with-temp-buffer
    (setq buffer-file-name "book.pdf" documents--password "secret" documents--generation (documents--public "book.pdf"))
    (cl-letf (((symbol-function 'romacs-document-query)
               (lambda (_file password _query)
                 (should (equal password "secret"))
                 (setq documents--generation '(:id 2))
                 "old")))
      (should-error (documents-query '(text 1)) :type 'document-error))))

(ert-deftest documents-staging-drops-interrupted-or-superseded-preparations ()
  (documents-tests--with-pdf file
    (with-temp-buffer
      (setq buffer-file-name file documents--id 1 documents--pages 3 documents--size '(600 . 800))
      (let ((first (documents-make-generation file))
            (second (documents-make-generation file))
            (documents--views nil) created)
        (cl-letf (((symbol-function 'romacs-document--create) (lambda (&rest _) (cl-incf created)))
                  ((symbol-function 'documents-store-notes) (lambda (_) (error "locked"))))
          (should-error (documents-show-generation (current-buffer) first))
          (should-not documents--candidate)
          (should-not (file-exists-p (plist-get first :file)))
          (cl-letf (((symbol-function 'documents-store-notes) (lambda (_) (documents--discard))))
            (should-not (documents-show-generation (current-buffer) second)))
          (should-not created)
          (should-not documents--candidate)
          (should-not (file-exists-p (plist-get second :file))))))))

(ert-deftest documents-hidden-reload-and-close-drop-their-leases-without-gc ()
  (documents-tests--with-pdf file
    (let ((buffer (find-file-noselect file))
          (documents--views nil) (next 10) freed)
      (cl-letf (((symbol-function 'romacs-document--create)
                 (lambda (_ password &rest _) (should (equal "secret" password)) (cl-incf next)))
                ((symbol-function 'romacs-document--stage) #'ignore)
                ((symbol-function 'romacs-document--publish) #'ignore)
                ((symbol-function 'romacs-document--marks) #'ignore)
                ((symbol-function 'romacs-surface-destroy) (lambda (id) (push id freed))))
        (unwind-protect
            (with-current-buffer buffer
              (setq documents--id 10 documents--pages 3 documents--size '(600 . 800) documents--password "secret")
              (documents--draw)
              (let (previous)
                (dotimes (_ 3)
                  (let ((generation (documents-make-generation file)))
                    (documents-show-generation buffer generation)
                    (documents--event (list 'romacs-document next 'staged '(:revision 1 :pages 3 :page 2 :top 0)))
                    (should (eq (documents-generation) generation))
                    (when previous (should-not (file-exists-p previous)))
                    (setq previous (plist-get generation :file))
                    (should (file-exists-p previous))
                    (should-not documents--retired)))
                (should (equal freed '(12 11 10)))
                (kill-buffer buffer)
                (should-not (file-exists-p previous))))
          (when (buffer-live-p buffer) (kill-buffer buffer)))))))

(ert-deftest documents-public-reader-rejects-a-rebuild-during-its-query ()
  (documents-tests--with-pdf file
    (let ((reader (documents-reader file))
          (query (symbol-function 'romacs-document-query)))
      (should (string-search "First page" (documents-query-file reader '(text 1))))
      (cl-letf (((symbol-function 'romacs-document-query)
                 (lambda (&rest args)
                   (prog1 (apply query args) (documents-tests--pdf file t)))))
        (should-error (documents-query-file reader '(text 2)) :type 'document-error)))))

(ert-deftest documents-revert-keeps-the-captured-time-password-and-new-outline ()
  (documents-tests--with-pdf file
    (with-temp-buffer
      (setq buffer-file-name file documents--id 23 documents--size '(600 . 800) documents--pages 3
            documents--outline '((:title "Old")) documents--password "secret")
      (documents--draw)
      (let ((query (symbol-function 'romacs-document-query))
            (documents--views nil))
        (cl-letf (((symbol-function 'romacs-document-query)
                   (lambda (path password request)
                     (prog1 (funcall query path password request)
                       (when (eq (car request) 'snapshot)
                         (should (equal "secret" password))
                         (set-file-times file (time-add (current-time) 300))))))
                  ((symbol-function 'romacs-document--create) (lambda (&rest _) 24))
                  ((symbol-function 'romacs-document--stage) #'ignore)
                  ((symbol-function 'romacs-document--publish) #'ignore)
                  ((symbol-function 'romacs-document--marks) #'ignore)
                  ((symbol-function 'romacs-surface-destroy) #'ignore))
          (unwind-protect
              (progn
                (documents--revert)
                (documents--event '(romacs-document 24 staged (:revision 1 :pages 3 :page 2 :top 0)))
                (should (= documents--id 24))
                (let (asked)
                  (cl-letf (((symbol-function 'romacs-document-query) (lambda (&rest _) (setq asked t))))
                    (should (equal "book" (documents--title)))
                    (should-not asked)))
                (should-not (verify-visited-file-modtime (current-buffer)))
                (should (equal "Renal" (plist-get (car (documents-outline)) :title))))
            (documents--close)))))))

(ert-deftest documents-unpresented-reloads-keep-only-the-last-frame-until-exit ()
  (documents-tests--with-pdf file
    (let ((documents--views nil)
          (documents--leases (make-hash-table :test 'eq))
          (documents--accepted (make-hash-table :test 'equal))
          (next 10) freed)
      (with-temp-buffer
        (save-window-excursion
          (switch-to-buffer (current-buffer))
          (setq buffer-file-name file documents--id 10 documents--pages 3 documents--size '(600 . 800))
          (documents--draw)
          (cl-letf (((symbol-function 'romacs-document--create) (lambda (&rest _) (cl-incf next)))
                    ((symbol-function 'romacs-document--stage) #'ignore)
                    ((symbol-function 'romacs-document--publish) #'ignore)
                    ((symbol-function 'romacs-document--marks) #'ignore)
                    ((symbol-function 'romacs-surface-destroy) (lambda (id) (push id freed))))
            (let ((paper (documents-make-generation file :paper "/paper"))
                  (middle (documents-make-generation file))
                  (live (documents-make-generation file))
                  (latest (documents-make-generation file :paper "/paper")))
              (dolist (generation (list paper middle live))
                (documents-show-generation (current-buffer) generation)
                (documents--event (list 'romacs-document next 'staged '(:revision 1 :pages 3 :page 1 :top 0))))
              (should (equal freed '(12 11)))
              (should-not (file-exists-p (plist-get middle :file)))
              (should (file-exists-p (plist-get paper :file)))
              (should (file-exists-p (plist-get live :file)))
              (documents-show-generation (current-buffer) latest)
              (documents--event '(romacs-document 14 staged (:revision 1 :pages 3 :page 1 :top 0)))
              (should-not (file-exists-p (plist-get paper :file)))
              (should (file-exists-p (plist-get latest :file)))
              (documents--shutdown)
              (should (equal freed '(10 14 13 12 11)))
              (should-not (file-exists-p (plist-get live :file)))
              (should-not (file-exists-p (plist-get latest :file))))))))))

(defmacro documents-tests--pin-during (file request before after &rest body)
  "Run BODY, pinning FILE during REQUEST with BEFORE and AFTER around the pin."
  (declare (indent 4))
  `(documents-tests--with-pdf ,file
     (let* ((buffer (find-file-noselect ,file))
            (documents--views (list (cons 77 buffer)))
            (query (symbol-function 'romacs-document-query))
            (clone (concat ,file ".pinned.pdf")) pinned)
       (cl-letf (((symbol-function 'romacs-document--marks) #'ignore)
                 ((symbol-function 'romacs-document--goto) #'ignore)
                 ((symbol-function 'romacs-surface-destroy) #'ignore)
                 ((symbol-function 'romacs-document-query)
                  (lambda (path password question)
                    (when (and (not pinned) (eq (car question) ,request))
                      (setq pinned t)
                      ,before
                      (copy-file ,file clone)
                      (documents--event (list 'romacs-document 77 'ready (list :file clone :pages 3)))
                      ,after)
                    (funcall query path password question))))
         (unwind-protect
             (with-current-buffer buffer
               (setq documents--id 77 documents--size '(600 . 800) documents--problem nil)
               ,@body
               (should pinned))
           (kill-buffer buffer))))))

(ert-deftest documents-note-survives-pinning-during-the-label-query ()
  (documents-tests--pin-during file 'labels nil nil
    (documents-keep-note 2 :note "once")
    (let ((notes (documents-store-notes (documents-store-identity file))))
      (should (equal '("once") (mapcar (lambda (note) (plist-get note :note)) notes)))
      (should (equal "1" (plist-get (car notes) :label))))))

(ert-deftest documents-note-cannot-follow-a-rewrite-before-pinning ()
  (documents-tests--pin-during file 'labels (documents-tests--pdf file t) nil
    (let ((old (documents-store-identity file)))
      (should-error (documents-keep-note 1 :quote "First page" :note "old") :type 'document-error)
      (should-not (equal old documents--identity))
      (should-not (documents-store-notes old))
      (should-not (documents-store-notes documents--identity)))))

(ert-deftest documents-public-question-overtaken-by-pinning-uses-the-clone ()
  (documents-tests--pin-during file 'text nil (documents-tests--pdf file t)
    (let ((reader (documents-reader file)))
      (should (string-search "First page" (documents-query-file reader '(text 1))))
      (should (string-search "First page" (documents-query-file reader '(text 1)))))))

(ert-deftest documents-first-pin-cannot-supersede-an-in-flight-revert ()
  (documents-tests--pin-during file 'snapshot nil nil
    (cl-letf (((symbol-function 'romacs-document--create) (lambda (&rest _) 78))
              ((symbol-function 'romacs-document--stage) #'ignore))
      (revert-buffer t t)
      (should (= 78 (documents--stage-id documents--candidate))))))

(ert-deftest documents-an-unpinned-note-rejects-a-changed-source-before-ready ()
  (documents-tests--with-pdf file
    (let ((buffer (find-file-noselect file)))
      (unwind-protect
          (with-current-buffer buffer
            (documents-kept-notes)
            (documents-tests--pdf file t)
            (should-error (documents-keep-note 1 :note "unseen") :type 'document-error)
            (should-not (documents-store-notes documents--identity)))
        (kill-buffer buffer)))))

(ert-deftest documents-context-rejects-a-replacement-between-label-and-title ()
  (documents-tests--with-pdf file
    (let ((buffer (find-file-noselect file)) (label (symbol-function 'documents-label)))
      (unwind-protect
          (with-current-buffer buffer
            (cl-letf (((symbol-function 'documents-label)
                       (lambda (page)
                         (prog1 (funcall label page)
                           (setq documents--generation (documents--public file))))))
              (should-error (documents-context) :type 'document-error)))
        (kill-buffer buffer)))))

(ert-deftest documents-agent-view-reads-text-only-from-the-edition-it-described ()
  (documents-tests--with-pdf file
    (let ((buffer (find-file-noselect file)) (state (symbol-function 'romacs-agent-documents--state)))
      (unwind-protect
          (save-window-excursion
            (switch-to-buffer buffer)
            ;; SMELL(test-stub): Replace the edition after the real state call and before the text read.
            (cl-letf (((symbol-function 'romacs-agent-documents--state)
                       (lambda (&rest args)
                         (prog1 (apply state args)
                           (with-current-buffer buffer
                             (setq documents--generation (documents--public file)))))))
              (should-error (romacs-agent-documents--view nil) :type 'document-error)))
        (kill-buffer buffer)))))

(ert-deftest documents-agent-never-paints-a-hit-after-a-replacement ()
  (documents-tests--with-pdf file
    (let ((buffer (find-file-noselect file))
          (query (symbol-function 'romacs-agent-documents--query)) painted)
      (unwind-protect
          (with-current-buffer buffer
            ;; SMELL(test-stub): Deliver a replacement between the real search result and painting its hits.
            (cl-letf (((symbol-function 'romacs-agent-documents--query)
                       (lambda (source request)
                         (prog1 (funcall query source request)
                           (setq documents--generation (documents--public file)))))
                      ((symbol-function 'documents-mark) (lambda (hits) (setq painted hits))))
              (should-error (romacs-agent-documents--point-at (documents-reader file) 2 "kidney")
                            :type 'document-error)
              (should-not painted)))
        (kill-buffer buffer)))))

(ert-deftest documents-note-rechecks-the-edition-after-reading-the-store-and-label ()
  (documents-tests--with-pdf file
    (let ((buffer (find-file-noselect file))
          (notes (symbol-function 'documents-store-notes))
          (label (symbol-function 'documents-label)))
      (unwind-protect
          (with-current-buffer buffer
            (let ((id (documents-store-identity file)))
              (cl-letf (((symbol-function 'documents-store-notes)
                         (lambda (identity)
                           (prog1 (funcall notes identity)
                             (setq documents--generation (documents--public file))))))
                (should-error (documents-keep-note 1 :note "during identification") :type 'document-error)
                (should-not documents--identity))
              (documents--identify)
              (cl-letf (((symbol-function 'documents-label)
                         (lambda (page)
                           (prog1 (funcall label page)
                             (setq documents--generation (documents--public file))))))
                (should-error (documents-keep-note 1 :note "after identification") :type 'document-error))
              (should-not (documents-store-notes id))))
        (kill-buffer buffer)))))

(ert-deftest documents-a-failed-public-read-follows-the-clone-until-close ()
  (documents-tests--pin-during file 'text nil (delete-file file)
    (let ((reader (documents-reader file)))
      (should (string-search "First page" (documents-query-file reader '(text 1))))
      (kill-buffer buffer)
      (should-error (documents-check-reader reader) :type 'document-error))))

(ert-deftest documents-a-survivor-of-the-kill-hook-reads-a-fresh-edition ()
  (documents-tests--with-pdf file
    (let ((buffer (find-file-noselect file)))
      (unwind-protect
          (with-current-buffer buffer
            (documents--identify)
            (documents--forget)
            (documents-tests--pdf file t)
            (should-not (string-search "First page" (documents-query-file (documents-reader file) '(text 1))))
            (documents-keep-note 1 :note "new")
            (should (equal "new" (plist-get (car (documents-store-notes (documents-store-identity file))) :note))))
        (kill-buffer buffer)))))

(ert-deftest documents-a-rebuild-during-the-note-prompt-keeps-the-original-passage ()
  (require 'documents-notes)
  (documents-tests--with-pdf file
    (let ((buffer (find-file-noselect file))
          (id (documents-store-identity file)))
      (unwind-protect
          (with-current-buffer buffer
            (setq documents--selection '(:page 2 :text "kidney" :rects ((1 2 3 4))))
            (cl-letf (((symbol-function 'read-string)
                       (lambda (&rest _)
                         (documents-tests--pdf file t)
                         (revert-buffer t t)
                         (setq documents--selection '(:page 1 :text "new"))
                         "my note")))
              (call-interactively #'documents-add-note))
            (should (equal (plist-get documents--selection :text) "new"))
            (let ((note (car (documents-store-notes id))))
              (should (equal (list 2 "kidney" '((1 2 3 4)) "my note")
                             (mapcar (lambda (key) (plist-get note key)) '(:page :quote :areas :note))))
              (should-not (documents-kept-notes))))
        (kill-buffer buffer)))))

(ert-deftest documents-saving-a-copy-rechecks-after-overwrite-confirmation ()
  (documents-tests--with-pdf file
    (let ((buffer (find-file-noselect file)) (target (concat file ".saved")))
      (unwind-protect
          (with-current-buffer buffer
            (with-temp-file target (insert "original"))
            (cl-letf (((symbol-function 'yes-or-no-p)
                       (lambda (&rest _) (documents-tests--pdf file t) (revert-buffer t t) t)))
              (should-error (documents-save-copy target) :type 'document-error))
            (setq documents--generation (documents-make-generation file))
            (cl-letf (((symbol-function 'yes-or-no-p)
                       (lambda (&rest _) (delete-file (documents--file)) t)))
              (let ((private (documents--file))
                    (err (should-error (documents-save-copy target) :type 'document-error)))
                (should-not (string-search private (error-message-string err)))))
            (should (equal "original" (with-temp-buffer (insert-file-contents target) (buffer-string)))))
        (kill-buffer buffer)))))

(ert-deftest documents-unsaved-note-text-survives-a-store-error ()
  (require 'documents-notes)
  (documents-tests--with-pdf file
    (let ((buffer (find-file-noselect file)) (kill-ring nil))
      (unwind-protect
          (with-current-buffer buffer
            (cl-letf (((symbol-function 'documents-store-add-note)
                       (lambda (&rest _) (error "Database locked"))))
              (should-error (documents-add-note "typed here") :type 'user-error))
            (should (equal "typed here" (car kill-ring)))
            (should-not (documents-store-notes (documents-store-identity file))))
        (kill-buffer buffer)))))

(ert-deftest documents-note-refused-by-the-database-keeps-the-selection-and-text ()
  (require 'documents-notes)
  (documents-tests--with-pdf file
    (let ((buffer (find-file-noselect file)) (kill-ring nil) other)
      (unwind-protect
          (with-current-buffer buffer
            (setq documents--selection '(:page 2 :text "kidney"))
            (cl-letf (((symbol-function 'read-string)
                       (lambda (&rest _)
                         (setq other (sqlite-open documents-database))
                         (sqlite-execute other "BEGIN IMMEDIATE")
                         "typed under lock")))
              (let ((err (should-error (call-interactively #'documents-add-note) :type 'user-error)))
                (should (string-match-p "kill ring" (error-message-string err)))))
            (should (equal "typed under lock" (car kill-ring)))
            (should (equal "kidney" (plist-get documents--selection :text)))
            (should-not (documents-store-notes documents--identity)))
        (when other (sqlite-close other))
        (kill-buffer buffer)))))

(ert-deftest documents-note-follows-the-displayed-digest-across-reloads ()
  (dolist (editions '((t) (nil) (t nil)))
    (documents-tests--with-pdf file
      (let ((buffer (find-file-noselect file)) messages)
        (unwind-protect
            (with-current-buffer buffer
              (let ((target (documents-note-target 2)))
                (dolist (dense editions)
                  (documents-tests--pdf file dense)
                  (revert-buffer t t)
                  (documents-kept-notes))
                (cl-letf (((symbol-function 'message)
                           (lambda (format &rest args) (when format (push (apply #'format format args) messages)))))
                  (documents-keep-note target :note "on A"))
                (if (car (last editions))
                    (progn
                      (should (equal 1 (length messages)))
                      (should (string-match-p "rebuilt.*earlier" (car messages)))
                      (should-not (documents-kept-notes)))
                  (should-not messages)
                  (should (equal "on A" (plist-get (car (documents-kept-notes)) :note))))))
          (kill-buffer buffer))))))

(ert-deftest documents-note-refresh-cannot-list-a-previous-editions-notes ()
  (documents-tests--with-pdf file
    (let ((buffer (find-file-noselect file)) (read-notes (symbol-function 'documents-store-notes)))
      (unwind-protect
          (with-current-buffer buffer
            (let ((target (documents-note-target 2)))
              (cl-letf (((symbol-function 'documents-store-notes)
                         (lambda (identity)
                           (prog1 (funcall read-notes identity)
                             (documents-tests--pdf file t)
                             (revert-buffer t t)))))
                (documents-keep-note target :note "only on A"))
              (should-not documents--notes)))
        (kill-buffer buffer)))))

(ert-deftest documents-note-outlives-its-view-without-touching-the-next-pdf ()
  (require 'documents-notes)
  (documents-tests--with-pdf file
    (let* ((other (documents-tests--pdf (concat file ".other.pdf") t))
           (first (find-file-noselect file)) (second (find-file-noselect other)) messages)
      (unwind-protect
          (with-current-buffer first
            (cl-letf (((symbol-function 'read-string)
                       (lambda (&rest _)
                         (kill-buffer first)
                         (set-buffer second)
                         (setq documents--marks '((1 (1 1 2 2))))
                         (setq-local documents-database (concat other ".sqlite"))
                         "on A"))
                      ((symbol-function 'message)
                       (lambda (format &rest args) (when format (push (apply #'format format args) messages)))))
              (call-interactively #'documents-add-note))
            (should (equal documents--marks '((1 (1 1 2 2)))))
            (should (string-match-p "closed" (car messages)))
            (should-not (string-match-p "rebuilt" (car messages))))
        (when (buffer-live-p first) (kill-buffer first))
        (kill-buffer second))
      (should (equal "on A" (plist-get (car (documents-store-notes (documents-store-identity file))) :note))))))

(ert-deftest documents-reopen-only-on-command-in-a-surviving-view ()
  (documents-tests--with-pdf file
    (let ((buffer (find-file-noselect file)) queued)
      (unwind-protect
          (with-current-buffer buffer
            (setq documents--id 23)
            (cl-letf (((symbol-function 'romacs-surface-destroy) #'ignore)
                      ((symbol-function 'run-with-timer)
                       (lambda (_time _repeat fn &rest args) (push (cons fn args) queued))))
              (documents--forget))
            ;; A later kill hook can yield to every timer before the buffer dies.
            (dolist (call queued) (apply (car call) (cdr call)))
            (should-not documents--generation)
            (run-hooks 'pre-command-hook)
            (should (documents-generation)))
        (kill-buffer buffer)))))

(ert-deftest documents-pinned-link-adopts-notes-and-stays-pinned-on-rename ()
  (documents-tests--with-pdf file
    (let* ((link (concat file ".link.pdf")) (new (concat file ".new.pdf"))
           (old (progn (make-symbolic-link file link)
                       (documents-store--digest link (file-attribute-size (file-attributes link)))))
           (buffer (find-file-noselect link)))
      (unwind-protect
          (with-current-buffer buffer
            (documents-store-visit old link "Book" 3)
            (documents-store-add-note old 2 :note "kept")
            (setq documents--generation (documents-make-generation file))
            (should (equal "kept" (plist-get (car (documents-kept-notes)) :note)))
            (should (= 3 (documents-store-page documents--identity)))
            (rename-file link new)
            (documents-tests--pdf file t)
            (set-visited-file-name new t t)
            (should (string-search "First page" (documents-query '(text 1)))))
        (kill-buffer buffer)))))

(ert-deftest documents-revert-drops-a-copy-overtaken-by-close-or-another-revert ()
  (documents-tests--with-pdf file
    (dolist (event '(closed superseded))
      (with-temp-buffer
        (setq buffer-file-name file documents--id 1 documents--pages 3)
        (let ((make (symbol-function 'documents-make-generation)) copy)
          (cl-letf (((symbol-function 'documents-make-generation)
                     (lambda (&rest args)
                       (prog1 (setq copy (apply make args))
                         (if (eq event 'closed) (setq documents--id nil)
                           (setq documents--requested (1+ documents--serial)))))))
            (should-error (documents--revert) :type 'user-error)
            (should-not (file-exists-p (plist-get copy :file)))))))))

;;; documents-generation-tests.el ends here
