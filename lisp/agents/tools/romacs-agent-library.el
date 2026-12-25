;;; romacs-agent-library.el --- Search and use the Library from agents -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The same query, rows and open requests as the Library screen.  Only the
;; open action visits an item.  A poll takes one slice, even on a miss.

;;; Code:

(require 'cl-lib)
(require 'isolate)
(require 'subr-x)
(require 'romacs-mcp)
(require 'romacs-agent-page)
(require 'romacs-rows)

(defvar library-types)
(declare-function org-link-make-string "ol" (link &optional description))
(declare-function library-query "library-store" (text))
(declare-function library-rows "library-store" (query))
(declare-function library-row-item "library-store" (row))
(declare-function library-place-text "library" (item))
(declare-function library-link "library" (&optional id-or-path whole))
(declare-function library-item "library-store" (id-or-path))
(declare-function library-add "library-store" (path title &rest plist))
(declare-function library-tag "library-store" (id add remove))
(declare-function library-open "library" (id-or-path &optional fields then))
(declare-function library-open-cancel "library" (&optional then))

(defun romacs-agent-library--id (item)
  "Return ITEM's catalog ID without identifying its file."
  (or (plist-get item :id) (user-error "The Library item no longer exists")))

(defun romacs-agent-library--item (item &optional search)
  "Return ITEM with its readable place and Org link.
For SEARCH, link to the whole item without requesting identification
of every hit on the source disk."
  (let ((id (romacs-agent-library--id item)))
    (romacs-mcp--object
     "id" id "path" (plist-get item :path) "title" (plist-get item :title)
     "type" (if-let* ((type (plist-get item :type))) (symbol-name type) :null)
     "source" (or (plist-get item :source) :null)
     "year" (or (plist-get item :year) :null)
     "tags" (vconcat (plist-get item :tags))
     "place" (or (library-place-text item) :null)
     "link" (if search
                (org-link-make-string (concat "library:" id) (plist-get item :title))
              (library-link id)))))

(defun romacs-agent-library--anchor (cursor)
  "Resume after CURSOR's row ID and two-part sort key."
  (cond ((null cursor) 'first)
        ((and (= 3 (length cursor)) (cl-every #'stringp cursor))
         (cons 'after (append cursor nil)))
        (t (user-error "Pass next from the previous search as cursor"))))

(defun romacs-agent-library--page (source results more unknown)
  "Fit RESULTS from SOURCE on the wire, including UNKNOWN terms.
Offer a cursor at the last returned row if MORE or the page was cut."
  (romacs-agent-page-fit
   (length results)
   (lambda (n)
     (let* ((kept (take n results))
            (reply (romacs-mcp--object "count" n "items" (vconcat (mapcar #'cdr kept))
                                       "unknown" unknown)))
       (when (or more (< n (length results)))
         (let* ((row (caar (last kept)))
                (key (funcall (romacs-rows-source-key source) row nil nil)))
           (puthash "next" (vconcat (cons (romacs-rows-id source row) key)) reply)))
       reply))))

(defun romacs-agent-library--search (args)
  "Search using the screen query in ARGS and yield between row slices."
  (require 'ol)
  (let* ((limit (gethash "limit" args 10))
         (anchor (romacs-agent-library--anchor (gethash "cursor" args)))
         (query (library-query (gethash "query" args "")))
         (unknown (vconcat (mapcar (lambda (span)
                                     (substring (plist-get query :text) (car span) (cdr span)))
                                   (plist-get query :unknown))))
         (source (library-rows query))
         results)
    (unless (<= 1 limit 50) (user-error "limit must be 1 to 50"))
    (cl-labels
        ((slice ()
           (let* ((page (romacs-rows-ask source nil anchor (min 5 (- limit (length results))) #'ignore))
                  (more (plist-get page :more)))
             (dolist (row (plist-get page :rows))
               (push (cons row (romacs-agent-library--item (library-row-item row) t)) results))
             (if (and more (< (length results) limit))
                 (progn
                   (setq anchor (cons 'after (cons nil (plist-get page :last))))
                   (romacs-mcp-deferred-retime (+ (float-time) 0.005))
                   nil)
               (list (romacs-agent-library--page source (nreverse results) more unknown))))))
      (or (car (slice)) (romacs-mcp-defer #'slice (+ (float-time) 0.005))))))

(defun romacs-agent-library--open (item fields)
  "Open ITEM at FIELDS, reporting the probe outcome and retiring it on cancel."
  (let* ((id (romacs-agent-library--id item))
         result
         (then (lambda (buffer error) (setq result (cons buffer error)))))
    (library-open id fields then)
    (romacs-mcp-defer
     (lambda ()
       (when (and noninteractive (not result)) (isolate-poll))
       (when result
         (when (cdr result) (user-error "%s" (cdr result)))
         (list (romacs-agent-library--item (library-item id)))))
     nil (lambda () (unless result (library-open-cancel then))))))

(defun romacs-agent-library--tags (args key)
  "Read an optional array of tags at KEY in ARGS."
  (let ((tags (gethash key args [])))
    (unless (cl-every (lambda (tag) (and (stringp tag) (not (string-blank-p tag)))) tags)
      (user-error "%s must contain nonempty tag names" key))
    (append tags nil)))

(defun romacs-agent-library--required (args key)
  "Read the required nonempty string KEY in ARGS."
  (let ((value (gethash key args)))
    (if (and value (not (string-blank-p value))) value (user-error "Provide %s" key))))

(defun romacs-agent-library--add (args)
  "Add the Library item named by ARGS and return its catalog entry."
  (let* ((name (romacs-agent-library--required args "type"))
         (type (intern-soft name))
         (path (romacs-agent-library--required args "path"))
         (title (romacs-agent-library--required args "title")))
    (unless (assq type library-types) (user-error "Unknown Library type: %s" name))
    (romacs-agent-library--item
     (library-item
      (library-add path title :type type :tags (romacs-agent-library--tags args "tags")
                   :year (gethash "year" args) :author (gethash "author" args))))))

(defun romacs-agent-library--by-item (action args)
  "Apply ACTION to one item identified by ID or path in ARGS."
  (when (and (gethash "id" args) (gethash "path" args))
    (user-error "Give either id or path"))
  (let* ((key (or (gethash "id" args) (gethash "path" args) (user-error "Give id or path")))
         (item (or (library-item key) (user-error "No Library item: %s" key))))
    (pcase action
      ("get" (romacs-agent-library--item item))
      ("open" (romacs-agent-library--open item (gethash "fields" args)))
      ("tag"
       (let ((add (romacs-agent-library--tags args "add"))
             (remove (romacs-agent-library--tags args "remove")))
         (unless (or add remove) (user-error "Give tags to add or remove"))
         (let ((id (romacs-agent-library--id item)))
           (library-tag id add remove)
           (romacs-agent-library--item (library-item id))))))))

(defconst romacs-agent-library--actions
  '(("search" "query" "limit" "cursor")
    ("get" "id" "path")
    ("add" "path" "title" "type" "tags" "year" "author")
    ("tag" "id" "path" "add" "remove")
    ("open" "id" "path" "fields"))
  "Arguments accepted by each Library action.")

(defun romacs-agent-library--call (args)
  "Route Library ARGS, rejecting unrelated keys before acting."
  (let* ((action (gethash "action" args))
         (allowed (or (assoc action romacs-agent-library--actions)
                      (user-error "Unknown library action: %s" action))))
    (maphash (lambda (key _)
               (unless (or (member key '("action" "instance")) (member key (cdr allowed)))
                 (user-error "Unsupported argument for %s: %s" action key)))
             args)
    (require 'library)
    (pcase action
      ("search" (romacs-agent-library--search args))
      ("add" (romacs-agent-library--add args))
      (_ (romacs-agent-library--by-item action args)))))

(let ((strings (romacs-mcp--object "type" "array" "items" (romacs-mcp--object "type" "string"))))
  (romacs-mcp-register-instance-tool "library"
    "Search the Library, get, add, tag or open an item. Search query: words or \"a phrase\", \
type:book,paper tag:study year:2010..2015 year:>2015 is:reading,done,new in:Source, - negates. \
Limit 1–50 (default 10), repeat query with next as cursor. Pass path as file to document_read, \
get for a citation at the saved place. Get, tag and open take id or path. Add needs path, title and type, optional \
tags, year, author. Tag takes add/remove arrays of personal tags. Open visits the item at its \
saved place or fields such as page=7."
    `(("action" . ,(romacs-mcp--object "type" "string" "enum" (vconcat (mapcar #'car romacs-agent-library--actions))))
      ("query" . "string") ("limit" . "integer") ("cursor" . ,strings)
      ("id" . "string") ("path" . "string") ("title" . "string") ("type" . "string")
      ("year" . "integer") ("author" . "string") ("fields" . "string")
      ("tags" . ,strings) ("add" . ,strings) ("remove" . ,strings))
    '("action") #'romacs-agent-library--call))

(declare-function romacs-agent-rows-define "romacs-agent-rows" (name &rest renderer))
(declare-function romacs-agent-rows--json "romacs-agent-rows-output" (output))
(declare-function romacs-agent-rows--field "romacs-agent-rows-output" (table key))

(defun romacs-agent-library--row (input &optional output)
  "Summarize INPUT and optional OUTPUT without exposing the paging cursor."
  (let* ((action (romacs-agent-rows--field input "action"))
         (reply (romacs-agent-rows--json output))
         (items (and reply (gethash "items" reply)))
         (detail (or (romacs-agent-rows--field input "query")
                     (romacs-agent-rows--field reply "title")
                     (romacs-agent-rows--field input "title")
                     (romacs-agent-rows--field input "id"))))
    (concat "library " action
            (unless (string-blank-p (or detail "")) (concat " · " (string-clean-whitespace detail)))
            (when (vectorp items)
              (format " · %d item%s" (length items) (if (= (length items) 1) "" "s"))))))

(defun romacs-agent-library--body (_input output)
  "Show titles and places from OUTPUT as plain text."
  (when-let* ((reply (romacs-agent-rows--json output))
              (items (gethash "items" reply (vector reply)))
              ((vectorp items)))
    (mapconcat (lambda (item)
                 (string-join (delq nil (list (romacs-agent-rows--field item "title")
                                              (romacs-agent-rows--field item "place")))
                              " · "))
               items "\n")))

(with-eval-after-load 'romacs-agent-rows
  (romacs-agent-rows-define "library" :row #'romacs-agent-library--row
                            :ended #'romacs-agent-library--row :body #'romacs-agent-library--body))

(provide 'romacs-agent-library)
;;; romacs-agent-library.el ends here
