;;; gnosis-test-link-here.el --- Copying and returning to citations -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:
(require 'ert)
(require 'gnosis-test-helpers)
(require 'gnosis-review)
(require 'gnosis-dashboard-themata)
(require 'gnosis-model-explore)
(require 'gnosis-backlinks)
(require 'romacs-markdown-mode)
(require 'romacs-markdown-links)
(require 'documents)

(defun gnosis-test-link--copy (link title)
  "Copy here and check the destinations parsed by both readers."
  (let ((kill-ring nil) (org-stored-links nil))
    (romacs-link-copy)
    (should (equal (car org-stored-links) (list link title)))
    (with-temp-buffer (yank) (should (equal (buffer-string) (format "%s (%s)" title link))))
    (with-temp-buffer
      (org-mode)
      (yank)
      (goto-char 2)
      (should (equal link (org-element-property :raw-link (org-element-context)))))
    (with-temp-buffer
      (romacs-markdown-mode)
      (yank)
      (should (equal link (nth 3 (romacs-markdown-link-at 2)))))))

(ert-deftest gnosis-link-create-distinct-files ()
  "A collision must neither save an existing draft nor link its ID."
  (gnosis-test-with-db
    (let* ((gnosis-nodes-dir gnosis-dir) (gnosis-nodes-timestring "fixed")
           (old (gnosis-nodes-create-link "C"))
           (file (gnosis-nodes-path (substring (car old) 3))))
      (with-current-buffer (find-file-noselect (expand-file-name file gnosis-dir))
        (insert "unfinished")
        (unwind-protect
            (progn
              (should-not (equal (car old) (car (gnosis-nodes-create-link "C#"))))
              (should (buffer-modified-p))
              (let* ((title "Input/output tables")
                     (id (substring (car (gnosis-nodes-create-link title)) 3)))
                (should (equal title (gnosis-get 'title 'nodes `(= id ,id))))
                (should-not (file-name-directory (gnosis-get 'file 'nodes `(= id ,id))))))
          (set-buffer-modified-p nil))))))

(ert-deftest gnosis-link-parent-number ()
  "Cut the heading before losing the only difference between two parents."
  (cl-loop for width from 13 to 60
           for first = (gnosis-backlinks--title "Lecture 12:Filtration pressure in the body" '(nil nil nil (10)) width)
           for second = (gnosis-backlinks--title "Lecture 13:Filtration pressure in the body" '(nil nil nil (10)) width)
           do (should (<= (string-width first) width))
           (should-not (equal first second))))

(ert-deftest gnosis-link-long-title ()
  "Keep a long title intact inside a note with a legal filename."
  (gnosis-test-with-db
    (let* ((gnosis-nodes-dir gnosis-dir) (title (make-string 300 ?λ))
           (id (substring (car (gnosis-nodes-create-link title)) 3)))
      (should (equal title (gnosis-get 'title 'nodes `(= id ,id)))))))

(ert-deftest gnosis-link-create-rollback ()
  "A failed save must leave neither a file nor a visiting draft."
  (gnosis-test-with-db
    (let* ((gnosis-nodes-dir gnosis-dir) (gnosis-nodes-timestring nil)
           (file (expand-file-name "Fresh.org" gnosis-dir))
           (write-file-functions (list (lambda () (error "Out of space")))))
      (should-error (gnosis-nodes-create-link "Fresh"))
      (should-not (file-exists-p file))
      (should-not (get-file-buffer file)))))

(ert-deftest gnosis-link-backlinks-clipped-match ()
  "Nested lectures need their nearest parent and a late match needs its title."
  (let ((name "Pharmacology:Lecture 12:Filtration pressure in the body"))
    (should (string-prefix-p "Lecture 12 › " (gnosis-backlinks--title name '(nil nil nil (23 12)) 32))))
  (pcase-dolist (`(,title ,word ,width ,start)
                 '(("Introduction to Renal Filtration Pressure" "Pressure" 25 "Introduction")
                   ("AlphaBetaGamma" "Gamma" 10 "")))
    (let ((text (copy-sequence title)))
      (put-text-property (string-search word text) (length text) 'face 'romacs-complete-match text)
      (let ((shown (gnosis-backlinks--shorten text width)))
        (should (string-prefix-p start shown))
        (should (string-search word shown))
        (should (<= (string-width shown) width))))))

(ert-deftest gnosis-link-backlinks-same-heading ()
  "Two long, identical headings still need the lecture number and whole words."
  (should (string-prefix-p "Lecture 12 › " (gnosis-backlinks--title
                                         "Lecture 12:Filtration pressure in the body"
                                         '(nil nil nil (10)) 29)))
  (dolist (width '(25 36))
    (let* ((name "Week 2:Filtration pressure in the body")
           (line (gnosis-backlinks--title name (list "n" name "n.org" '(6)) width)))
      (should (string-prefix-p "Week 2 › Filtration" line))
      (should (<= (string-width line) width))
      (should-not (string-match-p "p[r]?…$" line)))))

(ert-deftest gnosis-link-backlinks-citation-bracket ()
  "Closing punctuation belongs to the sentence, outside the bold citation."
  (let ((text (gnosis-backlinks--sentence "See [" "this note" "] here" 30)))
    (should (equal text "See [this note] here"))
    (should (memq 'bold (ensure-list (get-text-property 5 'face text))))
    (should-not (memq 'bold (ensure-list (get-text-property 14 'face text)))))
  (should (equal (gnosis-backlinks--sentence "" "Pressure across membranes" "" 12) "Pressure…")))

(ert-deftest gnosis-link-copy-uses-the-heading-only-with-consent ()
  (gnosis-test-with-db
    (with-temp-buffer
      (org-mode)
      (setq buffer-file-name (expand-file-name "journal.org" gnosis-dir))
      (insert ":PROPERTIES:\n:ID: root\n:END:\n#+title: Morning ]] [notes]\n")
      (gnosis-test-link--copy "id:root" "Morning ]] [notes]")
      (insert "* Afternoon\n")
      (should-not (romacs-link-here))
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) nil)))
        (should-error (romacs-link-copy) :type 'user-error))
      (should-not (org-entry-get nil "ID"))
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) t))) (romacs-link-copy))
      (let ((id (org-entry-get nil "ID")))
        (should id)
        (gnosis-test-link--copy (concat "id:" id) "Afternoon"))
      (should-not (file-exists-p buffer-file-name)))))

(ert-deftest gnosis-link-copy-keeps-the-page-and-highlight ()
  (gnosis-test-with-db
    (with-temp-buffer
      (setq major-mode 'documents-mode buffer-file-name (expand-file-name "example.pdf" gnosis-dir)
            documents--pending '(5 . 24))
      (gnosis-test-link--copy (concat "docview:" (abbreviate-file-name buffer-file-name) "::5++24") "example, p. 5")
      (should-not (file-exists-p library-database))
      (sqlite-execute (library--database)
                      "INSERT INTO items(path,id,words,title,type) VALUES (?,'book','example','Example','book')"
                      (list buffer-file-name))
      (sqlite-close (cdr library--connection))
      (setq library--connection nil)
      (should (string-prefix-p "docview:" (car (romacs-link-here))))
      (should-not library--connection)
      (gnosis-test-link--copy "library:book::page=5" "Example, p. 5")
      (should (caar (library--select "SELECT digest FROM items WHERE id='book'"))))
    (with-temp-buffer
      (gnosis-model-explore-mode)
      (setq gnosis-model-explore--state '(:resource "bones" :highlight ("ulna")
                                       :scene ((objects . (((id . "ulna") (label . "Ulna")))))))
      (gnosis-test-link--copy "gnosis-model:bones#ulna" "Ulna"))))

(ert-deftest gnosis-link-copy-review-does-not-give-away-the-card ()
  (gnosis-test-with-db
    (save-window-excursion
      (let ((id (gnosis-add-thema-fields "basic" "A revealing prompt" nil '("Secret")
                                         "* Header\n:PROPERTIES:\n:ID: inner\n:END:\nInside"
                                         nil 0 nil nil 42)))
        (with-current-buffer (gnosis-review--setup-buffer (list id))
          (unwind-protect (gnosis-test-link--copy "card:42" "Card in review")
            (kill-buffer)))
        (gnosis-dashboard-output-themata (list id))
        (with-current-buffer gnosis-dashboard-buffer-name
          (unwind-protect
              (progn (gnosis-test-link--copy "card:42" "A revealing prompt") (romacs-link-copy))
            (kill-buffer)))
        (with-temp-buffer
          (org-mode)
          (yank)
          (goto-char 2)
          (org-open-at-point)
          (search-forward "Inside")
          (should (equal (org-entry-get nil "ID") "inner"))
          (unwind-protect (gnosis-test-link--copy "card:42" "A revealing prompt")
            (kill-buffer)))))))

(ert-deftest gnosis-link-backlinks-land-on-the-right-line-and-return ()
  (gnosis-test-with-db
    (save-window-excursion
      (let ((gnosis-nodes-dir gnosis-dir) (origin (current-buffer))
            (file (expand-file-name "sky.org" gnosis-dir))
            (link "[[id:light][light in air]]"))
        (with-temp-file file
          (insert ":PROPERTIES:\n:ID: sky\n:END:\n#+title: Sky\n* Rays\nSee " link "\n"))
        (gnosis-add-thema-fields "basic" "Colour?" nil '("Blue") (concat "Recall " link) nil 0 '("light") nil 12)
        (dolist (choice '("Sky" "Colour?"))
          (let ((gnosis-nodes-completing-read-func
                 (lambda (_ choices)
                   (should (equal choices '("Sky" "Colour?")))
                   (let ((annotate (plist-get completion-extra-properties :annotation-function)))
                     (should (string-search "See light in air" (funcall annotate "Sky")))
                     (should (string-search "Recall light in air" (funcall annotate "Colour?"))))
                   choice)))
            (gnosis-backlinks "light")
            (let ((source (current-buffer)))
              (unwind-protect
                  (progn
                    (should (looking-at "light in air"))
                    (should-not (invisible-p (point)))
                    (when (equal choice "Colour?") (should buffer-read-only))
                    (let ((last-command 'romacs-link-backlinks)) (call-interactively #'org-mark-ring-goto))
                    (should (eq origin (current-buffer))))
                (kill-buffer source)))))))))

(ert-deftest gnosis-link-backlinks-keep-the-citation-in-view ()
  (gnosis-test-with-db
    (let* ((gnosis-nodes-dir gnosis-dir)
           (file (expand-file-name "echo.org" gnosis-dir))
           (link "[[id:echo][the echo]]")
           (gnosis-nodes-completing-read-func
            (lambda (_ choices)
              (let* ((metadata (completion-metadata "" choices nil))
                     (prop (lambda (key) (completion-metadata-get metadata key)))
                     (annotate (funcall prop 'annotation-function))
                     (line (funcall annotate "Ήχος"))
                     (other (funcall annotate "Ήχος:Θόρυβος")))
                (dolist (key '(display-sort-function cycle-sort-function))
                  (should (equal (funcall (funcall prop key) (reverse choices))
                                 '("Δάσος" "Ήχος" "Ήχος:Θόρυβος" "A card"))))
                (let* ((completion-styles '(flex))
                       (matches (completion-all-completions "ο" choices nil 1 metadata)))
                  (setcdr (last matches) nil)
                  (should (equal (funcall (funcall prop 'display-sort-function) matches)
                                 '("Δάσος" "Ήχος" "Ήχος:Θόρυβος"))))
                (let* ((display (funcall prop 'group-function))
                       (first (concat (funcall display "Ήχος" t) line))
                       (second (concat (funcall display "Ήχος:Θόρυβος" t) other)))
                  (should (= (string-search "…" first) (string-search "heading" second)
                             (+ 2 (string-width "Ήχος › Θόρυβος")))))
                (should-not (string-search "Θόρυβος" other))
                (should (string-search "property · the echo" (funcall annotate "Δάσος")))
                (should (memq 'default (ensure-list (get-text-property (string-search "the echo" line) 'face line))))
                (should (eq (get-text-property (string-search "…" line) 'face line) 'romacs-ui-muted))
                (throw 'read t)))))
      (with-temp-file file
        (insert ":PROPERTIES:\n:ID: sound\n:END:\n#+title: Ήχος\n"
                "Standing at the top of the hill in the late afternoon we hear " link ".\n"
                "* [[id:echo][Θόρυβος]]\n:PROPERTIES:\n:ID: noise\n:END:\n"))
      (with-temp-file (expand-file-name "forest.org" gnosis-dir)
        (insert ":PROPERTIES:\n:ID: woods\n:SOURCE: " link "\n:END:\n#+title: Δάσος\n"))
      (gnosis-add-thema-fields "basic" "A card" nil '("Echo") link nil 0 '("echo") nil 18)
      (should (catch 'read (gnosis-backlinks "echo") nil)))))

(ert-deftest gnosis-link-backlinks-use-enclosing-id-without-writing ()
  (gnosis-test-with-db
    (let ((gnosis-nodes-dir gnosis-dir)
          (gnosis-nodes-completing-read-func (lambda (_ choices) (throw 'read choices))))
      (with-temp-file (expand-file-name "source.org" gnosis-dir)
        (insert ":PROPERTIES:\n:ID: source\n:END:\n#+title: Source\n[[id:outer][Topic]]"))
      (with-temp-buffer
        (org-mode)
        (insert "* Topic\n:PROPERTIES:\n:ID: outer\n:END:\n** Details\nDetails here")
        (setq buffer-read-only t)
        (should (equal (catch 'read (gnosis-nodes-visit-backlinks)) '("Source")))
        (should-not (org-entry-get nil "ID"))))))

(ert-deftest gnosis-link-backlinks-without-collection ()
  (let ((gnosis-dir (make-temp-file "empty-gnosis" t)) (gnosis-db nil))
    (unwind-protect
        (progn (gnosis-backlinks "outside")
               (should-not (file-exists-p (expand-file-name "gnosis.db" gnosis-dir))))
      (when gnosis-db (gnosis-sqlite-close gnosis-db))
      (delete-directory gnosis-dir t))))

(ert-deftest gnosis-link-markdown-pastes-unbalanced-titles-and-paths ()
  (let ((link "docview:/tmp/book <draft>.pdf::3"))
    (dolist (title '("With [unclosed" "See [a](b) now" "Backslash\\" "An <https://example.org>"))
      (with-temp-buffer
        (romacs-markdown-mode)
        (romacs-link--yank (cons link title))
        (should (equal link (nth 3 (romacs-markdown-link-at 2))))))))

(ert-deftest gnosis-link-backlinks-merge-both-document-names ()
  (gnosis-test-with-db
    (with-temp-buffer
      (setq major-mode 'documents-mode buffer-file-name (expand-file-name "example.pdf" gnosis-dir)
            documents--pending '(5 . 24))
      (let* ((lecture (concat "gnosis-lecture:" buffer-file-name))
             (text (format "[[gnosis-lecture:3:%s][Lecture]]" buffer-file-name))
             (gnosis-nodes-completing-read-func
              (lambda (_ choices)
                (should (equal (sort choices #'string<) '("Alias" "Both" "Page")))
                (let ((line (funcall (plist-get completion-extra-properties :annotation-function) "Page")))
                  (should (string-search "Lecture" line)))
                (throw 'read t))))
        (sqlite-execute (library--database)
                        "INSERT INTO items(path,id,words,title,type) VALUES (?,'book','example','Example','book')"
                        (list buffer-file-name))
        (gnosis-add-thema-fields "basic" "Page" nil '("One") text nil 0 (list lecture) nil 80)
        (gnosis-add-thema-fields "basic" "Both" nil '("Two") (concat text " [[library:book][Book]]")
                                 nil 0 (list lecture "library:book") nil 81)
        (with-temp-file buffer-file-name (insert "PDF"))
        (setq-local library--item (cons "book" buffer-file-name))
        (let ((alias (expand-file-name "alias.pdf" gnosis-dir)))
          (make-symbolic-link buffer-file-name alias)
          (setq buffer-file-name alias)
          (gnosis-add-thema-fields "basic" "Alias" nil '("Three") (format "[[gnosis-lecture:4:%s]]" alias)
                                   nil 0 (list (concat "gnosis-lecture:" alias)) nil 82))
        (should (catch 'read (romacs-link-backlinks) nil))
        (should (equal (sort (plist-get (gnosis-source-backlinks "book") :themata) #'<) '(80 81)))))))

(ert-deftest gnosis-link-backlinks-use-wrapped-live-text-once ()
  (gnosis-test-with-db
    (let* ((gnosis-nodes-dir gnosis-dir)
           (file (expand-file-name "source.org" gnosis-dir))
           (gnosis-nodes-completing-read-func
            (lambda (_ choices)
              (let* ((annotate (plist-get completion-extra-properties :annotation-function))
                     (line (funcall annotate (car choices))))
                (should (string-search "first line second line" line))
                (should-not (string-search "id:" line))
                (should (eq line (funcall annotate (car choices))))
                (throw 'read t)))))
      (with-temp-file file
        (insert ":PROPERTIES:\n:ID: source\n:END:\n#+title: Source\nSee [[id:dest][Original]]."))
      (with-current-buffer (find-file-noselect file)
        (unwind-protect
            (progn
              (goto-char (point-min)) (search-forward "Original") (replace-match "first line\nsecond line" t)
              (should (catch 'read (gnosis-backlinks "dest") nil))
              (delete-region (pos-bol 0) (point-max))
              (should (equal (gnosis-backlinks--excerpt '("source" "Source" "source.org") "dest") "link removed")))
          (set-buffer-modified-p nil)
          (kill-buffer)))
      (should (equal (gnosis-backlinks--excerpt '("locked" "Secret" "locked.org.gpg") "dest")
                     "Encrypted note")))))

(ert-deftest gnosis-link-backlinks-protect-the-unanswered-card ()
  (gnosis-test-with-db
    (gnosis-add-thema-fields "basic" "Secret {{c1::Athens}}" nil '("Athens") "[[id:city][Athens]]"
                             nil 0 '("city") nil 77)
    (should (equal (cadar (gnosis-backlinks--rows "city")) "Secret Athens"))
    (save-window-excursion
      (with-current-buffer (gnosis-review--setup-buffer '(77))
        (rename-buffer "*renamed review*" t)
        (unwind-protect
            (let* ((gnosis-review--display-buffer (current-buffer))
                   (gnosis-review--running (gnosis-review-state-session-id gnosis-review--state))
                   (row (car (gnosis-backlinks--rows "city"))))
              (should (equal (cadr row) "Card in review"))
              (should (string-empty-p (gnosis-backlinks--excerpt row "city")))
              (should-error (gnosis-card-open "77") :type 'user-error))
          (kill-buffer))))))

(ert-deftest gnosis-link-backlinks-follow-a-file-moved-during-selection ()
  (gnosis-test-with-db
    (save-window-excursion
      (let* ((gnosis-nodes-dir gnosis-dir)
             (old (expand-file-name "old.org" gnosis-dir))
             (new (expand-file-name "new.org" gnosis-dir))
             (gnosis-nodes-completing-read-func
              (lambda (_ choices) (rename-file old new) (car choices))))
        (with-temp-file old
          (insert ":PROPERTIES:\n:ID: source\n:END:\n#+title: Source\nSee [[id:dest][Target]]."))
        (gnosis-backlinks "dest")
        (unwind-protect
            (progn (should (equal new buffer-file-name)) (should (looking-at "Target")))
          (kill-buffer))))))

(ert-deftest gnosis-link-backlinks-bound-preview-work ()
  (gnosis-test-with-db
    (let ((gnosis-nodes-dir gnosis-dir) (row '("long" "Long" "long.org")))
      (with-temp-file (expand-file-name "long.org" gnosis-dir)
        (insert ":PROPERTIES:\n:ID: long\n:END:\n#+title: Long\n"
                (make-string 25000 ?a) " [[id:dest][The whole phrase]] " (make-string 25000 ?b)))
      (let ((line (gnosis-backlinks--excerpt row "dest" 20)))
        (should (<= (string-width line) 20))
        (should (string-search "The whole phrase" line)))
      (with-temp-file (expand-file-name "long.org" gnosis-dir)
        (insert (make-string 200000 ?x)))
      (should (string-empty-p (gnosis-backlinks--excerpt row "dest"))))))

(ert-deftest gnosis-link-backlinks-display-a-long-lecture-citation ()
  (gnosis-test-with-db
    (let* ((file (concat "/tmp/" (make-string 80 ?α) ".pdf"))
           (key (concat "gnosis-lecture:" file))
           (link (format "[[gnosis-lecture:1:%s][Notes]]" (url-hexify-string file))))
      (gnosis-add-thema-fields "basic" (concat "{{c1::Read}} (" link ").")
                               nil '("Yes") "" nil 0 (list key) nil 89)
      (let ((row (car (gnosis-backlinks--rows key))))
        (should (equal (gnosis-backlinks--excerpt row key) "Read (Notes)."))
        (should (equal (gnosis-backlinks--excerpt row key 9) "…(Notes)."))))))

(ert-deftest gnosis-link-backlinks-keep-heading-colons-and-matches ()
  (gnosis-test-with-db
    (let* ((gnosis-nodes-dir gnosis-dir)
           (gnosis-nodes-completing-read-func
            (lambda (_ choices)
              (let* ((meta (completion-metadata "" choices nil))
                     (sorter (completion-metadata-get meta 'display-sort-function))
                     (group (completion-metadata-get meta 'group-function))
                     (names (funcall sorter choices))
                     (name (copy-sequence (car names))))
                (should (equal (cdr names) '("Physics: waves:Part 1: Overview:Note 10")))
                (put-text-property 0 (length name) 'face 'completions-common-part name)
                (let ((shown (string-trim-right (funcall group name t))))
                  (should (string-suffix-p " › Note 2" shown))
                  (should (memq 'completions-common-part (ensure-list (get-text-property 0 'face shown))))
                  (should (memq 'romacs-ui-muted (ensure-list (get-text-property 0 'face shown)))))
                (throw 'read t)))))
      (with-temp-file (expand-file-name "waves.org" gnosis-dir)
        (insert ":PROPERTIES:\n:ID: waves\n:END:\n#+title: Physics: waves\n"
                "* Part 1: Overview\n:PROPERTIES:\n:ID: overview\n:END:\n"
                "** Note 10\n:PROPERTIES:\n:ID: ten\n:END:\n[[id:dest]]\n"
                "** Note 2\n:PROPERTIES:\n:ID: two\n:END:\n[[id:dest]]\n"))
      (should (catch 'read (gnosis-backlinks "dest") nil))
      (let* ((row (car (gnosis-backlinks--rows "dest")))
             (name (copy-sequence (cadr row))))
        (should (string-prefix-p "Physics: waves › Part 1: Overview › Note "
                                 (gnosis-backlinks--title name row 60)))
        (should (string-prefix-p "Note " (gnosis-backlinks--title name row 10)))
        (let ((at (string-search "Overview" name)))
          (put-text-property at (+ at 8) 'face 'romacs-complete-match name))
        (let* ((shown (gnosis-backlinks--title name row 24))
               (match (string-search "Overview" shown)))
          (should match)
          (should (memq 'romacs-complete-match (ensure-list (get-text-property match 'face shown)))))))))

(provide 'gnosis-test-link-here)
;;; gnosis-test-link-here.el ends here
