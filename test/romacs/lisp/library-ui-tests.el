;;; library-ui-tests.el --- Tests for the Romacs Library screen  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Focused ERT tests for `library-ui' and `library-manuals' backed by the
;; real SQLite `library' core over isolated temporary databases.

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
     :type book :year 2021 :source "Books" :tags ("botany" "atlas")
     :place ((page . 118) (pages . 280)) :opened 1798113900.0)
    (:path "demo:civic" :title "Foundations of Civic Architecture"
     :type course :year 2019 :source "Courses" :tags ("architecture" "history")
     :place ((part . 4) (parts-count . 16) (time . 870)) :opened 1798034000.0)
    (:path "demo:elements" :title "Éléments of Coastal Navigation"
     :type book :year 2018 :source "Books" :tags ("botany" "coastal")
     :place ((page . 44)) :opened 1797950000.0)
    (:path "demo:harbor" :title "Lanterns Over Harbor"
     :type film :year 2020 :source "Films" :tags ("cinema")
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
  "An empty library renders the guidance card and omits Continue."
  (library-ui-tests--with-db nil
    (lambda (_ids _opened)
      (let ((text (buffer-string)))
        (should (string-search "Your library is empty" text))
        (should (string-search "library-sources" text))
        (should-not (string-search "Continue" text))))))

(ert-deftest library-ui-home-cards-subjects-progress-and-resume ()
  "Home renders Continue cards, Subjects grid, omits redundant Sources, and RET resumes."
  (library-ui-tests--with-db library-ui-tests--items
    (lambda (ids opened-fn)
      (let ((text (buffer-string)))
        (should (string-search "Continue" text))
        (should (string-search "Atlas of Coastal Flora" text))
        (should (string-search "Subjects" text))
        (should (string-search "botany" text))
        ;; Sources match type plurals ("Books", "Courses", "Films"): quiet line omitted.
        (should-not (string-search "Sources:" text))
        ;; Progress bars use `━', never fractional :height spaces.
        (should (string-search "━" text))
        (let ((pos (point-min)))
          (while (< pos (point-max))
            (let ((disp (get-text-property pos 'display)))
              (when (eq (car-safe disp) 'space)
                (should-not (plist-get (cdr disp) :height))))
            (setq pos (next-single-property-change pos 'display nil (point-max)))))
        ;; Item 3 has page 44 without total pages: library-progress is nil -> no bar.
        (let* ((it3 (library-item "demo:elements"))
               (card3 (library-ui--continue-card it3 34 nil)))
          (should-not (library-progress it3))
          (should-not (seq-some (lambda (l) (string-search "━" l)) (plist-get card3 :lines))))
        ;; RET right after open resumes the most recent Continue item.
        (library-ui-open)
        (should (equal (funcall opened-fn) (list (cdr (assoc "demo:atlas" ids)))))))))

(ert-deftest library-ui-results-highlight-backlinks-unknown-and-sel-tags ()
  "Results highlight folded matches, preserve selected tag boxes, show backlinks, and warn on unknown."
  (library-ui-tests--with-db library-ui-tests--items
    (lambda (ids _opened)
      (let* ((atlas-id (cdr (assoc "demo:atlas" ids)))
             (library-backlinks-functions
              (list (lambda (id)
                      (when (equal id atlas-id)
                        '(:nodes ("n1" "n2" "n3") :themata (1 2 3 4)
                          :titles ("Salt marshes" "Dune flora")))))))
        ;; Accented title match highlighting via real `library-query-fold'.
        (library-ui--set-query "type:book elements")
        (let* ((buf-str (buffer-string))
               (pos (string-search "Éléments" buf-str)))
          (should pos)
          (should (eq (get-text-property pos 'face buf-str) 'library-ui-match)))
        ;; Inline preview card with Gnosis backlinks, no query repeat in header, and nested tag boxes.
        (library-ui--set-query "type:book coastal")
        (let ((text (buffer-string)))
          (should (string-search "3 notes" text))
          (should (string-search "4 cards" text))
          (should (string-search "Salt marshes, Dune flora" text))
          (should-not (string-search "type:book" (library-ui--header)))
          (should library-ui--sel-ov)
          (should library-ui--sel-inner-ovs)
          (dolist (ov library-ui--sel-inner-ovs)
            (should (<= (length (overlay-get ov 'romacs-block)) 4))))
        ;; Unknown field warns without signaling or hiding matches.
        (library-ui--set-query "bogus:123 coastal")
        (let ((text (buffer-string)))
          (should (string-search "Unknown: bogus:123" text))
          (should (string-search "Atlas of Coastal Flora" text)))))))

(ert-deftest library-ui-quiet-sources-only-when-distinct ()
  "Quiet Sources line shows only when source names convey info beyond types."
  (should-not (library-ui--distinct-sources '(("Books" . 10) ("Films" . 2)) '((book . 10) (film . 2))))
  (should (library-ui--distinct-sources '(("Research" . 10) ("Films" . 2)) '((book . 10) (film . 2)))))

(ert-deftest library-ui-narrow-window-stacks-and-fits ()
  "Narrow windows stack cards, wrap type chips, and drop overflow columns cleanly."
  (library-ui-tests--with-db library-ui-tests--items
    (lambda (_ids _opened)
      (cl-letf (((symbol-function 'library-ui--body-width) (lambda () 42)))
        (library-ui--set-query "")
        (should (string-search "Atlas of Coastal Flora" (buffer-string)))
        (library-ui--set-query "coastal")
        (let ((row (library-ui--result-row (library-item "demo:atlas") '("coastal") 42)))
          (should (<= (string-width row) 44))
          (should-not (string-search "botany" row)))))))

(ert-deftest library-ui-icon-styles-and-emoji-single-line ()
  "`library-icons' switches cleanly, emoji chips stay on one line at desktop width, and string :icon wins."
  (let ((library-icons 'emoji))
    (should (equal (library-ui--type-icon 'book) "📖"))
    (should (equal (library-ui--type-icon 'film) "🎬"))
    (let ((lines (library-ui--type-chip-lines
                  '((book . 18420) (manual . 4120) (film . 518) (audiobook . 344) (course . 290) (series . 41))
                  23733 nil 124)))
      (should (= 1 (length lines)))))
  (let ((library-icons 'icons)
        (library-types '((book :label "Book" :plural "Books" :icon "📚"))))
    (should (equal (library-ui--type-icon 'book) "📚"))))

(ert-deftest library-ui-completion-table-uses-real-core ()
  "Completion over real `library-query-complete' preserves boundaries, icons, and counts."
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
        (should (string-search "2" (nth 2 (car rows))))))))

(ert-deftest library-ui-help-key-menu-which-key-and-evil ()
  "`C-h i' dispatches per `library-info-command' and Evil list keys activate."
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
          (should (eq (key-binding "j") 'library-ui-next))
          (should (eq (key-binding "k") 'library-ui-previous))
          (should (eq (key-binding "G") 'romacs-list-rows-last))
          (should (eq (key-binding "/") 'library-ui-filter))
          (should (eq (key-binding "g") 'library-ui-refresh))
          (should (keymapp (key-binding (kbd "C-w"))))
          (should (eq (key-binding (kbd "SPC f f")) 'find-file))))
    (romacs-set-editing-style 'emacs)))

(ert-deftest library-manuals-scan-produces-bookmark-items ()
  "`library-manuals-scan' turns Info and man entries into manual items."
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
            (should (eq (alist-get 'handler (plist-get (cddr man-row) :place)) 'library-manuals-man-jump))
            (let (opened)
              (cl-letf (((symbol-function 'man) (lambda (p) (setq opened p))))
                (library-manuals-man-jump (plist-get (cddr man-row) :place))
                (should (equal opened "ls(1)"))))
            (should-error (library-manuals-man-jump '((man-page . ""))) :type 'user-error)))
      (delete-directory dir t))))

(provide 'library-ui-tests)
;;; library-ui-tests.el ends here
