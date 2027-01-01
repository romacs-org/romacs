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
(declare-function library-ui-read-tags "library-ui" ())
(declare-function library-ui-read-item "library-ui" ())
(declare-function library-ui--changed "library-ui" (&optional id))
(declare-function org-link-make-string "ol" (link &optional description))

(defun library--record (item link)
  "Return ITEM with its readable place and LINK."
  (list :id (plist-get item :id) :path (plist-get item :path) :title (plist-get item :title)
        :type (or (plist-get item :type) :null) :source (or (plist-get item :source) :null)
        :year (or (plist-get item :year) :null) :tags (vconcat (plist-get item :tags))
        :place (or (library-place-text item) :null) :link link))

(defun library--hit (row)
  "Link to ROW without requesting identification on disk."
  (let ((item (library-row-item row)))
    (library--record item (org-link-make-string (concat "library:" (plist-get item :id))
                                                (plist-get item :title)))))

;;;###autoload
(defun library-search (&optional query limit cursor)
  "Search the user's Library. Query: words or \"a phrase\", type:book,paper
tag:study year:2010..2015 year:>2015 is:reading,done,new in:Source; a leading -
negates. Limit 1–50 (default 10). For more, repeat the query with next as
cursor. Pass path as file to document_read.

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
  "Return one item, by id or path, with a link citing its saved place."
  (declare (operation library (id string) (path string)))
  (let ((item (library--target id path)))
    (library--record item (library-link (plist-get item :id)))))

(defun library--check-tags (tags)
  "Refuse blank TAGS before changing the catalog."
  (when (seq-some #'string-blank-p tags) (user-error "Give nonempty tag names")))

;;;###autoload (put 'library-ui-add 'operation-choices '(type . library-types))
;;;###autoload
(defun library-ui-add (path title type &optional tags year author)
  "Add a file or URL."
  (declare (operation library (path string) (title string) (type string)
                      (tags strings) (year integer) (author string) :name add))
  (interactive (progn (require 'library-ui) (library-ui-read-item)) library-ui-mode)
  (when (and type (not (assq (intern-soft type) library-types))) (user-error "Unknown Library type: %s" type))
  (when (or (string-blank-p path) (string-blank-p title)) (user-error "Give a nonempty path and title"))
  (library--check-tags tags)
  (let ((key (library-add path title :type (and type (intern-soft type)) :tags tags :year year :author author)))
    (when (featurep 'library-ui) (library-ui--changed))
    (library-get key)))

;;;###autoload
(defun library-ui-tag (&optional id add remove path)
  "Add or remove the user's own tags on one item, by id or path."
  (declare (operation library (id string) (add strings) (remove strings) (path string) :name tag))
  (interactive (progn (require 'library-ui) (library-ui-read-tags)) library-ui-mode)
  (unless (or (length> add 0) (length> remove 0) (called-interactively-p 'interactive)) (user-error "Give tags to add or remove"))
  (library--check-tags (append add remove nil))
  (let ((key (plist-get (library--target id path) :id)))
    (library-tag key add remove)
    (when (featurep 'library-ui) (library-ui--changed key))
    (library-get key)))

;;;###autoload
(defun library-visit (&optional id path fields)
  "Show the item to the user at its saved place, or at fields such as page=7."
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
