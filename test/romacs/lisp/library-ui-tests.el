;;; library-ui-tests.el --- Tests for the Romacs Library screen  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Focused ERT tests for `library-ui' and `library-manuals'.
;; Includes a minimal test-only stand-in for the core `library' API when
;; the core branch has not yet merged; once `library.el' is present, the
;; real library loads and tests mock only the data fixtures they need.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-rows)

;;;; Minimal test-only stand-in until core branch merges

(unless (locate-library "library")
  (defvar library-sources nil)
  (defvar library-refresh-hook nil)
  (defvar library-types
    '((book :label "Book" :plural "Books" :icon library-book :names ("books"))
      (paper :label "Paper" :plural "Papers" :icon library-paper :names ("papers"))
      (film :label "Film" :plural "Films" :icon library-film :names ("movie" "movies"))
      (series :label "Series" :plural "Series" :icon library-series :names ("tv"))
      (course :label "Course" :plural "Courses" :icon library-course :names ("courses"))
      (audiobook :label "Audiobook" :plural "Audiobooks" :icon library-audiobook)
      (music :label "Music" :plural "Music" :icon library-music)
      (manual :label "Manual" :plural "Manuals" :icon library-manual)
      (web :label "Web" :plural "Web" :icon library-web)
      (video :label "Video" :plural "Videos" :icon library-video)))
  (defun library-type-get (type key)
    (plist-get (cdr (assq type library-types)) key))
  (defun library-query-fold (s)
    (let ((out (downcase (or s ""))))
      (dolist (pair '(("é" . "e") ("è" . "e") ("ê" . "e") ("á" . "a") ("ö" . "o") ("ü" . "u")))
        (setq out (string-replace (car pair) (cdr pair) out)))
      out))
  (defun library-query-parse (text)
    (let ((pos 0) (len (length text)) terms words unknown)
      (while (< pos len)
        (while (and (< pos len) (memq (aref text pos) '(?\s ?\t))) (setq pos (1+ pos)))
        (when (< pos len)
          (let* ((beg pos)
                 (end (or (string-match-p "[ \t]" text beg) len))
                 (tok (substring text beg end)))
            (setq pos end)
            (if (string-match "\\`\\(-?\\)\\([[:alpha:]]+\\):\\(.*\\)\\'" tok)
                (let* ((neg (not (string-empty-p (match-string 1 tok))))
                       (fname (match-string 2 tok))
                       (val (match-string 3 tok))
                       (fsym (intern fname)))
                  (if (memq fsym '(type tag year is in))
                      (let ((vals (split-string val "," t)))
                        (push (list :field fsym :not neg
                                    :values (if (eq fsym 'type) (mapcar #'intern vals) vals)
                                    :beg beg :end end)
                              terms))
                    (push (cons beg end) unknown)))
              (push (list :field nil :not nil :values (list tok) :beg beg :end end) terms)
              (push (library-query-fold tok) words)))))
      (list :text text :words (nreverse words) :terms (nreverse terms) :unknown (nreverse unknown))))
  (defun library-query (text) (library-query-parse text))
  (defun library-query-complete (_text _pos) nil)
  (defun library-rows (_query) (romacs-rows-sequence []))
  (defun library-row-item (row) (cadr row))
  (defun library-item (_id) nil)
  (defun library-count-by (_field &optional _query) nil)
  (defun library-continue (_limit) nil)
  (defun library-open (_id &optional _fields) nil)
  (defun library-id (path) (format "id-%s" (sxhash-equal path)))
  (defun library-add (_path _title &rest _plist) nil)
  (defun library-done (_id &optional _undo) nil)
  (defun library-tag (_id _add _remove) nil)
  (defun library-refresh () nil)
  (defun library-progress (item) (plist-get item :progress))
  (defun library-place-text (item) (plist-get item :place-text))
  (provide 'library))

(require 'library-ui)
(require 'library-manuals)
(require 'romacs-menus-prefixes)
(require 'which-key)
(require 'romacs-editing-style)
(require 'romacs-evil-views)

;;;; Test fixture helpers

(defconst library-ui-tests--items
  '((:id "lib-1" :path "/lib/books/atlas.pdf" :title "Atlas of Coastal Flora"
     :type book :year 2021 :source "Books" :tags ("botany" "atlas")
     :place-text "p. 118" :opened 1798113900.0 :progress 0.42)
    (:id "lib-2" :path "/lib/courses/roman-history/" :title "Foundations of Civic Architecture"
     :type course :year 2019 :source "Courses" :tags ("architecture" "history")
     :place-text "Lesson 4 · 14:30" :opened 1798034000.0 :progress 0.25)
    (:id "lib-3" :path "/lib/books/elements.pdf" :title "Éléments of Coastal Navigation"
     :type book :year 2018 :source "Books" :tags ("botany" "coastal")
     :place-text "p. 44" :opened 1797950000.0 :progress nil)
    (:id "lib-4" :path "/lib/films/harbor.mkv" :title "Lanterns Over Harbor"
     :type film :year 2020 :source "Films" :tags ("cinema")
     :place-text nil :opened nil :progress nil))
  "Invented fixture items for Library UI tests.")

(defun library-ui-tests--match-item (item parsed)
  "Whether fixture ITEM matches PARSED query."
  (let ((ok t))
    (dolist (term (plist-get parsed :terms))
      (let* ((field (plist-get term :field))
             (vals (plist-get term :values))
             (neg (plist-get term :not))
             (hit (pcase field
                    ('type (memq (plist-get item :type) vals))
                    ('tag (cl-some (lambda (v) (member v (plist-get item :tags))) vals))
                    ('in (member (plist-get item :source) vals))
                    ('is (cond ((member "reading" vals) (and (plist-get item :opened) (not (plist-get item :done))))
                               ((member "done" vals) (plist-get item :done))
                               (t t)))
                    ('year (cl-some (lambda (v) (eql (plist-get item :year) (string-to-number v))) vals))
                    (_ (let ((hay (library-query-fold (plist-get item :title))))
                         (cl-every (lambda (w) (string-search (library-query-fold w) hay)) vals))))))
        (when (if neg hit (not hit)) (setq ok nil))))
    ok))

(defun library-ui-tests--with-fixture (items fn)
  "Run FN in a fresh `*Library*' buffer backed by fixture ITEMS."
  (let* ((buf (generate-new-buffer " *library-ui-test*"))
         (opened nil))
    (unwind-protect
        (cl-letf (((symbol-function 'library-count-by)
                   (lambda (field &optional _q)
                     (let ((tbl (make-hash-table :test #'equal)))
                       (dolist (it items)
                         (if (eq field 'tag)
                             (dolist (tg (plist-get it :tags))
                               (puthash tg (1+ (gethash tg tbl 0)) tbl))
                           (let ((k (plist-get it (if (eq field 'type) :type :source))))
                             (when k (puthash k (1+ (gethash k tbl 0)) tbl)))))
                       (let (out)
                         (maphash (lambda (k v) (push (cons k v) out)) tbl)
                         (sort out (lambda (a b) (> (cdr a) (cdr b))))))))
                  ((symbol-function 'library-continue)
                   (lambda (limit)
                     (seq-take (seq-filter (lambda (it) (and (plist-get it :opened) (not (plist-get it :done)))) items)
                               limit)))
                  ((symbol-function 'library-rows)
                   (lambda (parsed)
                     (let* ((kept (seq-filter (lambda (it) (library-ui-tests--match-item it parsed)) items))
                            (rows (vconcat (mapcar (lambda (it) (list (plist-get it :path) it)) kept))))
                       (romacs-rows-sequence rows))))
                  ((symbol-function 'library-row-item) #'cadr)
                  ((symbol-function 'library-item)
                   (lambda (key)
                     (seq-find (lambda (it) (or (equal (plist-get it :path) key) (equal (plist-get it :id) key)))
                               items)))
                  ((symbol-function 'library-open)
                   (lambda (id &optional _fields) (push id opened)))
                  ((symbol-function 'library-progress) (lambda (it) (plist-get it :progress)))
                  ((symbol-function 'library-place-text) (lambda (it) (plist-get it :place-text))))
          (with-current-buffer buf
            (library-ui-mode)
            (library-ui--load-counts)
            (library-ui--set-query "")
            (funcall fn (lambda () opened))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

;;;; Tests

(ert-deftest library-ui-empty-library-guides-user ()
  "An empty library renders the guidance card and omits Continue."
  (library-ui-tests--with-fixture nil
    (lambda (_)
      (let ((text (buffer-string)))
        (should (string-search "Your library is empty" text))
        (should (string-search "library-sources" text))
        (should-not (string-search "Continue" text))))))

(ert-deftest library-ui-home-cards-progress-and-resume ()
  "Home renders Continue cards, Subjects grid, omits redundant Sources, and RET resumes."
  (library-ui-tests--with-fixture library-ui-tests--items
    (lambda (opened-fn)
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
        ;; Item 3 has nil progress: its card has no `━' bar on its text.
        (let ((card3 (library-ui--continue-card (nth 2 library-ui-tests--items) 34 nil)))
          (should-not (seq-some (lambda (l) (string-search "━" l)) (plist-get card3 :lines))))
        ;; RET right after open resumes the first Continue item.
        (library-ui-open)
        (should (equal (funcall opened-fn) '("lib-1")))))))

(ert-deftest library-ui-quiet-sources-and-header-no-query-repeat ()
  "Quiet Sources line appears only for distinct source names; header omits query text."
  (should-not (library-ui--distinct-sources '(("Books" . 10) ("Films" . 2)) '((book . 10) (film . 2))))
  (should (library-ui--distinct-sources '(("Research" . 10) ("Films" . 2)) '((book . 10) (film . 2))))
  (library-ui-tests--with-fixture library-ui-tests--items
    (lambda (_)
      (library-ui--set-query "type:book coastal")
      (should-not (string-search "type:book" (library-ui--header)))
      ;; Selected row preserves nested tag boxes (depth 2 <= 4).
      (should library-ui--sel-ov)
      (should library-ui--sel-inner-ovs)
      (dolist (ov library-ui--sel-inner-ovs)
        (should (<= (length (overlay-get ov 'romacs-block)) 4))))))

(ert-deftest library-ui-results-highlight-backlinks-and-unknown ()
  "Results highlight folded matches, show inline preview with backlinks, and warn on unknown fields."
  (let ((library-backlinks-functions
         (list (lambda (id)
                 (when (equal id "lib-1")
                   '(:nodes ("n1" "n2" "n3") :themata (1 2 3 4)
                     :titles ("Salt marshes" "Dune flora")))))))
    (library-ui-tests--with-fixture library-ui-tests--items
      (lambda (_)
        ;; Accented title match highlighting.
        (library-ui--set-query "type:book elements")
        (let* ((buf-str (buffer-string))
               (pos (string-search "Éléments" buf-str)))
          (should pos)
          (should (eq (get-text-property pos 'face buf-str) 'library-ui-match)))
        ;; Inline preview card with Gnosis backlinks hook.
        (library-ui--set-query "type:book coastal")
        (let ((text (buffer-string)))
          (should (string-search "3 notes" text))
          (should (string-search "4 cards" text))
          (should (string-search "Salt marshes, Dune flora" text)))
        ;; Unknown field displays warning without signaling or hiding matches.
        (library-ui--set-query "bogus:123 coastal")
        (let ((text (buffer-string)))
          (should (string-search "Unknown: bogus:123" text))
          (should (string-search "Atlas of Coastal Flora" text)))))))

(ert-deftest library-ui-narrow-window-stacks-and-fits ()
  "Narrow windows stack cards, wrap type chips, and drop overflow columns cleanly."
  (library-ui-tests--with-fixture library-ui-tests--items
    (lambda (_)
      (cl-letf (((symbol-function 'romacs-list-columns) (lambda (_) 42)))
        (library-ui--set-query "")
        ;; Narrow Home stacks 3 Continue cards (blank lines between stacked card rows).
        (should (string-search "Atlas of Coastal Flora" (buffer-string)))
        (library-ui--set-query "coastal")
        ;; Narrow results drop tag chips so titles stay visible without errors.
        (let ((row (library-ui--result-row (car library-ui-tests--items) '("coastal") 42)))
          (should (<= (string-width row) 44))
          (should-not (string-search "botany" row)))))))

(ert-deftest library-ui-icon-styles-and-emoji-override ()
  "Icon style switches cleanly, emoji chips stay on one line at desktop width, and string :icon wins."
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

(ert-deftest library-ui-completion-table-affixates-icons-and-counts ()
  "Completion table preserves boundaries, order, icons, and formatted counts."
  (cl-letf (((symbol-function 'library-query-complete)
             (lambda (text _pos)
               (if (string-suffix-p "type:" text)
                   (list (- (length text) 5) (length text)
                         '(("type:book" 23000 library-book)
                           ("type:film" 522 library-film)))
                 (list 0 (length text) nil)))))
    (let* ((library-icons 'emoji)
           (table (library-ui--complete-table))
           (cands (all-completions "tag:botany type:" table))
           (bounds (completion-boundaries "tag:botany type:" table nil " rest"))
           (meta (completion-metadata "tag:botany type:" table nil))
           (aff (cdr (assq 'affixation-function meta)))
           (rows (funcall aff cands)))
      (should (equal cands '("type:book" "type:film")))
      (should (equal bounds '(11 . 0)))
      (should (string-search "📖" (nth 1 (car rows))))
      (should (string-search "23,000" (nth 2 (car rows)))))))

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
