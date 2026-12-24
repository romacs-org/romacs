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

(defvar library-refresh-hook nil "Run once what a scan found is written.")

;;;; The database

(defvar library--connection nil "(FILE . DATABASE), or nil.")
(defvar library--batch nil
  "How many turns' work of a scan the open transaction holds, or nil without one.")
(defvar library--scan nil "The scan under way, its worker's job.")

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
        year INTEGER, source TEXT, id TEXT NOT NULL UNIQUE, digest TEXT, sought INTEGER,
        place TEXT, opened REAL, done REAL)"
     "CREATE TABLE IF NOT EXISTS tags (tag TEXT, path TEXT, found INTEGER NOT NULL, mine INTEGER NOT NULL, PRIMARY KEY (tag, path)) WITHOUT ROWID"
     "CREATE TABLE IF NOT EXISTS counts (field TEXT, value TEXT, n INTEGER NOT NULL, PRIMARY KEY (field, value)) WITHOUT ROWID"
     "CREATE INDEX IF NOT EXISTS counts_tags ON counts (n DESC, value) WHERE field = 'tag' AND n > 0"
     ;; A search reads this one from end to end, so it has all a row is told by.
     "CREATE INDEX IF NOT EXISTS items_words ON items (words, path, type, year, source)"
     "CREATE INDEX IF NOT EXISTS items_type ON items (type)"
     "CREATE INDEX IF NOT EXISTS items_year ON items (year)"
     "CREATE INDEX IF NOT EXISTS items_source ON items (source)"
     "CREATE INDEX IF NOT EXISTS items_opened ON items (opened) WHERE opened IS NOT NULL"
     "CREATE INDEX IF NOT EXISTS items_done ON items (done) WHERE done IS NOT NULL"
     "CREATE INDEX IF NOT EXISTS items_unread ON items (id) WHERE digest = ''"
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
Of an item that is kept `digest' says what it is, empty until that is read, and
`sought' that a scan did not find it anywhere.
`counts' says how many items have each type, source and tag.")

(defun library--database ()
  "The open database."
  (unless (and (equal (car library--connection) library-database) (sqlitep (cdr library--connection)))
    (make-directory (file-name-directory (expand-file-name library-database)) t)
    (let ((database (sqlite-open library-database)))
      ;; A scan's worker holds the lock for a moment as it empties the log.
      (sqlite-pragma database "busy_timeout = 5000")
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
      ;; What a scan's open transaction holds is written when it ends, not before.
      (sqlite-pragma database "cache_spill = OFF")
      (with-sqlite-transaction database (dolist (form library--schema) (sqlite-execute database form)))
      (setq library--batch nil library--connection (cons library-database database))))
  (cdr library--connection))

(defun library--select (sql &rest values)
  "The rows SQL finds with VALUES, none while there is no database.
Looking makes none: links are looked up for who never had a Library."
  (when (or (equal (car library--connection) library-database) (file-exists-p library-database))
    (sqlite-select (library--database) sql values)))

(defun library--do (sql &rest values)
  "Execute SQL with VALUES, in `library--saving' if it writes what is the user's."
  (sqlite-execute (library--database) sql values))

(defun library--commit ()
  "Have the disk hold what a scan wrote since the last time."
  (when library--batch
    (setq library--batch nil)
    (let ((done nil))
      (unwind-protect (progn (sqlite-execute (library--database) "COMMIT") (setq done t))
        (unless done (sqlite-rollback (library--database)))))))

(defun library--call-saving (write)
  "Call WRITE and have the disk hold what it wrote, or none of it if it fails.
What a scan wrote before goes with it and is not undone."
  (let ((database (library--database)) (batch library--batch) (done nil))
    (unwind-protect
        (prog1 (progn (sqlite-execute database "SAVEPOINT saving") (funcall write))
          ;; This commits, unless a scan has a transaction open.
          (sqlite-execute database "RELEASE saving")
          (library--commit)
          (setq done t))
      (unless (or done (sqlite-execute-batch database "ROLLBACK TO saving; RELEASE saving") (null batch))
        ;; SQLite undid the scan's work too, which the next scan does again.
        (setq library--batch nil)
        (when library--scan (isolate-kill (isolate-future-isolate library--scan)))))))

