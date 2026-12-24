;;; library.el --- What there is to open, and where it was left  -*- lexical-binding: t; -*-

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
;; A place is a bookmark record.  What a buffer shows is asked with its
;; `bookmark-make-record-function' and shown again by the record's handler,
;; so a viewer that can be bookmarked resumes, and knows nothing of this.
;; In a record kept here, what begins with the item's path has a mark in
;; place of it (`library-scan-mark'), so an item that moved resumes.
;;
;; Only the session writes the database, a few milliseconds a turn, and it
;; reads no disk an item is on before a worker has.

;;; Code:

(require 'cl-lib)
(require 'bookmark)
(require 'isolate)
(require 'library-query)
(require 'library-scan)
(require 'romacs-rows)
(require 'sqlite)
(require 'url-util)
(declare-function org-link-set-parameters "ol" (type &rest parameters))
(declare-function org-link-make-string "ol" (link &optional description))
(declare-function org-export-data "ox" (data info))
(defvar documents-extensions)
(defvar romacs-media-extensions)

(defgroup library nil "What there is to open." :group 'files)

(defcustom library-database (locate-user-emacs-file "library.sqlite")
  "The database of items." :type 'file)

(defcustom library-sources nil
  "Where items are found: each (NAME :type TYPE . PLIST).
NAME says which items are its own and TYPE, of `library-types', what they
are.  A folder needs only :folder DIR.  With :depth N a folder that deep is
one item with all it holds, and :holders are folders in it that only hold
items.  Anything else has :scan FUNCTION, as library-scan.el says; it runs
in a worker, which autoloads it.  An item two sources have is the first's.
\\[library-refresh] looks at them."
  :type '(repeat sexp))

(defcustom library-tag-names '(("misc") ("other") ("unsorted") ("new") ("new-folder"))
  "What names of folders stand for as tags: each (NAME . TAG).
Without a TAG a folder so named gives none.  A search for NAME finds TAG."
  :type '(alist :key-type string :value-type (choice (const :tag "None" nil) string)))

(defcustom library-save-interval 30
  "Seconds between saves of the places of items being read."
  :type 'natnum)

(defcustom library-keep-visits t
  "Whether a document or a recording is an item once it is opened anywhere.
It is then listed and goes on where it was left.  Batch runs keep none."
  :type 'boolean)

(defvar library-refresh-hook nil "Run once what a scan found is written.")

;;;; The database

(defvar library--connection nil "(FILE . DATABASE), or nil.")

(defun library--counting (name event field value sign)
  "A trigger NAME that at EVENT adds SIGN one to the count of FIELD's VALUE."
  (format "CREATE TRIGGER IF NOT EXISTS %s AFTER %s BEGIN
             INSERT OR IGNORE INTO counts VALUES ('%s', ifnull(%s, ''), 0);
             UPDATE counts SET n = n %s 1 WHERE field = '%s' AND value = ifnull(%s, ''); END"
          name event field value sign field value))

(defconst library--schema
  (append
   ;; With row numbers the small indexes hold those and not the long paths.
   '("CREATE TABLE IF NOT EXISTS items (path TEXT PRIMARY KEY, title TEXT NOT NULL, words TEXT NOT NULL, type TEXT,
        year INTEGER, source TEXT, id TEXT NOT NULL UNIQUE, digest TEXT, place TEXT, opened REAL, done REAL)"
     "CREATE TABLE IF NOT EXISTS tags (tag TEXT, path TEXT, mine INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (tag, path)) WITHOUT ROWID"
     "CREATE TABLE IF NOT EXISTS counts (field TEXT, value TEXT, n INTEGER NOT NULL, PRIMARY KEY (field, value)) WITHOUT ROWID"
     ;; A search reads this one from end to end, so it has all a row is told by.
     "CREATE INDEX IF NOT EXISTS items_words ON items (words, path, type, year, source)"
     "CREATE INDEX IF NOT EXISTS items_type ON items (type)"
     "CREATE INDEX IF NOT EXISTS items_year ON items (year)"
     "CREATE INDEX IF NOT EXISTS items_source ON items (source)"
     "CREATE INDEX IF NOT EXISTS items_opened ON items (opened) WHERE opened IS NOT NULL"
     "CREATE INDEX IF NOT EXISTS items_done ON items (done) WHERE done IS NOT NULL"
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
Of `tags', what is `mine' the user or an agent wrote and no scan touches.
`counts' says how many items have each type, source and tag.")

(defun library--database ()
  "The open database."
  (unless (and (equal (car library--connection) library-database) (sqlitep (cdr library--connection)))
    (make-directory (file-name-directory (expand-file-name library-database)) t)
    (let ((database (sqlite-open library-database)))
      (sqlite-pragma database "journal_mode = WAL")
      (sqlite-pragma database "synchronous = NORMAL")
      ;; What a statement might have to undo is else a file of its own on the disk.
      (sqlite-pragma database "temp_store = MEMORY")
      ;; A checkpoint waits for the disk, so a scan's worker makes them
      ;; (`library-scan-checkpoint') and the session only past 400 MB of log.
      (sqlite-pragma database "wal_autocheckpoint = 100000")
      (sqlite-pragma database "journal_size_limit = 33554432")
      ;; 16 MiB holds what a search reads of 50,000 items.
      (sqlite-pragma database "cache_size = -16384")
      (with-sqlite-transaction database (dolist (form library--schema) (sqlite-execute database form)))
      (setq library--connection (cons library-database database))))
  (cdr library--connection))

(defun library--select (sql &rest values)
  "The rows SQL finds with VALUES, none while there is no database.
Looking makes none: links are looked up for who never had a Library."
  (when (or (equal (car library--connection) library-database) (file-exists-p library-database))
    (sqlite-select (library--database) sql values)))

(defun library--do (sql &rest values) "Execute SQL with VALUES." (sqlite-execute (library--database) sql values))

;;;; Scans

(defvar library--scan nil "The scan under way, its worker's job.")

(defun library--extensions ()
  "The extensions of files that can be items, as `library-scan-extensions' has them."
  (list (bound-and-true-p documents-extensions) (bound-and-true-p romacs-media-extensions)))

(defun library--sources ()
  "`library-sources' with what else a scan of each is told."
  (let ((extensions (library--extensions)))
    (mapcar (pcase-lambda (`(,name . ,plist))
              `(,name :name ,name :extensions ,extensions :tag-names ,library-tag-names ,@plist))
            library-sources)))

(defconst library--writing
  '("INSERT INTO items (path, title, words, type, year, source, place, id)
       SELECT value ->> 0, value ->> 1, value ->> 2, value ->> 3, value ->> 4, value ->> 5, value ->> 7,
              lower(hex(randomblob(6))) FROM json_each(?) WHERE true
       ON CONFLICT (path) DO UPDATE SET title = excluded.title, words = excluded.words, type = excluded.type,
         year = excluded.year, source = excluded.source, place = ifnull(place, excluded.place)"
    "DELETE FROM tags WHERE mine = 0 AND path IN (SELECT value ->> 0 FROM json_each(?))"
    "INSERT OR IGNORE INTO tags SELECT tag.value, entry.value ->> 0, 0 FROM json_each(?) entry, json_each(entry.value, '$[6]') tag")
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
One made there meanwhile that is kept has the path."
  (pcase-let ((`(,old ,digest ,path . ,_) move))
    (library--do "DELETE FROM items WHERE path = ? AND digest IS NULL" path)
    (library--do "UPDATE OR IGNORE items SET path = ? WHERE path = ? AND digest = ?" path old digest)
    (library--write-entry (cddr move))))

(defun library--step (step)
  "Take STEP, of `library-scan--compare'."
  (pcase step
    (`(write . ,batch) (library--write-batch batch))
    (`(move . ,move) (library--write-move move))
    ;; One that is kept stays, to be found again.
    (`(gone . ,path) (library--do "DELETE FROM items WHERE path = ? AND digest IS NULL" path))))

(defun library--write (steps worker)
  "Take STEPS for a few milliseconds and the rest in later turns.
Then WORKER, which found them, sends more.  If one fails the scan ends."
  (condition-case err
      (let ((until (+ (float-time) 0.004)))
        (with-sqlite-transaction (library--database)
          (while (and steps (< (float-time) until)) (library--step (pop steps))))
        (cond (steps (run-with-timer 0.005 nil #'library--write steps worker))
              ((isolate-live-p worker) (isolate-send worker 'more))))
    (error (message "Library: %s" (error-message-string err))
           (isolate-kill worker))))

(defun library--sent (sender message)
  "Write the steps in MESSAGE if SENDER is the scan's worker."
  (when (and library--scan (eq sender (isolate-future-isolate library--scan)) (eq (car-safe message) 'library-steps))
    (run-with-timer 0 nil #'library--write (cdr message) sender)))

(defun library--scanned (job)
  "Tell what JOB, a scan whose steps are all written, could not see."
  (setq library--scan nil)
  (condition-case err
      (pcase-dolist (`(,name . ,why) (isolate-await job)) (message "Library: %s: %s" name why))
    ((error quit) (message "Library: %s" (error-message-string err))))
  (isolate-retire (isolate-future-isolate job))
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

(defun library-item (id-or-path)
  "The item with the id or at the path ID-OR-PATH, a plist, or nil.
It has :id, :path, :title, :type, a symbol or nil, :year, :source, :tags,
:place, where it was left, a bookmark record's alist, and :opened and
:done, times or nil.  To hold its :id anywhere, ask `library-id' for it."
  (car (library--items "WHERE id = ? OR path = ?" id-or-path id-or-path)))

(defun library--item-or-lose (id-or-path)
  "`library-item' of ID-OR-PATH, which must be one."
  (or (library-item id-or-path) (user-error "The Library has no item %s" id-or-path)))

(defun library-continue (limit)
  "The LIMIT items opened last, the last first, but for those done."
  (library--items "WHERE opened IS NOT NULL AND done IS NULL ORDER BY opened DESC LIMIT ?" limit))

;;;; Searches

(defun library--counts (field)
  "How many items have each value of FIELD: ((VALUE N)...), the most first."
  (library--select "SELECT value, n FROM counts WHERE field = ? AND n > 0 ORDER BY n DESC, value" field))

(defun library--tags-named (name whole)
  "The tags there are that NAME stands for, as `library--known' has it."
  (cl-flet ((tags (condition &rest values)
              (mapcar #'car (apply #'library--select (concat "SELECT value FROM counts WHERE field = 'tag' AND n > 0 AND " condition) values))))
    (or (tags "value = ?" name)
        (and-let* ((tag (cdr (assoc name library-tag-names)))) (tags "value = ?" (library-query-tag tag)))
        (unless whole (tags "value >= ?1 AND value < ?1 || char(1114111)" name)))))

(defun library--known (field name whole)
  "The names of FIELD, \"tag\" or \"in\", that NAME stands for now.
FIELD, NAME and WHOLE are as `library-query-parse' says."
  (if (equal field "tag") (library--tags-named name whole)
    (library-query-named name (mapcar (pcase-lambda (`(,source ,_)) (list source (library-query-fold source))) (library--counts "source"))
                         whole)))

(defun library-query (text)
  "What the search TEXT says of the items there are.
It is `library-query-parse' of TEXT, a tag or source half typed standing
for those it begins and one nothing has being unknown."
  (library-query-parse text #'library--known))

(defconst library--few 1000 "The most items looked at one by one rather than in order.")
(defconst library--stretch 2000 "The items in order looked at, at once, for those a search finds.")
(defconst library--budget 0.002 "The seconds one page of a search is looked for.")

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
  (car (sqlite-select (library--database)
                      (format "SELECT words, path FROM items INDEXED BY items_words %s ORDER BY words %s, path %s LIMIT 1 OFFSET %d"
                              (if key (format "WHERE (words, path) %s (?, ?)" (if backward "<" ">")) "")
                              (if backward "DESC" "ASC") (if backward "DESC" "ASC") (1- library--stretch))
                      key)))

(defun library--stretch-page (condition anchor n)
  "The page of up to N items that meet CONDITION in the stretch at ANCHOR."
  (let* ((backward (or (eq anchor 'last) (eq (car-safe anchor) 'before)))
         (end (library--stretch-end (and (consp anchor) (cddr anchor)) backward))
         (all (library--and condition (and end (cons (format "(words, path) %s (?, ?)" (if backward ">=" "<=")) end))))
         (page (romacs-rows-ask (library--rows-of "items INDEXED BY items_words" (car all) (cdr all)) nil anchor n #'ignore)))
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
They are looked for a stretch at a time, for `library--budget' seconds."
  (let ((backward (or (eq anchor 'last) (eq (car-safe anchor) 'before))) (until (+ (float-time) library--budget)) (page nil))
    (while (let ((next (library--stretch-page condition anchor n)))
             (setq page (library--joined page next backward) n (- n (length (plist-get next :rows)))
                   anchor (if backward `(before nil . ,(plist-get next :first)) `(after nil . ,(plist-get next :last))))
             (and (plist-get next (if backward :less :more)) (> n 0) (< (float-time) until))))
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
          (t (let ((plain (library--rows-of "items" nil nil)))
               (romacs-rows-source (lambda (_view anchor n _land) (library--looked-for where anchor n))
                                   :filters t :key (romacs-rows-source-key plain) :current (romacs-rows-source-current plain)))))))

(defun library-count (query limit)
  "How many items QUERY finds, or one more than LIMIT when there are more.
It may read every item, which is too much to do at every key."
  (let* ((where (library-query-where query)) (driver (and (car where) (file-exists-p library-database) (library--driver query)))
         (all (library--and (and driver (cons (format "path IN (%s)" (car driver)) (cdr driver))) where)))
    (or (caar (apply #'library--select (format "SELECT count(*) FROM (SELECT 1 FROM items %s LIMIT %d)"
                                               (if (car all) (concat "WHERE " (car all)) "") (1+ limit))
                     (cdr all)))
        0)))

(defun library-count-by (field &optional query)
  "How many items there are by FIELD, `type', `source' or `tag'.
Returns ((VALUE . COUNT)...), the most first, a type being a symbol; those
without one count as nil.  Of the items QUERY finds alone it looks at each
of them, which is too much to do at every key."
  (let* ((name (symbol-name field)) (where (and query (library-query-where query)))
         (counts (if (null (car where)) (library--counts name)
                   (apply #'library--select
                          (format (if (eq field 'tag) "SELECT tag, count(*) FROM items JOIN tags USING (path) WHERE %s GROUP BY 1 ORDER BY 2 DESC, 1"
                                    (format "SELECT ifnull(%s, ''), count(*) FROM items WHERE %%s GROUP BY 1 ORDER BY 2 DESC, 1" name))
                                  (car where))
                          (cdr where)))))
    (mapcar (pcase-lambda (`(,value ,n)) (cons (unless (equal value "") (if (eq field 'type) (intern value) value)) n)) counts)))

(defun library--states ()
  "How many items are in each state a search may name: ((STATE N ICON)...)."
  (pcase-let ((`((,reading ,done)) (library--select "SELECT (SELECT count(*) FROM items WHERE opened IS NOT NULL AND done IS NULL),
                                                            (SELECT count(*) FROM items WHERE done IS NOT NULL)"))
              (`((,all)) (library--select "SELECT ifnull(sum(n), 0) FROM counts WHERE field = 'type'")))
    `(("reading" ,(or reading 0) clock) ("done" ,(or done 0) check) ("new" ,(- (or all 0) (or reading 0) (or done 0)) library))))

(defun library--candidates (field typed)
  "The values of FIELD, as `library-query-candidates' takes them.
Of tags they are the first 200 with TYPED in them."
  (pcase field
    ("type" (cl-loop for (type . n) in (library-count-by 'type) when type
                     collect (list (library-query-type-names type) (symbol-name type) n (library-type-get type :icon))))
    ("tag" (mapcar (pcase-lambda (`(,tag ,n)) (list (list tag) tag n 'tag))
                   (library--select "SELECT value, n FROM counts WHERE field = 'tag' AND n > 0 AND instr(value, ?1)
                                     ORDER BY instr(value, ?1) > 1, n DESC, value LIMIT 200" typed)))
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
  (pcase (library--select "SELECT id, digest FROM items WHERE path = ?" path)
    ('nil (user-error "The Library has no item %s" path))
    (`((,id ,digest))
     (unless digest
       (library--do "UPDATE items SET digest = '' WHERE path = ?" path)
       (library--identify path))
     id)))

(defun library--id (id-or-path)
  "The id of the item with the id or at the path ID-OR-PATH, now kept."
  (library-id (plist-get (library--item-or-lose id-or-path) :path)))

(defun library-add (path title &rest plist)
  "Make PATH, a file, folder (ending in /), URL or name, an item; its id.
PLIST may have :type, :year, :author, :tags, kept as the user's own, :source
and :place, a bookmark record's alist to begin at.  An item that is there
gains the :tags alone."
  (let ((entry (library-scan-entry (append (list path title :tags nil) plist) (list (plist-get plist :source)))))
    (unless (library-item path) (with-sqlite-transaction (library--database) (library--write-entry entry)))
    (let ((id (library-id path)))
      (library-tag id (plist-get plist :tags) nil)
      id)))

(defun library-tag (id add remove)
  "Give the item ID the tags ADD, the user's own, and take off those in REMOVE.
Its own tags follow it wherever it moves.  One its folder gives it cannot be
taken off."
  (let* ((id (library--id id)) (path (plist-get (library-item id) :path)) (remove (library-scan-tags remove)))
    (with-sqlite-transaction (library--database)
      (dolist (tag (library-scan-tags add))
        (library--do "INSERT INTO tags VALUES (?, ?, 1) ON CONFLICT (tag, path) DO UPDATE SET mine = 1" tag path))
      (dolist (tag remove) (library--do "DELETE FROM tags WHERE tag = ? AND path = ? AND mine = 1" tag path)))
    (when-let* ((kept (seq-intersection remove (plist-get (library-item path) :tags))))
      (user-error "%s comes from the item's folder" (string-join kept ", ")))))

(defun library-done (id &optional undo)
  "Have the item ID be done, or with UNDO not; its place stays."
  (library--do "UPDATE items SET done = ? WHERE id = ?" (unless undo (float-time)) (library--id id)))

;;;; Places

(defvar-local library--item nil "(ID . PATH) of the item this buffer shows.")
(defvar-local library--saved nil "The place last saved from this buffer.")
(defvar library--timer nil)

(defun library--told (record)
  "What the bookmark RECORD tells of a place, an alist.
When it was asked is no part of that, and a file's name is a whole one."
  (cl-loop for (field . value) in (seq-filter #'consp (cdr record))
           unless (memq field '(defaults last-modified))
           collect (cons field (if (and (eq field 'filename) (stringp value)) (expand-file-name value) value))))

(defun library--place (path)
  "Where the current buffer, which showed PATH, is in it, or nil if it left."
  (when-let* ((record (ignore-errors (bookmark-make-record)))
              (place (library-scan-swap (library--told record) path library-scan-mark)))
    ;; A page may have been left for another; an item with no address cannot tell.
    (and (or (not (string-match-p "\\`/\\|://" path))
             (seq-some (lambda (cell) (and (stringp (cdr-safe cell)) (string-prefix-p library-scan-mark (cdr cell)))) place))
         place)))

(defun library-save ()
  "Save the place of the item the current buffer shows, if it moved."
  (when library--item
    (let ((place (library--place (cdr library--item))))
      (when (and place (not (equal place library--saved)))
        (library--do "UPDATE items SET place = ?, opened = ? WHERE id = ?" (prin1-to-string place) (float-time) (car library--item))
        (setq library--saved place)))))

(defun library--leave ()
  "Save the place as its buffer goes, which nothing here keeps from going."
  (with-demoted-errors "Library: %S" (library-save)))

(defun library-save-all ()
  "Save the place of every item being read."
  (dolist (buffer (buffer-list))
    (when (buffer-local-value 'library--item buffer)
      (with-current-buffer buffer (library--leave)))))

(defun library--track (id path)
  "Keep the place of the item ID at PATH, which the current buffer shows."
  (library--do "UPDATE items SET opened = ? WHERE id = ?" (float-time) id)
  ;; What it says before it has loaded is no place to keep.
  (setq library--item (cons id path) library--saved (library--place path))
  (add-hook 'kill-buffer-hook #'library--leave -90 t)
  (add-hook 'kill-emacs-hook #'library-save-all)
  (unless library--timer
    (setq library--timer (run-with-timer library-save-interval library-save-interval #'library-save-all))))

(defun library--clock (seconds)
  "SECONDS as 14:30 or 1:02:03."
  (let ((s (truncate seconds)))
    (if (< s 3600) (format "%d:%02d" (/ s 60) (% s 60)) (format "%d:%02d:%02d" (/ s 3600) (/ (% s 3600) 60) (% s 60)))))

(defun library-place-text (item)
  "Where ITEM was left, to read, as \"p. 312\" or \"Lesson 7 · 14:30\", or nil."
  (let-alist (plist-get item :place)
    (cond ((integerp .page) (format "p. %d" .page))
          (.info-node .info-node)
          (t (let ((part (and (stringp .filename) (not (equal .filename (plist-get item :path))) (car (library-scan-parsed .filename))))
                   (clock (and (numberp .time) (> .time 0) (library--clock .time))))
               (and (or part clock) (string-join (delq nil (list part clock)) " · ")))))))

(defun library-progress (item)
  "How much of ITEM is behind where it was left, 0.0 to 1.0, or nil if not known.
Of an item of many files each counts the same."
  (let-alist (plist-get item :place)
    (cond ((and (integerp .page) (integerp .pages) (> .pages 0)) (min 1.0 (/ (float .page) .pages)))
          ((and (numberp .time) (numberp .duration) (> .duration 0))
           (min 1.0 (/ (+ (or .part 0) (/ (float .time) .duration)) (or .parts-count 1)))))))

;;;; Opening

(defvar library--awaited nil "(JOB . THEN) of the item asked for last, its probe and what to call, or nil.")
(defvar library--opening nil "Whether the Library itself opens what is visited.")

(defvar library--unread nil "The paths a worker is still to read, of items that are to be known if they move.")
(defvar library--reading nil "The worker's job that reads some now, or nil.")

(defun library--identify (path)
  "Have a worker learn what is at PATH, so that its item is known if it moves.
One worker reads all that wait, then those that came meanwhile."
  (when (file-name-absolute-p path) (cl-pushnew path library--unread :test #'equal))
  (when (and library--unread (not library--reading))
    (setq library--reading (isolate-spawn 'library-scan-identify-all library--unread (library--extensions) :require '(library-scan))
          library--unread nil)
    (isolate-on-done library--reading #'library--read)))

(defun library--read (job)
  "Note what JOB read, and read what waits."
  (setq library--reading nil)
  (with-demoted-errors "Library: %S"
    (pcase-dolist (`(,path . ,digest) (isolate-await job)) (library--identified path digest)))
  (when library--unread (library--identify (car library--unread))))

(defun library--identified (path digest)
  "Note that the item at PATH is DIGEST."
  (library--do "UPDATE items SET digest = ? WHERE path = ?" digest path))

(defun library--default-place (path parts)
  "Where to begin PATH, whose PARTS a worker found if it is a folder."
  (cond ((string-match-p "\\`https?://" path) `((location . ,path) (handler . romacs-browser-bookmark-jump)))
        (parts `((filename . ,(concat path (car parts))) (handler . romacs-media-bookmark-jump)))
        (t `((filename . ,path)))))

(defun library--show (id path place probe fields)
  "Show the item ID at PATH, at PLACE or from its start; its buffer.
PROBE is what a worker found, (DIGEST . PARTS), or nil.  FIELDS, a link's,
name another place."
  (let* ((parts (cdr probe)) (place (or place (library--default-place path parts))))
    (when parts
      (push (cons 'parts (mapcar (lambda (part) (concat path part)) parts)) place)
      ;; The part it was left in is gone.
      (unless (member (alist-get 'filename place) (alist-get 'parts place))
        (setf (alist-get 'filename place) (cadr (assq 'parts place)) (alist-get 'time place) 0)))
    (when probe (library--identified path (car probe)))
    (library--jump path (if (and fields (alist-get 'handler place)) (library--with-fields place fields path) place))
    ;; Only the viewer can say how one never left anywhere goes to a place.
    (when (and fields (null (alist-get 'handler place)))
      (library--jump path (library--with-fields (append (library-scan-swap (library--place path) library-scan-mark path) place) fields path)))
    (library--track id path)
    (current-buffer)))

(defun library--jump (path place)
  "Show the item at PATH at PLACE."
  (let ((library--opening t)) (bookmark-jump (cons path place) #'pop-to-buffer-same-window)))

(defun library--opened (then &rest arguments)
  "Show an item as `library--show' does with ARGUMENTS and tell THEN."
  (pcase-let ((`(,buffer . ,error) (condition-case err (cons (apply #'library--show arguments) nil)
                                     (error (cons nil (error-message-string err))))))
    (when error (message "Cannot open %s: %s" (cadr arguments) error))
    (when then (funcall then buffer error))))

(defun library-open-cancel (&optional then)
  "Have the item asked for and not yet shown not be shown.
Of the one opened with THEN alone, unless nil.  Its THEN is called."
  (pcase-let ((`(,job . ,told) library--awaited))
    (when (and job (or (null then) (eq then told)))
      (setq library--awaited nil)
      (when told (funcall told nil "Cancelled")))))

;;;###autoload
(defun library-open (id-or-path &optional fields then)
  "Open the item ID-OR-PATH where it was left, or where a link's FIELDS say.
A worker reads it first, so a disk that sleeps or is gone keeps nothing
waiting, and this returns at once.  THEN, if a function, is called once,
with the buffer that shows it, or nil and why not, a string."
  (pcase-let* ((id (library--id id-or-path)) ((map :path :title :place) (library-item id)))
    (library-open-cancel)
    (if (not (file-name-absolute-p path)) (library--opened then id path place nil fields)
      (message "Opening %s..." title)
      (let ((job (isolate-spawn 'library-scan-probe path (library--extensions) :require '(library-scan))))
        (setq library--awaited (cons job then))
        (isolate-on-done job (lambda (job) (library--probed job id path place fields)))))
    nil))

(defun library--probed (job id path place fields)
  "Show the item ID, which JOB probed, if it is still the one asked for.
PATH, PLACE and FIELDS are as `library--show' takes them."
  (when (eq job (car library--awaited))
    (let ((then (cdr library--awaited)))
      (setq library--awaited nil)
      (pcase (condition-case err (list (isolate-await job)) (error (error-message-string err)))
        (`(,probe) (library--opened then id path place probe fields))
        (reason (message "Cannot open %s: %s" path reason)
                (when then (funcall then nil reason)))))))

;;;; Files opened from elsewhere

(defun library--holding (file)
  "The path of the item FILE is or is in, or nil."
  (let ((paths (list file)) (up (file-name-directory file)))
    (while up
      (push up paths)
      (let ((next (file-name-directory (directory-file-name up)))) (setq up (unless (equal next up) next))))
    (caar (apply #'library--select (format "SELECT path FROM items WHERE path IN (%s) ORDER BY length(path) DESC LIMIT 1"
                                           (mapconcat (lambda (_) "?") paths ","))
                 paths))))

(defun library--found (file)
  "The path of the item FILE is or is in, made one now if there is none."
  (or (library--holding file)
      (let ((entry (or (seq-some (lambda (source) (library-scan-found source file)) (library--sources))
                       (pcase-let ((`(,title ,year ,author) (library-scan-parsed file)))
                         (library-scan-entry (list file title :year year :author author) '(nil))))))
        (with-sqlite-transaction (library--database) (library--write-entry entry))
        (car entry))))

(defun library--visited ()
  "Make the file just visited an item, and show it where it was left."
  (when (and library-keep-visits (not noninteractive) buffer-file-name (not library--opening) (not (file-in-directory-p buffer-file-name temporary-file-directory)))
    ;; The file is visited whatever becomes of its item.
    (with-demoted-errors "Library: %S"
      (let* ((path (library--found buffer-file-name)) (id (library-id path)) (place (plist-get (library-item id) :place)))
        ;; Of a folder it may be another part that was left.
        (when (equal (alist-get 'filename place) buffer-file-name)
          (save-window-excursion (save-current-buffer (bookmark-handle-bookmark (cons path place)))))
        (library--identify path)
        (library--track id path)))))

;;;###autoload
(defun library-track-visit ()
  "Have the file being visited in this buffer be read and resumed as an item.
For the hook of a mode whose files are items however they are opened."
  (add-hook 'find-file-hook #'library--visited nil t))

;;;###autoload
(add-hook 'documents-mode-hook #'library-track-visit)
;;;###autoload
(add-hook 'romacs-media-mode-hook #'library-track-visit)

;;;; Links: library:ID or library:ID::FIELD=VALUE&...

(defconst library--unlinked '(handler parts part parts-count duration pages front-context-string rear-context-string)
  "What of a place no link says: what to run, how far it is, and its text.")

(defun library--fields (place path)
  "What of PLACE in the item at PATH a link holds: its short fields."
  (mapconcat (pcase-lambda (`(,field . ,value))
               (format "%s=%s" field (url-hexify-string (if (stringp value) (string-replace library-scan-mark "./" value) (number-to-string value)))))
             (seq-filter (pcase-lambda (`(,field . ,value))
                           (and (not (memq field library--unlinked)) (not (equal value library-scan-mark))
                                (or (numberp value) (and (stringp value) (< (length value) 200)))))
                         (library-scan-swap place path library-scan-mark))
             "&"))

(defun library--with-fields (place fields path)
  "PLACE of the item at PATH, with those a link's FIELDS name as they say."
  ;; The text about the place it was left is not about this one.
  (setq place (seq-remove (lambda (cell) (memq (car cell) '(front-context-string rear-context-string))) place))
  (dolist (field (split-string fields "&" t) place)
    (when (string-match "\\`\\([a-z-]+\\)=\\(.*\\)" field)
      (let* ((name (intern (match-string 1 field))) (text (url-unhex-string (match-string 2 field) t))
             (value (cond ((string-match-p "\\`-?[0-9.]+\\'" text) (string-to-number text))
                          ((string-prefix-p "./" text) (concat path (substring text 2)))
                          (t text))))
        ;; A note names a place in the item: nothing to run, and no other file.
        (unless (or (memq name library--unlinked) (eq name 'location)
                    (and (eq name 'filename) (not (member value (alist-get 'parts place)))))
          (setf (alist-get name place) value))))))

(defun library-link (&optional id-or-path whole)
  "An Org link to where the item ID-OR-PATH was left, or to the WHOLE item.
Without ID-OR-PATH it is to where the current buffer is in its item."
  (require 'ol)
  (unless (or id-or-path library--item) (user-error "This buffer shows no item of the Library"))
  (pcase-let* ((id (library--id (or id-or-path (car library--item)))) ((map :path :title :place) (library-item id))
               (place (if id-or-path place (library-scan-swap (library--place path) library-scan-mark path)))
               (fields (if whole "" (library--fields place path))))
    (org-link-make-string (concat "library:" id (if (equal fields "") "" "::") fields) title)))

(defun library-link-parts (link)
  "What LINK, the part of a link after library:, names: (ID . FIELDS), or nil.
FIELDS is nil when it names no place.  An empty id or place is no link."
  (when (string-match "\\`\\([^:]+\\)\\(?:::\\([^:]+\\)\\)?\\'" link)
    (cons (match-string 1 link) (match-string 2 link))))

;;;###autoload
(defun library-follow (link &optional _)
  "Open what LINK, the part of a link after library:, names."
  (pcase (library-link-parts link)
    (`(,id . ,fields) (library-open id fields))
    (_ (user-error "Not a link to an item of the Library: %s" link))))

;;;###autoload
(defun library--export (link description _backend info)
  "What an exported LINK reads: DESCRIPTION, else the item's title.
INFO is what the exporter goes by."
  (or description
      (when-let* ((title (plist-get (and-let* ((parts (library-link-parts link))) (library-item (car parts))) :title))) (org-export-data title info))))

;;;###autoload
(with-eval-after-load 'ol
  (org-link-set-parameters "library" :follow #'library-follow :export #'library--export))

(provide 'library)
;;; library.el ends here
