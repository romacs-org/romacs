;;; library-scan.el --- What the Library's sources have  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What touches the disks items are on runs here, in a worker VM
;; (`isolate-spawn') and never in the session: a disk may sleep or be gone.
;; It takes and returns plain data and writes nothing.
;;
;; A source is (NAME . PLIST), as `library-sources' says.  Its :scan, called
;; with PLIST and :name, :extensions and :tag-names, returns every row the
;; source has, each (PATH TITLE . PLIST) with :type, :year, :author, :tags
;; and :place as it knows them, or signals when it cannot tell.  A plain
;; folder has `library-scan-folder'.
;;
;; What the session writes is an entry,
;; (PATH TITLE WORDS TYPE YEAR SOURCE TAGS PLACE).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'library-query)

(defvar documents-extensions)
(defvar romacs-media-extensions)

(defconst library-scan-mark "\0library/" "What stands for the item's path in a place that is kept.")

;;;; Names, pure

(defconst library-scan--catalogued
  "\\`\\(1[4-9][0-9][0-9]\\|20[0-9][0-9]\\)-\\([^[:space:]]+?\\)--\\([^[:space:]]+\\)\\'"
  "YEAR-The_Title--The_Author: only a catalogue writes all three so.")

(defconst library-scan--dated "\\`\\(.*[^[:space:]]\\) (\\(1[89][0-9][0-9]\\|20[0-9][0-9]\\))\\(?: *\\[[^]]*\\]\\)*\\'"
  "The Title (YEAR), with notes in brackets after it or not.")

(defconst library-scan--released
  "\\`\\([^[:space:]]+\\)\\.\\(19[0-9][0-9]\\|20[0-9][0-9]\\)\\.\\(?:[^[:space:]]*\\.\\)?\\(?:480\\|576\\|720\\|1080\\|2160\\)[pi]\\(?:\\.[^[:space:]]*\\)?\\'"
  "The.Title.YEAR.and.more.1080p.and.more.")

(defconst library-scan--digest
  "[-_ ]*\\(?:\\[[[:xdigit:]]\\{8\\}\\]\\|\\(?:[-_ ]\\|\\b\\)[[:xdigit:]]\\{32,64\\}\\)\\'"
  "A digest at the end of a name, by itself or a short one in brackets.")

(defun library-scan--spaced (text)
  "TEXT, words joined by underscores, or by hyphens as in a web address, apart."
  (cond ((string-match-p "[[:space:]]" text) text)
        ((string-search "_" text) (string-trim (string-replace "_" " " text)))
        ((let ((case-fold-search nil)) (string-match-p "\\`[a-z0-9]+\\(?:-[a-z0-9]+\\)\\{3,\\}\\'" text))
         (string-replace "-" " " text))
        (t text)))

(defun library-scan--year (text)
  "The year TEXT is, or nil of one to come, as in a title."
  (let ((year (string-to-number text))) (and (<= year (1+ (decoded-time-year (decode-time)))) year)))

(defun library-scan-name (name)
  "What NAME, a folder's or a file's less its extension, says.
Returns (TITLE YEAR AUTHOR).  YEAR and AUTHOR are nil unless the form of
NAME makes them certain, and TITLE is then as near NAME as reading it allows."
  (let* ((case-fold-search t)
         (short (if (string-match library-scan--digest name) (substring name 0 (match-beginning 0)) name))
         (name (if (equal short "") name short)))
    (cl-flet ((year (form group) (and (string-match form name) (library-scan--year (match-string group name)))))
      (if-let* ((year (year library-scan--catalogued 1)))
          (let ((author (match-string 3 name)) (title (library-scan--spaced (match-string 2 name))))
            ;; The edition is the last thing before the author.
            (list (replace-regexp-in-string "-\\([0-9]+e\\)d?\\'" ", \\1" title) year
                  (string-replace "+" ", " (string-replace "_" " " author))))
        (if-let* ((year (year library-scan--released 2)))
            (list (string-replace "." " " (match-string 1 name)) year nil)
          (if-let* ((year (year library-scan--dated 2)))
              (list (library-scan--spaced (match-string 1 name)) year nil)
            (list (library-scan--spaced name) nil nil)))))))

(defun library-scan-parsed (path)
  "What the name of what is at PATH says, as `library-scan-name' returns it."
  (let ((name (file-name-nondirectory (directory-file-name path))))
    (library-scan-name (if (directory-name-p path) name (file-name-sans-extension name)))))

