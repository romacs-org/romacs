;;; romacs-mail-search-rows.el --- What a mail search reads -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The source of the rows of `romacs-mail-search-mode' (romacs-mail-search.el):
;; read from the index, or wherever the daemon keeps them, and why each matched,
;; which the daemon is asked for as they are read.

;;; Code:

(require 'romacs-mail)
(require 'romacs-mail-search-core)
(require 'romacs-mail-search-format)
(require 'romacs-rows)

(defconst romacs-mail-search--ages-last 300
  "The seconds the ages in a list's rows (`12m', `3h') stand as they were
read when the list is shown again.")

(defun romacs-mail-search--wrap-source (sql-source query readable hits told)
  "Wrap `romacs-rows-sql' SQL-SOURCE to yield formatted mail thread rows for QUERY.
READABLE is a function that says whether they can be read now.  While they
cannot, what is drawn stays: once they can the list draws again.  HITS keeps
why each row matched, nil for a query that has no words, and TOLD, a function,
is called with the ids of those said late."
  (let* ((key-fn (romacs-rows-source-key sql-source))
         (buf (current-buffer))
         (hidden (romacs-mail-search--hidden-tags query))
         (format (lambda (p)
                   (let ((page (romacs-mail-search--format-page p key-fn buf hidden hits)))
                     (when hits (romacs-mail-search--want-hits buf query hits (plist-get page :rows) told))
                     page))))
    (romacs-rows-source
     (lambda (view anchor n land)
       (if (not (funcall readable)) 'later
         (let ((page (romacs-rows-ask sql-source view anchor n
                                      (lambda (p) (funcall land (funcall format p))))))
           (if (romacs-rows-page-p page)
               (funcall format page)
             page))))
     :id 0
     :key (lambda (row &rest _) (aref row 7))
     :current (lambda (stamp read)
                (and (< (- (float-time) read) romacs-mail-search--ages-last)
                     (romacs-rows-current-p sql-source stamp read)))
     :cancel (lambda (ticket) (unless (eq ticket 'later) (romacs-rows-cancel sql-source ticket))))))

(defun romacs-mail-search--want-hits (buf query hits rows &optional told)
  "Ask the daemon why the threads of ROWS (formatted rows) in BUF matched QUERY,
those not in HITS yet; call TOLD there with those it says.  After an error
they are asked again when their page is next read.  An answer is not taken
for a thread that changed since: it says why that matched before."
  (when (and (romacs-mail-connected-p) (buffer-live-p buf))
    (let ((want nil) (mark (list 'asked)))
      (seq-doseq (row rows)
        (let ((id (aref row 0)))
          (unless (gethash id hits)
            (puthash id mark hits)
            (push id want))))
      (when want
        (romacs-mail-request
         "hits" (romacs-rpc-object "query" query
                                         "threads" (vconcat want)
                                         "utc_offset" (romacs-mail-utc-offset))
         (lambda (result err)
           (let ((found nil))
             (unless err
               (seq-doseq (hit (gethash "hits" result))
                 (let ((id (gethash "thread" hit)))
                   (when (eq (romacs-mail-search-core-hit (gethash id hits) mark hit nil) 'record)
                     (puthash id hit hits)
                     (push id found)))))
             (dolist (id want)
               (pcase (romacs-mail-search-core-hit (gethash id hits) mark nil err)
                 ('retry (remhash id hits))
                 ('none (puthash id 'none hits))))
             (when (and found told (buffer-live-p buf))
               (with-current-buffer buf (funcall told found))))))))))

(provide 'romacs-mail-search-rows)
;;; romacs-mail-search-rows.el ends here
