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
          (and type (symbol-name type)) (plist-get more :year) (unless (equal (car source) "") (car source))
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
                  (digest (ignore-errors (library-scan-identify (car entry) extensions)))
                  ((gethash digest olds)))
        (push entry (gethash digest news))))
    (cl-loop for digest being the hash-keys of news using (hash-values entries)
             unless (cdr entries) collect (cons (gethash digest olds) (cons digest (car entries))))))

(defun library-scan--checked (move extensions)
  "The step for MOVE, (OLD DIGEST . ENTRY), as the files are now.
It is a write of ENTRY alone if they changed since the plan."
  ;; Only a file replaced between this and the commit of its group is missed,
  ;; the time to look at the others of the group and to write them.  Nothing
  ;; but a lock on it could tell; to the Library it is then the same item,
  ;; replaced in place.
  (pcase-let ((`(,old ,digest . ,entry) move))
    (if (and (not (file-exists-p old))
             (equal digest (ignore-errors (library-scan-identify (car entry) extensions))))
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

(defun library-scan--plan (entries known failed names extensions)
  "What makes KNOWN, of `library-scan--known', what ENTRIES say: (STEPS . MOVES).
ENTRIES, by path, are of all sources at once, but for those FAILED tell
nothing of.  NAMES are all the sources'.  Each step is (KIND . ARGUMENT):
\(write . BATCH) or (gone . PATH) for an item nobody used.  MOVES, of
`library-scan--moves', are of those kept and come after.
An item is gone if its source was seen and no source has its path."
  (let ((new nil) (changed nil) (dropped nil) (gone nil) (moved (make-hash-table :test #'equal)))
    (maphash (lambda (path entry)
               (let ((item (gethash path known)))
                 (cond ((null item) (push entry new))
                       ((not (equal (take 6 item) (take 6 (cdr entry)))) (push entry changed)))))
             entries)
    (maphash (lambda (path item)
               (pcase-let ((`(,source ,_ ,digest) (nthcdr 4 item)))
                 (unless (or (null source) (assoc source failed) (gethash path entries))
                   (cond ((null digest) (push path dropped))
                         ((and (member source names) (not (equal digest ""))) (push (cons path digest) gone))))))
             known)
    (let ((moves (library-scan--moves gone new extensions)))
      (dolist (move moves) (puthash (caddr move) t moved))
      (cons (nconc (mapcar (lambda (batch) (cons 'write batch))
                           (library-scan--batches (nconc changed (seq-remove (lambda (entry) (gethash (car entry) moved)) new))))
                   (mapcar (lambda (path) (cons 'gone path)) dropped))
            moves))))

(defun library-scan--entries (sources)
  "What SOURCES have and why some failed: (ENTRIES . ((NAME . WHY)...)).
ENTRIES are by path.  What two sources have is the first's."
  (let ((entries (make-hash-table :test #'equal)) (failed nil))
    (dolist (source sources)
      (condition-case err
          (dolist (row (if (member (car source) '(nil "")) (error "A source needs a name")
                         (funcall (or (plist-get (cdr source) :scan) #'library-scan-folder) (cdr source))))
            ;; A name with bytes that are no text cannot be written, or found.
            (unless (or (gethash (car row) entries) (string-match-p "[\x3fff80-\x3fffff]" (car row)))
              (puthash (car row) (library-scan-entry row source) entries)))
        (error (push (cons (car source) (error-message-string err)) failed))))
    (cons entries (nreverse failed))))

(defun library-scan-sources (file sources)
  "Scan SOURCES and compare what they have with the database FILE.
Returns ((STEPS . MOVES) . FAILED), as `library-scan--plan' and
`library-scan--entries' have them."
  (pcase-let* ((extensions (and sources (library-scan-extensions (plist-get (cdar sources) :extensions))))
               (`(,entries . ,failed)
                (library-scan--entries (mapcar (pcase-lambda (`(,name . ,plist)) `(,name :extensions ,extensions ,@plist)) sources)))
               (database (sqlite-open file t)))
    (unwind-protect
        (cons (library-scan--plan entries (library-scan--known database) failed (mapcar #'car sources) extensions) failed)
      (sqlite-close database))))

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
               (extensions (and moves (library-scan-extensions (plist-get (cdar sources) :extensions)))))
    (cl-flet ((tell (steps) (isolate-send 'parent (cons 'library-steps steps)) (isolate-receive)))
      (cl-loop for piece in (seq-partition steps library-scan--piece) for told from 1 do (tell piece)
               ;; After one the session's next write waits for the disk, so they are few.
               when (= 0 (% told library-scan--pieces)) do (library-scan-checkpoint file))
      (dolist (group (seq-partition moves library-scan--group))
        (tell (mapcar (lambda (move) (library-scan--checked move extensions)) group))))
    (when (or steps moves) (library-scan-checkpoint file))
    failed))

(provide 'library-scan)
;;; library-scan.el ends here
