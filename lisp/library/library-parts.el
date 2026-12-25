;;; library-parts.el --- The episodes, lessons or chapters of an item  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; An item that is a folder has parts, the files in it that are played, each
;; named relative to the folder as `library-scan-parts' has them.  What there
;; is of them a worker reads when asked.  Kept of each, by the item's id, is
;; where it was left and whether it is done, so that goes along when it moves.

;;; Code:

(require 'cl-lib)
(require 'isolate)
(require 'library-scan)
(require 'library-store)

;;;; What the name of one says, pure

(defconst library-parts--episode
  "\\(?:\\`\\|[^[:alnum:]]\\)\\(?:S\\(?1:[0-9]\\{1,2\\}\\)[-._ ]*\\)?E\\(?2:[0-9]\\{1,3\\}\\)\\(?3:\\(?:-?E[0-9]+\\)*\\)\\(?:[^[:alnum:]]\\|\\'\\)"
  "S01E05, S01.E05, S01E05-E06 or E05.")

(defconst library-parts--led "\\`\\([0-9]\\{1,3\\}\\)[-._ ]+\\(?:of[-._ ]*[0-9]+[-._ ]+\\)?\\([^0-9[:space:]].*\\)\\'"
  "001 Title, 05 - Title or 05 of 12 - Title.")

(defconst library-parts--counted " - \\([0-9]\\{1,3\\}\\)\\(?:v[0-9]\\)? *\\(?:[[(].*\\)?\\'"
  "[Group] The Title - 05 [notes].")

(defun library-parts--title (text)
  "The title in TEXT, without how it was made and notes in brackets."
  (let* ((text (if (string-match library-scan--quality text) (substring text 0 (match-beginning 0)) text))
         (text (replace-regexp-in-string "\\(?:[ _]*\\[[^]]*\\]\\)+\\'" "" text)))
    (string-trim (library-scan--undotted text) "[-._ ]+" "[-._ ]+")))

(defun library-parts-named (part)
  "What the name of PART says: (GROUP NUMBER TITLE).
GROUP is its season, or the folder it is in, or nil.  NUMBER, a string, is nil
and TITLE empty where the name says none."
  (let* ((case-fold-search t) (folder (file-name-directory part))
         (group (and folder (file-name-nondirectory (directory-file-name folder))))
         (name (string-trim (file-name-sans-extension (file-name-nondirectory part))))
         (spaced (string-replace "_" " " name)))
    (cond ((string-match library-parts--episode name)
           (let ((season (match-string 1 name)) (last (match-string 3 name))
                 (number (number-to-string (string-to-number (match-string 2 name))))
                 (title (library-parts--title (substring name (match-end 3)))))
             (list (cond ((null season) group) ((= (string-to-number season) 0) "Specials")
                         (t (format "Season %d" (string-to-number season))))
                   (if (string-match "\\([0-9]+\\)\\'" last) (format "%s-%d" number (string-to-number (match-string 1 last))) number)
                   title)))
          ((string-match library-parts--led spaced)
           (let ((title (match-string 2 spaced))) (list group (number-to-string (string-to-number (match-string 1 spaced))) (library-parts--title title))))
          ((string-match library-parts--counted spaced)
           (list group (number-to-string (string-to-number (match-string 1 spaced))) ""))
          (t (list group nil (let ((title (library-parts--title name))) (if (equal title "") name title)))))))

;;;; What is kept of them

(defun library-parts-kept (id)
  "What is kept of the parts of the item ID, a table by part.
Each is (DONE TIME DURATION).
DONE is when it was, and TIME and DURATION are seconds, or nil."
  (let ((kept (make-hash-table :test #'equal)))
    (pcase-dolist (`(,part . ,facts) (library--select "SELECT part, done, time, duration FROM parts WHERE id = ?" id) kept)
      (puthash part facts kept))))

(defun library-part-done (id parts &optional undo)
  "Have PARTS of the item ID be done, or with UNDO not; where they were left stays."
  (let ((id (library--id id)))
    (with-sqlite-transaction (library--database)
      (dolist (part parts)
        (library--do "INSERT INTO parts (id, part, done) VALUES (?1, ?2, ?3) ON CONFLICT (id, part) DO UPDATE SET done = excluded.done"
                     id part (unless undo (float-time)))))))

(defun library--write-part (id place)
  "Save where the part that PLACE, of the item ID, is in was left, if it has parts."
  (let-alist place
    (when (and .parts-count (stringp .filename) (string-prefix-p library-scan-mark .filename))
      (library--do "INSERT INTO parts (id, part, time, duration) VALUES (?1, ?2, ?3, ?4)
                      ON CONFLICT (id, part) DO UPDATE SET time = excluded.time, duration = ifnull(excluded.duration, duration)"
                   id (substring .filename (length library-scan-mark)) .time .duration))))

;;;; What there is of them

(defun library-parts-read (id then)
  "Have a worker read what parts the item ID has, and call THEN once.
It is given their names, in the order they are played, and nil, or nil and why
they could not be read."
  (let ((path (plist-get (library-item id) :path)))
    (unless (and path (directory-name-p path)) (user-error "It is no folder of things to play"))
    (isolate-on-done
     (isolate-spawn 'library-scan-probe path (library--extensions) (library--folders) :require '(library-scan))
     (lambda (job)
       (pcase (condition-case err (isolate-await job) ((error quit) (error-message-string err)))
         ((and (pred stringp) why) (funcall then nil why))
         (`(,_ . ,parts) (funcall then parts nil)))))))

(provide 'library-parts)
;;; library-parts.el ends here
