;;; library-store.el --- What is known of what there is to open  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; One table of items: books, films, courses, pages.  An item is what is at
;; one PATH: a file, a folder (its name ends in /), a URL or a name of its
;; own as `info:elisp'.  Sources fill in what exists (library-scan.el, in a
;; worker).  Links hold an item's id.  One that was opened, linked, tagged or
;; added is kept: it has a digest, by which a scan finds it when it moved,
;; and stays when it is gone.  library-query.el says what a search means.
;;
;; Only the session writes the database, a few milliseconds a turn.

;;; Code:

(require 'cl-lib)
(require 'isolate)
(require 'library-query)
(require 'library-scan)
(require 'romacs-rows)
(require 'sqlite)
(defvar documents-extensions)
(defvar romacs-media-extensions)

(defgroup library nil "What there is to open." :group 'files)

(defcustom library-database (locate-user-emacs-file "library.sqlite")
  "The database of items." :type 'file)

(defcustom library-sources nil
  "Where items are found: each (NAME :type TYPE . PLIST).
NAME, not empty, says which items are its own and TYPE, of `library-types',
what they are.  A folder needs only :folder DIR.  With :depth N a folder
that deep is one item with all it holds, and :holders are folders in it
that only hold items.  Anything else has :scan FUNCTION, as
library-scan.el says; it runs in a worker, which autoloads it.  An item two
sources have is the first's.  \\[library-refresh] looks at them.
The items of a source taken from here stay until \\[library-forget-source]."
  :type '(repeat sexp))

