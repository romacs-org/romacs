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
        :type (plist-get item :type) :source (plist-get item :source) :year (plist-get item :year)
        :tags (vconcat (plist-get item :tags)) :place (library-place-text item) :link link))

(defun library--hit (row)
  "Link to ROW without requesting identification on disk."
  (let ((item (library-row-item row)))
    (library--record item (org-link-make-string (concat "library:" (plist-get item :id))
                                                (plist-get item :title)))))

;;;###autoload
(defun library-search (&optional query limit cursor)
  "Search the user's Library. Query: words or \"a phrase\", type:book,paper
tag:study year:2010..2015 year:2015.. year:>2015 is:reading,done,new in:Source.
A leading - negates. Limit 1–50 (default 10). For more, repeat the query
with next as cursor. Pass path as file to document_read.

Return a request for `library-search-page'."
  (declare (operation library (query string) (limit integer) (cursor strings)
                      :reads t :wait library-search-page))
  (unless (<= 1 (or limit 10) 50) (user-error "limit must be 1 to 50"))
  (when (and cursor (/= 3 (length cursor))) (user-error "Pass next from the previous search as cursor"))
  (require 'ol)
  (let* ((parsed (library-query (or query "")))
         (unknown (mapcar (lambda (span) (substring (plist-get parsed :text) (car span) (cdr span)))
                          (plist-get parsed :unknown))))
    (list :state 'running :progress t :source (library-rows parsed) :limit (or limit 10)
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

;;;###autoload
(defun library-get (id)
  "Return one item by ID or path, with a link citing its saved place."
  (declare (operation library (id string)))
  (let ((item (library--item-or-lose id)))
    (library--record item (library-link (plist-get item :id)))))

;;;###autoload
(defun library-visit (id &optional fields)
  "Show the item by ID or path at its saved place, or use FIELDS such as page=7."
  (declare (operation library (id string) (fields string)
                      :name open :wait (library-open-result library-open-stop)))
  (let* ((key (plist-get (library--item-or-lose id) :id))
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