(defmacro library--saving (&rest body)
  "Evaluate BODY, which writes what is the user's, and have the disk hold it at once."
  (declare (indent 0) (debug t))
  `(library--call-saving (lambda () ,@body)))

;;;; Scans

(defun library--extensions ()
  "The extensions of items, as `library-scan-extensions' has them."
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
One made there meanwhile that is kept has the path."
  (pcase-let ((`(,old ,digest ,path . ,_) move))
    (library--do "DELETE FROM items WHERE path = ? AND digest IS NULL" path)
    (library--do "UPDATE OR IGNORE items SET path = ?, sought = NULL WHERE path = ? AND digest = ?" path old digest)
    (library--write-entry (cddr move))))

(defun library--step (step)
  "Take STEP, of `library-scan--compare'."
  (pcase step
    (`(write . ,batch) (library--write-batch batch))
    (`(move . ,move) (library--write-move move))
    (`(gone ,path . ,digest)
     (library--do "DELETE FROM items WHERE path = ? AND digest IS NULL" path)
     ;; One that is kept stays, to be found again.
     (when digest (library--do "UPDATE items SET sought = 1 WHERE path = ? AND digest = ? AND digest <> ''" path digest)))))

(defconst library--batched 40 "The turns of a scan that are committed as one.")

(defun library--write (steps worker)
  "Take STEPS for a few milliseconds and the rest in later turns.
Then WORKER, which found them, sends more, or ends if these are none.
Any commit may wait long for a busy disk, so the transaction stays open for
`library--batched' turns.  If one fails what it holds is undone and the scan
ends."
  (when (isolate-live-p worker)
    (condition-case err
        (let ((until (+ (float-time) 0.004)))
          (cond ((null steps) (library--commit))
                (library--batch (cl-incf library--batch))
                (t (sqlite-execute (library--database) "BEGIN") (setq library--batch 1)))
          (while (and steps (< (float-time) until)) (library--step (pop steps)))
          (when (and library--batch (>= library--batch library--batched)) (library--commit))
          (if steps (run-with-timer 0.005 nil #'library--write steps worker)
            (isolate-send worker 'more)))
      ((error quit)
       (when library--batch (setq library--batch nil) (sqlite-rollback (library--database)))
       (message "Library: %s" (error-message-string err))
       (isolate-kill worker)))))

(defun library--sent (sender message)
  "Write the steps in MESSAGE if SENDER is the scan's worker."
  (when (and library--scan (eq sender (isolate-future-isolate library--scan)) (eq (car-safe message) 'library-steps))
    (run-with-timer 0 nil #'library--write (cdr message) sender)))

(defun library--scanned (job)
  "Tell what JOB, a scan whose steps are all written, could not see."
  (setq library--scan nil)
  (with-demoted-errors "Library: %S" (library--commit))
  (condition-case err
      (pcase-dolist (`(,name . ,why) (isolate-await job)) (message "Library: %s: %s" name why))
    ((error quit) (message "Library: %s" (error-message-string err))))
  (isolate-retire (isolate-future-isolate job))
  ;; Its disk may be there now.
  (pcase-dolist (`(,id ,path) (library--select "SELECT id, path FROM items WHERE digest = ''")) (library--identify id path))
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
              (mapcar #'car (apply #'library--select (concat "SELECT value FROM counts WHERE field = 'tag' AND n > 0 AND " condition " LIMIT 1") values))))
    (or (tags "value = ?" name)
        (and-let* ((tag (cdr (assoc name library-tag-names)))) (tags "value = ?" (library-query-tag tag)))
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

(defvar library--reads (make-hash-table :test #'equal)
  "The last read asked for of each item, by id, (ID . PATH), while it is under way.")

(defun library-id (path)
  "The id of the item at PATH, which is kept from now on.
Kept, it is found again when it moves, and its id with it."
  (pcase (library--select "SELECT id, digest FROM items WHERE path = ?" path)
    ('nil (user-error "The Library has no item %s" path))
    (`((,id ,digest))
     (unless digest (library--saving (library--do "UPDATE items SET digest = '' WHERE path = ?" path)))
     ;; What could not be read is tried again.
     (when (and (member digest '(nil "")) (not (gethash id library--reads))) (library--identify id path))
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
    (unless (library-item path) (library--saving (library--write-entry entry)))
    (let ((id (library-id path)))
      (library-tag id (plist-get plist :tags) nil)
      id)))

(defun library-tag (id add remove)
  "Give the item ID the tags ADD, the user's own, and take off those in REMOVE.
Its own tags follow it wherever it moves.  One its folder gives it cannot be
taken off."
  (let* ((id (library--id id)) (path (plist-get (library-item id) :path)) (remove (library-scan-tags remove)))
    (library--saving
      (dolist (tag (library-scan-tags add))
        (library--do "INSERT INTO tags VALUES (?, ?, 0, 1) ON CONFLICT (tag, path) DO UPDATE SET mine = 1" tag path))
      (dolist (tag remove)
        (library--do "DELETE FROM tags WHERE tag = ? AND path = ? AND found = 0" tag path)
        (library--do "UPDATE tags SET mine = 0 WHERE tag = ? AND path = ?" tag path)))
    (when-let* ((kept (seq-intersection remove (plist-get (library-item path) :tags))))
      (user-error "%s comes from the item's folder" (string-join kept ", ")))))

(defun library-done (id &optional undo)
  "Have the item ID be done, or with UNDO not; its place stays."
  (let ((id (library--id id)))
    (library--saving (library--do "UPDATE items SET done = ? WHERE id = ?" (unless undo (float-time)) id))))

;;;; What is there

(defvar library--unread nil "What a worker is still to read, of `library--reads'.")
(defvar library--reading nil "The worker's job that reads some now, or nil.")

(defun library--read (id path)
  "Note that what is at PATH, where the item ID is, is read now."
  (puthash id (cons id path) library--reads))

(defun library--identified (read digest)
  "Note that what READ, of `library--read', found is DIGEST, nil if it failed.
Not when it was asked again since, or the item is elsewhere now: then READ
tells of another file."
  (pcase-let ((`(,id . ,path) read))
    (when (eq read (gethash id library--reads))
      (remhash id library--reads)
      (when digest (library--do "UPDATE items SET digest = ?, sought = NULL WHERE id = ? AND path = ?" digest id path)))))

(defun library--identify (id path)
  "Have a worker learn what is at PATH, so that the item ID is known if it moves."
  (when (file-name-absolute-p path)
    (push (library--read id path) library--unread)
    (library--read-next)))

(defun library--read-next ()
  "Have one worker read all that wait, unless one does."
  (when (and library--unread (not library--reading))
    (let ((reads library--unread))
      (setq library--unread nil
            library--reading (isolate-spawn 'library-scan-identify-all (mapcar #'cdr reads) (library--extensions) :require '(library-scan)))
      (isolate-on-done library--reading (lambda (job) (library--read-done job reads))))))

(defun library--read-done (job reads)
  "Note what JOB found of READS, and read what waits."
  (setq library--reading nil)
  (let ((digests (with-demoted-errors "Library: %S" (isolate-await job))))
    (library--saving (dolist (read reads) (library--identified read (cdr (assoc (cdr read) digests))))))
  (library--read-next))

(provide 'library-store)
;;; library-store.el ends here
