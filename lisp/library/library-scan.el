;;; library-scan.el --- What the Library's sources have  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What touches the disks items are on runs here, in a worker VM
;; (`isolate-spawn') and never in the session: a disk may sleep or be gone.
;; It takes and returns plain data and writes nothing.
;;
;; A source is (NAME . PLIST), as `library-sources' says.  Its :scan, called
;; with PLIST and :name, :extensions, :tag-names, :subjects and :folders,
;; those of all sources, returns every row the
;; source has, each (PATH TITLE . PLIST) with :type, :year, :author, :tags
;; and :place as it knows them, or signals when it cannot tell.  A source
;; that failed only for some paths calls :failed-prefix with their prefix
;; and the reason.  A plain folder has `library-scan-folder'.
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

(defconst library-scan--quality "[^[:alnum:]]\\(?:480\\|576\\|720\\|1080\\|2160\\)[pi]\\(?:[^[:alnum:]]\\|\\'\\)" "How a film or a series was made.")

(defconst library-scan--released
  (concat "\\`\\(.+\\)\\([. ]\\)\\(19[0-9][0-9]\\|20[0-9][0-9]\\)\\(?:\\2.*\\)?" library-scan--quality)
  "The.Title.YEAR.and.more.1080p.and.more, or the same with spaces.")

(defconst library-scan--seasons
  (concat "\\`\\(?:\\[[^]]*\\] *\\)?\\(.*?[^-._ ([]\\)[-._ ]*[._ ]"
          "\\(?:S\\(?3:[0-9][0-9]\\)\\(?4:-S?[0-9][0-9]\\)?\\|\\(?5:Seasons?\\)[._ ][0-9][0-9]?\\(?4:-[0-9][0-9]?\\)?\\)"
          "\\(?6:[^[:alnum:]].*\\)?\\'")
  "The title before S01, S01-S03 or Season 1, and what comes after.")

(defconst library-scan--numbered
  "\\`\\[[^]]*\\] *\\(.+\\) - [0-9]\\{2,3\\} *- *[0-9]\\{2,3\\}\\(?: *\\(?:\\[[^]]*\\]\\|([^)]*)\\)\\)*\\'"
  "[Group] The Title - 01-12 [notes].")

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

(defun library-scan--undotted (text)
  "TEXT, words joined by dots or underscores and not by spaces, apart."
  (if (string-match-p "[[:space:]]" text) text (string-trim (replace-regexp-in-string "[._]+" " " text))))

(defun library-scan--read-catalogued (name)
  "What NAME says as `library-scan--catalogued', or nil."
  (when-let* (((string-match library-scan--catalogued name)) (author (match-string 3 name)) (title (match-string 2 name))
              (year (library-scan--year (match-string 1 name))))
    ;; The edition is the last thing before the author.
    (list (replace-regexp-in-string "-\\([0-9]+e\\)d?\\'" ", \\1" (library-scan--spaced title)) year
          (string-replace "+" ", " (string-replace "_" " " author)))))

(defun library-scan--read-seasons (name)
  "What NAME says as `library-scan--seasons', or nil when it may be no series.
A phone is an S21 too, or S20-S23, and an S01E05 is no whole series."
  (when-let* (((string-match library-scan--seasons name)) (title (match-string 1 name)) (rest (or (match-string 6 name) ""))
              ((or (string-match-p library-scan--quality rest)
                   (and (or (match-string 5 name) (eq ?0 (aref (match-string 3 name) 0)))
                        (or (match-string 4 name) (string-match-p "\\`[-._ ]*\\(?:[[(]\\|\\'\\)" rest))))))
    (let ((dated "[._ ([]+\\(19[0-9][0-9]\\|20[0-9][0-9]\\)"))
      (if-let* (((string-match (concat dated "\\(?:[])].*\\)?\\'") title)) (year (library-scan--year (match-string 1 title))))
          (list (library-scan--undotted (substring title 0 (match-beginning 0))) year nil)
        (list (library-scan--undotted title)
              (and (string-match (concat dated "\\(?:[]._ )]\\|\\'\\)") rest) (library-scan--year (match-string 1 rest)))
              nil)))))

