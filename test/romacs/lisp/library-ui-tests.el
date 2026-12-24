;;; library-ui-tests.el --- Tests for the Romacs Library screen  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Focused ERT tests for `library-ui', `library-ui-home', and `library-manuals'
;; backed by the real SQLite `library' core and real Gnosis backlinks over
;; isolated temporary databases.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'library)
(require 'library-ui)
(require 'library-manuals)
(require 'romacs-menus-prefixes)
(require 'which-key)
(require 'romacs-editing-style)
(require 'romacs-evil-views)
(require 'org-id)
(require 'gnosis)
(require 'gnosis-nodes)
(require 'gnosis-links)

;;;; Isolated real-core SQLite fixture helpers

(defun library-ui-tests--seed (items)
  "Populate the current isolated `library-database' with ITEMS."
  (let ((db (library--database))
        (ids nil))
    (dolist (it items (nreverse ids))
      (let* ((id (apply #'library-add (plist-get it :path) (plist-get it :title)
                        (list :type (plist-get it :type)
                              :year (plist-get it :year)
                              :source (plist-get it :source)
                              :tags (plist-get it :tags)
                              :place (plist-get it :place)))))
        (when (plist-get it :opened)
          (sqlite-execute db "UPDATE items SET opened = ? WHERE id = ?"
                          (list (plist-get it :opened) id)))
        (push (cons (plist-get it :path) id) ids)))))

(defconst library-ui-tests--items
  '((:path "demo:atlas" :title "Atlas of Coastal Flora"
     :type book :year 2021 :source "Books" :tags ("botany" "atlas" "fieldwork" "ecology")
     :place ((page . 118) (pages . 280)) :opened 1798113900.0)
    (:path "demo:civic" :title "Foundations of Civic Architecture"
     :type course :year 2019 :source "Courses" :tags ("architecture" "history" "urbanism")
     :place ((part . 4) (parts-count . 16) (time . 870) (duration . 2400)) :opened 1798034000.0)
    (:path "demo:elements" :title "Éléments of Coastal Navigation"
     :type book :year 2018 :source "Books" :tags ("botany" "coastal" "cartography")
     :place ((page . 44)) :opened 1797950000.0)
    (:path "demo:harbor" :title "Lanterns Over Harbor"
     :type film :year 2020 :source "Films" :tags ("cinema" "lighting")
     :place nil :opened nil))
  "Invented fixture items for Library UI tests over real SQLite.")

