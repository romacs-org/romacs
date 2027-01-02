;;; documents.el --- View documents  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; The render thread lays out the pages rendered by crates/romacs-documents
;; and handles scrolling and zoom. No document bytes enter the buffer.
;; Lisp sends requests and handles `romacs-document ID TYPE PLIST' events.
;; `romacs-document-query' reads text, outlines, labels and search results.
;;
;; A page's number is its place in the file, from 1; its label is what the
;; file calls it, often the number printed on it.  Points count from a
;; page's top left.

;;; Code:

(autoload 'romacs-link-copy "romacs-link-commands" nil t)
(autoload 'romacs-link-backlinks "romacs-link-commands" nil t)
(require 'cl-lib)
(require 'romacs-menu-registry)
(require 'documents-store)
(require 'documents-viewport)

(declare-function romacs-document--scroll "prims/document.rs" (id lines pages))
(declare-function romacs-document--fit "prims/document.rs" (id fit))
(declare-function romacs-document--zoom "prims/document.rs" (id factor))
(declare-function documents-search "documents-search" (text))
(declare-function documents-search-again "documents-search" ())
(declare-function documents-search-back "documents-search" ())
(autoload 'documents-copy "documents-notes" nil t)
(autoload 'documents-page-text "documents-notes" nil t)
(autoload 'documents-follow-link "documents-notes" nil t)
(autoload 'documents-goto-note "documents-notes" nil t)
(autoload 'documents-add-note "documents-notes" nil '(documents-mode))
(autoload 'documents-edit-note "documents-notes" nil '(documents-mode))
(autoload 'documents-delete-note "documents-notes" nil '(documents-mode))
(put 'documents-delete-note 'romacs-danger t)
(autoload 'documents-restore-note "documents-notes" nil '(documents-mode))
(autoload 'documents-refresh-notes "documents-notes")
(declare-function documents-point-to-register "documents-places" (register))
(define-error 'document-error "Document error")

(defgroup documents nil "Viewing documents." :group 'files :prefix "documents-")

(require 'documents-lifecycle)

;;;###autoload
(defcustom documents-extensions
  '("pdf" "xps" "oxps" "epub" "fb2" "mobi" "cbz")
  "The extensions of files Romacs views as documents.
Set it directly in the init file, not once the library loads: every
visited file is checked against it before that."
  :type '(repeat string))

;;;###autoload
(defconst documents-unviewable-extensions
  '("djvu" "dvi" "odt" "ods" "odp" "odg" "odf" "docx" "xlsx" "pptx" "hwpx")
  "Document formats Romacs visits as plain files rather than in the viewer.")

;;;; Pure parts

;; Startup defines this and `documents-visit' whole: every file visited asks
;; them, and only a document is to load the rest.
;;;###autoload
(progn
  (defun documents-viewable-p (file)
    "Whether FILE is a local document Romacs views."
    (and (member (downcase (or (file-name-extension file) "")) documents-extensions)
         (not (file-remote-p file)) (file-regular-p file) (file-readable-p file))))

(defun documents-parse-pages (text pages)
  "The (FIRST . LAST) TEXT, \"N\" or \"N-M\", names of PAGES pages."
  (unless (string-match "\\`[ \t]*\\([0-9]+\\)\\(?:[ \t]*-[ \t]*\\([0-9]+\\)\\)?[ \t]*\\'" text)
    (user-error "Pages are N or N-M, not %s" text))
  (let* ((first (max 1 (min pages (string-to-number (match-string 1 text)))))
         (last (if (match-string 2 text) (string-to-number (match-string 2 text)) first)))
    (cons first (max first (min pages last)))))

(defun documents-label-page (label labels)
  "The page whose label among LABELS is LABEL, or nil."
  (when-let* ((index (cl-position label labels :test #'equal))) (1+ index)))

(defun documents-find-buffer (file)
  "Return a live `documents-mode' buffer visiting local FILE, or nil.
Prefer a buffer that holds a password when more than one matches."
  (let ((expanded (expand-file-name file))
        match)
    (dolist (buffer (buffer-list) match)
      (with-current-buffer buffer
        (when (and (derived-mode-p 'documents-mode)
                   buffer-file-name
                   (not (file-remote-p buffer-file-name))
                   (or (equal expanded (expand-file-name buffer-file-name))
                       (and (file-exists-p expanded)
                            (file-exists-p buffer-file-name)
                            (file-equal-p expanded buffer-file-name))))
          (when (or (null match) (plist-get documents--generation :password))
            (setq match buffer)))))))

(cl-defstruct (documents-reader (:constructor documents--reader))
  "One edition and the credentials for a sequence of questions about it."
  buffer generation)

(defun documents-reader (file &optional buffer)
  "Borrow the edition of BUFFER viewing FILE.  Closing it ends the loan.
For a file without a viewer use `documents-call-with-reader'."
  (let ((view (or buffer (documents-find-buffer file))))
    (unless (buffer-live-p view) (signal 'document-error '("The document has no viewer")))
    (documents--reader :buffer view :generation (with-current-buffer view (documents--ensure-view)))))

(defun documents-call-with-reader (source function)
  "Call FUNCTION on a reader for SOURCE, a file, viewing buffer or nil.
A view owns its edition.  An unvisited file is held just for this call.
Pass nil through for an image."
  (let ((view (if (stringp source) (documents-find-buffer source) source)))
    (cond (view (funcall function (documents-reader nil view)))
          (source
           (let ((generation (documents--generation source nil)))
             (documents--acquire generation 'edition
                                 (lambda () (funcall function (documents--reader :generation generation))))))
          (t (funcall function nil)))))

(defun documents-reader-identity (reader)
  "The notes identity of READER's opened bytes."
  (let ((generation (documents-reader-generation reader)))
    (documents--edition generation)
    (plist-get generation :identity)))

(defun documents-reader-file (reader)
  "Where the bytes of READER's edition are now."
  (let ((generation (documents-reader-generation reader)))
    (documents--edition generation)
    (when (documents--missing-p generation)
      (signal 'document-error '("PDF cache cleared during this operation. Try again.")))
    (plist-get generation :file)))

(defun documents-check-reader (reader)
  "Signal a document error if READER no longer names the same edition."
  (let ((generation (documents-reader-generation reader)) (buffer (documents-reader-buffer reader)))
    ;; Callers can read a public file themselves: the engine says if it changed.
    (unless (plist-get generation :private) (documents--ask generation '(info)))
    (when buffer
      (unless (buffer-live-p buffer) (signal 'document-error '("The document was closed meanwhile")))
      (with-current-buffer buffer (documents--check generation)))))

(defun documents-query-file (file query)
  "QUERY of local document FILE or a reader made by `documents-reader'.
Read the generation of a live buffer visiting FILE with its password."
  (cond
   ((documents-reader-p file)
    ;; The worker checks the opened file before it reads. Check again
    ;; after the wait, including changes while its answer was in transit.
    (prog1 (documents--ask (documents-reader-generation file) query)
      (documents-check-reader file)))
   (t (if-let* ((buffer (documents-find-buffer file)))
          (with-current-buffer buffer (documents-query query))
        (romacs-document-query file nil query)))))

(defun documents-goto-page (page &optional y center)
  "Go to PAGE, its number in the file, Y points down it; `documents-back' returns.
CENTER shows Y a third of the way down the window rather than at its top."
  (interactive (list (read-number "Page: " (documents--navigation-page))) documents-mode)
  (documents--goto-page page y center))

(defun documents-goto-label (label)
  "Go to the page the document labels LABEL."
  (interactive (list (completing-read "Page label: " (delq nil (copy-sequence (documents-labels)))))
               documents-mode)
  (documents-goto-page (or (documents-label-page label (documents-labels))
                           (user-error "No page is labelled %s" label))))

(dolist (command '(documents-back documents-forward documents-cancel documents-toggle-invert))
  (function-put command 'command-modes '(documents-mode)))

(defun documents-next-page (&optional count)
  "Go COUNT pages on."
  (interactive "p" documents-mode)
  (documents--goto (+ (documents--navigation-page) (or count 1)) nil nil))

(defun documents-previous-page (&optional count)
  "Go COUNT pages back."
  (interactive "p" documents-mode)
  (documents-next-page (- (or count 1))))

(defun documents-first-page () "Go to the first page." (interactive nil documents-mode) (documents-goto-page 1))

(defun documents-last-page ()
  "Go to the last page."
  (interactive nil documents-mode)
  (documents-goto-page (or documents--pages 1)))

(defun documents-scroll-down-page (&optional count)
  "Scroll COUNT windowfuls on."
  (interactive "p" documents-mode)
  (romacs-document--scroll (documents--live) 0 (or count 1))
  (documents--retarget))

(defun documents-scroll-up-page (&optional count)
  "Scroll COUNT windowfuls back."
  (interactive "p" documents-mode)
  (romacs-document--scroll (documents--live) 0 (- (or count 1)))
  (documents--retarget))

(defun documents-scroll-line (&optional count)
  "Scroll COUNT lines on."
  (interactive "p" documents-mode)
  (romacs-document--scroll (documents--live) (or count 1) 0)
  (documents--retarget))

(defun documents-scroll-line-back (&optional count)
  "Scroll COUNT lines back."
  (interactive "p" documents-mode)
  (romacs-document--scroll (documents--live) (- (or count 1)) 0)
  (documents--retarget))

;;;; Size and colours
(defun documents-fit-width () "Fit pages to the window's width." (interactive nil documents-mode)
  (romacs-document--fit (documents--live) 'width)
  (documents--retarget))
(defun documents-fit-page () "Fit whole pages in the window." (interactive nil documents-mode)
  (romacs-document--fit (documents--live) 'page)
  (documents--retarget))
(defun documents-wheel-zoom (event)
  "Zoom the document under the pointer for EVENT."
  (interactive "e" documents-mode)
  (with-selected-window (posn-window (event-start event))
    (documents-enlarge (if (eq (event-basic-type event) 'wheel-up) 1.25 0.8))))
(defun documents-enlarge (&optional factor)
  "Show pages larger by FACTOR, 1.25 if nil."
  (interactive nil documents-mode)
  (romacs-document--zoom (documents--live) (or factor 1.25))
  (documents--retarget))
(defun documents-shrink () "Show pages smaller." (interactive nil documents-mode) (documents-enlarge 0.8))
(defun documents-quit-or-cancel ()
  "Drop the search, marks and selection, or quit as usual when there are none."
  (interactive nil documents-mode)
  (if (or documents--candidate documents--seeking documents--marks documents--selection) (documents-cancel) (keyboard-quit)))

;;;; Imenu

(defun documents-imenu-index (outline)
  "OUTLINE's headings with pages as an imenu index, nested by level."
  (car (documents--imenu-level outline 1)))

(defun documents--imenu-level (outline level)
  "The entries OUTLINE starts with at LEVEL or deeper, and the rest of it."
  (let (entries)
    (while (and outline (>= (plist-get (car outline) :level) level))
      (pcase-let* ((heading (pop outline))
                   (`(,children . ,rest) (documents--imenu-level outline (1+ (plist-get heading :level))))
                   (title (plist-get heading :title)) (page (plist-get heading :page)))
        (setq outline rest)
        (cond (children (push (cons title (if page (cons (cons title page) children) children)) entries))
              (page (push (cons title page) entries)))))
    (cons (nreverse entries) outline)))

(defun documents--imenu ()
  "The document's outline as an imenu index; its pages when it has none."
  (or (documents-imenu-index (documents-outline))
      (cl-loop for page from 1 to (or documents--pages 0)
               collect (cons (format "Page %d" page) page))))

(defun documents--imenu-goto (_name page &rest _)
  "Go to PAGE, imenu's position."
  (documents-goto-page page))

;;;; Citing and Org links

(defun documents--context-page ()
  "The page this document shows, will show once open, or was left at."
  (if (or documents--pending documents--pages) (documents-current-page)
    (or (documents-store-page (documents--store-id)) 1)))

(defun documents-context (&optional reader)
  "What this document shows, checked against READER if given.
:file its file and :title its title; :page the page shown (to be shown
once it opens, else where it was left) and :label what the document
calls it; :pages how many it has; :selection the text selected with the
pointer, (:page :text :rects), or nil; :problem why it is not shown, or
nil; :notes how many notes are kept on it.  What it lacks, the page
count or the notes, it reads and keeps; nothing shown changes.
`documents-shown' reads nothing."
  (let ((reader (or reader (documents-reader buffer-file-name (current-buffer))))
        (context (documents-shown)) (page (documents--context-page)))
    (documents-check-reader reader)
    (plist-put context :page page)
    (plist-put context :label (documents-label page))
    (plist-put context :title (documents--title))
    (plist-put context :pages (or documents--pages (plist-get (documents-query '(info)) :pages)))
    (plist-put context :notes (length (documents-kept-notes)))
    (documents-check-reader reader)
    context))

(defun documents-shown ()
  "What this document's buffer holds now, as `documents-context' says it.
It reads nothing, from the document or the notes' database: what the
buffer has not read yet is nil, the page before the document opens with
none pending, the page count, the labels and the notes."
  (let ((page (and (or documents--pending documents--pages) (documents-current-page))))
    (list :file buffer-file-name
          :title (if (and documents--title (not (string-blank-p documents--title)))
                     documents--title
                   (file-name-base (or buffer-file-name (buffer-name))))
          :page page :label (and page (listp documents--labels) (nth (1- page) documents--labels))
          :pages documents--pages :selection documents--selection :problem documents--problem
          :notes (and documents--identity (length (cdr documents--notes))))))

(defun documents-link-target (path)
  "What a docview or pdfview link's PATH names: (FILE PAGE Y).
PATH is FILE, FILE::PAGE or FILE::PAGE++Y; PAGE and Y are nil when it
names none, Y points down the page.  A Y of 0 or that is no number is nil."
  (string-match "\\`\\(.*?\\)\\(?:::\\([0-9]+\\)\\(?:\\+\\+\\(.*\\)\\)?\\)?\\'" path)
  (let ((page (match-string 2 path)) (y (match-string 3 path)))
    (list (match-string 1 path)
          (and page (string-to-number page))
          (and y (let ((y (string-to-number y))) (and (> y 0) y))))))

(defun documents-link-file (file)
  "FILE, or where the document once there is now: a user error if neither."
  (if (file-exists-p file)
      (expand-file-name file)
    (let ((moved (or (documents-store-locate file) (user-error "No such file: %s" file))))
      (message "%s moved to %s" (abbreviate-file-name file) (abbreviate-file-name moved))
      moved)))

(defun documents-cited-y (page)
  "Where on PAGE a citation of it points, in points, or nil for its top.
The text selected on PAGE, else the view's top when it shows PAGE."
  (let ((place (documents--place))
        (rect (and (eql (plist-get documents--selection :page) page)
                   (car (plist-get documents--selection :rects)))))
    (cond (rect (nth 1 rect))
          ((and (eql page (car place)) (numberp (cdr place)) (> (cdr place) 0)) (cdr place)))))

(defun documents-citation (&optional page cached)
  "Link to PAGE (default current).  If CACHED, use only a known title.
The link points down the page at the selection on it, or at the view's
top (`documents-cited-y'): docview:FILE::PAGE++Y."
  (let* ((page (or page (documents-current-page)))
         (y (documents-cited-y page)))
    (cons (format "docview:%s::%d%s" (abbreviate-file-name buffer-file-name) page
                  (if y (format "++%d" (round y)) ""))
          (format "%s, p. %d" (if cached (plist-get (documents-shown) :title) (documents--title)) page))))

(declare-function org-link-store-props "ol" (&rest plist))
(declare-function org-link-set-parameters "ol" (type &rest parameters))
(declare-function org-open-file "org" (path &optional in-emacs line search))
(declare-function org-store-link "ol" (arg &optional interactive?))

;;;###autoload
(defun documents-store-link (&optional _interactive)
  "Store an Org link to the page shown."
  (when (derived-mode-p 'documents-mode)
    (pcase-let ((`(,link . ,description) (documents-citation)))
      (org-link-store-props :type "docview" :link link :description description))))

;;;###autoload
(defun documents-open-link (path &optional _argument)
  "Open PATH: FILE, FILE::PAGE or FILE::PAGE++Y, Y points down the page.
A document no longer at FILE opens where it was opened since
\(`documents-link-file')."
  (pcase-let ((`(,file ,page ,y) (documents-link-target path)))
    (org-open-file (documents-link-file file) 1)
    (when (and page (derived-mode-p 'documents-mode)) (documents-goto-page page y))))

;;;###autoload
(with-eval-after-load 'ol
  (org-link-set-parameters "pdfview" :follow #'documents-open-link))

;;;; The mode

(defvar desktop-save-buffer)
(defvar imenu-create-index-function)
(defvar imenu-default-goto-function)

(defun documents--header ()
  "The header line: the page, the document and what goes on."
  (let* ((page (car (documents--place)))
         (label (and page documents--pages (not (eq documents--labels 'unknown)) (documents-label page))))
    (concat " "
            (propertize (concat (if page (number-to-string page) (or documents--problem "Opening…"))
                                (when documents--pages (format " of %d" documents--pages))
                                (when (and label (not (equal label (number-to-string page))))
                                  (format " (label %s)" label)))
                        'face 'documents-page)
            "  " (propertize (if documents--pages (documents--title) (file-name-nondirectory buffer-file-name))
                             'face 'documents-title)
            (when documents--seeking (propertize "  searching..." 'face 'documents-page)))))

(defvar-keymap documents-mode-map
  :doc "Keys of `documents-mode'."
  :parent special-mode-map
  "n" #'documents-next-page "p" #'documents-previous-page
  "<next>" #'documents-scroll-down-page "<prior>" #'documents-scroll-up-page
  "SPC" #'documents-scroll-down-page "S-SPC" #'documents-scroll-up-page "DEL" #'documents-scroll-up-page
  "C-v" #'documents-scroll-down-page "M-v" #'documents-scroll-up-page
  "C-n" #'documents-scroll-line "C-p" #'documents-scroll-line-back
  "<down>" #'documents-scroll-line "<up>" #'documents-scroll-line-back
  "<right>" #'documents-next-page "<left>" #'documents-previous-page
  "M-<" #'documents-first-page "M->" #'documents-last-page
  "M-g g" #'documents-goto-page "M-g M-g" #'documents-goto-page "M-g l" #'documents-goto-label
  "l" #'documents-back "r" #'documents-forward
  "+" #'documents-enlarge "=" #'documents-enlarge "-" #'documents-shrink
  "C-<wheel-up>" #'documents-wheel-zoom "C-<wheel-down>" #'documents-wheel-zoom
  "W" #'documents-fit-width "P" #'documents-fit-page "i" #'documents-toggle-invert
  "o" #'imenu "t" #'documents-add-note "T" #'documents-goto-note
  "e" #'documents-edit-note "d" #'documents-delete-note "u" #'documents-restore-note
  "C-s" #'documents-search "s" #'documents-search-again "C-r" #'documents-search-back
  "M-w" #'documents-copy "w" #'documents-copy "v" #'documents-page-text "f" #'documents-follow-link
  "m" #'documents-point-to-register "'" #'jump-to-register
  "<remap> <point-to-register>" #'documents-point-to-register
  "C-x M-l" #'romacs-link-copy "C-x M-b" #'romacs-link-backlinks
  "C-g" #'documents-quit-or-cancel "C-c C-l" #'org-store-link
  "<remap> <save-buffer>" #'documents-save-copy "<remap> <write-file>" #'documents-save-copy
  "<down-mouse-1>" #'ignore "<mouse-1>" #'ignore "<drag-mouse-1>" #'ignore "<double-mouse-1>" #'ignore)

(romacs-mode-menu-annotate-default documents-mode-map
  :description "Document"
  :exit-key "C-g"
  :group "Pages"
  documents-next-page "Next page" documents-previous-page "Previous page" documents-goto-page "Go to page"
  documents-back "Back"
  documents-forward "Forward"
  imenu "Outline"
  :group "View"
  documents-enlarge "Zoom in"
  documents-shrink "Zoom out"
  documents-fit-width "Fit width"
  documents-fit-page "Fit page"
  documents-toggle-invert "Invert colors"
  :group "Search and links"
  documents-search "Find text" documents-search-again "Next match" documents-search-back "Search backward"
  romacs-link-copy "Copy link" romacs-link-backlinks "Backlinks"
  documents-follow-link "Follow link"
  documents-copy "Copy text"
  :group "Notes"
  documents-add-note "Add note"
  documents-goto-note "Go to note"
  documents-edit-note "Edit note"
  documents-delete-note "Delete note"
  documents-restore-note "Restore note")

(defun documents-password (password)
  "Open this document with PASSWORD."
  (interactive (list (read-passwd "Password: ")) documents-mode)
  (documents--reload password))

(defun documents-save-copy (file)
  "Copy this edition into FILE, checking it again after confirmation."
  (interactive "FCopy document to: " documents-mode)
  (let* ((reader (documents-reader buffer-file-name (current-buffer)))
         (file (if (directory-name-p file) (expand-file-name (file-name-nondirectory buffer-file-name) file) file))
         (mode (file-modes buffer-file-name))
         (replace (file-exists-p file)))
    (when (and replace (not (yes-or-no-p (format "Overwrite %s? " file))))
      (user-error "Copy cancelled"))
    (documents-check-reader reader)
    (copy-file (documents-reader-file reader) file replace)
    (when mode (set-file-modes file mode))))

(define-derived-mode documents-mode special-mode "Document"
  "View a document.

\\{documents-mode-map}"
  :interactive nil
  (buffer-disable-undo)
  (romacs-set-page-default nil)
  (documents--guard)
  (setq-local desktop-save-buffer #'documents--desktop-data
              imenu-create-index-function #'documents--imenu
              imenu-default-goto-function #'documents--imenu-goto
              header-line-format '((:eval (documents--header)))
              cursor-type nil
              truncate-lines t
              auto-hscroll-mode nil
              left-fringe-width 0 right-fringe-width 0
              make-cursor-line-fully-visible nil)
  (when (fboundp 'display-line-numbers-mode) (display-line-numbers-mode -1))
  (add-hook 'kill-buffer-hook #'documents--forget nil t)
  (add-hook 'change-major-mode-hook #'documents--forget nil t)
  (add-hook 'after-set-visited-file-name-hook #'documents--renamed nil t)
  (add-hook 'window-size-change-functions #'documents--resized nil t)
  (add-hook 'window-buffer-change-functions #'documents--resized nil t)
  (when buffer-file-name (documents--open)))

(put 'documents-mode 'mode-class 'special)

;;;###autoload
(progn
  (defun documents-visit (file)
    "A new buffer that views the document FILE, or nil if Romacs does not view it."
    (let ((file (expand-file-name file)))
      (when (documents-viewable-p file)
        (with-current-buffer (create-file-buffer file)
          (setq buffer-file-name file
                buffer-file-truename (abbreviate-file-name (file-truename file))
                default-directory (file-name-directory file))
          (set-visited-file-modtime)
          (documents-mode)
          (run-hooks 'find-file-hook)
          (current-buffer))))))

;;;###autoload
(defun documents-unviewable-mode ()
  "Visit a document Romacs does not view as the plain file it is, saying so."
  (fundamental-mode)
  (message "Romacs does not view %s files; this is the file as it is"
           (upcase (or (file-name-extension (or buffer-file-name "")) "such"))))

;;;###autoload
(autoload 'documents-mode "documents" "View a document.")
;;;###autoload
(defalias 'doc-view-mode #'documents-mode)
;;;###autoload
(add-hook 'find-file-viewer-functions #'documents-visit)
;; What runs `normal-mode' on a document's buffer keeps its mode.  The
;; matching ignores case (`auto-mode-case-fold').
;;;###autoload
(add-to-list 'auto-mode-alist (cons (concat "\\." (regexp-opt documents-extensions) "\\'") 'documents-mode))
;;;###autoload
(add-to-list 'auto-mode-alist (cons (concat "\\." (regexp-opt documents-unviewable-extensions) "\\'")
                                    'documents-unviewable-mode))

(provide 'documents)
;;; documents.el ends here