(defun library-scan--read (name series)
  "What a form that NAME has says, or nil.  SERIES as for `library-scan-name'."
  (cl-flet ((dated (form group read)
              (when-let* (((string-match form name)) (title (match-string 1 name)) (year (library-scan--year (match-string group name))))
                (list (funcall read title) year nil))))
    (or (library-scan--read-catalogued name)
        (and series (or (library-scan--read-seasons name)
                        (and (string-match library-scan--numbered name) (list (match-string 1 name) nil nil))))
        (dated library-scan--released 3 #'library-scan--undotted)
        (dated library-scan--dated 2 #'library-scan--spaced))))

(defun library-scan--title-p (title)
  "Whether TITLE has a letter or digit that is in no brackets."
  (string-match-p "[[:alnum:]]" (replace-regexp-in-string "\\[[^]]*\\]" "" title)))

(defun library-scan-name (name &optional series)
  "What NAME, a folder's or a file's less its extension, says.
Returns (TITLE YEAR AUTHOR).  YEAR and AUTHOR are nil unless the form of
NAME makes them certain, and TITLE is then as near NAME as reading it allows.
Only what is of a SERIES is read for seasons."
  (let* ((case-fold-search t)
         (short (if (string-match library-scan--digest name) (substring name 0 (match-beginning 0)) name))
         (short (if (equal short "") name short)) (read (library-scan--read short series)) (spaced (library-scan--spaced short)))
    (cond ((and read (library-scan--title-p (car read))) read)
          ((and (null read) (library-scan--title-p spaced)) (list spaced nil nil))
          (t (list name nil nil)))))

(defun library-scan-parsed (path &optional type)
  "What the name of what is at PATH says, as `library-scan-name' returns it.
TYPE is that of its source."
  (let ((name (file-name-nondirectory (directory-file-name path))))
    (library-scan-name (if (directory-name-p path) name (file-name-sans-extension name)) (eq type 'series))))

(defun library-scan-tags (names)
  "The tags called NAMES, sorted, each once."
  (sort (delete-dups (seq-remove #'string-empty-p (mapcar #'library-query-tag names))) #'string<))

(defconst library-scan--order
  (concat "\\`\\(?:[0-9]+[.):][-._:) ]+\\|0[0-9]+[-_ ][-._:) ]*\\|[0-9]+ +- +\\)\\(?1:[[:alnum:]].*\\)"
          "\\|\\`[0-9]+[.):]\\(?1:[[:alpha:]].*\\)")
  "A number that says the order of folders: 5., 5), 05- or 5 - before a name.
A year or a count, as in 2015-exam, does not.")

(defun library-scan--unnumbered (name)
  "NAME, a folder's, less the number that puts it in its place, as 05. or 01 -."
  (if (string-match library-scan--order name) (match-string 1 name) name))

(defun library-scan-tag-names (tag-names)
  "TAG-NAMES, as `library-tag-names', as a table to look the tags of folders up.
A name in it may be spelled as the folder's or as the tag it would be."
  (let ((table (make-hash-table :test #'equal)))
    ;; Of two that are the same the first counts.
    (dolist (entry (reverse tag-names) table) (puthash (library-query-tag (car entry)) entry table))))

(defun library-scan--folder-tags (names table)
  "The tags folders called NAMES give, by TABLE, of `library-scan-tag-names'.
A number or a lone letter sorts folders and tells nothing of an item."
  (library-scan-tags
   (cl-loop for name in names for tag = (library-query-tag (library-scan--unnumbered name))
            for said = (or (gethash (library-query-tag name) table) (gethash tag table))
            if said when (cdr said) collect it end
            else unless (string-match-p "\\`\\(?:[-.0-9]*\\|.\\)\\'" tag) collect tag)))

(defun library-scan--words (text) "The words of TEXT, folded." (split-string (library-query-fold text) "[^[:alnum:]]+" t))

(defun library-scan-subjects (subjects)
  "SUBJECTS, as `library-subjects', as a table to look the words of titles up.
By the first word of each phrase it has ((MORE-WORDS . TAG)...)."
  (let ((table (make-hash-table :test #'equal)))
    (pcase-dolist (`(,tag . ,phrases) subjects table)
      (dolist (phrase (or phrases (list tag)))
        (when-let* ((words (library-scan--words phrase))) (push (cons (cdr words) (library-query-tag tag)) (gethash (car words) table)))))))

(defun library-scan--subjects-of (title table)
  "The tags TITLE has by TABLE, of `library-scan-subjects', in one pass."
  (when (> (hash-table-count table) 0)
    (cl-loop for (word . more) on (library-scan--words title)
             nconc (cl-loop for (phrase . tag) in (gethash word table) when (equal phrase (take (length phrase) more)) collect tag))))

(defun library-scan-entry (row source)
  "The entry the session writes for ROW of SOURCE, (NAME . PLIST).
Its :subjects are `library-subjects' and its :tag-names `library-tag-names',
or the tables of those."
  (pcase-let* ((`(,path ,title . ,more) row) (`(,name . ,plist) source) (type (or (plist-get more :type) (plist-get plist :type)))
               (subjects (plist-get plist :subjects)) (names (plist-get plist :tag-names)))
    (list path title
          (library-query-fold (string-join (delq nil (list title (plist-get more :author))) " "))
          (and type (symbol-name type)) (plist-get more :year) (unless (equal name "") name)
          (library-scan-tags (nconc (library-scan--subjects-of title (if (hash-table-p subjects) subjects (library-scan-subjects subjects)))
                                    (library-scan--folder-tags (plist-get more :tags) (if (hash-table-p names) names (library-scan-tag-names names)))))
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

(defun library-scan--apart (plist)
  "The folders in that of the source PLIST that are other sources' own."
  (let ((root (library-scan--root plist)))
    (seq-filter (lambda (folder) (and (string-prefix-p root folder) (not (equal root folder))))
                (mapcar (lambda (folder) (library-scan--root (list :folder folder))) (plist-get plist :folders)))))

(defun library-scan--row (root path &optional type)
  "The row of what is at PATH under ROOT, from their names and the source's TYPE."
  (pcase-let ((`(,title ,year ,author) (library-scan-parsed path type))
              (folders (file-name-directory (directory-file-name (substring path (length root))))))
    (list path title :year year :author author :tags (and folders (split-string folders "/" t)))))

(defun library-scan-found (source file)
  "The entry of the item of the folder SOURCE that FILE is or is in, or nil.
It is what a scan would find, told from names alone."
  (when-let* ((plist (cdr source)) ((plist-get plist :folder)) (root (library-scan--root plist))
              ((and (string-prefix-p root file) (not (equal root file))
                    (not (seq-some (lambda (folder) (string-prefix-p folder file)) (library-scan--apart plist))))))
    (library-scan-entry (library-scan--row root (or (library-scan--item-folder root file plist) file) (plist-get plist :type)) source)))

(defun library-scan--item-folder (root file plist)
  "The folder under ROOT that FILE is in and that is one item, or nil.
It goes down as `library-scan-folder' does by PLIST."
  (cl-loop with holders = (library-scan--holders plist) with dir = root with left = (plist-get plist :depth)
           for name in (butlast (split-string (substring file (length root)) "/"))
           do (setq dir (concat dir name "/"))
           if (member dir holders) do (setq left 1)
           else if (eql left 1) return dir
           else do (setq left (and left (1- left)))))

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

(defun library-scan--any (dir wanted apart)
  "Whether a file WANTED is in DIR or below, looked for no further than the first.
The folders APART are not looked into."
  (let ((names (file-name-all-completions "" dir)))
    (or (seq-some wanted names)
        (seq-some (lambda (name) (and (library-scan--folder-p name) (not (file-symlink-p (concat dir (directory-file-name name))))
                                      (not (member (concat dir name) apart))
                                      (library-scan--any (concat dir name) wanted apart)))
                  names))))

(defun library-scan-folder (plist)
  "The rows of what is under :folder of PLIST: the files of its :extensions.
With :depth N, a folder N folders down is one item with all it holds, if
it holds any such file.  :holders are folders, named from :folder, that
only hold items: each folder in one is an item.  One that is in an item is
none, so name each folder down to it.  An item's tags are the
folders it is in.  What is in another source's folder is not this one's."
  (let* ((apart (library-scan--apart plist))
         (root (library-scan--root plist)) (holders (library-scan--holders plist))
         (wanted (library-scan--wanted (plist-get plist :extensions))) (paths nil))
    (cl-labels
        ((enter (dir left)
           (cond ((or (member dir apart) (file-symlink-p (directory-file-name dir))))
                 ((member dir holders) (walk dir 1))
                 ((not (eql left 1)) (walk dir (and left (1- left))))
                 ((library-scan--any dir wanted apart) (push dir paths))))
         (walk (dir left)
           (dolist (name (file-name-all-completions "" dir))
             (cond ((library-scan--folder-p name) (enter (concat dir name) left))
                   ((funcall wanted name) (push (concat dir name) paths))))))
      (walk root (plist-get plist :depth)))
    ;; The folder a missing disk is mounted on is there, and empty.
    (unless (or paths (seq-some #'file-directory-p apart)) (error "Nothing in %s" root))
    (mapcar (lambda (path) (library-scan--row root path (plist-get plist :type))) paths)))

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

(defun library-scan--reads (extensions folders)
  "What the folders of items are read by: (EXTENSIONS . FOLDERS).
EXTENSIONS is as `library-scan-extensions' takes it.  FOLDERS are the
sources', by their true names then, once for all that is read."
  (cons (library-scan-extensions extensions) (mapcar #'library-scan--true folders)))

(defun library-scan-parts (path reads)
  "The files under the folder PATH, relative to it, in order.
Those of READS, `library-scan--reads', and not in another source's folder."
  (let ((case-fold-search t) (apart (remove path (library-scan--named path (cdr reads)))))
    (sort (mapcar (lambda (file) (substring file (length path)))
                  (directory-files-recursively path (concat "\\`[^.].*\\." (regexp-opt (car reads)) "\\'") nil
                                               (lambda (folder) (not (member (file-name-as-directory folder) apart)))))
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

(defun library-scan-identify (path reads)
  "The digest of what is at PATH, a folder read by READS (`library-scan--reads')."
  (library-scan--digest path (and (directory-name-p path) (library-scan-parts path reads))))

(defun library-scan-identify-all (paths extensions folders)
  "What is at each of PATHS that can be read: ((PATH . DIGEST)...).
EXTENSIONS and FOLDERS are as `library-scan--reads' takes them."
  (cl-loop with reads = (library-scan--reads extensions folders)
           for path in paths for digest = (ignore-errors (library-scan-identify path reads))
           when digest collect (cons path digest)))

(defun library-scan-probe (path extensions folders)
  "Wake the disk PATH is on and read what opening it reads: (DIGEST . PARTS).
PARTS are the files in a folder that are played.
EXTENSIONS and FOLDERS are as `library-scan--reads' takes them."
  (unless (file-exists-p path) (error "It is not there"))
  ;; Visiting a file looks for these beside it and above, each a wait on a cold disk.
  (pcase (dir-locals-find-file path)
    ((and (pred stringp) dir)
     (dolist (file (dir-locals--all-files dir)) (with-temp-buffer (insert-file-contents-literally file)))))
  (ignore-errors (vc-visit-work-tree path))
  (let ((parts (and (directory-name-p path) (library-scan-parts path (library-scan--reads extensions folders))))
        (playable (library-scan--playable extensions)))
    (cons (library-scan--digest path parts)
          (seq-filter (lambda (part) (member (downcase (or (file-name-extension part) "")) playable)) parts))))

;;;; What changed

(defun library-scan--moves (gone new reads)
  "Which of the entries NEW each item of GONE, (PATH . DIGEST), is now.
READS is `library-scan--reads'.
Each move is (OLD DIGEST . ENTRY).  Where a digest is new twice nothing
moves, and where two items have it the write refuses: the user can tell
them apart."
  (let ((kinds (make-hash-table :test #'equal)) (olds (make-hash-table :test #'equal)) (news (make-hash-table :test #'equal)))
    (pcase-dolist (`(,path . ,digest) gone)
      (puthash (car (split-string digest ":")) t kinds)
      (puthash digest path olds))
    (dolist (entry (and gone new))
      (when-let* (((file-name-absolute-p (car entry)))
                  ((gethash (ignore-errors (library-scan--kind (car entry))) kinds))
                  (digest (ignore-errors (library-scan-identify (car entry) reads)))
                  ((gethash digest olds)))
        (push entry (gethash digest news))))
    (cl-loop for digest being the hash-keys of news using (hash-values entries)
             unless (cdr entries) collect (cons (gethash digest olds) (cons digest (car entries))))))

(defun library-scan--checked (move reads)
  "The step for MOVE, (OLD DIGEST . ENTRY), as the files, by READS, are now.
It is a write of ENTRY alone if they changed since the plan."
  ;; Only a file replaced between this and the commit of its group is missed,
  ;; the time to look at the others of the group and to write them.  Nothing
  ;; but a lock on it could tell; to the Library it is then the same item,
  ;; replaced in place.
  (pcase-let ((`(,old ,digest . ,entry) move))
    (if (and (not (file-exists-p old))
             (equal digest (ignore-errors (library-scan-identify (car entry) reads))))
        (cons 'move move)
      (cons 'write (library-scan-batch (list entry))))))

(defun library-scan--known (database)
  "What DATABASE has, by path: each (TITLE WORDS TYPE YEAR SOURCE TAGS DIGEST).
TAGS are those a scan gave it."
  (let ((known (make-hash-table :test #'equal)))
    (pcase-dolist (`(,path . ,item) (sqlite-select database "SELECT path, title, words, type, year, source, NULL, digest FROM items"))
      (puthash path item known))
    (pcase-dolist (`(,path ,tag) (sqlite-select database "SELECT path, tag FROM tags WHERE found = 1 ORDER BY tag DESC"))
      (and-let* ((item (gethash path known))) (push tag (nth 5 item))))
    known))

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

(defun library-scan--plan (entries known failed names reads)
  "What makes KNOWN, of `library-scan--known', what ENTRIES say: (STEPS . MOVES).
ENTRIES, by path, are of all sources at once, but for those FAILED tell
nothing of.  NAMES are all the sources', READS `library-scan--reads'.
Each step is (KIND . ARGUMENT):
\(write . BATCH) or (gone . PATH) for an item nobody used.  MOVES, of
`library-scan--moves', are of those kept and come after.
An item is gone if its source was seen and no source has its path.  One of
a source that is not there now is left alone: nobody can tell."
  (let ((new nil) (changed nil) (dropped nil) (gone nil) (moved (make-hash-table :test #'equal)))
    (maphash (lambda (path entry)
               (let ((item (gethash path known)))
                 (cond ((null item) (push entry new))
                       ((not (equal (take 6 item) (take 6 (cdr entry)))) (push entry changed)))))
             entries)
    (maphash (lambda (path item)
               (pcase-let ((`(,source ,_ ,digest) (nthcdr 4 item)))
                 (unless (or (not (member source names)) (gethash path entries)
                             (cl-loop for (name _ prefix) in failed
                                      thereis (and (equal name source) (string-prefix-p prefix path))))
                   (cond ((null digest) (push path dropped))
                         ((not (equal digest "")) (push (cons path digest) gone))))))
             known)
    (let ((moves (library-scan--moves gone new reads)))
      (dolist (move moves) (puthash (caddr move) t moved))
      (cons (nconc (mapcar (lambda (batch) (cons 'write batch))
                           (library-scan--batches (nconc changed (seq-remove (lambda (entry) (gethash (car entry) moved)) new))))
                   (mapcar (lambda (path) (cons 'gone path)) dropped))
            moves))))

(defun library-scan--raw-p (value)
  "Whether VALUE holds raw-byte characters that JSON cannot encode."
  (cond ((stringp value)
         (or (and (not (multibyte-string-p value)) (string-match-p "[^\0-\177]" value))
             (string-match-p "[\x3fff80-\x3fffff]" value)))
        ((consp value) (cl-some #'library-scan--raw-p value))))

(defun library-scan--entries (sources)
  "What SOURCES have and why some failed: (ENTRIES . ((NAME WHY PREFIX)...)).
ENTRIES are by path.  What two sources have is the first's."
  (let ((entries (make-hash-table :test #'equal)) (failed nil))
    (dolist (source sources)
      (condition-case err
          (let ((scan (plist-get (cdr source) :scan))
                (report (lambda (prefix why) (push (list (car source) why prefix) failed))))
            (when (member (car source) '(nil "")) (error "A source needs a name"))
            (dolist (row (if scan (funcall scan `(:failed-prefix ,report ,@(cdr source)))
                           (library-scan-folder (cdr source))))
              ;; Text with raw bytes cannot be encoded as JSON for SQLite.
              (unless (or (gethash (car row) entries) (library-scan--raw-p (car row)))
                (let ((entry (library-scan-entry row source)))
                  (unless (library-scan--raw-p entry)
                    (puthash (car row) entry entries))))))
        (error (push (list (car source) (error-message-string err) "") failed))))
    (cons entries (nreverse failed))))

(defun library-scan--retag (entries known subjects)
  "Add to ENTRIES the items of KNOWN without a source that SUBJECTS change."
  (maphash (lambda (path item)
             (pcase-let ((`(,title ,words ,type ,year ,source ,tags) (take 6 item)))
               (unless (or source (gethash path entries))
                 (let ((new (library-scan-tags (library-scan--subjects-of title subjects))))
                   (unless (equal new tags) (puthash path (list path title words type year nil new nil) entries))))))
           known))

(defun library-scan--true (folder)
  "The true name of FOLDER, or its own when links make a circle.
The scan of that source tells what is wrong."
  (file-name-as-directory (condition-case nil (file-truename folder) (error (expand-file-name folder)))))

(defun library-scan--named (root folders)
  "Those of FOLDERS, true names, that are in the folder ROOT, as it names them."
  (when-let* ((folders) (true (library-scan--true root)))
    (cl-loop for folder in folders when (string-prefix-p true folder) collect (concat root (substring folder (length true))))))

(defun library-scan--resolved (plist folders)
  "PLIST, a source's, with :folders those of FOLDERS in its own, as it names them.
FOLDERS are true names, so that a link hides none."
  (if (plist-get plist :folder) `(:folders ,(library-scan--named (library-scan--root plist) folders) ,@plist)
    plist))

(defun library-scan--told (sources)
  "SOURCES with what they share made ready, once for a scan."
  (let* ((shared (cdar sources)) (extensions (library-scan-extensions (plist-get shared :extensions))) (subjects (library-scan-subjects (plist-get shared :subjects)))
         (names (library-scan-tag-names (plist-get shared :tag-names)))
         (folders (mapcar #'library-scan--true (plist-get shared :folders))))
    (mapcar (pcase-lambda (`(,name . ,plist)) `(,name :extensions ,extensions :tag-names ,names :subjects ,subjects ,@(library-scan--resolved plist folders))) sources)))

(defun library-scan--reads-of (sources)
  "What SOURCES tell `library-scan--reads', or nil without any."
  (when sources
    (library-scan--reads (plist-get (cdar sources) :extensions) (plist-get (cdar sources) :folders))))

(defun library-scan-sources (file sources)
  "Scan SOURCES and compare what they have with the database FILE.
Returns ((STEPS . MOVES) . FAILED), as `library-scan--plan' has them,
with each failure reported as (NAME . WHY)."
  (pcase-let* ((reads (library-scan--reads-of sources)) (sources (and sources (library-scan--told sources))) (shared (cdar sources))
               (`(,entries . ,failed) (library-scan--entries sources))
               (database (sqlite-open file t)) (known (unwind-protect (library-scan--known database) (sqlite-close database))))
    ;; Without a source nobody told what the subjects are.
    (when sources (library-scan--retag entries known (plist-get shared :subjects)))
    (cons (library-scan--plan entries known failed (mapcar #'car sources) reads)
          (mapcar (lambda (failure) (cons (car failure) (cadr failure))) failed))))

;;;; Handing it over

(defconst library-scan--piece 100 "The most steps the session is given at once.")
(defconst library-scan--group 10
  "The most moves looked at again and given at once.
With one at a time there are ten times the commits, and any may wait for the
disk.")
(defconst library-scan--pieces 10 "How many pieces are written, some 130 MB of log, before a checkpoint.")

(defun library-scan-checkpoint (file)
  "Bring what was written into the database FILE itself.
That waits for the disk, which the session must not.  It holds no lock that
one who writes waits for."
  (when (file-exists-p file)
    (let ((database (sqlite-open file)))
      (unwind-protect (sqlite-select database "PRAGMA wal_checkpoint(PASSIVE)")
        (sqlite-close database)))))

(defun library-scan-tell (file sources)
  "Scan SOURCES as `library-scan-sources' does and send the session the steps.
It gets a piece at a time and asks for the next when it wrote that one.
Moves come in small groups, each looked at again just before.
Returns what failed, ((NAME . WHY)...)."
  (pcase-let* ((`((,steps . ,moves) . ,failed) (library-scan-sources file sources))
               (reads (and moves (library-scan--reads-of sources))))
    (cl-flet ((tell (steps) (isolate-send 'parent (cons 'library-steps steps)) (isolate-receive)))
      (cl-loop for piece in (seq-partition steps library-scan--piece) for told from 1 do (tell piece)
               ;; After one the session's next write waits for the disk, so they are few.
               when (= 0 (% told library-scan--pieces)) do (library-scan-checkpoint file))
      (dolist (group (seq-partition moves library-scan--group))
        (tell (mapcar (lambda (move) (library-scan--checked move reads)) group))))
    (when (or steps moves) (library-scan-checkpoint file))
    failed))

(provide 'library-scan)
;;; library-scan.el ends here
