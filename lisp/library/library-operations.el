;;; library-operations.el --- Catalog records, pages and visits -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Searches advance by one bounded slice per call.  Visits keep their own
;; callback so withdrawing a request cannot cancel another reader.

;;; Code:

(require 'library)
(require 'romacs-rows)
(require 'subr-x)
(declare-function org-link-make-string "ol" (link &optional description))

(defun library--record (item link)
  "Return ITEM with its readable place and LINK."
  (list :id (plist-get item :id) :path (plist-get item :path) :title (plist-get item :title)
        :type (plist-get item :type) :source (plist-get item :source)
        :year (plist-get item :year) :tags (vconcat (plist-get item :tags))
        :place (library-place-text item) :link link))

(defun library--hit (row)
  "Link to ROW without requesting identification on disk."
  (let ((item (library-row-item row)))
    (library--record item (org-link-make-string (concat "library:" (plist-get item :id))
                                                (plist-get item :title)))))

;;;###autoload
(defun library-search (&optional query limit cursor)
  "Find words or \"a phrase\". Repeat with next as cursor. Limit 1–50 (default 10).
Use type:book,paper tag:study year:2010..2015 is:reading,done,new in:Source.
A leading - negates a term.
Return a request for `library-search-page'."
  (declare (operation library (query string) (limit integer) (cursor strings)
                      :reads t :wait library-search-page))
  (unless (<= 1 (or limit 10) 50) (user-error "limit must be 1 to 50"))
  (when (and cursor (/= 3 (length cursor))) (user-error "Pass next from the previous search as cursor"))
  (require 'ol)
  (let* ((parsed (library-query (or query "")))
         (unknown (mapcar (lambda (span) (substring (plist-get parsed :text) (car span) (cdr span)))
                          (plist-get parsed :unknown))))
    (list :state 'running :source (library-rows parsed) :limit (or limit 10)
          :anchor (if cursor (cons 'after cursor) 'first) :unknown (vconcat unknown) :hits nil)))

(defun library-search-page (request)
  "Advance REQUEST by one row slice, returning the page when complete."
  (let* ((source (plist-get request :source))
         (hits (plist-get request :hits))
         (limit (plist-get request :limit))
         (page (romacs-rows-ask source nil (plist-get request :anchor) (min 5 (- limit (length hits))) #'ignore))
         (more (plist-get page :more)))
    (dolist (row (plist-get page :rows))
      (push (library--hit row) hits))
    (if (and more (< (length hits) limit))
        (progn
          (plist-put request :hits hits)
          (plist-put request :anchor (cons 'after (cons nil (plist-get page :last)))))
      (let ((reply (list :count (length hits) :items (vconcat (nreverse hits))
                         :unknown (plist-get request :unknown))))
        (when more
          (let ((row (car (last (plist-get page :rows)))))
            (setq reply (plist-put reply :next (vconcat (cons (romacs-rows-id source row)
                                                              (funcall (romacs-rows-source-key source) row nil nil)))))))
        reply))))

(defun library--target (id path)
  "Resolve exactly one of ID and PATH."
  (when (and id path) (user-error "Give either id or path"))
  (library--item-or-lose (or id path (user-error "Give id or path"))))

;;;###autoload
(defun library-get (&optional id path)
  "Get an item by ID or PATH and a citation at the saved place."
  (declare (operation library (id string) (path string)))
  (let ((item (library--target id path)))
    (library--record item (library-link (plist-get item :id)))))

(defun library--check-tags (tags)
  "Refuse blank TAGS before changing the catalog."
  (when (seq-some #'string-blank-p tags) (user-error "Give nonempty tag names")))

;;;###autoload
(defun library-add-item (path title type &optional tags year author)
  "Add PATH with TITLE and TYPE, returning the catalog entry."
  (declare (operation library (path string) (title string) (type string)
                      (tags strings) (year integer) (author string) :name add))
  (unless (assq (intern-soft type) library-types) (user-error "Unknown Library type: %s" type))
  (when (or (string-blank-p path) (string-blank-p title)) (user-error "Give a nonempty path and title"))
  (library--check-tags tags)
  (library-get (library-add path title :type (intern-soft type) :tags (append tags nil) :year year :author author)))

;;;###autoload
(defun library-tag-item (&optional id path add remove)
  "ADD or REMOVE personal tags by ID or PATH."
  (declare (operation library (id string) (path string) (add strings) (remove strings) :name tag))
  (unless (or (length> add 0) (length> remove 0)) (user-error "Give tags to add or remove"))
  (library--check-tags (append add remove))
  (let ((key (plist-get (library--target id path) :id)))
    (library-tag key (append add nil) (append remove nil))
    (library-get key)))

;;;###autoload
(defun library-open-item (&optional id path fields)
  "Visit ID or PATH at its saved place or FIELDS such as page=7."
  (declare (operation library (id string) (path string) (fields string)
                      :name open :wait (library-open-result library-open-stop)))
  (let* ((key (plist-get (library--target id path) :id))
         (request (list :state 'running :id key :result nil :then nil))
         (then (lambda (buffer error) (plist-put request :result (cons buffer error)))))
    (plist-put request :then then)
    (library-open key fields then)
    request))

(defun library-open-result (request)
  "Return the item once REQUEST's visit has finished."
  (when (and noninteractive (not (plist-get request :result))) (isolate-poll))
  (let ((result (plist-get request :result)))
    (cond ((null result) request)
          ((cdr result) (user-error "%s" (cdr result)))
          (t (library-get (plist-get request :id))))))

(defun library-open-stop (request)
  "Withdraw only the visit started by REQUEST."
  (unless (plist-get request :result) (library-open-cancel (plist-get request :then))))

(provide 'library-operations)
;;; library-operations.el ends here