(defun library-ui-tests--with-db (items fn)
  "Run FN in a fresh `*Library*' buffer over a temporary SQLite core DB."
  (let* ((dir (make-temp-file "library-ui-test-" t))
         (library-database (expand-file-name "library.sqlite" dir))
         (library--connection nil)
         (library-sources nil)
         (buf (generate-new-buffer " *library-ui-test*"))
         (opened nil))
    (unwind-protect
        (let ((ids (library-ui-tests--seed items)))
          (cl-letf (((symbol-function 'library-open)
                     (lambda (id &optional _fields) (push id opened))))
            (with-current-buffer buf
              (library-ui-mode)
              (library-ui--load-counts)
              (library-ui--set-query "")
              (funcall fn ids (lambda () opened)))))
      (when (buffer-live-p buf) (kill-buffer buf))
      (when (sqlitep (cdr library--connection)) (sqlite-close (cdr library--connection)))
      (delete-directory dir t))))

;;;; Tests

(ert-deftest library-ui-empty-library-guides-user ()
  "An empty library shows the neutral one-sentence card with no search line."
  (library-ui-tests--with-db nil
    (lambda (_ids _opened)
      (let ((text (buffer-string))
            (hdr (library-ui--header)))
        (should (string-search "Your library is empty" text))
        (should (string-search "library-sources" text))
        (should-not (string-search "type:book" text))
        (should-not (text-property-not-all (point-min) (point-max) 'library-ui-stop nil))
        (should-not (string-search "Continue" text))
        (should (string-search "add" hdr))
        (should (string-search "refresh" hdr))
        (should (string-search "quit" hdr))
        (should-not (string-search "open" hdr))
        (should-not (string-search "filter" hdr))))))

(ert-deftest library-ui-home-cards-subjects-romacs-progress-and-resume ()
  "Home shows icon-prefixed cards, Subjects, Romacs manuals, progress bars, and RET resumes."
  (library-ui-tests--with-db library-ui-tests--items
    (lambda (ids opened-fn)
      (let ((text (buffer-string)))
        (should (string-search "Continue" text))
        (should (string-search "Atlas of Coastal Flora" text))
        ;; Cards drop uppercase type words like BOOK and COURSE.
        (should-not (string-search "BOOK" text))
        (should-not (string-search "COURSE" text))
        (should (string-search "Subjects" text))
        (should (string-search "botany" text))
        ;; Romacs's own manuals appear on Home dynamically from manual.org.
        (should (string-search "Romacs" text))
        (should (string-search "Tutorial" text))
        (should-not (string-search "Sources:" text))
        (should (string-search "━" text))
        ;; Course with duration + parts-count has real progress; book without total does not.
        (should (numberp (library-progress (library-item "demo:civic"))))
        (let* ((it3 (library-item "demo:elements"))
               (card3 (library-ui-home--continue-card it3 34 2 3)))
          (should-not (library-progress it3))
          (should-not (seq-some (lambda (l) (string-search "━" l)) (plist-get card3 :lines))))
        (library-ui-open)
        (should (equal (funcall opened-fn) (list (cdr (assoc "demo:atlas" ids)))))))))

(ert-deftest library-ui-home-2d-keyboard-navigation-and-selection ()
  "Every chip, Continue card, Subject, and Romacs manual is keyboard-reachable and actionable."
  (library-ui-tests--with-db library-ui-tests--items
    (lambda (ids opened-fn)
      (cl-letf (((symbol-function 'library-ui--body-width) (lambda () 120)))
        (library-ui--set-query "")
        ;; Starts on Continue card 0, visibly highlighted.
        (should (eq (plist-get (library-ui-home-stop-at) :kind) 'card))
        (should (eql (plist-get (library-ui-home-stop-at) :idx) 0))
        (should (overlayp library-ui-home--sel-ov))
        (let ((blk (overlay-get library-ui-home--sel-ov 'romacs-block)))
          (should (eq (plist-get (cdr (nth 0 blk)) :face) 'romacs-ui-surface-selected))
          (should (eq (plist-get (cdr (nth 1 blk)) :face) 'romacs-ui-surface)))
        ;; Right steps across Continue cards.
        (library-ui-right)
        (should (eql (plist-get (library-ui-home-stop-at) :idx) 1))
        (library-ui-open)
        (should (equal (car (funcall opened-fn)) (cdr (assoc "demo:civic" ids))))
        ;; Up reaches Type chips keeping column 1 (`Books'); RET filters.
        (library-ui-up)
        (should (eq (plist-get (library-ui-home-stop-at) :kind) 'chip))
        (should (equal (plist-get (library-ui-home-stop-at) :query) "type:book"))
        (library-ui-open)
        (should (equal library-ui--query "type:book"))
        ;; Back Home: Down reaches Subjects, preserving column across rows.
        (library-ui-home)
        (library-ui-down)
        (should (eq (plist-get (library-ui-home-stop-at) :kind) 'subject))
        (library-ui-right)
        (let ((col (cdr library-ui-home--pos)))
          (should (= col 1))
          (library-ui-down)
          (should (eq (plist-get (library-ui-home-stop-at) :kind) 'subject))
          (should (= (cdr library-ui-home--pos) col))
          (let ((want-q (plist-get (library-ui-home-stop-at) :query)))
            (should (string-prefix-p "tag:" want-q))
            (library-ui-open)
            (should (equal library-ui--query want-q))))
        ;; Down past Subjects reaches Romacs manuals and RET opens the selected one.
        (library-ui-home)
        (let (manual-opened)
          (cl-letf (((symbol-function 'library-manuals-open-romacs)
                     (lambda (sec) (setq manual-opened (or sec 'tutorial)))))
            (while (not (eq (plist-get (library-ui-home-stop-at) :kind) 'manual))
              (library-ui-down))
            (library-ui-open)
            (should manual-opened)))))))

(ert-deftest library-ui-results-count-place-tags-hl-line-and-header ()
  "Results show count in search bar, dim place, borderless tags, hl-line, and no duplicate keys."
  (library-ui-tests--with-db library-ui-tests--items
    (lambda (_ids _opened)
      ;; Lone type: query knows exact count immediately in the search line.
      (should (string-search "4 items" (library-ui--header)))
      (library-ui--set-query "type:book")
      (let ((text (buffer-string)))
        (should (string-search "2 results" text))
        (should (string-search "p. 118" text))
        ;; Selected row uses left accent rail plus nested selected-tag overlays.
        (should-not (bound-and-true-p hl-line-mode))
        (should (consp library-ui--sel-ovs))
        (should (eq (plist-get (cdr library-ui--row-sel-box) :rail) 'romacs-ui-accent))
        ;; Header drops total count in Results and keeps screen keys only.
        (let ((hdr (library-ui--header)))
          (should-not (string-search "items" hdr))
          (should (string-search "preview" hdr))
          (should-not (string-search "cite" hdr))
          (should-not (string-search "done" hdr))
          (should (string-search "cite" text))
          (should (string-search "Book" text))
          (should (string-search "Left at p. 118 of 280" text)))
        ;; Toggling preview off and back on restores inline preview cleanly.
        (library-ui-toggle-preview)
        (should-not library-ui-preview)
        (should-not (library-ui--inline-preview-p))
        (library-ui-toggle-preview)
        (should library-ui-preview)
        (should (library-ui--inline-preview-p)))
      ;; Middle-elision keeps late matches visible; early matches avoid elision.
      (let* ((long "Lecture 04 Structural Timber Connections and Long Span Trusses Revised Working Notes")
             (late (library-ui--fit-title long '("working" "notes") 42))
             (early (library-ui--fit-title long '("lecture") 42))
             (wpos (string-search "Working" late)))
        (should (string-search " … " late))
        (should wpos)
        (should (eq (get-text-property wpos 'face late) 'library-ui-match))
        (should-not (string-search " … " early)))
      ;; Dynamic title room: rows without place/year claim that free space.
      (let* ((base-title "A Very Long Botanical Monograph Title Extending Past Place Column")
             (with-place (library-ui--result-row
                          (list :title base-title :type 'book :year 2021
                                :place '((page . 118)) :tags '("botany"))
                          nil 100))
             (no-place (library-ui--result-row
                        (list :title base-title :type 'book :year 2021 :tags '("botany"))
                        nil 100))
             (no-year (library-ui--result-row
                       (list :title base-title :type 'book :tags '("botany"))
                       nil 100)))
        (should (< (string-search "…" with-place) (string-search "…" no-place)))
        (should (or (null (string-search "…" no-year))
                    (< (string-search "…" no-place) (string-search "…" no-year)))))
      ;; Completion rows lead with a space and tint tag icons in info colour.
      (let* ((meta (let ((ht (make-hash-table :test #'equal)))
                     (puthash "botany" '(12 . tag) ht) ht))
             (row (car (library-ui--complete-rows '("botany") meta)))
             (pref (cadr row)))
        (should (string-prefix-p " " pref))
        (should (or (= (length pref) 3)
                    (eq (get-text-property 1 'face pref) 'romacs-ui-info))))
      ;; Row tags use soft fill with no border (:edge nil).
      (let* ((row (library-ui--result-row (library-item "demo:atlas") nil 100))
             (pos (string-search "botany" row))
             (blk (and pos (get-text-property pos 'romacs-block row))))
        (should blk)
        (should-not (plist-get (cdr blk) :edge)))
      ;; Accented match highlighting via real `library-query-fold'.
      (library-ui--set-query "type:book elements")
      (let* ((buf-str (buffer-string))
             (pos (string-search "Éléments" buf-str)))
        (should pos)
        (should (eq (get-text-property pos 'face buf-str) 'library-ui-match)))
      ;; Unknown field shows plain ignored text inline without shifting rows or hiding matches.
      (library-ui--set-query "bogus:123 coastal")
      (let ((text (buffer-string)))
        (should (string-search "bogus:123 ignored" text))
        (should-not (string-search "bogus:123 ?" text))
        (should (string-search "Atlas of Coastal Flora" text))
        ;; Search line sits on line 2 and first result on line 4 (never pushed down).
        (should (string-search "Atlas of Coastal Flora" (nth 3 (split-string text "\n")))))
      ;; While prompting, unfinished `type:' is neutral, no ignored note, and uses stored total.
      (let ((library-ui--prompting t))
        (library-ui--set-query "type:")
        (let ((text (buffer-string)))
          (should-not (string-search "ignored" text))
          (should-not (string-search "type: ?" text))
          (should (string-search "4 results" text))))
      ;; Half-typed tag prefix `(begins . TEXT)' routes through idle `library-count' cleanly.
      (library-ui--set-query "tag:bot")
      (should (string-search "Atlas of Coastal Flora" (buffer-string)))
      ;; Exact lone type: count > filter-limit is never capped; bounded idle count caps at N+.
      (let ((library-ui-filter-limit 2))
        (should (equal (substring-no-properties (library-ui--count-label 1500)) "1,500 results"))
        (should (equal (substring-no-properties (library-ui--count-label 3 t)) "2+ results"))
        (library-ui--set-query "year:2018..2021")
        (library-ui--run-idle-count (current-buffer) library-ui--count-gen library-ui--parsed)
        (should (string-search "2+ results" (buffer-string)))))))

(ert-deftest library-ui-preview-shows-real-gnosis-backlinks ()
  "Preview renders real Gnosis note and card backlinks in neutral pills with glyphs."
  (let* ((gdir (file-name-as-directory (make-temp-file "library-ui-gnosis-" t)))
         (gnosis-dir gdir)
         (gnosis-nodes-dir gdir)
         (gnosis-testing t)
         (gnosis-vc-auto-push nil)
         (gnosis-db--failed-integrity (make-hash-table :test 'equal))
         (gnosis--id-cache nil)
         (org-id-locations (make-hash-table :test 'equal))
         (org-id-files nil)
         (org-id-locations-file (expand-file-name "org-ids" gdir))
         (gnosis-db (gnosis-sqlite-open (expand-file-name "gnosis.db" gdir))))
    (unwind-protect
        (progn
          (gnosis-db-init)
          (library-ui-tests--with-db library-ui-tests--items
            (lambda (ids _opened)
              (let* ((atlas-id (cdr (assoc "demo:atlas" ids)))
                     (note-file (expand-file-name "coastal-field-notes.org" gdir))
                     (cite (format "[[library:%s::page=118][Atlas of Coastal Flora]]" atlas-id)))
                (with-temp-file note-file
                  (insert ":PROPERTIES:\n:ID: note-coastal-1\n:END:\n"
                          "#+title: Salt Marsh Zonation Notes\n\n"
                          "See " cite ".\n"))
                (gnosis-nodes-update-file note-file)
                (gnosis-add-thema-fields "basic" "What zone borders tidal flats?" nil '("Low marsh")
                                         cite nil 0 (gnosis-extract-id-links cite))
                (library-ui--set-query "type:book atlas")
                (let* ((text (buffer-string))
                       (np (string-search "1 note" text))
                       (cp (string-search "1 card" text)))
                  (should np)
                  (should cp)
                  (should (string-search "Salt Marsh Zonation Notes" text))
                  ;; Neutral pills (no green success or orange warning wash).
                  (should-not (eq (plist-get (cdr (get-text-property np 'romacs-block text)) :face)
                                  'romacs-ui-surface-success))
                  (should-not (eq (plist-get (cdr (get-text-property cp 'romacs-block text)) :face)
                                  'romacs-ui-surface-warning)))))))
      (gnosis-sqlite-close gnosis-db)
      (delete-directory gdir t))))

(ert-deftest library-ui-quiet-sources-and-subjects-overflow ()
  "Quiet Sources shows only when distinct; Subjects reports `+N more' when cut."
  (should-not (library-ui-home--sources-line '(("Books" . 10) ("Films" . 2))
                                             '((book . 10) (film . 2)) 100))
  (let ((line (library-ui-home--sources-line '(("Research" . 10) ("Films" . 2))
                                             '((book . 10) (film . 2)) 100)))
    (should line)
    (should (string-search "Research" line)))
  (let* ((tags (cl-loop for i from 1 to 20 collect (cons (format "subj-%02d" i) i)))
         (res (library-ui-home--columns tags 100 'subject 4)))
    (should (= (length (car res)) 5))
    (should (= (length (cdr res)) 4)))
  ;; Narrow window fits 2 columns for subjects instead of collapsing to 1.
  (should (= (library-ui-home--auto-cols 30 50) 2)))

(ert-deftest library-ui-narrow-window-stacks-and-fits ()
  "Narrow windows stack cards, wrap chips across reachable rows, and drop overflow columns."
  (library-ui-tests--with-db library-ui-tests--items
    (lambda (_ids _opened)
      (cl-letf (((symbol-function 'library-ui--body-width) (lambda () 42)))
        (library-ui--set-query "")
        (should (string-search "Atlas of Coastal Flora" (buffer-string)))
        (should (eql (plist-get (library-ui-home-stop-at) :idx) 0))
        (library-ui-down)
        (should (eql (plist-get (library-ui-home-stop-at) :idx) 1))
        (library-ui--set-query "coastal")
        (let ((row (library-ui--result-row (library-item "demo:atlas") '("coastal") 42)))
          (should (<= (string-width row) 44))
          (should-not (string-search "botany" row)))))))

(ert-deftest library-ui-icon-styles-and-emoji-single-line ()
  "`library-icons' switches cleanly, emoji chips stay on one line at desktop width, and string wins."
  (let ((library-icons 'emoji))
    (should (equal (library-ui--icon 'book) "📖"))
    (should (equal (library-ui--icon 'film) "🎬"))
    (let ((lines (library-ui-home--chip-lines
                  '((book . 18420) (manual . 4120) (film . 518)
                    (audiobook . 344) (course . 290) (series . 41))
                  23733 124)))
      (should (= 1 (length lines)))))
  (let ((library-icons 'icons)
        (library-types '((book :label "Book" :plural "Books" :icon "📚"))))
    (should (equal (library-ui--icon 'book) "📚"))))

(ert-deftest library-ui-completion-table-uses-real-core ()
  "Completion over real `library-query-complete' preserves boundaries, icons, and muted counts."
  (library-ui-tests--with-db library-ui-tests--items
    (lambda (_ids _opened)
      (let* ((library-icons 'emoji)
             (table (library-ui--complete-table))
             (cands (all-completions "tag:botany type:" table))
             (bounds (completion-boundaries "tag:botany type:" table nil " rest"))
             (meta (completion-metadata "tag:botany type:" table nil))
             (aff (cdr (assq 'affixation-function meta)))
             (rows (funcall aff cands)))
        (should (equal cands '("book" "course" "film")))
        (should (equal bounds '(16 . 0)))
        (should (string-search "📖" (nth 1 (car rows))))
        (should (string-search "2" (nth 2 (car rows))))
        (should (eq (get-text-property (1- (length (nth 2 (car rows)))) 'face (nth 2 (car rows)))
                    'library-ui-muted))))))

(ert-deftest library-ui-help-key-menu-which-key-and-evil ()
  "`C-h i' dispatches per `library-info-command' and Evil h/j/k/l keys activate."
  (should (eq (keymap-lookup help-map "i") 'library-info-dispatch))
  (should (assoc '(nil . "\\`library-info-dispatch\\'") which-key-replacement-alist))
  (let (ran)
    (cl-letf (((symbol-function 'romacs-manuals) (lambda () (interactive) (setq ran 'manuals)))
              ((symbol-function 'info) (lambda () (interactive) (setq ran 'info))))
      (let ((library-info-command 'romacs-manuals))
        (library-info-dispatch)
        (should (eq ran 'manuals)))
      (let ((library-info-command 'info))
        (library-info-dispatch)
        (should (eq ran 'info)))))
  (unwind-protect
      (progn
        (romacs-set-editing-style 'vim)
        (with-temp-buffer
          (library-ui-mode)
          (should romacs-evil-views--active)
          (should (eq (key-binding "h") 'library-ui-left))
          (should (eq (key-binding "l") 'library-ui-right))
          (should (eq (key-binding "j") 'library-ui-down))
          (should (eq (key-binding "k") 'library-ui-up))
          (should (eq (key-binding "G") 'romacs-list-rows-last))
          (should (eq (key-binding "/") 'library-ui-filter))
          (should (eq (key-binding "g") 'library-ui-refresh))
          (should (keymapp (key-binding (kbd "C-w"))))
          (should (eq (key-binding (kbd "SPC f f")) 'find-file))))
    (romacs-set-editing-style 'emacs)))

(ert-deftest library-manuals-scan-and-romacs-entries ()
  "`library-manuals-scan' builds bookmark items and `library-manuals-romacs' reads manual.org."
  (let ((romacs (library-manuals-romacs)))
    (should (equal (car romacs) '("Tutorial")))
    (should (> (length romacs) 5)))
  (let* ((dir (make-temp-file "library-manuals-test-" t))
         (man-sh (expand-file-name "fake-man.sh" dir)))
    (unwind-protect
        (progn
          (write-region "Tools\n* Elisp: (elisp).  The Emacs Lisp Reference Manual.\n"
                        nil (expand-file-name "dir" dir))
          (write-region "#!/bin/sh\necho 'ls (1) - list directory contents'\n" nil man-sh)
          (set-file-modes man-sh #o755)
          (let* ((rows (library-manuals-scan (list :directories (list dir) :program man-sh)))
                 (info-row (assoc "info:(elisp)Top" rows))
                 (man-row (assoc "man:ls(1)" rows)))
            (should info-row)
            (should (eq (plist-get (cddr info-row) :type) 'manual))
            (should (eq (alist-get 'handler (plist-get (cddr info-row) :place)) 'Info-bookmark-jump))
            (should man-row)
            (should (eq (alist-get 'handler (plist-get (cddr man-row) :place))
                        'library-manuals-man-jump))
            (let (opened)
              (cl-letf (((symbol-function 'man) (lambda (p) (setq opened p))))
                (library-manuals-man-jump (plist-get (cddr man-row) :place))
                (should (equal opened "ls(1)"))))
            (should-error (library-manuals-man-jump '((man-page . ""))) :type 'user-error)))
      (delete-directory dir t))))

(provide 'library-ui-tests)
;;; library-ui-tests.el ends here
