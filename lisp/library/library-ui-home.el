;;; library-ui-home.el --- The first view of the Library screen  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Home: the types there are, what was read last, the most used tags, the
;; sources and Romacs's own manuals.  `library-ui-home-read' asks the Library
;; for what it shows, and `library-ui-home-page' says that as a page
;; (romacs-page.el).
;;
;; What names an item is what opens it: (search), (type . TYPE), nil for all,
;; (card . ID), (tag . NAME), (source . NAME), (manual . TITLE), or (tags) and
;; (sources) for those there is no place for.

;;; Code:

(require 'library)
(require 'library-ui-look)
(require 'library-ui-search)
(require 'romacs-key-hint)
(require 'romacs-manual)
(require 'romacs-page)

(defcustom library-ui-continue-limit 3
  "How many items opened last Home shows."
  :type 'natnum
  :group 'library-ui)

(defconst library-ui-home-spacing 0.2 "What a row of Home has more than its text, in rows (`line-spacing').")

(defconst library-ui-home--tags 400 "The most tags Home reads: more than a window shows.")
(defvar library-ui-home--manuals nil "Romacs's own manual, `romacs-manual-contents'', once read.")

;;;; What it shows

(defun library-ui-home-read ()
  "What Home shows of the Library now, a plist."
  (cl-flet ((named (counts) (seq-filter #'car counts)))
    (let ((types (library-count-by 'type)))
      (list :total (apply #'+ (mapcar #'cdr types)) :types (library-ui-home--as-shown (named types) (mapcar #'car library-types))
            :sources (named (library-count-by 'source))
            :tags (named (library-count-by 'tag nil library-ui-home--tags))
            :tag-count (library-count-values 'tag)
            :items (library-continue library-ui-continue-limit)
            :manuals (with-memoization library-ui-home--manuals (romacs-manual-contents))))))

(defun library-ui-home--shown (key items)
  "The names that ITEMS has in the section KEY, in their order there."
  (cl-loop for (section (_ . name)) in items when (and name (eq section key)) collect name))

(defun library-ui-home--as-shown (counts names)
  "COUNTS, (NAME . COUNT) each, those of NAMES first, in their order there."
  (append (delq nil (mapcar (lambda (name) (assoc name counts)) names))
          (seq-remove (lambda (counted) (member (car counted) names)) counts)))

(defun library-ui-home-as-shown (facts items)
  "FACTS with subjects and sources in the order of Home's ITEMS.
A new one comes after them: nothing moves as a count changes.  Nor does a tag
leave that others have come to be more used than."
  (cl-loop for (fact key) in '((:tags tags) (:sources sources))
           for names = (library-ui-home--shown key items) for counts = (plist-get facts fact)
           for unread = (and (eq key 'tags) (seq-remove (lambda (name) (assoc name counts)) names))
           do (setq facts (plist-put facts fact (library-ui-home--as-shown (append counts (library-count-tagged unread)) names)))
           finally return facts))

;;;; What is on it

(defun library-ui-home--type (counted)
  "The chip of COUNTED, a type and how many items have it."
  (pcase-let* ((`(,type . ,count) counted) (name (library-type-get type :plural)))
    (romacs-page-item (cons 'type type) name :icon (library-ui--icon type) :note (romacs-grouped count)
                      :help (format "Show the %s" (downcase name)))))

(defun library-ui-home--card (item)
  "The card of ITEM: where it was left, and when."
  (let ((title (romacs-mask-url-passwords (plist-get item :title)))
        (left (delq nil (list (library-ui--place-text item) (library-ui--ago (plist-get item :opened))))))
    (romacs-page-item (cons 'card (plist-get item :id)) title
                      :icon (library-ui--icon (plist-get item :type) 'romacs-ui-accent)
                      :note (and left (string-join left " · ")) :progress (library-ui--progress item)
                      :help (format "Open %s" title))))

(defun library-ui-home--link (field help)
  "A function that makes (NAME . COUNT) the link (FIELD . NAME), its help what
`format' makes of HELP and NAME."
  (pcase-lambda (`(,name . ,count))
    (romacs-page-item (cons field name) name :note (and count (romacs-grouped count)) :help (format help name))))

(defun library-ui-home--first (names count most)
  "Those of NAMES to show of COUNT, MOST places being there for them: the last
is to say how many more there are."
  (take (if (> count most) (1- most) most) names))

(defun library-ui-home--named (key title field names count most help)
  "The section KEY, called TITLE, of links to NAMES, (NAME . COUNT) each, in MOST
places of the COUNT there are, or nil without any.  FIELD and HELP are
`library-ui-home--link''s."
  (when names
    (romacs-page-section key title 'links (mapcar (library-ui-home--link field help) (library-ui-home--first names count most))
                         :note (romacs-grouped count) :count count :more (list key))))

(defun library-ui-home--sources (facts)
  "The sources in FACTS, or none when they are called as its types are."
  (let ((names (cl-loop for (type . _) in (plist-get facts :types)
                        nconc (list (library-type-get type :label) (library-type-get type :plural))))
        (sources (plist-get facts :sources)))
    (unless (seq-every-p (pcase-lambda (`(,name . ,_)) (member-ignore-case name names)) sources) sources)))

(defun library-ui-home--empty ()
  "The section of a Library with nothing in it, or nothing yet: what to do."
  (pcase-let ((`(,head . ,text)
               (if (library-refreshing-p)
                   '("Looking at your folders" . "Items appear here once your folders are read.")
                 (cons "Your library is empty"
                       (concat "Add a folder to " (propertize "library-sources" 'face 'bold)
                               " and press \\[library-ui-refresh] to scan,"
                               " or press \\[library-ui-add] to add an item.")))))
    (romacs-page-section 'empty head 'rows
                         (list (romacs-page-item '(empty) (romacs-key-hint text 'library-ui-muted)
                                                 :icon (library-ui--icon 'library) :action nil)))))

(defun library-ui-home--example (facts)
  "A search to type, of a type and a short tag that FACTS has."
  (let ((type (caar (plist-get facts :types)))
        (tag (seq-find (lambda (tag) (<= (string-width tag) library-ui--short-tag)) (mapcar #'car (plist-get facts :tags)))))
    (string-join (delq nil (list (and type (library-query-term "type" (symbol-name type)))
                                 (and tag (library-query-term "tag" tag)) "…"))
                 " ")))

(defun library-ui-home-page (facts)
  "The sections of Home, of FACTS, `library-ui-home-read''s."
  (pcase-let (((map :total :types :items :tags :tag-count :manuals) facts) (sources (library-ui-home--sources facts)))
    (list
     (and (> total 0)
          (romacs-page-section 'search nil 'field
                               (list (romacs-page-item '(search) (library-ui-home--example facts) :help "Search the Library"
                                                       :note (and (library-refreshing-p) "looking at your folders…")))))
     (if (= total 0) (library-ui-home--empty)
       (romacs-page-section 'types nil 'chips
                            (cons (romacs-page-item '(type) "All" :note (romacs-grouped total) :tone 'tint :help "Show all items")
                                  (mapcar #'library-ui-home--type types))))
     (and items (romacs-page-section 'continue "Continue" 'cards (mapcar #'library-ui-home--card items)
                                     :note (number-to-string (length items))))
     (library-ui-home--named 'tags "Subjects" 'tag tags tag-count 40 "Show what is tagged %s")
     (library-ui-home--named 'sources "Sources" 'source sources (length sources) 20 "Show what is in %s")
     (and manuals (romacs-page-section 'manuals "Romacs manuals" 'links
                                       (mapcar (library-ui-home--link 'manual "Read %s") (mapcar #'list (mapcar #'car manuals)))
                                       :note (number-to-string (length manuals)))))))

;;;; Where its windows are

(defun library-ui-home-put ()
  "Windows at the first of an empty Library's manuals:
point was put there, and goes to the start once there are items."
  (when-let* (((text-property-any (point-min) (point-max) 'romacs-page-section 'empty))
              (first (seq-find (lambda (item) (eq (car item) 'manuals)) (romacs-page-items))))
    (seq-filter (lambda (window) (equal (romacs-page-selected-name window) (take 2 first))) (or (get-buffer-window-list nil nil t) '(nil)))))

(provide 'library-ui-home)
;;; library-ui-home.el ends here
