;;; gnosis-nodes-links.el --- Find note titles for links  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Search the collection without loading Org and the node editor.
;; Only acceptance needs to check the file behind the indexed title.

;;; Code:

(require 'gnosis-card)
(require 'gnosis-nodes-files)
(autoload 'gnosis-nodes-pick-link "gnosis-nodes")
(declare-function gnosis-nodes-update-file "gnosis-nodes-index" (&optional file index-only))

(defun gnosis-nodes--ancestor-rows (ids)
  "Collect titles and their ancestor boundaries without splitting literal colons.
The index links a heading to its nearest parent with an ID in the same file."
  (let ((parents (make-hash-table :test #'equal)) rows)
    (cl-loop for (source id title file) in
             (gnosis-sqlite-select-batch
              gnosis-db
              ;; Titles are printed Lisp strings.  Omit the parent's closing quote.
              "WITH RECURSIVE path(source,id,title,file,level) AS (
                 SELECT id,id,title,file,level FROM nodes WHERE id IN (%s)
                 UNION
                 SELECT n.source,p.id,p.title,p.file,p.level FROM path n
                 JOIN node_links l ON l.source=n.id JOIN nodes p ON p.id=l.dest
                 WHERE p.file=n.file AND CAST(p.level AS INTEGER)<CAST(n.level AS INTEGER)
                   AND instr(n.title,substr(p.title,1,length(p.title)-1)||':')=1)
               SELECT source,id,title,file FROM path ORDER BY length(title)" ids)
             if (equal id source) do (push (list id title file (gethash id parents)) rows)
             else do (push (length title) (gethash source parents)))
    (nreverse rows)))

(defun gnosis-nodes--link-title (id title)
  "Display indexed TITLE of ID with separators only at actual heading boundaries."
  (when (string-search ":" title)
    (dolist (cut (nth 3 (car (gnosis-nodes--ancestor-rows (list id)))))
      (setq title (concat (substring title 0 cut) " › " (substring title (1+ cut))))))
  title)

(defun gnosis-nodes--link-current (link)
  "Check LINK against the file, including edits outside Romacs.
As in a refresh, an encrypted note is linked as indexed, never decrypted."
  (let* ((id (substring link 3))
         (file (gnosis-get 'file 'nodes `(= id ,id)))
         (path (and file (expand-file-name file gnosis-nodes-dir))))
    (when (and path (file-regular-p path))
      (when (and (not (string-suffix-p ".gpg" path)) (gnosis-nodes--file-changed-p path 'nodes))
        (require 'gnosis-nodes-index)
        (gnosis-nodes-update-file path))
      (when-let* ((title (gnosis-get 'title 'nodes `(= id ,id))))
        (cons link (gnosis-nodes--link-title id title))))))

(defun gnosis-nodes--link-row (row)
  "Decode ID and file only for a visible ROW."
  (pcase-let ((`(,id ,title ,file) (mapcar #'gnosis-sqlite--decode row)))
    (list (concat "id:" id) (gnosis-nodes--link-title id title)
          (or (and-let* ((dir (file-name-directory file)))
                (file-name-nondirectory (directory-file-name dir)))
              (file-name-base file))
          'scratch title)))

(defun gnosis-nodes-find-links (words limit cache)
  "Find LIMIT notes for WORDS in one decoded title snapshot in CACHE."
  (when-let* ((db (gnosis-card-collection t)))
    (let ((table (with-memoization (gethash 'nodes cache)
                   (romacs-link-title-table (sqlite-select db "SELECT id,title,file FROM nodes")
                                            (lambda (row) (gnosis-sqlite--decode (cadr row)))))))
      (when words
        (let ((hits (romacs-link-title-matches table (string-replace " › " ":" words) (1+ limit))))
          (list :rows (mapcar #'gnosis-nodes--link-row (take limit hits)) :accept #'gnosis-nodes--link-current
                :create t :more (and (length> hits limit) (lambda () (gnosis-nodes-pick-link nil nil words)))))))))

(provide 'gnosis-nodes-links)
;;; gnosis-nodes-links.el ends here