(defun library-scan-tags (names)
  "The tags called NAMES, sorted, each once."
  (sort (delete-dups (seq-remove #'string-empty-p (mapcar #'library-query-tag names))) #'string<))

(defun library-scan--folder-tags (names tag-names)
  "The tags folders called NAMES give, by TAG-NAMES, as `library-tag-names'.
A number or a lone letter sorts folders and tells nothing of an item."
  (library-scan-tags
   (cl-loop for name in names for tag = (library-query-tag name) for said = (assoc tag tag-names)
            if said when (cdr said) collect it end
            else unless (string-match-p "\\`\\(?:[-.0-9]*\\|.\\)\\'" tag) collect tag)))

(defun library-scan-entry (row source)
  "The entry the session writes for ROW of SOURCE, (NAME . PLIST)."
  (pcase-let* ((`(,path ,title . ,more) row) (type (or (plist-get more :type) (plist-get (cdr source) :type))))
    (list path title
          (library-query-fold (string-join (delq nil (list title (plist-get more :author))) " "))
          (and type (symbol-name type)) (plist-get more :year) (car source)
          (library-scan--folder-tags (plist-get more :tags) (plist-get (cdr source) :tag-names))
          (and-let* ((place (plist-get more :place))) (prin1-to-string (library-scan-swap place path library-scan-mark))))))

(defun library-scan--in-p (address path)
  "Whether ADDRESS is PATH or in it: lesson/2 is in lesson, lesson2 is not."
  (and (stringp address) (string-prefix-p path address)
       (or (= (length address) (length path)) (string-suffix-p "/" path)
           (memq (aref address (length path)) '(?/ ?? ?#)))))

(defun library-scan-swap (place from to)
  "PLACE, an alist, its values that are FROM or in it now TO or in that."
  (mapcar (lambda (cell)
            (if (library-scan--in-p (cdr-safe cell) from)
                (cons (car cell) (concat to (substring (cdr cell) (length from))))
              cell))
          place))

;;;; Folders

(defun library-scan--root (plist)
  "The folder of the source PLIST, its name ending in /."
  (file-name-as-directory (expand-file-name (plist-get plist :folder))))

(defun library-scan--row (root path)
  "The row of what is at PATH under ROOT, from their names alone."
  (pcase-let ((`(,title ,year ,author) (library-scan-parsed path))
              (folders (file-name-directory (directory-file-name (substring path (length root))))))
    (list path title :year year :author author :tags (and folders (split-string folders "/" t)))))

(defun library-scan-found (source file)
  "The entry of the item of the folder SOURCE that FILE is or is in, or nil.
It is what a scan would find, told from names alone."
  (when-let* ((plist (cdr source)) ((plist-get plist :folder)) (root (library-scan--root plist))
              ((and (string-prefix-p root file) (not (equal root file)))))
    (let* ((holder (seq-find (lambda (folder) (string-prefix-p folder file)) (library-scan--holders plist)))
           (base (or holder root)) (depth (if holder 1 (plist-get plist :depth)))
           (parts (split-string (substring file (length base)) "/"))
           (path (if (and depth (> (length parts) depth)) (concat base (string-join (take depth parts) "/") "/") file)))
      (library-scan-entry (library-scan--row root path) source))))

(defun library-scan--holders (plist)
  "The folders of the source PLIST that only hold items."
  (mapcar (lambda (name) (file-name-as-directory (expand-file-name name (library-scan--root plist)))) (plist-get plist :holders)))

(defun library-scan--folder-p (name) (and (directory-name-p name) (not (eq (aref name 0) ?.))))

(defun library-scan--wanted (extensions)
  "A function telling whether the name of a file has one of EXTENSIONS."
  (let ((known (make-hash-table :test #'equal)))
    (dolist (extension extensions) (puthash extension t known))
    (lambda (name) (and (not (eq (aref name 0) ?.)) (not (directory-name-p name))
                        (gethash (downcase (or (file-name-extension name) "")) known)))))

(defun library-scan--any (dir wanted)
  "Whether a file WANTED is in DIR or below, looked for no further than the first."
  (let ((names (file-name-all-completions "" dir)))
    (or (seq-some wanted names)
        (seq-some (lambda (name) (and (library-scan--folder-p name) (not (file-symlink-p (concat dir (directory-file-name name))))
                                      (library-scan--any (concat dir name) wanted)))
                  names))))

(defun library-scan-folder (plist)
  "The rows of what is under :folder of PLIST: the files of its :extensions.
With :depth N, a folder N folders down is one item with all it holds, if
it holds any such file.  :holders are folders, named from :folder, that
only hold items: each folder in one is an item.  An item's tags are the
folders it is in."
  (let* ((root (library-scan--root plist)) (holders (library-scan--holders plist))
         (wanted (library-scan--wanted (plist-get plist :extensions))) (paths nil))
    (cl-labels
        ((enter (dir left)
           (cond ((file-symlink-p (directory-file-name dir)))
                 ((member dir holders) (walk dir 1))
                 ((not (eql left 1)) (walk dir (and left (1- left))))
                 ((library-scan--any dir wanted) (push dir paths))))
         (walk (dir left)
           (dolist (name (file-name-all-completions "" dir))
             (cond ((library-scan--folder-p name) (enter (concat dir name) left))
                   ((funcall wanted name) (push (concat dir name) paths))))))
      (walk root (plist-get plist :depth)))
    ;; The folder a missing disk is mounted on is there, and empty.
    (unless paths (error "Nothing in %s" root))
    (mapcar (lambda (path) (library-scan--row root path)) paths)))

;;;; What an item is made of

(defun library-scan-extensions (told)
  "The extensions of files that can be items, those TOLD or the viewers' own.
TOLD is (DOCUMENTS MEDIA), nil for each viewer the session has not loaded:
that takes too long there."
  (append (or (car told) (progn (require 'documents) documents-extensions))
          (library-scan--playable told)))

(defun library-scan--playable (told)
  "The extensions of what is played; TOLD is `library-scan-extensions''s."
  (or (cadr told) (progn (require 'romacs-media-preview) romacs-media-extensions)))

(defun library-scan-parts (path extensions)
  "The files of EXTENSIONS under the folder PATH, relative to it, in order."
  (let ((case-fold-search t))
    (sort (mapcar (lambda (file) (substring file (length path)))
                  (directory-files-recursively path (concat "\\`[^.].*\\." (regexp-opt extensions) "\\'")))
          #'string-version-lessp)))

(defun library-scan--size (file) (file-attribute-size (file-attributes file)))

(defun library-scan--kind (path)
  "What begins the digest of what is at PATH.
The size is in it, so that a file of another size is not read."
  (if (directory-name-p path) "folder" (number-to-string (library-scan--size path))))

(defun library-scan--ends (file)
  "The size of FILE and its first and last 64 KiB."
  (let* ((file (file-truename file)) (size (library-scan--size file)) (end 65536))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert (number-to-string size) "\n")
      (insert-file-contents-literally file nil 0 (min end size))
      (goto-char (point-max))
      (when (> size end) (insert-file-contents-literally file nil (max end (- size end)) size))
      (buffer-string))))

(defun library-scan--digest (path parts)
  "What is at PATH wherever it lies, PARTS its files if it is a folder.
A file's is a digest of its size and both ends, a folder's of its parts'
names and sizes."
  (concat (library-scan--kind path) ":"
          (secure-hash 'sha256
                       (if (directory-name-p path)
                           (mapconcat (lambda (part) (format "%s\t%s\n" part (library-scan--size (concat path part)))) parts "")
                         (library-scan--ends path)))))

(defun library-scan-identify (path extensions)
  "The digest of what is at PATH."
  (library-scan--digest path (and (directory-name-p path) (library-scan-parts path extensions))))

(defun library-scan-identify-all (paths extensions)
  "What is at each of PATHS that can be read: ((PATH . DIGEST)...).
EXTENSIONS is as `library-scan-extensions' takes it."
  (cl-loop with extensions = (library-scan-extensions extensions)
           for path in paths for digest = (ignore-errors (library-scan-identify path extensions))
           when digest collect (cons path digest)))

(defun library-scan-probe (path extensions)
  "Wake the disk PATH is on and read what opening it reads: (DIGEST . PARTS).
PARTS are the files in a folder that are played.
EXTENSIONS is as `library-scan-extensions' takes it."
  (unless (file-exists-p path) (error "It is not there"))
  ;; Visiting a file looks for these beside it and above, each a wait on a cold disk.
  (pcase (dir-locals-find-file path)
    ((and (pred stringp) dir)
     (dolist (file (dir-locals--all-files dir)) (with-temp-buffer (insert-file-contents-literally file)))))
  (ignore-errors (vc-backend path))
  (let ((parts (and (directory-name-p path) (library-scan-parts path (library-scan-extensions extensions))))
        (playable (library-scan--playable extensions)))
    (cons (library-scan--digest path parts)
          (seq-filter (lambda (part) (member (downcase (or (file-name-extension part) "")) playable)) parts))))

;;;; What changed

(defun library-scan--moves (gone new extensions)
  "Which of the entries NEW each item of GONE, (PATH . DIGEST), is now.
Each move is (OLD DIGEST . ENTRY).  Two items that are the same, or one
found at two paths, are left for the user to tell apart."
  (let ((kinds (make-hash-table :test #'equal)) (olds (make-hash-table :test #'equal)) (news (make-hash-table :test #'equal)))
    (pcase-dolist (`(,path . ,digest) gone)
      (puthash (car (split-string digest ":")) t kinds)
      (push path (gethash digest olds)))
    (dolist (entry (and gone new))
      (when-let* (((file-name-absolute-p (car entry)))
                  ((gethash (ignore-errors (library-scan--kind (car entry))) kinds))
                  (digest (ignore-errors (library-scan-identify (car entry) extensions)))
                  ((gethash digest olds)))
        (push entry (gethash digest news))))
    (cl-loop for digest being the hash-keys of news using (hash-values entries)
             for paths = (gethash digest olds)
             unless (or (cdr entries) (cdr paths)) collect (cons (car paths) (cons digest (car entries))))))

(defun library-scan--known (database name)
  "What DATABASE has of the source NAME, by path.
Each is [TITLE WORDS TYPE YEAR DIGEST SOUGHT TAGS], TAGS those a scan gave it."
  (let ((known (make-hash-table :test #'equal)))
    (pcase-dolist (`(,path . ,rest) (sqlite-select database "SELECT path, title, words, type, year, digest, sought FROM items WHERE source = ?" (list name)))
      (puthash path (vconcat rest [nil]) known))
    (pcase-dolist (`(,path ,tag)
                   (sqlite-select database "SELECT t.path, t.tag FROM tags t JOIN items i ON i.path = t.path
                                            WHERE t.found = 1 AND i.source = ? ORDER BY t.tag DESC" (list name)))
      (push tag (aref (gethash path known) 6)))
    known))

(defun library-scan--same-p (entry known)
  "Whether KNOWN, what the database has of an item, says what ENTRY does."
  (pcase-let ((`(,_ ,title ,words ,type ,year ,_ ,tags ,_) entry))
    (and (equal title (aref known 0)) (equal words (aref known 1)) (equal type (aref known 2)) (eql year (aref known 3))
         (equal tags (aref known 6)))))

(defun library-scan-batch (entries)
  "ENTRIES as one text, JSON, which SQLite takes apart by itself."
  (let ((text (json-serialize (vconcat (mapcar (lambda (entry)
                                                 (vconcat (mapcar (lambda (field) (cond ((null field) :null) ((consp field) (vconcat field)) (t field)))
                                                                  entry)))
                                               entries)))))
    (if (multibyte-string-p text) text (decode-coding-string text 'utf-8))))

(defun library-scan--batches (entries)
  "ENTRIES as batches the session writes one at a time, each in 1 to 4 ms.
In the order of their paths each batch changes few pages of an index."
  (mapcar #'library-scan-batch (seq-partition (sort entries :key #'car) 10)))

(defun library-scan--compare (entries known extensions)
  "The steps that make KNOWN into ENTRIES, each (KIND . ARGUMENT).
Those are (move OLD DIGEST . ENTRY), (write . BATCH) and (gone PATH . DIGEST),
as library.el takes them.  Each path there still is goes from KNOWN."
  (let ((new nil) (changed nil) (unused nil) (gone nil) (seek nil))
    (dolist (entry entries)
      (if-let* ((old (gethash (car entry) known)))
          (progn (remhash (car entry) known)
                 (unless (aref old 4) (push entry unused))
                 (unless (library-scan--same-p entry old) (push entry changed)))
        (push entry new)))
    (maphash (lambda (path old)
               (push (cons path (aref old 4)) gone)
               ;; It was read after a scan saw it elsewhere, so it may be any that nobody used.
               (unless (or (member (aref old 4) '(nil "")) (aref old 5)) (setq seek t)))
             known)
    (let* ((moves (library-scan--moves (seq-remove (lambda (item) (member (cdr item) '(nil ""))) gone)
                                       (if seek (append new unused) new) extensions)) (moved (make-hash-table :test #'equal)))
      (dolist (move moves) (puthash (car move) t moved) (puthash (caddr move) t moved))
      (cl-flet ((stays (item) (not (gethash (car item) moved))))
        (nconc (mapcar (lambda (move) (cons 'move move)) moves)
               (mapcar (lambda (batch) (cons 'write batch)) (library-scan--batches (nconc changed (seq-filter #'stays new))))
               (mapcar (lambda (item) (cons 'gone item)) (seq-filter #'stays gone)))))))

(defun library-scan--source (database source taken)
  "What changed in SOURCE since DATABASE was written.
What an earlier source has, TAKEN by path, is that one's."
  (let ((known (library-scan--known database (car source))) (entries nil))
    (dolist (row (funcall (or (plist-get (cdr source) :scan) #'library-scan-folder) (cdr source)))
      ;; A name with bytes that are no text cannot be written, or found.
      (unless (or (gethash (car row) taken) (string-match-p "[\x3fff80-\x3fffff]" (car row)))
        (puthash (car row) t taken)
        (push (library-scan-entry row source) entries)))
    (library-scan--compare (nreverse entries) known (plist-get (cdr source) :extensions))))

(defun library-scan--left (database sources)
  "The items DATABASE has of sources that are none of SOURCES now.
Those kept stay."
  (mapcar #'car (sqlite-select database (format "SELECT path FROM items WHERE digest IS NULL AND source NOT IN (%s)"
                                                (mapconcat (lambda (_) "?") sources ","))
                               (mapcar #'car sources))))

(defun library-scan-sources (file sources)
  "Scan each of SOURCES in turn against the database FILE.
Returns ((NAME . RESULT)...), RESULT what `library-scan--compare' returns,
or why it failed, a string.  The last, named nil, is what other sources left."
  (let ((sources (mapcar (pcase-lambda (`(,name . ,plist))
                           `(,name :extensions ,(library-scan-extensions (plist-get plist :extensions)) ,@plist))
                         sources))
        (taken (make-hash-table :test #'equal)) (database (sqlite-open file t)))
    (unwind-protect
        (append (mapcar (lambda (source)
                          (cons (car source) (condition-case err (library-scan--source database source taken)
                                               (error (error-message-string err)))))
                        sources)
                (list (cons nil (mapcar (lambda (path) (list 'gone path))
                                        (seq-remove (lambda (path) (gethash path taken)) (library-scan--left database sources))))))
      (sqlite-close database))))

;;;; Handing it over

(defconst library-scan--piece 100 "The most steps the session is given at once.")
(defconst library-scan--pieces 10 "How many pieces are written, some 130 MB of log, before a checkpoint.")

(defun library-scan-checkpoint (file &optional empty)
  "Bring what was written into the database FILE itself.
That waits for the disk, which the session must not.  It holds no lock that
one who writes waits for, but for a moment to EMPTY the log after it.  A log
that one still reads stays as it is."
  (when (file-exists-p file)
    (let ((database (sqlite-open file)))
      (unwind-protect
          (progn (sqlite-select database "PRAGMA wal_checkpoint(PASSIVE)")
                 (when empty (sqlite-select database "PRAGMA wal_checkpoint(TRUNCATE)")))
        (sqlite-close database)))))

(defun library-scan-tell (file sources)
  "Scan SOURCES as `library-scan-sources' does and send the session the steps.
It gets a piece at a time and asks for the next when it wrote that one.
Returns what failed, ((NAME . WHY)...)."
  (let* ((results (library-scan-sources file sources))
         (steps (cl-loop for (_ . result) in results unless (stringp result) nconc result))
         (written 0) (some steps))
    (while steps
      (isolate-send 'parent (cons 'library-steps (take library-scan--piece steps)))
      (setq steps (nthcdr library-scan--piece steps))
      (isolate-receive)
      ;; After one the session's next write waits for the disk, so they are few.
      (when (and steps (= 0 (% (cl-incf written) library-scan--pieces))) (library-scan-checkpoint file)))
    (when some
      ;; An empty piece has the session commit what it still holds.
      (isolate-send 'parent (list 'library-steps))
      (isolate-receive)
      (library-scan-checkpoint file t))
    (seq-filter (lambda (result) (stringp (cdr result))) results)))

(provide 'library-scan)
;;; library-scan.el ends here