(defcustom library-tag-names '(("misc") ("other") ("unsorted") ("new") ("new-folder"))
  "What names of folders stand for as tags: each (NAME . TAG).
NAME is spelled as the folder is or as a tag: \"Old Maps\" or \"old-maps\".
Without a TAG a folder so named gives none.  A search for NAME finds TAG."
  :type '(alist :key-type string :value-type (choice (const :tag "None" nil) string)))

(defcustom library-subjects nil
  "What words of titles say an item is about: each (TAG WORD...).
An item whose title has one of the words has TAG, as if a folder said so.
A WORD is whole, or a phrase of whole words; case and accents don't matter.
Words are letters and digits, so C++ is c.  Without any TAG itself is the word.
\\[library-refresh] brings what changed, but not to an item added with a
source of its own, nor while `library-sources' is empty."
  :type '(alist :key-type string :value-type (repeat string)))

(defvar library-refresh-hook nil "Run once what a scan found is written.")

;;;; The database

(defvar library--connection nil "(FILE . DATABASE), or nil.")

(defun library--counting (name event field value sign)
  "A trigger NAME that at EVENT adds SIGN one to the count of FIELD's VALUE."
  ;; One statement: OR IGNORE here would be what the statement outside says.
  (format "CREATE TRIGGER IF NOT EXISTS %s AFTER %s BEGIN
             INSERT INTO counts VALUES ('%s', ifnull(%s, ''), %s1)
               ON CONFLICT (field, value) DO UPDATE SET n = n + excluded.n; END"
          name event field value sign))

(defconst library--schema
  (append
   ;; With row numbers the small indexes hold those and not the long paths.
   '("CREATE TABLE IF NOT EXISTS items (path TEXT PRIMARY KEY, title TEXT NOT NULL, words TEXT NOT NULL, type TEXT,
        year INTEGER, source TEXT, id TEXT NOT NULL UNIQUE, digest TEXT,
        place TEXT, opened REAL, done REAL)"
     "CREATE TABLE IF NOT EXISTS tags (tag TEXT, path TEXT, found INTEGER NOT NULL, mine INTEGER NOT NULL, PRIMARY KEY (tag, path)) WITHOUT ROWID"
     "CREATE TABLE IF NOT EXISTS parts (id TEXT, part TEXT, done REAL, time REAL, duration REAL, saved REAL, PRIMARY KEY (id, part)) WITHOUT ROWID"
     ;; Not a column of `parts', so that an older Romacs and this one open each other's.
     "CREATE TABLE IF NOT EXISTS begun (id TEXT, part TEXT, at REAL, PRIMARY KEY (id, part)) WITHOUT ROWID"
     "CREATE TABLE IF NOT EXISTS counts (field TEXT, value TEXT, n INTEGER NOT NULL, PRIMARY KEY (field, value)) WITHOUT ROWID"
     "CREATE INDEX IF NOT EXISTS counts_tags ON counts (n DESC, value) WHERE field = 'tag' AND n > 0"
     ;; A search reads this one from end to end, so it has all a row is told by.
     "CREATE INDEX IF NOT EXISTS items_words ON items (words, path, type, year, source)"
     "CREATE INDEX IF NOT EXISTS items_type ON items (type)"
     "CREATE INDEX IF NOT EXISTS items_year ON items (year)"
     "CREATE INDEX IF NOT EXISTS items_source ON items (source)"
     "CREATE INDEX IF NOT EXISTS items_opened ON items (opened) WHERE opened IS NOT NULL"
     "CREATE INDEX IF NOT EXISTS items_done ON items (done) WHERE done IS NOT NULL"
     "CREATE INDEX IF NOT EXISTS items_digest ON items (digest) WHERE digest IS NOT NULL"
     "CREATE INDEX IF NOT EXISTS tags_path ON tags (path)"
     "CREATE TRIGGER IF NOT EXISTS items_go AFTER DELETE ON items BEGIN DELETE FROM tags WHERE path = OLD.path; END"
     "CREATE TRIGGER IF NOT EXISTS items_move AFTER UPDATE OF path ON items WHEN OLD.path <> NEW.path
        BEGIN UPDATE tags SET path = NEW.path WHERE path = OLD.path; END")
   (list (library--counting "tags_more" "INSERT ON tags" "tag" "NEW.tag" "+")
         (library--counting "tags_less" "DELETE ON tags" "tag" "OLD.tag" "-"))
   (cl-loop for field in '("type" "source") for change = (format "UPDATE OF %s ON items WHEN OLD.%s IS NOT NEW.%s" field field field)
            collect (library--counting (concat field "_more") "INSERT ON items" field (concat "NEW." field) "+")
            collect (library--counting (concat field "_less") "DELETE ON items" field (concat "OLD." field) "-")
            collect (library--counting (concat field "_to") change field (concat "NEW." field) "+")
            collect (library--counting (concat field "_from") change field (concat "OLD." field) "-")))
  "What makes the database.
A tag is `found' if a scan gave it, `mine' if the user or an agent did, or both.
Of an item that is kept `digest' says what it is, empty until that is read.
`counts' says how many items have each type, source and tag.
Of an item with files to play `parts' keeps each, and `begun' when the user
last started it: library-parts.el.")

(defun library--database ()
  "The open database."
  (unless (and (equal (car library--connection) library-database) (sqlitep (cdr library--connection)))
    (make-directory (file-name-directory (expand-file-name library-database)) t)
    (let ((database (or (sqlite-open library-database)
                        (error "Cannot open the Library's database %s" (abbreviate-file-name library-database)))))
      ;; No `busy_timeout': who waits for another's lock here is the session.
      (sqlite-pragma database "journal_mode = WAL")
      (sqlite-pragma database "synchronous = NORMAL")
      ;; What a statement might have to undo is else a file of its own on the disk.
      (sqlite-pragma database "temp_store = MEMORY")
      ;; A checkpoint waits for the disk, so a scan's worker makes them
      ;; (`library-scan-checkpoint') and the session only past 400 MB of log.
      ;; Nor is there a `journal_size_limit': the session would cut the log, 50 ms.
      (sqlite-pragma database "wal_autocheckpoint = 100000")
      ;; 16 MiB holds what a search reads of 50,000 items.
      (sqlite-pragma database "cache_size = -16384")
      (with-sqlite-transaction database (dolist (form library--schema) (sqlite-execute database form)))
      (setq library--connection (cons library-database database))))
  (cdr library--connection))

(defun library--available-p ()
  "Whether a catalog is open or exists on disk."
  (or (equal (car library--connection) library-database) (file-exists-p library-database)))

(defun library--select (sql &rest values)
  "The rows SQL finds with VALUES, none while there is no database.
Looking makes none: links are looked up for who never had a Library."
  (when (library--available-p)
    (sqlite-select (library--database) sql values)))

(defun library--do (sql &rest values) "Execute SQL with VALUES." (sqlite-execute (library--database) sql values))

;;;; Scans

(defvar library--scan nil "The scan under way, its worker's job.")
(defvar library--reads (make-hash-table :test #'equal)
  "The last read asked for of each item, by id, (ID . PATH), while it is under way.")

(defun library--extensions ()
  "The extensions of items, as `library-scan-extensions' has them."
  (list (bound-and-true-p documents-extensions) (bound-and-true-p romacs-media-extensions)))

(defun library--folders ()
  "The folders of `library-sources'."
  (delq nil (mapcar (lambda (source) (plist-get (cdr source) :folder)) library-sources)))

(defun library--sources ()
  "`library-sources' with what else a scan of each is told."
  (let ((extensions (library--extensions)) (folders (library--folders)))
    (mapcar (pcase-lambda (`(,name . ,plist))
              `(,name :name ,name :extensions ,extensions :tag-names ,library-tag-names :subjects ,library-subjects :folders ,folders ,@plist))
            library-sources)))

(defconst library--writing
  '("INSERT INTO items (path, title, words, type, year, source, place, id)
       SELECT value ->> 0, value ->> 1, value ->> 2, value ->> 3, value ->> 4, value ->> 5, value ->> 7,
              lower(hex(randomblob(6))) FROM json_each(?) WHERE true
       ON CONFLICT (path) DO UPDATE SET title = excluded.title, words = excluded.words, type = excluded.type,
         year = excluded.year, source = excluded.source, place = ifnull(place, excluded.place)"
    "DELETE FROM tags WHERE mine = 0 AND path IN (SELECT value ->> 0 FROM json_each(?))"
    "UPDATE tags SET found = 0 WHERE path IN (SELECT value ->> 0 FROM json_each(?))"
    "INSERT INTO tags SELECT tag.value, entry.value ->> 0, 1, 0 FROM json_each(?) entry, json_each(entry.value, '$[6]') tag WHERE tag.value IS NOT NULL
       ON CONFLICT (tag, path) DO UPDATE SET found = 1")
  "What makes items what the entries of a batch say, but for what is the user's.
An id is a row's own: what takes the path of one that is no more has another.")

(defun library--write-batch (batch)
  "Make the items at the paths of BATCH, of `library-scan-batch', what it says."
  (dolist (sql library--writing) (library--do sql batch)))

(defun library--write-entry (entry)
  "Make the item at ENTRY's path what ENTRY says."
  (library--write-batch (library-scan-batch (list entry))))

(defun library--write-move (move)
  "Have the item MOVE names, (OLD DIGEST . ENTRY), be at ENTRY's path.
Unless it is no longer what and where it was, an item is there, or another
one is known by the same digest, whether it is gone or not."
  (pcase-let ((`(,old ,digest ,path . ,_) move))
    (library--do "UPDATE items SET path = ?1 WHERE path = ?2 AND digest = ?3
                    AND NOT EXISTS (SELECT 1 FROM items WHERE path = ?1)
                    AND NOT EXISTS (SELECT 1 FROM items WHERE digest = ?3 AND path <> ?2)"
                 path old digest)
    (library--write-entry (cddr move))
    ;; What is being read may be of a file that lay where an item is now.
    (clrhash library--reads)))

(defun library--step (step)
  "Take STEP, of `library-scan--plan'."
  (pcase step
    (`(write . ,batch) (library--write-batch batch))
    (`(gone . ,path) (library--do "DELETE FROM items WHERE path = ? AND digest IS NULL" path))
    (`(move . ,move) (library--write-move move))))

(defun library--write (steps scan)
  "Take STEPS of SCAN for a few milliseconds and the rest in later turns.
Then its worker sends more.  If one fails the scan ends.  What a scan that
ended left to write is not written: the files may have changed since."
  (let ((worker (isolate-future-isolate scan)))
    (when (and (eq scan library--scan) (isolate-live-p worker))
      (condition-case err
          (let ((until (+ (float-time) 0.004)))
            (with-sqlite-transaction (library--database)
              (while (and steps (< (float-time) until)) (library--step (pop steps))))
            (if steps (run-with-timer 0.005 nil #'library--write steps scan)
              (isolate-send worker 'more)))
        ((error quit) (message "Library: %s" (error-message-string err))
         (isolate-kill worker))))))

(defun library--sent (sender message)
  "Write the steps in MESSAGE if SENDER is the scan's worker."
  (when (and library--scan (eq sender (isolate-future-isolate library--scan)) (eq (car-safe message) 'library-steps))
    (run-with-timer 0 nil #'library--write (cdr message) library--scan)))

(defun library--scanned (job)
  "Tell what JOB, a scan whose steps are all written, could not see."
  (setq library--scan nil)
  (condition-case err
      (pcase-dolist (`(,name . ,why) (isolate-await job)) (message "Library: %s: %s" name why))
    ((error quit) (message "Library: %s" (error-message-string err))))
  (isolate-retire (isolate-future-isolate job))
  ;; What could not be read yet may be there now.
  (pcase-dolist (`(,id ,path) (library--select "SELECT id, path FROM items WHERE digest = ''"))
    (unless (gethash id library--reads) (library--identify id path)))
  (run-hooks 'library-refresh-hook))

;;;###autoload
(defun library-refresh ()
  "Look again at what every source has, in a worker."
  (interactive)
  (library--database)
  (if library--scan (message "The Library is being looked at already")
    (add-hook 'isolate-message-functions #'library--sent)
    (setq library--scan (isolate-spawn 'library-scan-tell (expand-file-name library-database) (library--sources)
                                       ;; One of its own: it waits while the session writes.
                                       :isolate (isolate-create :name "Library" :require '(library-scan))))
    (isolate-on-done library--scan #'library--scanned)))

;;;###autoload
(defun library-forget-source (source)
  "Take the items of SOURCE, no longer in `library-sources', out of the Library.
No file is touched.  What you opened, linked, tagged or added stays."
  (interactive
   (list (completing-read "Forget the items of: "
                          (seq-remove (lambda (name) (or (equal name "") (assoc name library-sources)))
                                      (mapcar #'car (library--counts "source")))
                          nil t)))
  (cond ((or (string-empty-p source) (assoc source library-sources))
         (user-error "Not a source taken from `library-sources': %s" source))
        ;; The scan has the sources as they were and would write the items again.
        (library--scan (user-error "The Library is being looked at: try again when it is done")))
  (library--forget source (expand-file-name library-database)))

(defun library--forget (source database)
  "Delete the items of SOURCE in DATABASE nobody used, a few in a turn.
Stop if the session has another database or SOURCE by then, or a scan."
  (let ((more nil))
    (unwind-protect
        (if (or library--scan (assoc source library-sources)
                (not (equal database (expand-file-name library-database))))
            (message "Library: not all of %s is forgotten: its sources changed" source)
          (library--do "DELETE FROM items WHERE path IN (SELECT path FROM items WHERE source = ? AND digest IS NULL LIMIT 200)" source)
          (setq more (library--select "SELECT 1 FROM items WHERE source = ? AND digest IS NULL LIMIT 1" source)))
      (if more (run-with-timer 0.005 nil #'library--forget source database)
        (run-hooks 'library-refresh-hook)))))

(defun library-refreshing-p ()
  "Whether the sources are being looked at now."
  (and library--scan t))

;;;; Items

(defconst library--columns
  '("id" "title" "type" "year" "source" "(SELECT group_concat(tag, ' ') FROM tags WHERE tags.path = items.path)"
    "place" "opened" "done")
  "The columns of a row after its path.")

(defun library-row-item (row)
  "The item ROW of `library-rows' is, as `library-item' returns it."
  (pcase-let ((`(,path ,id ,title ,type ,year ,source ,tags ,place ,opened ,done . ,_) row))
    (list :id id :path path :title title :type (and type (intern type)) :year year :source source
          :tags (and tags (split-string tags " ")) :place (and place (library-scan-swap (read place) library-scan-mark path))
          :opened opened :done done)))

(defun library--items (rest &rest values)
  "The items REST, SQL after the table's name, finds with VALUES."
  (mapcar #'library-row-item
          (apply #'library--select (format "SELECT path, %s FROM items %s" (string-join library--columns ", ") rest) values)))

(defun library--expand-path (path)
  "Expand a leading ~/ in PATH, leaving names, URLs and ids alone."
  (if (string-prefix-p "~/" path) (expand-file-name path "/") path))

(defun library--lookup (select sql key)
  "SELECT by SQL what is at KEY, or else with its home spelled the other way.
A folder ends in / and a file does not: one is never taken for the other."
  (or (funcall select sql key)
      (and (string-prefix-p "~/" key) (funcall select sql (library--expand-path key)))
      (and-let* (((string-prefix-p "/" key)) (home (expand-file-name "~/" "/"))
                 ((string-prefix-p home key)))
        (funcall select sql (concat "~/" (substring key (length home)))))))

(defun library-item (id-or-path)
  "The item with the id or at the path ID-OR-PATH, a plist, or nil.
It has :id, :path, :title, :type, a symbol or nil, :year, :source, :tags,
:place, where it was left, a bookmark record's alist, and :opened and
:done, times or nil.  To hold its :id anywhere, ask `library-id' for it."
  (car (library--lookup #'library--items "WHERE id = ?1 OR path = ?1" id-or-path)))

(defun library--check-folder (path)
  "If PATH lacks a known folder's final /, report the folder name."
  (when-let* (((file-name-absolute-p path)) ((not (directory-name-p path)))
              (folder (library-item (file-name-as-directory path))))
    (user-error "The Library has no item %s. Use %s for the folder" path (plist-get folder :path))))

(defun library--missing (key)
  "Report that KEY names no item."
  (library--check-folder key)
  (user-error "The Library has no item %s%s" key
              (if (file-name-absolute-p key) ". Use add first" "")))

(defun library--item-or-lose (id-or-path)
  "`library-item' of ID-OR-PATH, which must be one."
  (or (library-item id-or-path) (library--missing id-or-path)))

(defun library-continue (limit)
  "The LIMIT items opened last, the last first, but for those done."
  (library--items "WHERE opened IS NOT NULL AND done IS NULL ORDER BY opened DESC LIMIT ?" limit))

;;;; Searches

(defun library--counts (field &optional limit)
  "How many items have each value of FIELD: ((VALUE N)...), the most first.
With LIMIT, no more than that."
  ;; Tags may be many, and have an index in this order.
  (library--select (format "SELECT value, n FROM counts %s WHERE field = '%s' AND n > 0 ORDER BY n DESC, value LIMIT ?"
                           (if (equal field "tag") "INDEXED BY counts_tags" "") field)
                   (or limit -1)))

(defun library--tags-named (name whole)
  "The tags there are that NAME stands for, as `library--known' has it."
  (cl-flet ((tags (condition &rest values)
              (mapcar #'car (apply #'library--select (concat "SELECT value FROM counts WHERE field = 'tag' AND n > 0 AND " condition " LIMIT 1") values))))
    (or (tags "value = ?" name)
        (and-let* ((tag (cdr (seq-find (lambda (entry) (equal name (library-query-tag (car entry)))) library-tag-names)))) (tags "value = ?" (library-query-tag tag)))
        (and (not whole) (tags "value >= ?1 AND value < ?1 || char(1114111)" name) (list (cons 'begins name))))))

(defun library--known (field name whole)
  "The names of FIELD that NAME, a WHOLE one or not, stands for now."
  (if (equal field "tag") (library--tags-named name whole)
    (library-query-named name (mapcar (pcase-lambda (`(,source ,_)) (list source (library-query-fold source))) (library--counts "source"))
                         whole)))

(defun library-query (text)
  "What the search TEXT says of the items there are, a plist.
As `library-query-parse' has it, a tag or source nothing has being unknown."
  (library-query-parse text #'library--known))

(defconst library--few 1000 "The most items looked at one by one rather than in order.")
(defconst library--stretch 2000 "The items in order looked at, at once, for those a search finds.")
(defconst library--budget 0.016
  "The seconds one page of a search is looked for, if no key waits.
In 25,000 items, words that few titles have are found in one page then;
with half of it their rows come a frame later.")

(defun library--driver (query)
  "The part of QUERY that finds the fewest items, if few: (SQL . VALUES)."
  (let ((best nil) (least (1+ library--few)))
    (pcase-dolist (`(,sql . ,values) (library-query-drivers query) best)
      (let ((n (caar (sqlite-select (library--database) (format "SELECT count(*) FROM (%s LIMIT %d)" sql least) values))))
        (when (< n least) (setq least n best (cons sql values)))))))

(defun library--rows-of (from where args)
  "A source of the rows of FROM that meet WHERE with ARGS, by title."
  (romacs-rows-sql (library--database) :from from :columns library--columns :id "path" :order '(("words" . asc))
                   :where where :args args))

(defun library--and (&rest conditions)
  "CONDITIONS, each (SQL . VALUES), all of them, as one."
  (let ((conditions (seq-filter #'car conditions)))
    (cons (and conditions (mapconcat #'car conditions " AND ")) (apply #'append (mapcar #'cdr conditions)))))

(defun library--stretch-end (key backward)
  "The KEY as many rows from KEY as are looked at, at once, or nil at the end."
  (car (apply #'library--select
              (format "SELECT words, path FROM items INDEXED BY items_words %s ORDER BY words %s, path %s LIMIT 1 OFFSET %d"
                      (if key (format "WHERE (words, path) %s (?, ?)" (if backward "<" ">")) "")
                      (if backward "DESC" "ASC") (if backward "DESC" "ASC") (1- library--stretch))
              key)))

(defun library--stretch-page (condition anchor n)
  "The page of up to N items that meet CONDITION in the stretch at ANCHOR.
Of no row, it is still known where it began, for the rows before that."
  (let* ((backward (or (eq anchor 'last) (eq (car-safe anchor) 'before)))
         (end (library--stretch-end (and (consp anchor) (cddr anchor)) backward))
         (all (library--and condition (and end (cons (format "(words, path) %s (?, ?)" (if backward ">=" "<=")) end))))
         (page (romacs-rows-ask (library--rows-of "items INDEXED BY items_words" (car all) (cdr all)) nil anchor n #'ignore))
         (start (if backward :last :first)))
    (when (and (consp anchor) (null (plist-get page start))) (setq page (plist-put page start (cddr anchor))))
    ;; What is past the stretch is still to see.
    (cond ((or (null end) (plist-get page (if backward :less :more))) page)
          (backward (plist-put (plist-put page :less t) :first end))
          (t (plist-put (plist-put page :more t) :last end)))))

(defun library--joined (one next backward)
  "The pages ONE and NEXT, which is past it, as one."
  (if (null one) next
    (pcase-let ((`(,first . ,last) (if backward (cons next one) (cons one next))))
      (list :rows (append (plist-get first :rows) (plist-get last :rows))
            :first (plist-get first :first) :last (plist-get last :last)
            :less (plist-get first :less) :more (plist-get last :more)
            :stamp (if (equal (plist-get one :stamp) (plist-get next :stamp)) (plist-get one :stamp) 'changed)))))

(defun library--looked-for (condition anchor n)
  "The page of up to N items meeting CONDITION from ANCHOR.
They are looked for a stretch at a time, for `library--budget' seconds or
until a key waits."
  (let ((backward (or (eq anchor 'last) (eq (car-safe anchor) 'before))) (until (+ (float-time) library--budget)) (page nil))
    (while (let ((next (library--stretch-page condition anchor n)))
             (setq page (library--joined page next backward) n (- n (length (plist-get next :rows)))
                   anchor (if backward `(before nil . ,(plist-get next :first)) `(after nil . ,(plist-get next :last))))
             (and (plist-get next (if backward :less :more)) (> n 0)
                  (< (float-time) until) (not (input-pending-p)))))
    page))

(defun library-rows (query)
  "The items QUERY finds, a source as romacs-rows.el says, by title.
A row's first element is its path; `library-row-item' reads it.  No page
looks at more than a stretch of the items: one may have few rows or none
and more to come.  QUERY is `library-query''s."
  (let* ((where (library-query-where query)) (driver (library--driver query)))
    (cond ((null (car where)) (library--rows-of "items INDEXED BY items_words" nil nil))
          (driver (let ((all (library--and (cons (format "path IN (%s)" (car driver)) (cdr driver)) where)))
                    (library--rows-of "items INDEXED BY sqlite_autoindex_items_1" (car all) (cdr all))))
          (t (let ((plain (library--rows-of "items INDEXED BY items_words" (car where) (cdr where))))
               (romacs-rows-source (lambda (_view anchor n _land) (library--looked-for where anchor n))
                                   :filters t :key (romacs-rows-source-key plain)
                                   :nth (romacs-rows-source-nth plain) :current (romacs-rows-source-current plain)))))))

(defun library-row-key (query id)
  "The key of the item ID's row among those `library-rows' has of QUERY, or
nil when QUERY does not find it."
  (pcase-let ((`(,where . ,values) (library--and (list "id = ?" id) (library-query-where query))))
    (car (apply #'library--select (concat "SELECT words, path FROM items WHERE " where) values))))

(defun library-count-stored (query)
  "How many items QUERY finds if that is counted already, else nil.
It is of everything and of one type, tag or source.  No item is looked at."
  (pcase (plist-get query :terms)
    ('nil (or (caar (library--select "SELECT sum(n) FROM counts WHERE field = 'type'")) 0))
    (`(,(map :field :not (:values `(,value))))
     (when-let* ((name (cdr (assoc field '(("type" . "type") ("tag" . "tag") ("in" . "source"))))) ((not not)) ((atom value)))
       (or (caar (library--select "SELECT n FROM counts WHERE field = ? AND value = ?" name (format "%s" value))) 0)))))

(defun library-count-values (field)
  "How many values of FIELD, `type', `source' or `tag', there are."
  (or (caar (library--select "SELECT count(*) FROM counts WHERE field = ? AND n > 0 AND value <> ''" (symbol-name field))) 0))

(defun library-count-tagged (tags)
  "How many items have each of TAGS, as `library-count-by' has it: of those that
some have, in no order."
  (when tags
    (mapcar (pcase-lambda (`(,tag ,n)) (cons tag n))
            (apply #'library--select (format "SELECT value, n FROM counts WHERE field = 'tag' AND n > 0 AND value IN (%s)"
                                             (string-join (mapcar (lambda (_) "?") tags) ", "))
                   tags))))

(defun library-count-by (field &optional query limit)
  "How many items there are by FIELD, `type', `source' or `tag'.
With LIMIT no more values than that are told of.
Returns ((VALUE . COUNT)...), the most first, a type being a symbol; those
without one count as nil.  Of the items QUERY finds alone it looks at each
of them, which is too much to do at every key."
  (let* ((name (symbol-name field)) (where (and query (library-query-where query)))
         (counts (if (null (car where)) (library--counts name limit)
                   (apply #'library--select
                          (format (if (eq field 'tag) "SELECT tag, count(*) FROM items JOIN tags USING (path) WHERE %s GROUP BY 1 ORDER BY 2 DESC, 1 LIMIT ?"
                                    (format "SELECT ifnull(%s, ''), count(*) FROM items WHERE %%s GROUP BY 1 ORDER BY 2 DESC, 1 LIMIT ?" name))
                                  (car where))
                          (append (cdr where) (list (or limit -1)))))))
    (mapcar (pcase-lambda (`(,value ,n)) (cons (unless (equal value "") (if (eq field 'type) (intern value) value)) n)) counts)))

(defun library--states ()
  "How many items are in each state a search may name: ((STATE N ICON)...)."
  (pcase-let ((`((,reading ,done)) (library--select "SELECT (SELECT count(*) FROM items WHERE opened IS NOT NULL AND done IS NULL),
                                                            (SELECT count(*) FROM items WHERE done IS NOT NULL)"))
              (`((,all)) (library--select "SELECT ifnull(sum(n), 0) FROM counts WHERE field = 'type'")))
    `(("reading" ,(or reading 0) clock) ("done" ,(or done 0) check) ("new" ,(- (or all 0) (or reading 0) (or done 0)) library))))

(defun library--tags-with (typed)
  "The tags with TYPED in them, up to 200, those it begins first: ((TAG N)...)."
  ;; From the most used on, so what many tags have is found at once.
  (cl-flet ((tags (at limit)
              (library--select (format "SELECT value, n FROM counts INDEXED BY counts_tags WHERE field = 'tag' AND n > 0
                                          AND instr(value, ?) %s ORDER BY n DESC, value LIMIT %d" at limit) typed)))
    (let ((first (tags "= 1" 200)))
      (nconc first (and (< (length first) 200) (tags "> 1" (- 200 (length first))))))))

(defun library--candidates (field typed)
  "The values of FIELD, TYPED in them, as `library-query-candidates' takes them."
  (pcase field
    ("type" (cl-loop for (type . n) in (library-count-by 'type) when type
                     collect (list (library-query-type-names type) (symbol-name type) n (library-type-get type :icon))))
    ("tag" (mapcar (pcase-lambda (`(,tag ,n)) (list (list tag) tag n 'tag)) (library--tags-with typed)))
    ("in" (cl-loop for (source n) in (library--counts "source") unless (equal source "")
                   collect (list (list (library-query-fold source)) source n
                                 (library-type-get (plist-get (cdr (assoc source library-sources)) :type) :icon))))
    ("is" (cl-loop for state in (sort (library--states) :key #'cadr :reverse t) collect (cons (list (car state)) state)))))

(defun library-query-complete (text pos)
  "What may stand at POS in the search TEXT: (BEG END CANDIDATES), or nil.
A candidate, (VALUE COUNT ICON), replaces BEG to END.  Those most used are
first.  A field's name, as \"tag:\", has no count or icon."
  (library-query-candidates text pos #'library--candidates))

;;;; What the user says of an item

(defun library-id (path)
  "The id of the item at PATH, which is kept from now on.
Kept, it is found again when it moves, and its id with it."
  (library--kept path (library--lookup #'library--select "SELECT id, path, digest FROM items WHERE path = ?" path)))

(defun library--kept (asked rows)
  "The id of the item in ROWS, ((ID PATH DIGEST)), kept from now on.
ASKED is what it was looked for by."
  (pcase rows
    ('nil (library--missing asked))
    (`((,id ,path ,digest) . ,_)
     (unless digest (library--do "UPDATE items SET digest = '' WHERE id = ? AND digest IS NULL" id))
     ;; What could not be read is tried again.
     (when (and (member digest '(nil "")) (not (gethash id library--reads))) (library--identify id path))
     id)))

(defun library--id (id-or-path)
  "The id of the item with the id or at the path ID-OR-PATH, now kept."
  (library--kept id-or-path (library--lookup #'library--select "SELECT id, path, digest FROM items WHERE id = ?1 OR path = ?1" id-or-path)))

(defun library-check-path (path)
  "Return PATH or refuse a blank Library address."
  (when (string-blank-p path) (user-error "Give a path, a URL or a name"))
  path)

(defun library-add (path title &rest plist)
  "Make PATH, a file, folder (ending in /), URL or name, an item; its id.
PLIST may have :type, :year, :author, :tags, kept as the user's own, :source
and :place, a bookmark record's alist to begin at.  An item that is there
gains the :tags alone.  Expand ~/ and use the spelling of a known type."
  (unless (library-item (library-check-path path))
    (library--check-folder path)
    (setq path (library--expand-path path))
    (let* ((type (plist-get plist :type))
           (known (and type (car (assoc-string type library-types t))))
           (entry (library-scan-entry (append (list path title :tags nil :type (or known type)) plist)
                                      (list (plist-get plist :source) :subjects library-subjects))))
      (with-sqlite-transaction (library--database) (library--write-entry entry))))
  (let ((tags (plist-get plist :tags)))
    (if tags (library-tag path tags nil) (library-id path))))

(defun library-own-tags (id)
  "The tags of the item ID that are the user's own, not its folder's alone."
  (mapcar #'car (library--select "SELECT tag FROM tags JOIN items USING (path) WHERE id = ? AND mine = 1 ORDER BY tag" id)))

(defun library-tag (id add remove)
  "Give the item ID the tags ADD, the user's own, and take off those in REMOVE.
Its own tags follow it wherever it moves.  Giving one up leaves any
folder tag of the same name.  ID may be a path.  Return the item's id."
  ;; By its id: another Romacs may move it, and have another item where it was.
  (let ((id (plist-get (library--item-or-lose id) :id)) (remove (library-scan-tags remove)))
    (when-let* ((remove)
                (found (library--select "SELECT tag FROM tags JOIN items USING (path)
                                         WHERE id = ? AND found = 1 AND mine = 0" id))
                (kept (seq-intersection remove (mapcar #'car found))))
      (user-error "%s comes from the item's folder" (string-join kept ", ")))
    ;; A transaction that begins with a read cannot write once another Romacs has.
    (with-sqlite-transaction (library--database)
      (dolist (tag (library-scan-tags add))
        (library--do "INSERT INTO tags SELECT ?1, path, 0, 1 FROM items WHERE id = ?2 ON CONFLICT (tag, path) DO UPDATE SET mine = 1" tag id))
      (dolist (tag remove)
        (library--do "DELETE FROM tags WHERE tag = ?1 AND path = (SELECT path FROM items WHERE id = ?2) AND found = 0" tag id)
        (library--do "UPDATE tags SET mine = 0 WHERE tag = ?1 AND path = (SELECT path FROM items WHERE id = ?2)" tag id)))
    (library--id id)))

(defun library-done (id &optional undo)
  "Have the item ID be done, or with UNDO not; its place stays."
  (library--do "UPDATE items SET done = ? WHERE id = ?" (unless undo (float-time)) (library--id id)))

;;;; What is there

(defvar library--unread nil "What a worker is still to read, of `library--reads'.")
(defvar library--reading nil "The worker's job that reads some now, or nil.")

(defun library--read (id path)
  "Note that what is at PATH, where the item ID is, is read now.
It is (ID PATH DIGEST), the last as it is before."
  (puthash id (list id path (caar (library--select "SELECT ifnull(digest, '') FROM items WHERE id = ?" id))) library--reads))

(defun library--read-holds-p (read)
  "Whether READ, of `library--read', is its item's last and nothing moved since."
  (eq read (gethash (car read) library--reads)))

(defun library--identified (read digest)
  "Note that what READ, of `library--read', found is DIGEST, nil if it failed.
One that does not hold tells of another file, and one that another Romacs
read meanwhile stays as that found it."
  (when (library--read-holds-p read)
    (remhash (car read) library--reads)
    (when digest (apply #'library--do "UPDATE items SET digest = ? WHERE id = ? AND path = ? AND ifnull(digest, '') = ?" digest read))))

(defun library--identify (id path)
  "Have a worker learn what is at PATH, so that the item ID is known if it moves."
  (when (file-name-absolute-p path)
    (push (library--read id path) library--unread)
    (library--read-next)))

(defun library--read-next ()
  "Have one worker read all that wait, unless one does."
  (when (and library--unread (not library--reading))
    (let ((reads library--unread))
      (setq library--reading (isolate-spawn 'library-scan-identify-all (mapcar #'cadr reads) (library--extensions) (library--folders) :require '(library-scan))
            library--unread nil)
      (isolate-on-done library--reading (lambda (job) (library--read-done job reads))))))

(defun library--read-done (job reads)
  "Note what JOB found of READS, and read what waits."
  (let ((digests (make-hash-table :test #'equal)))
    (pcase-dolist (`(,path . ,digest) (with-demoted-errors "Library: %S" (isolate-await job))) (puthash path digest digests))
    (library--note-reads reads digests)))

(defun library--note-reads (reads digests)
  "Note what DIGESTS, by path, say of READS: some now, the rest in later turns."
  (let ((until (+ (float-time) 0.004)) (all reads))
    (condition-case err
        (with-sqlite-transaction (library--database)
          (while (progn (let ((read (pop reads))) (library--identified read (gethash (cadr read) digests)))
                        (and reads (< (float-time) until)))))
      ;; Those not written are read again after a scan.
      ((error quit)
       (message "Library: %s" (error-message-string err))
       (dolist (read all) (when (library--read-holds-p read) (remhash (car read) library--reads)))
       (setq reads nil))))
  (if reads (run-with-timer 0.005 nil #'library--note-reads reads digests)
    (setq library--reading nil)
    (library--read-next)))

(provide 'library-store)
;;; library-store.el ends here
