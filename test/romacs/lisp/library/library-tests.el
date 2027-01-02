;;; library-tests.el --- What the Library finds, keeps and opens  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'library)
(require 'documents-study)
(require 'org)
(require 'romacs-media)

;;;; A library of our own

(defvar library-tests--root nil "The folder that holds the test's files.")

(defun library-tests--file (name &optional text)
  "Make the file NAME, its text TEXT or its own; its path."
  (let ((file (expand-file-name name library-tests--root)))
    (make-directory (file-name-directory file) t)
    (write-region (or text (concat "%PDF " name)) nil file nil 'silent)
    file))

(defun library-tests--await (done)
  "Wait until DONE returns non-nil.
A worker took up to 25 seconds to start on a host with a load of 100."
  (with-timeout (300 (error "Nothing came: %S" (list library--scan library--reading library--awaited))) (while (not (funcall done)) (isolate-poll) (accept-process-output nil 0.01))))

(defun library-tests--settled-p ()
  "Whether no worker or write is under way."
  (not (or library--scan library--reading library--unread)))

(defun library-tests--refresh ()
  "Scan the sources and wait until what changed is written."
  (library-refresh)
  (library-tests--await #'library-tests--settled-p))

;; A worker is long to start here, so what one does is done in its place, on
;; a copy as it would get.  The last test has a real one.
(defvar library-tests--asked nil "Whether the session asked the worker for more.")

(defun library-tests--spawn (function &rest arguments)
  "A job that does FUNCTION on ARGUMENTS in a later turn.
It is [ERROR VALUE CALLBACK DEAD], and its own isolate."
  (let ((job (vector nil nil #'ignore nil)))
    (run-with-timer 0 nil (lambda ()
                            (condition-case err
                                (aset job 1 (apply function (read (prin1-to-string (take (- (length arguments) 2) arguments)))))
                              (error (aset job 0 err)))
                            (funcall (aref job 2) job)))
    job))

(defun library-tests--receive ()
  "Wait as a worker does until the session asks for more."
  (while (not library-tests--asked) (accept-process-output nil 0.001))
  (when (eq 'killed (prog1 library-tests--asked (setq library-tests--asked nil))) (error "Killed")))

(defmacro library-tests--here (&rest body)
  "Evaluate BODY with workers' work done in this VM."
  `(cl-letf (((symbol-function 'isolate-spawn) #'library-tests--spawn)
             ((symbol-function 'isolate-on-done) (lambda (job callback) (aset job 2 callback)))
             ((symbol-function 'isolate-await) (lambda (job) (if (aref job 0) (signal (car (aref job 0)) (cdr (aref job 0))) (aref job 1))))
             ((symbol-function 'isolate-create) #'ignore)
             ((symbol-function 'isolate-retire) #'ignore)
             ((symbol-function 'isolate-kill) (lambda (job) (aset job 3 t) (setq library-tests--asked 'killed)))
             ((symbol-function 'isolate-live-p) (lambda (job) (not (aref job 3))))
             ((symbol-function 'isolate-future-isolate) #'identity)
             ((symbol-function 'isolate-receive) #'library-tests--receive)
             ((symbol-function 'isolate-send) (lambda (to message) (if (eq to 'parent) (library--sent library--scan message) (setq library-tests--asked t)))))
     ,@body))

(defmacro library-tests--with (files sources &rest body)
  "Evaluate BODY in a library of FILES and SOURCES, scanned once."
  (declare (indent 2))
  `(let* ((library-tests--root (file-name-as-directory (file-truename (make-temp-file "library-tests-" t))))
          (library-database (expand-file-name "library.sqlite" library-tests--root))
          (temporary-file-directory "/nowhere/")
          (isolate-boot 'source) (library--connection nil) (library-tag-names '(("anat" . "anatomy"))) (library-sources ,sources))
     (unwind-protect
         (progn (dolist (file ,files) (library-tests--file file))
                (library-tests--refresh)
                ,@body)
       (library-tests--await #'library-tests--settled-p)
       (when library--connection (sqlite-close (cdr library--connection)))
       (delete-directory library-tests--root t))))

(defun library-tests--source (name &rest plist)
  "A source NAME of books in the folder NAME, with PLIST."
  `(,name :type book :folder ,(expand-file-name name library-tests--root) ,@plist))

(defun library-tests--titles (text &optional known)
  "The titles of what the search TEXT finds, asked for a page at a time.
KNOWN is as `library-query-parse' takes it, by default the database's."
  (let ((source (library-rows (if known (library-query-parse text known) (library-query text))))
        (titles nil) (anchor 'first) (page nil))
    (while (progn (setq page (romacs-rows-ask source nil anchor 7 #'ignore)
                        titles (nconc titles (mapcar (lambda (row) (nth 2 row)) (plist-get page :rows)))
                        anchor `(after nil . ,(plist-get page :last)))
                  (plist-get page :more)))
    titles))

(defun library-tests--at (name)
  "The item at the file NAME."
  (library-item (expand-file-name name library-tests--root)))

;;;; Searches

(ert-deftest library-query-reads-what-is-typed ()
  "Fields, phrases, negation and commas parse, and half of one hides nothing."
  (cl-flet ((read (text) (let ((query (library-query-parse text)))
                           (cons (mapcar (lambda (term) (list (plist-get term :field) (plist-get term :not) (plist-get term :values)))
                                         (plist-get query :terms))
                                 (plist-get query :unknown)))))
    (should (equal (read "type:movie,book -tag:\"Upper Limb\" \"a phrase\" Netter")
                   '((("type" nil (film book)) ("tag" t ("upper-limb")) (nil nil ("a phrase")) (nil nil ("netter"))))))
    (should (equal (read "year:2015 year:>2015 year:<=2015 year:2010..2015 year:201")
                   '((("year" nil ((2015 . 2015))) ("year" nil ((2016))) ("year" nil ((nil . 2015)))
                      ("year" nil ((2010 . 2015))) ("year" nil ((2010 . 2019)))))))
    ;; Each filters nothing, and says so.
    (dolist (text '("type:" "type:zz" "-type:bo" "tag:\"" "year:>20" "colour:red" "-" "in:"))
      (should (equal (read text) `(nil (0 . ,(length text))))))
    (should (equal (read "type:book,zz") '((("type" nil (book))) (10 . 12))))
    (should (equal (read "Matrix: \"half") '(((nil nil ("matrix")) (nil nil ("half"))))))
    ;; Accents and case tell nothing apart.
    (should (equal (read "Ὀδύσσεια Café") '(((nil nil ("οδυσσεια")) (nil nil ("cafe"))))))))

(ert-deftest library-query-completes-at-point ()
  "Fields complete, then their values, the one typed replaced as a whole."
  (cl-flet ((at (text) (library-query-candidates
                        text (length text)
                        (lambda (field _) (pcase field ("type" '((("book" "books") "book" 5 b) (("film" "movie") "film" 2 f)))
                                               ("in" '((("my films") "My Films" 3 f))))))))
    (should (equal (at "x -ty") '(3 5 (("type:" nil nil)))))
    (should (equal (at "type:") '(5 5 (("book" 5 b) ("film" 2 f)))))
    (should (equal (at "type:book,mo") '(10 12 (("film" 2 f)))))
    (should (equal (at "in:\"my") '(3 6 (("\"My Films\"" 3 f)))))
    (let ((name "A\\B \"Docs\""))
      (should (equal (plist-get (car (plist-get (library-query-parse (concat "in:" (library-query--quoted name)) (lambda (_ said _) (list said))) :terms))
                                :values)
                     (list (library-query-fold name)))))
    (should-not (at "\"type"))))

(defconst library-tests--named
  '(("2015-Basic_Pathology-10e--Ann_Smith+Bo_Jones" "Basic Pathology, 10e" 2015 "Ann Smith, Bo Jones")
    ("Some Film (1982) [1080p]" "Some Film" 1982 nil)
    ("Some.Film.2049.2017.1080p.BluRay-GRP" "Some Film 2049" 2017 nil)
    ("Some Film 2021 BluRay 1080p REMUX-GRP" "Some Film" 2021 nil)
    ("Our.Show.2021.S02.720p.WEB" "Our Show" 2021 nil)
    ("Some.Film.2009.1080p.2012.GRP" "Some Film" 2009 nil)
    ("how-to-read-a-book" "how to read a book" nil nil)
    ("Field_Notes-0123456789abcdef0123456789abcdef" "Field Notes" nil nil)
    ;; A title may begin or end in a year, and be no year of its own.
    ("1984 - George Orwell" "1984 - George Orwell" nil nil)
    ("2001-A_Space_Odyssey" "2001-A Space Odyssey" nil nil)
    ("Some.Film.2049.1080p" "Some.Film.2049.1080p" nil nil)
    ("x-ray-guide" "x-ray-guide" nil nil)
    ;; Nor is every S and number a season, or an episode the whole.
    ("Phone S21 User Guide" "Phone S21 User Guide" nil nil)
    ("Phone S21" "Phone S21" nil nil)
    ("Phone S20-S23 Repair" "Phone S20-S23 Repair" nil nil)
    ("The Dry Season 2 Years On" "The Dry Season 2 Years On" nil nil)
    ("Our.Show.S01E05.1080p.WEB" "Our.Show.S01E05.1080p.WEB" nil nil)
    ("[Group] Our Show - 05 [720p]" "[Group] Our Show - 05 [720p]" nil nil)
    ("Season 01" "Season 01" nil nil)
    ("____.1999.1080p" "____.1999.1080p" nil nil)
    ("___ (1999)" "___ (1999)" nil nil)
    ("0123456789abcdef0123456789abcdef" "0123456789abcdef0123456789abcdef" nil nil))
  "Names, each with its title, year and author, whatever they are of.")

(defconst library-tests--named-series
  '(("A.Show.of.Ours.S01-S03.1080p.WEBRip.x265-GRP" "A Show of Ours" nil nil)
    ("Our Show (2021) S01 (1080p WEB x265 10bit)" "Our Show" 2021 nil)
    ("Our Show - Season 01" "Our Show" nil nil)
    ("Our.Show.S01-S07.WEB-DL" "Our Show" nil nil)
    ("Our Show - Season 01 [2021] 1080p WEB" "Our Show" 2021 nil)
    ("Our Show (2015) Complete Series S01-S04 (1080p)" "Our Show" 2015 nil)
    ("Our Show Season 1-3 (1999) [480p]" "Our Show" 1999 nil)
    ("[Group] Our Show - 01-12 [720p]" "Our Show" nil nil)
    ;; There may be no title at all.
    ("(2021) S01" "(2021) S01" nil nil)
    ("..2021.S01" "..2021.S01" nil nil)
    ("[Group] S01-S03" "[Group] S01-S03" nil nil)
    ("[Group] - Season 1" "[Group] - Season 1" nil nil)
    ("[Group]   - 01-12 [720p]" "[Group]   - 01-12 [720p]" nil nil))
  "The same of names in a source of series.")

(defconst library-tests--named-books
  '(("Open Season 2" "Open Season 2" nil nil)
    ("Paper Appendix S01 (2022)" "Paper Appendix S01" 2022 nil)
    ("Tables S01-S05 for a Study" "Tables S01-S05 for a Study" nil nil)
    ("[2020] Our Lectures - 01-12" "[2020] Our Lectures - 01-12" nil nil))
  "The same of names that no series has.")

(ert-deftest library-scan-name-never-guesses ()
  (pcase-dolist (`(,series . ,names) `((nil ,@library-tests--named ,@library-tests--named-books) (t ,@library-tests--named ,@library-tests--named-series)))
    (pcase-dolist (`(,name . ,read) names)
      (should (equal (cons name (library-scan-name name series)) (cons name read))))))

(ert-deftest library-scan-reads-seasons-of-series-alone ()
  "In a scan and in a visit."
  (library-tests--here
   (library-tests--with '("B/Tables S01-S05 for All.pdf" "T/Our.Show.S01-S03.WEB/1.pdf")
       (list (library-tests--source "B") `("T" :type series :folder ,(expand-file-name "T" library-tests--root) :depth 1))
    (cl-flet ((titles () (mapcar #'car (library--select "SELECT title FROM items ORDER BY title"))))
      (should (equal (titles) '("Our Show" "Tables S01-S05 for All")))
      (library--do "DELETE FROM items")
      (library--found (expand-file-name "B/Tables S01-S05 for All.pdf" library-tests--root))
      (library--found (expand-file-name "T/Our.Show.S01-S03.WEB/1.pdf" library-tests--root))
      (should (equal (titles) '("Our Show" "Tables S01-S05 for All")))))))

(ert-deftest library-scan-numbers-of-folders-are-no-tags ()
  (pcase-dolist (`(,folder . ,tags) '(("05.-survival-phrases" "survival-phrases") ("01 - Bones" "bones") ("02_Joints" "joints") ("03 Skin" "skin")
                                      ("7) anat" "anatomy") ("3d-graphics" "3d-graphics") ("20th-century" "20th-century") ("100 Days of Code" "100-days-of-code")
                                      ("20-20-vision" "20-20-vision") ("2015-exam" "2015-exam") ("100-cases" "100-cases")
                                      ("3.5-inch" "3.5-inch") ("05-arrays" "arrays") ("01 - 3d-graphics" "3d-graphics") ("5 - Skin" "skin") ("05. 20th-century" "20th-century") ("2015") ("01. a")))
    (should (equal (cons folder (library-scan--folder-tags (list folder) (library-scan-tag-names '(("anat" . "anatomy"))))) (cons folder tags)))))

(ert-deftest library-rows-find-what-a-search-says ()
  "Every way a search is looked up finds the same, over many pages."
  (library-tests--here
   (library-tests--with (append '("B/Anat/Atlas/2015-Bones--Ann_Smith.pdf" "B/Anat/Joints (2010).pdf" "B/Art/2015-Hands--Bo_Lee.pdf")
                               (cl-loop for i to 40 collect (format "B/Many/Filler %02d.pdf" i)))
      (list (library-tests--source "B"))
    (should (equal (library-tests--titles "tag:anatomy") '("Bones" "Joints")))
    ;; Half typed or by its short name, a tag narrows; no tag at all hides nothing.
    (should (equal (library-tests--titles "tag:ana smith") '("Bones")))
    (should (equal (library-tests--titles "tag:anat -tag:atlas") '("Joints")))
    (should (= (length (library-tests--titles "tag:zzz")) 44))
    (should (equal (library-tests--titles "year:2015 -tag:atlas") '("Hands")))
    (should (= (length (library-tests--titles "-year:2015")) 42))
    (should-not (library-tests--titles "tag:zzz" (lambda (&rest _) '("zzz"))))
    ;; With nothing few to go by, the items are looked at a stretch at a time.
    (let ((library--few 0) (library--stretch 3) (library--budget 0))
      (should (equal (library-tests--titles "type:book filler") (cl-loop for i to 40 collect (format "Filler %02d" i))))
      (should (equal (library-tests--titles "lee tag:art year:2015") '("Hands")))
      ;; Those before a row that is not found any more are still to see.
      (let* ((library--budget 60) (key (car (library--select "SELECT words, path FROM items ORDER BY words, path LIMIT 1 OFFSET 20")))
             (source (library-rows (library-query "year:2015"))) (page (romacs-rows-ask source nil `(at nil . ,key) 7 #'ignore)))
        (should (equal (mapcar #'caddr (plist-get page :rows)) '("Hands")))
        (should (plist-get page :less))
        (setq page (romacs-rows-ask source nil `(before nil . ,(plist-get page :first)) 7 #'ignore))
        (should (equal (mapcar #'caddr (plist-get page :rows)) '("Bones"))))
      (let ((source (library-rows (library-query "tag:many"))) (anchor 'last) (rows nil) (page nil))
        (while (progn (setq page (romacs-rows-ask source nil anchor 7 #'ignore) rows (append (plist-get page :rows) rows)
                            anchor `(before nil . ,(plist-get page :first)))
                      (plist-get page :less)))
        (should (equal (mapcar #'caddr rows) (cl-loop for i to 40 collect (format "Filler %02d" i))))))
    ;; It goes on until the page is full or a key waits.
    (let* ((library--few 0) (library--stretch 3) (library--budget 60)
           (source (library-rows (library-query "tag:many"))) (ask (lambda () (romacs-rows-ask source nil 'first 7 #'ignore))))
      (should (length= (plist-get (funcall ask) :rows) 7))
      (let* ((unread-command-events (list ?x)) (page (funcall ask)))
        (should (length< (plist-get page :rows) 4))
        (should (plist-get page :more))))
    ;; A count that is kept is what the search finds, and there is none of others.
    ;; An entry of no source, or of one without a name, is in the source "" of a search.
    (library-add "https://a.org" "Loose" :source "")
    (should (equal (library-tests--titles (library-query-term "in" nil)) '("Loose")))
    (should (equal (library-tests--titles "in:B,\"\" loose") '("Loose")))
    ;; An index finds them, not a look at every item.
    (dolist (search '("in:\"\"" "in:B,\"\""))
      (pcase-let ((`((,sql . ,values)) (library-query-drivers (library-query search))))
        (let ((plan (mapcar (lambda (row) (nth 3 row)) (sqlite-select (library--database) (concat "EXPLAIN QUERY PLAN " sql) values))))
          (should (seq-some (lambda (step) (string-search "USING INDEX items_source" step)) plan))
          (should-not (seq-some (lambda (step) (string-prefix-p "SCAN" step)) plan)))))
    (dolist (half '("in: loose" "in:\" loose" "in:\u0301 loose")) (should (plist-get (library-query half) :unknown)))
    (dolist (search '("" "tag:anatomy" "type:book" "in:B" "type:film" "in:\"\""))
      (should (equal (library-count-stored (library-query search)) (length (library-tests--titles search)))))
    (dolist (search '("tag:ana,art" "-tag:art" "tag:man" "bones" "year:2015" "tag:art type:book"))
      (should-not (library-count-stored (library-query search))))
    (should (equal (mapcar #'library-count-values '(tag type source)) '(4 1 1)))
    (should (equal (library-count-by 'tag nil 2) '(("many" . 41) ("anatomy" . 2))))
    (should (equal (library-count-by 'tag (library-query "year:2015") 1) '(("anatomy" . 1))))
    (should (equal (library-count-by 'tag) '(("many" . 41) ("anatomy" . 2) ("art" . 1) ("atlas" . 1))))
    (should (equal (library-count-by 'tag (library-query "year:2015")) '(("anatomy" . 1) ("art" . 1) ("atlas" . 1))))
    ;; What a click puts there finds that value, whatever is in it.
    (dolist (name '("a, b" "say \"b\"" "a\\b c"))
      (should (equal (plist-get (car (plist-get (library-query-parse (library-query-term "in" name) (lambda (_ name _) (list name))) :terms)) :values)
                     (list name))))
    (should (equal (library-query-complete "type:book tag:an" 16) '(14 16 (("anatomy" 2 tag) ("many" 41 tag))))))))

;;;; Scans

(ert-deftest library-tag-names-are-spelled-as-folders-or-as-tags ()
  "In a scan, for a file opened from elsewhere and in a search."
  (library-tests--here
   (library-tests--with '("B/E-Books for Dummies (A-Z)/Knots.pdf" "B/Übungen/Scales.pdf") (list (library-tests--source "B"))
    (dolist (names '(("E-Books for Dummies (A-Z)" . "Übungen") ("e-books-for-dummies-(a-z)" . "ubungen")))
      (let ((library-tag-names `((,(car names) . "Easy Ones") (,(cdr names)))))
        (library-tests--refresh)
        (should (equal (library-count-by 'tag) '(("easy-ones" . 1))))
        (should (equal (library-tests--titles "tag:\"E-Books for Dummies (A-Z)\"") '("Knots")))
        (should (equal (nth 6 (library-scan-found (car (library--sources)) (expand-file-name "B/E-Books for Dummies (A-Z)/New.pdf" library-tests--root)))
                       '("easy-ones"))))
      (let ((library-tag-names nil)) (library-tests--refresh))))))

(ert-deftest library-subjects-are-tags-by-words-of-titles ()
  "They come and go with the option, and leave the user's own."
  (library-tests--here
   (library-tests--with '("B/Atlas of Anatomy.pdf" "B/Anatomic Drawing.pdf" "B/Internal Médicine (2010).pdf" "B/Internal Notes.pdf") (list (library-tests--source "B"))
    (let ((library-subjects '(("Anatomy") ("Medicine" "internal medicine" "surgery"))) (anatomy (plist-get (library-tests--at "B/Atlas of Anatomy.pdf") :id)))
      (library-tag anatomy '("anatomy" "exam") nil)
      (library-add "https://a.org" "Surgery, at once")
      (library-tests--refresh)
      (should (equal (library-tests--titles "tag:anatomy") '("Atlas of Anatomy")))
      (should (equal (library-tests--titles "tag:medicine") '("Internal Médicine" "Surgery, at once")))
      (should (equal (plist-get (library-item (library--found (library-tests--file "Else/Hand Surgery.pdf"))) :tags) '("medicine")))
      ;; What no source has follows the option too.
      (setq library-subjects '(("notes")))
      (library-tests--refresh)
      (should (equal (library-tests--titles "tag:notes") '("Internal Notes")))
      (should (equal (library-count-by 'tag) '(("anatomy" . 1) ("exam" . 1) ("notes" . 1))))
      (should (equal (plist-get (library-item anatomy) :tags) '("anatomy" "exam")))))))

(ert-deftest library-source-in-a-source-by-another-name ()
  "Through a link either may have, the outer still has none of it."
  (library-tests--here
   (library-tests--with '("Real/B/book.pdf" "Real/B/Course/lesson.pdf") nil
    (make-symbolic-link (expand-file-name "Real" library-tests--root) (expand-file-name "Link" library-tests--root))
    (dolist (names '(("Real/B" . "Link/B/Course") ("Link/B" . "Real/B/Course")))
      (let ((before (mapcar #'car library-sources)))
        (setq library-sources (list (library-tests--source (car names)) (library-tests--source (cdr names))))
        (library-tests--refresh)
        ;; Those of the names before stay until they are forgotten.
        (dolist (name before)
          (should (library--select "SELECT 1 FROM items WHERE source = ?" name))
          (library-forget-source name)))
      (should (equal (library--select "SELECT source, title FROM items ORDER BY title") `((,(car names) "book") (,(cdr names) "lesson"))))))))

(ert-deftest library-source-in-a-source-is-its-own ()
  "The one around it has none of it, in any order of the two."
  (library-tests--here
   (library-tests--with '("B/book.pdf" "B/Course/1/lesson.pdf" "B/Course/2/lesson.pdf") (list (library-tests--source "B"))
    (cl-flet ((items () (mapcar (lambda (row) (cons (file-relative-name (car row) library-tests--root) (cdr row)))
                                (library--select "SELECT path, source, type FROM items ORDER BY path")))
              (at (name) (expand-file-name name library-tests--root)))
      (let ((kept (library-id (at "B/Course/2/lesson.pdf"))) (inner (library-tests--source "B/Course" :type 'course :depth 1)))
        (library-tag kept '("mine") nil)
        (library-tests--await #'library-tests--settled-p)
        (setq library-sources (append library-sources (list (cons "Course" (append '(:type course) (cdr inner))))))
        (library-tests--refresh)
        ;; One that is kept stays though its path is no item any more.
        (should (equal (items) '(("B/Course/1/" "Course" "course") ("B/Course/2/" "Course" "course") ("B/Course/2/lesson.pdf" "B" "book") ("B/book.pdf" "B" "book"))))
        (should (equal (plist-get (library-item kept) :tags) '("course" "mine")))
        ;; What the one around it plays and is known by has none of it either.
        (library-tests--file "B/lesson.pdf")
        (let ((library-sources (list (cons "B" (append '(:type course :depth 0) (cdr (library-tests--source "B")))) (cadr library-sources))))
          (should (equal (cdr (library-scan-probe (at "B/") '(("pdf") ("pdf")) (library--folders))) '("book.pdf" "lesson.pdf"))))
        ;; A file that is visited is told the same.
        (library--do "DELETE FROM items WHERE path = ?" (at "B/Course/1/"))
        (should (equal (library--found (at "B/Course/1/lesson.pdf")) (at "B/Course/1/")))
        ;; And back: none is left of a source that is no more.
        (setq library-sources (take 1 library-sources))
        (library-tests--refresh)
        (should (assoc "B/Course/1/lesson.pdf" (items)))
        (library-forget-source "Course")
        (should-not (assoc "B/Course/1/" (items)))
        (should (equal (plist-get (library-item kept) :path) (at "B/Course/2/lesson.pdf"))))))))

(ert-deftest library-keeps-what-is-the-user-s ()
  "A moved item keeps its id, place and own tags, and takes its new folder's."
  (library-tests--here
   (library-tests--with '("B/Old/a.pdf" "B/Old/b.pdf" "B/Old/same.pdf") (list (library-tests--source "B"))
    (let* ((a (expand-file-name "B/Old/a.pdf" library-tests--root)) (id (library-id a)))
      (library-tag id '("Exam Soon") nil)
      (library-done id)
      (library-tests--await #'library-tests--settled-p)
      (library--do "UPDATE items SET place = '((filename . \"\\0library/\") (page . 12))' WHERE id = ?" id)
      (make-directory (expand-file-name "B/Fresh" library-tests--root))
      (rename-file a (expand-file-name "B/Fresh/2015-A--Ann_Smith.pdf" library-tests--root))
      (library-tests--refresh)
      (let ((item (library-item id)))
        (should (equal (plist-get item :path) (expand-file-name "B/Fresh/2015-A--Ann_Smith.pdf" library-tests--root)))
        (should (equal (sort (plist-get item :tags) #'string<) '("exam-soon" "fresh")))
        (should (equal (library-place-text item) "p. 12"))
        (should (and (plist-get item :done) (equal (plist-get item :year) 2015))))
      (should-not (library-item a))
      ;; What takes its old path is another item, which no link to it opens.
      (library-tests--file "B/Old/a.pdf" "another")
      (library-tests--refresh)
      (should-not (equal (library-id a) id))
      (library-tests--await #'library-tests--settled-p)
      (should (equal (library-count-by 'tag) '(("old" . 3) ("exam-soon" . 1) ("fresh" . 1))))
      ;; A tag of both is the folder's when the user takes theirs off.
      (library-tag id '("fresh") nil)
      (library-tests--refresh)
      (ignore-errors (library-tag id nil '("fresh")))
      (should (equal (assoc "fresh" (library-count-by 'tag)) '("fresh" . 1)))
      (should (member "fresh" (plist-get (library-item id) :tags)))
      ;; Its folder is gone, as with a disk that is not there, then only the file is.
      (rename-file (expand-file-name "B" library-tests--root) (expand-file-name "away" library-tests--root))
      (library-tests--refresh)
      (should (= (length (library-tests--titles "")) 4))
      (library-tests--file "B/other.pdf")
      (library-tests--refresh)
      (should (equal (library-tests--titles "") '("a" "A" "other")))
      (should (member "exam-soon" (plist-get (library-item id) :tags)))))))

(ert-deftest library-scan-tells-only-certain-moves ()
  "Of two that are the same neither is taken for the other."
  (library-tests--here
   (library-tests--with nil (list (library-tests--source "B"))
    (library-tests--file "B/one.pdf" "same") (library-tests--file "B/two.pdf" "same") (library-tests--file "B/three.pdf" "alone")
    (library-tests--refresh)
    (let ((ids (mapcar (lambda (name) (library-id (expand-file-name name library-tests--root))) '("B/one.pdf" "B/two.pdf" "B/three.pdf"))))
      (library-tests--await #'library-tests--settled-p)
      (rename-file (expand-file-name "B" library-tests--root) (expand-file-name "D" library-tests--root))
      (make-directory (expand-file-name "B" library-tests--root))
      (rename-file (expand-file-name "D" library-tests--root) (expand-file-name "B/D" library-tests--root))
      (library-tests--refresh)
      (should (equal (mapcar (lambda (id) (string-search "/D/" (plist-get (library-item id) :path))) ids)
                     (list nil nil (length (expand-file-name "B" library-tests--root)))))))))

(ert-deftest library-scan-follows-its-sources ()
  "A folder at the depth is one item, holders are none, and a change of names is seen."
  (library-tests--here
   (library-tests--with '("B/Set/One/1.mp4" "B/Set/One/2.mp4" "B/Two/x/1.mp4" "B/Empty/readme.txt" "B/2020/1.mp4")
      (list (library-tests--source "B" :depth 1 :holders '("Set")))
    (should (equal (mapcar (lambda (row) (file-relative-name (car row) (expand-file-name "B" library-tests--root)))
                           (plist-get (romacs-rows-ask (library-rows (library-query "")) nil 'first 9 #'ignore) :rows))
                   '("2020/" "Set/One/" "Two/")))
    ;; A file of one, opened from elsewhere, is of the same item.
    (should (equal (car (library-scan-found (car (library--sources)) (expand-file-name "B/Set/One/2.mp4" library-tests--root)))
                   (expand-file-name "B/Set/One/" library-tests--root)))
    ;; As it is with a holder in an item, which is none, and one in a holder.
    (dolist (holders '(("Two/x") ("Set/One" "Set") ("Set" "Set/One")))
      (let* ((source (cons "B" (append (list :holders holders :extensions '("mp4")) (cdar (library--sources))))) (paths (mapcar #'car (library-scan-folder (cdr source)))))
        (dolist (file '("B/Two/x/1.mp4" "B/Set/One/2.mp4" "B/2020/1.mp4"))
          (should (member (car (library-scan-found source (expand-file-name file library-tests--root))) paths)))))
    (let ((library-tag-names '(("set" . "collection"))) (library-sources (list (append (car library-sources) nil))))
      (library-tests--refresh)
      (should (equal (library-tests--titles "tag:collection") '("One"))))
    ;; A source of another name and type has the same items.
    (let ((library-sources `(("R" :type paper ,@(cddr (cdar library-sources))))))
      (library-tests--refresh)
      (should (equal (mapcar #'library-count-by '(type source)) '(((paper . 3)) (("R" . 3)))))))))

(ert-deftest library-refresh-leaves-what-no-source-tells-of ()
  "Games whose scanner is not set up outlive a refresh, until they are forgotten."
  (library-tests--here
   (library-tests--with '("B/book.pdf") (list (library-tests--source "B"))
    (dotimes (n 120)
      (library--write-entry (library-scan-entry (list (format "steam://rungameid/%d" n) (format "Game %d" n)) '("Steam" :type game))))
    (library-id "steam://rungameid/1")
    (dolist (sources (list nil library-sources))
      (let ((library-sources sources)) (library-tests--refresh))
      (should (equal (library-count-by 'source) '(("Steam" . 120) ("B" . 1)))))
    (should-error (library-forget-source "B") :type 'user-error)
    ;; A refresh under way knows the sources of before, and would bring them back.
    (library-refresh)
    (should-error (library-forget-source "Steam") :type 'user-error)
    (library-tests--await #'library-tests--settled-p)
    ;; A missing book is the next refresh's affair, not this command's.
    (delete-file (expand-file-name "B/book.pdf" library-tests--root))
    (library-forget-source "Steam")
    (should (equal (sort (library-tests--titles "") #'string<) '("Game 1" "book"))))))

(ert-deftest library-forget-source-stops-when-the-library-changes ()
  "What is left to forget in later turns is left if the source is back or the
database is another, and the screens hear of what went."
  (library-tests--here
   (library-tests--with nil nil
    (let* ((told 0) (library-refresh-hook (list (lambda () (setq told (1+ told)))))
           (first library-database) (other (expand-file-name "other.sqlite" library-tests--root)))
      (cl-flet ((fill (n) (library--write-batch
                           (library-scan-batch
                            (cl-loop for i below n collect
                                     (library-scan-entry (list (format "steam://rungameid/%d" i) (format "Game %d" i)) '("Steam" :type game))))))
                (left () (caar (library--select "SELECT count(*) FROM items"))))
        (fill 500)
        (library-forget-source "Steam")
        (let ((library-sources '(("Steam" :type game)))) (library-tests--await (lambda () (= told 1))))
        (should (equal (left) 300))
        (let ((library-database other)) (fill 3))
        (library-forget-source "Steam")
        (let ((library-database other))
          (library-tests--await (lambda () (= told 2)))
          (should (equal (left) 3)))
        (should (equal (left) 100))
        (library-forget-source "Steam")
        (should (equal (list (left) told library-database) (list 0 3 first))))))))

;;;; What comes late

(defmacro library-tests--held (held &rest body)
  "Evaluate BODY with what workers return kept in HELD, newest first.
Each is a function that has it arrive."
  (declare (indent 1))
  `(let ((,held nil) (arrive (symbol-function 'isolate-on-done)))
     (cl-letf (((symbol-function 'isolate-on-done)
                (lambda (job callback)
                  (funcall arrive job (lambda (job) (push (lambda () (funcall callback job)) ,held))))))
       ,@body)))

(defun library-tests--arrive (what)
  "Have WHAT, a job's end, arrive."
  (funcall what))

(ert-deftest library-open-follows-an-item-that-moves-meanwhile ()
  "Whether the worker read it where it lay, or came when it was gone from there."
  (library-tests--here
   (library-tests--with nil (list (library-tests--source "B"))
    (let ((path (library-tests--file "B/a.pdf" (make-string 400 ?a))) (told nil) (probe nil) (id nil))
      (library-tests--refresh)
      (setq id (library-id path))
      (library-tests--await #'library-tests--settled-p)
      (cl-letf (((symbol-function 'bookmark-jump)
                 (lambda (record &rest _) (set-buffer (find-file-noselect (alist-get 'filename (cdr record)) nil t)))))
        (pcase-dolist (`(,name ,gone) '(("read.pdf" nil) ("gone.pdf" t)))
          (let ((new (expand-file-name (concat "B/" name) library-tests--root)))
            (when gone (rename-file path new))
            (library-tests--held held
              (library-open id nil (lambda (&rest what) (setq told what)))
              (library-tests--await (lambda () held))
              (setq probe (pop held)))
            (unless gone (rename-file path new))
            (library-tests--refresh)
            (unless gone (library-tests--file "B/a.pdf" (make-string 400 ?z)))
            (library-tests--arrive probe)
            (library-tests--await (lambda () told))
            (should (bufferp (car told)))
            (with-current-buffer (car told)
              (should (equal buffer-file-name new))
              (kill-buffer))
            (setq path new told nil))))))))

(ert-deftest library-late-reads-tell-nothing-of-another-file ()
  "One put in the place of a file keeps its id, which a copy of the old one does not get."
  (library-tests--here
   (library-tests--with nil (list (library-tests--source "B"))
    (let ((a (library-tests--file "B/a.pdf" "edition one")) (id nil) (late nil))
      (library-tests--refresh)
      (library-tests--held held
        (setq id (library-id a))
        (library-tag id '("mine") nil)
        (library-tests--await (lambda () held))
        (setq late (pop held))
        (setq library--reading nil)
        (library-tests--file "B/a.pdf" "edition two, longer")
        (library--identify id a)
        (library-tests--await (lambda () held))
        (library-tests--arrive (pop held)))
      (library-tests--arrive late)
      (rename-file a (expand-file-name "B/two.pdf" library-tests--root))
      (library-tests--file "B/copy.pdf" "edition one")
      (library-tests--refresh)
      (should (string-suffix-p "/two.pdf" (plist-get (library-item id) :path)))
      (should-not (plist-get (library-tests--at "B/copy.pdf") :tags))
      ;; Read where the item was, after it moved: that is what took its place.
      (library--identified (library--read id a) "of another file")
      (rename-file (expand-file-name "B/two.pdf" library-tests--root) (expand-file-name "B/three.pdf" library-tests--root))
      (library-tests--refresh)
      (should (string-suffix-p "/three.pdf" (plist-get (library-item id) :path)))))))

(ert-deftest library-reads-again-what-could-not-be-read ()
  "A link follows its file though that was read late, or not at first."
  (library-tests--here
   (library-tests--with '("B/a.pdf" "B/b.pdf") (list (library-tests--source "B"))
    (cl-flet ((at (name) (expand-file-name (concat "B/" name) library-tests--root))
              (path (id) (file-name-nondirectory (plist-get (library-item id) :path))))
      ;; Its disk was away.
      (rename-file (at "a.pdf") (at "../a.pdf"))
      (let ((id (library-id (at "a.pdf"))))
        (library-tests--await #'library-tests--settled-p)
        (rename-file (at "../a.pdf") (at "a.pdf"))
        (library-tests--refresh)
        (rename-file (at "a.pdf") (at "moved.pdf"))
        (library-tests--refresh)
        (should (equal (path id) "moved.pdf")))
      ;; Renamed before it was read it is not followed, and keeps what is the user's.
      (let ((late nil) (id nil))
        (library-tests--held held
          (setq id (library-id (at "b.pdf")))
          (library-tests--await (lambda () held))
          (setq late (pop held)))
        (library-tag id '("mine") nil)
        (rename-file (at "b.pdf") (at "later.pdf"))
        (library-refresh)
        (library-tests--await (lambda () (not library--scan)))
        (library-tests--arrive late)
        (library-tests--refresh)
        (should (equal (list (path id) (plist-get (library-item id) :tags)) '("b.pdf" ("mine"))))
        ;; What was read is known all the same.
        (rename-file (at "later.pdf") (at "b.pdf"))
        (library-tests--refresh)
        (rename-file (at "b.pdf") (at "last.pdf"))
        (library-tests--refresh)
        (should (equal (path id) "last.pdf")))))))

(ert-deftest library-scan-moves-to-nothing-that-was-there ()
  "Neither a copy known before nor one beside a file two sources have gets an id."
  (library-tests--here
   (library-tests--with nil (list (library-tests--source "B"))
    (cl-flet ((at (name) (expand-file-name name library-tests--root))
              (names () (sort (mapcar (lambda (row) (file-relative-name (car row) library-tests--root)) (library--select "SELECT path FROM items")) #'string<)))
      (library-tests--file "B/a.pdf" "same") (library-tests--file "B/b.pdf" "same") (library-tests--file "B/sub/one.pdf") (library-tests--file "B/sub/two.pdf")
      (library-tests--refresh)
      (let ((a (library-id (at "B/a.pdf"))) (one (library-id (at "B/sub/one.pdf"))))
        (library-tests--await #'library-tests--settled-p)
        (delete-file (at "B/a.pdf"))
        (library-tests--refresh)
        (should (equal (plist-get (library-item a) :path) (at "B/a.pdf")))
        ;; Another source has it now, and there is a copy.
        (copy-file (at "B/sub/one.pdf") (at "B/copy.pdf"))
        (push (list "Sub" :type 'book :folder (at "B/sub")) library-sources)
        (library-tests--refresh)
        (should (equal (plist-get (library-item one) :path) (at "B/sub/one.pdf")))
        (should (equal (names) '("B/a.pdf" "B/b.pdf" "B/copy.pdf" "B/sub/one.pdf" "B/sub/two.pdf")))
        ;; What the item is may be read again between the plan and the write.
        (library--step `(move ,(at "B/sub/one.pdf") "3:what it was" . ,(library-scan-entry (list (at "B/new.pdf") "New") '(nil))))
        (should (equal (plist-get (library-item one) :path) (at "B/sub/one.pdf"))))))))

;; What happens between the plan and the write.  Each `(library-tests--planned
;; BODY...)' scans and does BODY once all is planned and nothing written.
(defmacro library-tests--planned (&rest body)
  "Scan, and evaluate BODY when that is planned."
  `(let ((scan (symbol-function 'library-scan-sources)))
     (cl-letf (((symbol-function 'library-scan-sources) (lambda (&rest arguments) (prog1 (apply scan arguments) ,@body))))
       (library-tests--refresh))))

(ert-deftest library-move-is-off-when-another-is-known-the-same ()
  "Identical files, and which one was renamed is learned after the plan."
  (library-tests--here
   (library-tests--with nil (list (library-tests--source "B"))
    (cl-flet ((at (name) (expand-file-name (concat "B/" name) library-tests--root)))
      (dolist (name '("B/a.pdf" "B/b.pdf")) (library-tests--file name "same"))
      (library-tests--refresh)
      (let ((a (library-id (at "a.pdf"))) (b nil) (late nil))
        (library-tests--await #'library-tests--settled-p)
        (library--write-place '((page . 42)) (float-time) a)
        (library-tests--held held
          (setq b (library-id (at "b.pdf")))
          (library-tests--await (lambda () held))
          (setq late (pop held)))
        (delete-file (at "a.pdf"))
        (rename-file (at "b.pdf") (at "q.pdf"))
        (library-tests--planned (library-tests--arrive late))
        (should (equal (mapcar (lambda (id) (plist-get (library-item id) :path)) (list a b)) (list (at "a.pdf") (at "b.pdf"))))
        (should-not (plist-get (library-tests--at "B/q.pdf") :place)))))))

(ert-deftest library-move-is-off-when-the-files-changed-since ()
  "It is back where it was, or another is where it had gone to."
  (library-tests--here
   (library-tests--with '("B/a.pdf") (list (library-tests--source "B"))
    (cl-flet ((at (name) (expand-file-name (concat "B/" name) library-tests--root)))
      (let ((id (library-id (at "a.pdf"))))
        (library-tests--await #'library-tests--settled-p)
        (rename-file (at "a.pdf") (at "p.pdf"))
        (library-tests--planned (copy-file (at "p.pdf") (at "a.pdf")))
        (should (equal (plist-get (library-item id) :path) (at "a.pdf")))
        (delete-file (at "p.pdf"))
        (rename-file (at "a.pdf") (at "q.pdf"))
        (library-tests--planned (rename-file (at "q.pdf") (at "a.pdf")) (library-tests--file "B/q.pdf" "unrelated"))
        (should (equal (plist-get (library-item id) :path) (at "a.pdf")))
        ;; Nor to one that is another by now, though nothing is where it was.
        (delete-file (at "q.pdf"))
        (library-tests--refresh)
        (rename-file (at "a.pdf") (at "r.pdf"))
        (library-tests--planned (library-tests--file "B/r.pdf" "unrelated"))
        (should (equal (plist-get (library-item id) :path) (at "a.pdf")))
        (should (library-tests--at "B/r.pdf")))))))

(ert-deftest library-move-is-off-when-another-writer-has-its-path ()
  "It scanned later and saw two files the same, so it moved nothing."
  (library-tests--here
   (library-tests--with '("B/a.pdf") (list (library-tests--source "B"))
    (cl-flet ((at (name) (expand-file-name (concat "B/" name) library-tests--root)))
      (let ((id (library-id (at "a.pdf"))))
        (library-tests--await #'library-tests--settled-p)
        (rename-file (at "a.pdf") (at "q.pdf"))
        (library-tests--planned
         (copy-file (at "q.pdf") (at "twin.pdf"))
         (let ((other (sqlite-open library-database)))
           (dolist (name '("q" "twin"))
             (sqlite-execute other "INSERT INTO items (path, title, words, type, source, id) VALUES (?, ?1, ?1, 'book', 'B', ?1)"
                             (list (at (concat name ".pdf")))))
           (sqlite-close other)))
        (should (equal (plist-get (library-item id) :path) (at "a.pdf")))
        (should (library-tests--at "B/q.pdf")))))))

(ert-deftest library-moves-of-one-group-do-not-share ()
  "Each is judged by what those before it in the transaction left."
  (library-tests--here
   (library-tests--with '("B/one.pdf" "B/two.pdf" "B/three.pdf" "B/four.pdf") (list (library-tests--source "B"))
    (cl-flet ((at (name) (expand-file-name (concat "B/" name ".pdf") library-tests--root)))
      (let ((ids (mapcar (lambda (name) (library-id (at name))) '("one" "two" "three" "four")))
            (library--scan (vector nil nil #'ignore nil)) (library-tests--asked nil))
        (cl-mapc (lambda (id digest) (library--do "UPDATE items SET digest = ? WHERE id = ?" digest id)) ids '("1:x" "1:y" "1:same" "1:same"))
        (clrhash library--reads)
        (library--write (mapcar (pcase-lambda (`(,from ,digest ,to)) `(move ,(at from) ,digest . ,(library-scan-entry (list (at to) to) '("B"))))
                                '(("one" "1:x" "new") ("two" "1:y" "new") ("three" "1:same" "other") ("four" "1:same" "other")))
                        library--scan)
        (library-tests--await (lambda () library-tests--asked))
        ;; Two for one path, and two known the same.
        (should (equal (mapcar (lambda (id) (plist-get (library-item id) :path)) ids) (mapcar #'at '("new" "two" "three" "four"))))
        (should (library-tests--at "B/other.pdf")))))))

(ert-deftest library-scan-that-ended-writes-nothing-more ()
  (library-tests--here
   (library-tests--with '("B/a.pdf") (list (library-tests--source "B"))
    (let* ((a (expand-file-name "B/a.pdf" library-tests--root)) (new (expand-file-name "B/new.pdf" library-tests--root))
           (id (library-id a)) (left nil) (timer (symbol-function 'run-with-timer)))
      (library-tests--await #'library-tests--settled-p)
      (rename-file a new)
      (cl-letf (((symbol-function 'run-with-timer)
                 (lambda (seconds repeat function &rest arguments)
                   (if (eq function #'library--write)
                         (progn (setq left (lambda () (apply function arguments))) (isolate-kill library--scan))
                     (apply timer seconds repeat function arguments)))))
        (library-tests--refresh))
      (rename-file new a)
      (funcall left)
      (should (equal (plist-get (library-item id) :path) a))))))

(ert-deftest library-open-tells-each-that-asked-once ()
  "Whatever a callback opens and whatever a viewer does."
  (library-tests--here
   (library-tests--with nil nil
    ;; One that is no more is answered as any other.
    (let ((told nil))
      (library-open "0123456789ab" nil (lambda (&rest what) (push what told)))
      (library-tests--await (lambda () told))
      (should (equal told '((nil "The Library has no item 0123456789ab")))))
    (let ((told nil) (ids (mapcar (lambda (name) (library-add (library-tests--file name (concat name " text")) name)) '("a.txt" "b.txt" "c.txt"))))
      (cl-flet ((then (name) (lambda (buffer why) (push (list name (and buffer (buffer-name buffer)) why) told))))
        (library-open (nth 0 ids) nil (lambda (&rest what)
                                        (apply (then "a") what)
                                        (library-open (nth 2 ids) nil (then "c"))))
        (library-open (nth 1 ids) nil (then "b"))
        (library-tests--await (lambda () (assoc "c" told)))
        (should (equal (reverse told) '(("a" nil "Cancelled") ("b" nil "Cancelled") ("c" "c.txt" nil))))
        (kill-buffer "c.txt")
        (setq told nil)
        (cl-letf (((symbol-function 'bookmark-jump) (lambda (&rest _) (signal 'quit nil))))
          (library-open (nth 0 ids) nil (then "a"))
          (library-tests--await (lambda () told)))
        (should (equal told '(("a" nil "Quit"))))
        ;; One that is told may fail, and the other still opens.
        (setq told nil)
        (library-open (nth 0 ids) nil (lambda (&rest _) (signal 'quit nil)))
        (library-open (nth 1 ids) nil (then "b"))
        (library-tests--await (lambda () told))
        (should (equal told '(("b" "b.txt" nil))))
        ;; Nor does a lock keep it from opening.
        (let ((other (sqlite-open library-database)) (debug-on-error nil))
          (setq told nil)
          (library-open (nth 2 ids) nil (then "c"))
          (sqlite-execute other "BEGIN IMMEDIATE")
          (library-tests--await (lambda () told))
          (sqlite-close other)
          (should (equal told '(("c" "c.txt" nil))))))))))

(ert-deftest library-open-asks-whether-it-is-still-wanted ()
  "Once it is read, before it is shown; who asked is told it was not."
  (library-tests--here
   (library-tests--with '("B/a.txt") nil
    (let* ((file (expand-file-name "B/a.txt" library-tests--root)) (id (library-add file "A")) (told nil) (wanted t))
      (library-open id nil (lambda (&rest what) (setq told what)) (lambda () wanted))
      (setq wanted nil)
      (library-tests--await (lambda () told))
      (should (equal told '(nil "Cancelled")))
      (should-not (get-file-buffer file))))))

;; Defect: what is played from a page beside a player takes the page's window.
(ert-deftest library-open-shows-in-the-window-it-is-told ()
  "The one that was selected stays, and shows what it did."
  (library-tests--here
   (library-tests--with '("B/a.txt") nil
    (let* ((file (expand-file-name "B/a.txt" library-tests--root)) (id (library-add file "A")) (told nil))
      (save-window-excursion
        (delete-other-windows)
        (let* ((here (selected-window)) (shown (window-buffer)) (there (split-window)))
          (library-open id nil (lambda (&rest what) (setq told what)) (lambda () there))
          (library-tests--await (lambda () told))
          (should (equal (buffer-file-name (window-buffer there)) file))
          (should (eq (car told) (window-buffer there)))
          (should (eq (selected-window) here))
          (should (eq (window-buffer here) shown))))))))

(ert-deftest library-open-by-a-viewer-stays-shown ()
  "Of an item whose viewer opens another as it starts, the other is shown."
  (library-tests--here
   (library-tests--with nil nil
    (let ((told nil) (inner (library-add "x:inner" "Inner" :place '((handler . library-tests--inner))))
          (outer (library-add "x:outer" "Outer" :place '((handler . library-tests--outer)))))
      (cl-flet ((then (name) (lambda (buffer why) (push (list name (and buffer (buffer-name buffer)) why) told))))
        (cl-letf (((symbol-function 'library-tests--inner) (lambda (_) (set-buffer (get-buffer-create "inner"))))
                  ((symbol-function 'library-tests--outer)
                   (lambda (_) (library-open inner nil (then "inner")) (set-buffer (get-buffer-create "outer")))))
          (save-window-excursion
            (library-open outer nil (then "outer"))
            (should (equal (buffer-name (window-buffer)) "inner")))
          (should (equal (reverse told) '(("outer" nil "Cancelled") ("inner" "inner" nil))))
          (should-not (buffer-local-value 'library--item (get-buffer "outer")))))
      (mapc #'kill-buffer '("inner" "outer"))))))

;;;; Opening

(ert-deftest library-opens-the-part-a-link-names ()
  "A part is named in any script, is one that is played, and is there."
  (library-tests--here
   (library-tests--with '("S/Show/00 Intro.pdf" "S/Show/01.mp4" "S/Show/Μέρος 2.mp4" "S/Notes/1.pdf")
      (list (library-tests--source "S" :depth 1))
    (let ((shown nil) (told nil) (path (expand-file-name "S/Show/" library-tests--root)))
      (cl-letf (((symbol-function 'bookmark-jump) (lambda (record &rest _) (setq shown (cdr record))))
                ((symbol-function 'library--track) #'ignore))
        (cl-flet ((opened (item fields)
                    (setq told nil shown nil)
                    (library-open item fields (lambda (&rest what) (setq told what)))
                    (library-tests--await (lambda () told))))
          (opened path (library--fields `((filename . ,(concat path "Μέρος 2.mp4")) (time . 23)) path))
          (should (equal (list (alist-get 'filename shown) (alist-get 'time shown)) (list (concat path "Μέρος 2.mp4") 23)))
          (should (equal (alist-get 'parts shown) (list (concat path "01.mp4") (concat path "Μέρος 2.mp4"))))
          ;; Of one that is not there, or none, the time is nobody's; and what
          ;; no player told of was not played.
          (dolist (fields '("filename=./gone.mp4&time=23" "filename=/etc/passwd&time=23" "time=23"))
            (opened path fields)
            (should (equal (list (alist-get 'filename shown) (alist-get 'time shown)) (list (concat path "01.mp4") 0))))
          ;; It was left in a part that is not played, which another viewer showed.
          (library--write-place `((filename . ,(concat library-scan-mark "00 Intro.pdf")) (page . 3) (handler . documents-bookmark-jump))
                                (library--now) (library-id path))
          (opened path nil)
          (should (equal (list (alist-get 'filename shown) (alist-get 'time shown)) (list (concat path "01.mp4") 0)))
          ;; What was read is old when the folder was read again since.
          (library-tests--await #'library-tests--settled-p)
          (library-tests--held held
            (setq told nil)
            (library-open path nil (lambda (&rest what) (setq told what)))
            (library-tests--await (lambda () held))
            (delete-file (concat path "01.mp4"))
            (library--identify (library-id path) path)
            (library-tests--await (lambda () (cdr held)))
            (library-tests--arrive (pop held))
            (library-tests--arrive (pop held))
            (library-tests--await (lambda () held))
            (library-tests--arrive (pop held)))
          (should (equal (alist-get 'filename shown) (concat path "Μέρος 2.mp4")))
          (opened (expand-file-name "S/Notes/" library-tests--root) nil)
          (should (equal shown `((filename . ,(expand-file-name "S/Notes/" library-tests--root)))))))))))

;; Defect: a card, a link or an agent plays again what was finished.
(ert-deftest library-open-goes-on-after-a-finished-part ()
  "With what the page of a show says is next, from where that was left.
Also when the finished one is still open."
  (library-tests--here
   (library-tests--with '("S/Show/Season 0/X.S00E01.mkv" "S/Show/Season 1/X.S01E01.mkv" "S/Show/Season 1/X.S01E02.mkv" "S/Show/Season 2/X.S02E01.mkv" "S/Film/Film.mkv")
      (list (library-tests--source "S" :depth 1))
    (let* ((shown nil) (path (expand-file-name "S/Show/" library-tests--root)) (id (library-id path)) (film (library-id (expand-file-name "S/Film/" library-tests--root)))
           (one "Season 1/X.S01E01.mkv") (two "Season 1/X.S01E02.mkv") (last "Season 2/X.S02E01.mkv") (special "Season 0/X.S00E01.mkv"))
      (cl-letf (((symbol-function 'bookmark-jump) (lambda (record &rest _) (setq shown (cdr record))))
                ((symbol-function 'library--track) #'ignore))
        (cl-labels ((left (id part time)
                      (library--write-place `((filename . ,(concat library-scan-mark part)) (time . ,time) (duration . 100)) (library--now) id))
                    (opened (id &optional fields)
                      (let ((told nil))
                        (setq shown nil)
                        (library-open id fields (lambda (&rest what) (setq told what)))
                        (library-tests--await (lambda () told))
                        (and shown (list (string-remove-prefix (plist-get (library-item id) :path) (alist-get 'filename shown)) (alist-get 'time shown) (length (alist-get 'parts shown)))))))
          (library--do "UPDATE items SET type = CASE id WHEN ? THEN 'series' ELSE 'film' END" id)
          (left id two 30)
          (left id one 85)
          (should (equal (opened id) (list one 85.0 4)))
          ;; The player goes on in the order of the page.
          (should (equal (alist-get 'parts shown) (mapcar (lambda (part) (concat path part)) (list one two last special))))
          (library-part-done id (list one))
          (should (equal (opened id) (list two 30.0 4)))
          (should (eq (alist-get 'handler shown) 'romacs-media-bookmark-jump))
          (should (equal (opened id (format "filename=./%s&time=7" (url-hexify-string one))) (list one 7 4)))
          ;; The specials are after the last season, not before the first.
          (library-part-done id (list two last))
          (left id last 97)
          (should (equal (opened id) (list special 0 4)))
          ;; What is beside a film is not what is next, nor plays after it.
          (library-tests--file "S/Film/Trailer.mkv")
          (left film "Film.mkv" 95)
          (library-part-done film '("Film.mkv"))
          (should (equal (opened film) (list "Film.mkv" 95.0 1)))
          (left id special 12)
          (library-part-done id (list one two last))
          (with-temp-buffer
            (let ((part last) (time 98))
              (setq-local bookmark-make-record-function (lambda () `("x" (filename . ,(concat path part)) (time . ,time) (duration . 100))))
              (setq library--item (cons id path))
              (should (equal (opened id) (list special 12.0 4)))
              ;; What is open and not finished is where it is, and not opened.
              (setq part special)
              (let ((said nil))
                (cl-letf (((symbol-function 'library--say-opening) (lambda (&rest _) (setq said t)))) (should-not (opened id)))
                (should-not said))))))))))

(ert-deftest library-open-goes-back-to-the-place ()
  "An item opens where it was left, by its id or a link, after a move too."
  (library-tests--here
   (library-tests--with '("B/a.txt") nil
    (let* ((file (library-tests--file "B/a.txt" (make-string 500 ?x))) (id (library-add file "A" :type 'book :tags '("mine"))) (told nil))
      (cl-flet ((opened (&rest arguments)
                  (setq told nil)
                  (apply #'library-open (append arguments (list (lambda (&rest what) (setq told what)))))
                  (library-tests--await (lambda () told))
                  (car told)))
        (with-current-buffer (opened id nil) (goto-char 300) (kill-buffer))
        (with-current-buffer (opened id nil) (should (= (point) 300)) (kill-buffer))
        (should (equal (mapcar (lambda (item) (plist-get item :title)) (library-continue 5)) '("A")))
        (should (string-match-p (format "\\`\\[\\[library:%s::position=300\\]\\[A\\]\\]\\'" id) (library-link id)))
        (with-current-buffer (opened id "position=20&handler=kill-emacs")
          (should (and (= (point) 20) (equal buffer-file-name file)))
          (kill-buffer))
        ;; Followed, a link says what it can, and the last of what it says twice.
        (library-follow (concat id "::nonsense&position=1&position=20&line=%zz"))
        (library-tests--await (lambda () (library--request-done library--awaited)))
        (with-current-buffer (get-file-buffer file) (should (= (point) 20)) (kill-buffer))
        (with-current-buffer (opened id "position=20&filename=/etc/passwd") (should (equal buffer-file-name file)) (kill-buffer))
        ;; One asked for later is the one shown.
        (let ((first nil) (other (library-tests--file "B/b.txt")))
          (library-open id nil (lambda (&rest what) (push what first)))
          (with-current-buffer (opened (library-add other "B") nil) (should (equal buffer-file-name other)) (kill-buffer))
          (should-not (get-file-buffer file))
          (should (equal first '((nil "Cancelled")))))
        (delete-file file)
        (should-not (opened id nil))
        (should (stringp (cadr told)))
        (library-done id)
        (should (equal (mapcar (lambda (item) (plist-get item :title)) (library-continue 5)) '("B"))))))))

(ert-deftest library-open-again-stays-where-it-is ()
  "An item still open is not taken back to where it was last saved."
  (library-tests--here
   (library-tests--with nil nil
    (let ((id (library-add (library-tests--file "a.txt" (make-string 500 ?x)) "A")) (told nil))
      (cl-flet ((opened ()
                  (setq told nil)
                  (library-open id nil (lambda (&rest what) (setq told what)))
                  (library-tests--await (lambda () told))
                  (car told)))
        (with-current-buffer (opened) (goto-char 200) (library-save) (goto-char 300))
        (with-current-buffer (opened) (should (= (point) 300)))
        ;; And that is still to be saved.
        (with-current-buffer (car told) (library-save) (kill-buffer))
        (with-current-buffer (opened) (should (= (point) 300)) (kill-buffer)))))))

(ert-deftest library-manual-left-for-another-is-left ()
  "Both show in one buffer, and the place in one is not the other's."
  (library-tests--here
   (library-tests--with nil nil
    (let ((id (library-add "info:(one)" "One" :type 'manual)) (file "/i/one.info"))
      (with-temp-buffer
        (setq-local bookmark-make-record-function (lambda () `("x" (filename . ,file) (info-node . ,(buffer-string)))))
        (insert "Top")
        (library--track id "info:(one)")
        (insert " two")
        (library-save)
        (should (eq (library--live id "info:(one)") (current-buffer)))
        ;; A part that is another item's now is not in this one.
        (let ((library--item '("c" . "/c/")) (bookmark-make-record-function (lambda () '("x" (filename . "/c/A/1.mp4")))))
          (should (eq (library--live "c" "/c/" '("A/1.mp4" "2.mp4")) (current-buffer)))
          (should-not (library--live "c" "/c/" '("2.mp4"))))
        (setq file "/i/other.info")
        (insert " three")
        (library-save)
        (should-not (library--live id "info:(one)")))
      (should (equal (alist-get 'info-node (plist-get (library-item id) :place)) "Top two"))))))

(ert-deftest library-document-in-a-folder-is-no-place-of-it ()
  "A course goes on in what it plays, whatever is read in it meanwhile."
  (library-tests--here
   (library-tests--with '("B/C/1.mp4") (list (library-tests--source "B" :depth 1))
    (let* ((folder (expand-file-name "B/C/" library-tests--root)) (id (library-id folder)) (noninteractive nil)
           (place `((filename . ,(concat folder "1.mp4")) (time . 60) (duration . 90))))
      (library--write-place (library-scan-swap place folder library-scan-mark) 5.0 id)
      (with-current-buffer (find-file-noselect (library-tests--file "B/C/notes.txt" "Notes"))
        (library--visited)
        (goto-char 3)
        (library-save-all)
        (kill-buffer))
      (should (equal (plist-get (library-item id) :place) place))))))

(ert-deftest library-tags-an-item-that-another-moves ()
  "The tag is the item's, not that of what lies where it was."
  (library-tests--here
   (library-tests--with '("B/a.pdf") (list (library-tests--source "B"))
    (let* ((id (library-id (expand-file-name "B/a.pdf" library-tests--root))) (other (sqlite-open library-database)) (tags (symbol-function 'library-scan-tags)))
      (unwind-protect
          (cl-letf (((symbol-function 'library-scan-tags)
                     (lambda (list)
                       (when (member "mine" list) (sqlite-execute other "UPDATE items SET path = path || '.moved'"))
                       (funcall tags list))))
            (library-tag id '("mine") '("old")))
        (sqlite-close other))
      (should (member "mine" (plist-get (library-item id) :tags)))
      (library-tag id nil '("mine"))
      (should-not (member "mine" (plist-get (library-item id) :tags)))))))

(ert-deftest library-notes-many-reads-in-turns ()
  "What a worker read of many is noted a little at a time, all of it."
  (library-tests--here
   (library-tests--with nil nil
    (let ((turns 0) (reads nil) (digests nil) (n 2000))
      (with-sqlite-transaction (library--database)
        (dotimes (i n)
          (let ((id (format "i%d" i)) (path (format "/x/%d.pdf" i)))
            (library--do "INSERT INTO items (id, path, title, words, digest) VALUES (?, ?, 'x', 'x', '')" id path)
            (push (library--read id path) reads)
            (push (cons path (format "d%d" i)) digests))))
      (setq library--reading (vector nil digests #'ignore nil))
      (cl-letf* ((note (symbol-function 'library--note-reads))
                 ((symbol-function 'library--note-reads)
                  (lambda (&rest arguments) (cl-incf turns) (apply note arguments))))
        (library--read-done library--reading reads)
        (should library--reading)
        (library-tests--await #'library-tests--settled-p))
      (should (> turns 1))
      (should (equal (library--select "SELECT count(*) FROM items WHERE digest = 'd' || substr(id, 2)") `((,n))))
      ;; Another has the database: none is waited for, and each can be read again.
      (let ((other (sqlite-open library-database)))
        (sqlite-execute other "BEGIN IMMEDIATE")
        (unwind-protect
            (let ((read (library--read "i1" "/x/1.pdf")))
              (setq library--reading t)
              (library--note-reads (list read) #s(hash-table test equal data ("/x/1.pdf" "late")))
              (should-not (or library--reading (gethash "i1" library--reads))))
          (sqlite-execute other "ROLLBACK")
          (sqlite-close other)))
      ;; Nor does a quit keep the next from being read.
      (setq library--reading t)
      (cl-letf (((symbol-function 'library--identified) (lambda (&rest _) (signal 'quit nil))))
        (library--note-reads (list (library--read "i1" "/x/1.pdf")) (make-hash-table)))
      (should-not (or library--reading (gethash "i1" library--reads)))))))

(ert-deftest library-late-read-leaves-what-another-found ()
  "Another Romacs that read the file later knows better what it is."
  (library-tests--here
   (library-tests--with '("B/a.pdf") (list (library-tests--source "B"))
    (let* ((path (expand-file-name "B/a.pdf" library-tests--root)) (id (library-id path)))
      (library-tests--await #'library-tests--settled-p)
      (cl-flet ((digest () (caar (library--select "SELECT digest FROM items WHERE id = ?" id))))
        (let ((read (library--read id path)))
          (library--do "UPDATE items SET digest = 'theirs' WHERE id = ?" id)
          (library--identified read "ours")
          (should (equal (digest) "theirs"))
          (library--identified (library--read id path) "new")
          (should (equal (digest) "new")))
        ;; A file that is visited is read again, whatever it was.
        (let ((noninteractive nil))
          (with-current-buffer (find-file-noselect path) (library--visited) (kill-buffer)))
        (library-tests--await #'library-tests--settled-p)
        (should-not (equal (digest) "new")))))))

(ert-deftest library-saves-later-what-a-lock-keeps-out ()
  "A place met by another's lock holds nothing up and is saved once that goes."
  (library-tests--here
   (library-tests--with nil nil
    (let ((other nil) (library--left nil) (debug-on-error nil))
      (cl-flet ((opened (name)
                  (let ((told nil))
                    (library-open (library-add (library-tests--file name (make-string 500 ?x)) name) nil (lambda (&rest what) (setq told what)))
                    (library-tests--await (lambda () told))
                    (car told)))
                (position (name) (alist-get 'position (plist-get (library-tests--at name) :place))))
        (let ((gone (opened "a.txt")) (live (opened "b.txt")) (start (float-time)))
          (with-current-buffer live (goto-char 200))
          (setq other (sqlite-open library-database))
          (sqlite-execute other "BEGIN IMMEDIATE")
          (with-current-buffer gone (goto-char 300) (kill-buffer))
          (library-save-all)
          (should-not (buffer-live-p gone))
          (should (< (- (float-time) start) 2))
          (should-not (position "a.txt"))
          (sqlite-execute other "ROLLBACK")
          (sqlite-close other)
          (library-save-all)
          (should (equal (list (position "a.txt") (position "b.txt")) '(300 200)))
          (should-not library--left)
          (kill-buffer live)
          ;; One saved elsewhere in between stays, though that is seen by none before.
          (setq other (sqlite-open library-database)
                library--left (list (list #'library--write-place '((position . 45)) (float-time) (plist-get (library-tests--at "a.txt") :id))))
          (let ((write (symbol-function 'library--do)))
            (cl-letf (((symbol-function 'library--do)
                       (lambda (&rest arguments)
                         (sqlite-execute other "UPDATE items SET place = '((position . 99))', opened = ?" (list (float-time)))
                         (apply write arguments))))
              (library--save-left)))
          ;; It was not to be known at first, and is as it is tried again.
          (library--save-left)
          (sqlite-close other)
          (should (= (position "a.txt") 99))
          (should-not library--left)))))))

(ert-deftest library-keeps-what-is-visited ()
  "A file opened anywhere goes on where it was left, unless none are kept."
  (library-tests--here
   (library-tests--with nil nil
    (let ((file (library-tests--file "B/a.txt" (make-string 500 ?x))))
      (cl-flet ((visit (then) (with-current-buffer (find-file-noselect file)
                                (library--visited) (prog1 (funcall then) (kill-buffer)))))
        (visit #'ignore)
        (let ((noninteractive nil))
          (let ((library-keep-visits nil)) (visit #'ignore))
          (should-not (library-item file))
          (visit (lambda () (goto-char 300)))
          (should (= (visit #'point) 300))
          (should (equal (plist-get (library-item file) :title) "a"))))))))

(ert-deftest library-saves-in-the-middle-of-a-scan ()
  "What the user saves while a scan is being written is there after it."
  (library-tests--here
   (library-tests--with (cl-loop for i to 60 collect (format "B/Old/%02d.pdf" i)) (list (library-tests--source "B"))
    (let* ((path (expand-file-name "B/Old/00.pdf" library-tests--root)) (id (library-id path)) (pieces 0) (library-scan--piece 1)
           (take (symbol-function 'library--write)))
      (library-tests--await #'library-tests--settled-p)
      (let ((library-tag-names '(("old" . "ancient"))))
        (cl-letf (((symbol-function 'library--write)
                   (lambda (steps worker)
                     (when (= (cl-incf pieces) 3)
                       (library-tag id '("mid") nil)
                       (library--do "UPDATE items SET place = '((page . 9))', opened = 5 WHERE id = ?" id))
                     (funcall take steps worker))))
          (library-tests--refresh)))
      (should (> pieces 5))
      (let ((item (library-item id)))
        (should (equal (list (sort (plist-get item :tags) #'string<) (plist-get item :place) (plist-get item :opened))
                       '(("ancient" "mid") ((page . 9)) 5.0))))
      (should (equal (assoc "ancient" (library-count-by 'tag)) '("ancient" . 61)))))))

(ert-deftest library-lookups-make-no-database ()
  "Who never used the Library has none for a link looked up in it."
  (let* ((folder (make-temp-file "library-tests-" t)) (library--connection nil)
         (library-database (expand-file-name "of/library.sqlite" folder)))
    (unwind-protect
        (progn
          (should (equal (list (library-count-stored (library-query "")) (library-count-values 'tag)) '(0 0)))
          (should-not (or (library-item "0123456789ab") (library-continue 5) (library-count-by 'tag)
                          (library-count-by 'type (library-query "tag:x bones"))))
          (should (equal (mapcar #'cadr (nth 2 (library-query-complete "is:" 3))) '(0 0 0)))
          (should-not (library-follow "0123456789ab::page=1"))
          (should-not (library-link-target "0123456789ab::page=1"))
          (should-not (directory-files folder nil "of"))
          (library-add "https://example.org/" "A page")
          (should (file-exists-p library-database)))
      (when library--connection (sqlite-close (cdr library--connection)))
      (delete-directory folder t))))

(ert-deftest library-links-have-an-id-and-no-empty-place ()
  (should (equal (mapcar #'library-link-parts '("ab12" "ab12::page=1" "::page=1" "ab12::" "" "ab12:page=1"))
                 '(("ab12") ("ab12" . "page=1") nil nil nil nil)))
  (dolist (link '("::page=1" "ab12::"))
    (should (string-prefix-p "Not a link" (cadr (should-error (library-follow link) :type 'user-error))))))

(ert-deftest library-link-target-says-the-link-and-keeps-nothing ()
  "A bad link is an error, one to nothing is nil, and looking writes nothing."
  (library-tests--here
   (library-tests--with '("B/a.pdf") (list (library-tests--source "B"))
    (let* ((path (expand-file-name "B/a.pdf" library-tests--root)) (id (plist-get (library-item path) :id))
           (before (library--select "SELECT * FROM items")))
      (should (equal (library-link-target (concat id "::page=16&info-node=A%26B%20%CE%B1&page=7"))
                     `(,(library-item id) ("page" . "16") ("info-node" . "A&B α") ("page" . "7"))))
      (dolist (link (list "::page=1" (concat id "::page") (concat id "::page=%zz") "0123456789ab::16"
                          (concat id "::page=16\nbogus") (concat id "::page=16\r") (concat id "\n")))
        (should-error (library-link-target link) :type 'user-error))
      ;; A path is no id, though an item is there.
      (should-not (or (library-link-target "0123456789ab::page=1") (library-link-target path)))
      (should-not (or library--reading library--unread))
      (should (equal (library--select "SELECT * FROM items") before))))))

(defun library-tests--study (sources)
  "Open the study SOURCES of a heading: (FILE PLACE PAGES), or what it says."
  (save-window-excursion
    (with-temp-buffer
      (org-mode)
      (insert (format "* Topic\n:PROPERTIES:\n:STUDY_SOURCES: %s\n:END:\n" sources))
      (goto-char (point-min))
      (condition-case err
          (progn (documents-open-study-sources)
                 (prog1 (list buffer-file-name (documents--place) (and documents-study-mode documents-study--pages))
                   (kill-buffer)))
        (user-error (cadr err))))))

(ert-deftest library-citation-in-a-study-heading-follows-its-document ()
  "The document moved and another at its old path, it opens the one cited."
  (library-tests--here
   (library-tests--with '("B/a.pdf") (list (library-tests--source "B"))
    (let* ((old (expand-file-name "B/a.pdf" library-tests--root)) (new (expand-file-name "B/Moved/a.pdf" library-tests--root))
           (documents-database (expand-file-name "documents.sqlite" library-tests--root)) (documents-store--connection nil)
           ;; Org keeps a file there.
           (temporary-file-directory library-tests--root) (id (library-id old)))
      (unwind-protect
          (cl-flet ((study (fields &optional pages) (library-tests--study (format "[[library:%s%s][A, p. 16]] %s" id fields (or pages ""))))
                    (left () (let ((item (library-item id))) (list (alist-get 'page (plist-get item :place)) (plist-get item :opened)))))
            (library-tests--await #'library-tests--settled-p)
            (library--write-place `((filename . ,library-scan-mark) (page . 4)) 5.0 id)
            (make-directory (file-name-directory new))
            (rename-file old new)
            (library-tests--refresh)
            (library-tests--file "B/a.pdf" "%PDF another")
            (library-tests--refresh)
            (should (equal (study "::page=16&time=9") `(,new (16 . 0) nil)))
            ;; Of no page, it says none: not the 4 it was left at.
            (should (equal (documents-study-link-place (concat "library:" id)) (list new nil nil)))
            (should (equal (study "::page=16" "pp. 9, 7") `(,new (9 . 0) (9 7))))
            ;; As the Library itself links to where the viewer is.
            (should (equal (study (concat "::" (library--fields `((filename . ,new) (page . 3) (top . 80.25) (pages . 20)) new)))
                           `(,new (3 . 80.25) nil)))
            (dolist (fields '("::page=0" "::page=1.5" "::page=2&page=3" "::page=2&top=1.2.3" "::page=2&top=1&top=2" "::top=80"))
              (should (stringp (study fields))))
            (should (equal (left) '(4 5.0)))
            ;; Gone, it is not the other, which was seen where it was.
            (let ((other (documents-store-identity old)))
              (delete-file new)
              (documents-store-visit other new "Other" 1)
              (documents-store-visit other old "Other" 1))
            (should (equal (documents-link-file new) old))
            (should (string-prefix-p "Cannot read a at" (study "::page=16")))
            (library--do "DELETE FROM items WHERE id = ?" id)
            (should (equal (study "::page=16") "No document found for A, p. 16")))
        (when documents-store--connection (sqlite-close (cdr documents-store--connection))))))))

(ert-deftest library-links-to-a-manual-go-there ()
  "Info calls a manual by a name, which is no part of the item."
  (library-tests--here
   (library-tests--with nil nil
    (let ((id (library-add "(elisp)" "Elisp" :place '((filename . "elisp") (info-node . "Buffers") (handler . Info-bookmark-jump)))) (jumped nil))
      (should (string-match "::\\(.*?\\)\\]" (library-link id)))
      (let ((fields (match-string 1 (library-link id))))
        (should-not (string-search "filename" fields))
        (setq jumped (library--with-fields (plist-get (library-item id) :place) (library--read-fields fields) "(elisp)"))
        (should (equal (list (alist-get 'info-node jumped) (alist-get 'filename jumped)) '("Buffers" "elisp"))))))))

(ert-deftest library-place-tells-the-part-and-the-time ()
  (cl-flet ((left (&rest place) (library-place-text (list :path "/x/" :place place))))
    (should (equal (left '(time . 870.4) '(duration . 3120)) "14:30 of 52:00"))
    (should (equal (left '(time . 870) '(duration . 3120) '(part . 0) '(parts-count . 1)) "14:30 of 52:00"))
    ;; By its file's name, as the page has it: a number of an order may be of another by now.
    (cl-flet ((named (type file time) (library-place-text `(:path "/x/" :type ,type :place ((filename . ,(concat "/x/" file)) (time . ,time) (part . 2) (parts-count . 9))))))
      (should (equal (named 'series "Season 1/X.S01E04.mkv" 870) "S1 E4 · 14:30"))
      (should (equal (named 'course "2 - More/05 Oars.mp4" 870) "lesson 5 · 14:30"))
      (should (equal (named 'audiobook "The Mast.mp3" 0) "The Mast"))
      (should (equal (named 'film "Film/Making Of.mkv" 0) "Making Of")))
    (should-not (left '(time . 0) '(duration . 3120)))))

(ert-deftest library-parts-say-season-number-and-title ()
  (pcase-dolist (`(,part . ,said)
                 '(("The.Show.S02.1080p-X/The.Show.S02E05.The.Long.Way.1080p.WEB-X.mkv" "Season 2" "5" "The Long Way")
                   ("Show (2021) S01E03 A Tale of Two (1080p NF Webrip x265 - X)[Y].mkv" "Season 1" "3" "A Tale of Two")
                   ("S/The Show - S01.E05 - Some Street 1080p WebRip [X].mkv" "Season 1" "5" "Some Street")
                   ("The.Show.S01E07.1080p.BluRay-X.mkv" "Season 1" "7" "")
                   ("The.Show.S01E01-E02.Pilot.720p.mkv" "Season 1" "1-2" "Pilot")
                   ("Extras/The.Show.S00E01.Making.Of.mkv" "Specials" "1" "Making Of")
                   ("The.Planet.E06.Ice.Worlds.1080p.WEB.mkv" nil "6" "Ice Worlds")
                   ("[Group] The Show - 18v2 (720p) [DA60822B].mkv" nil "18" "")
                   ("02. More/[Group]_The_Show_-_13_[BDFD3AB0].mkv" "02. More" "13" "")
                   ("01 - Start/001 Welcome.mp4" "01 - Start" "1" "Welcome")
                   ("12_of_15_-_A_Lecture.mp3" nil "12" "A Lecture")
                   ("01 - E10 Fuel.mp4" nil "1" "E10 Fuel")
                   (" 30.A Lesson – More.mp4" nil "30" "A Lesson – More")
                   ("The Book - Part 07.mp3" nil nil "The Book - Part 07")
                   ("Side 9/013.mp3" "Side 9" nil "013")))
    (should (equal (cons part said) (cons part (library-parts-named part)))))
  ;; Two that would read the same say what they are.
  (should (equal (mapcar #'cadddr (library-parts-all-named '("1 - Intro [English].mp4" "1 - Intro [Greek].mp4" "2 - End.mp4" "A/S01E01.mkv" "B/S01E01.mkv")))
                 '("1 - Intro [English].mp4" "1 - Intro [Greek].mp4" "End" "A/S01E01.mkv" "B/S01E01.mkv"))))

(ert-deftest library-parts-next-is-what-to-go-on-with ()
  "Of three seasons and a special, as DONE says when each was, LEFT in one."
  (let* ((files '("Extras/X.S00E01.mkv" "S1/X.S01E01.mkv" "S1/X.S01E02.mkv" "S1/X.S01E03.mkv" "S2/X.S02E01.mkv" "S10/X.S10E01.mkv"))
         (parts (library-parts-in-order files)))
    (cl-flet ((next (left &rest done)
                (let ((kept (make-hash-table :test #'equal)))
                  (pcase-dolist (`(,part . ,facts) done) (puthash (nth part parts) facts kept))
                  (seq-position parts (library-parts-next parts kept (and left (if (stringp left) left (nth left parts))))))))
      (pcase-dolist (`(,what ,is . ,said)
                     '(("nothing was watched" 0 nil)
                       ("stopped in one" 1 1 (0 5.0) (1 nil 30 100))
                       ("stopped in one, others done after it" 1 1 (1 nil 30 100) (3 9.0))
                       ("finished one, the next still loading" 1 1 (0 5.0))
                       ("finished one and stopped there" 2 1 (0 5.0) (1 6.0))
                       ("finished a season" 3 2 (0 5.0) (1 6.0) (2 7.0))
                       ("a hole before what was watched last" 4 3 (0 5.0) (1 6.0) (3 7.0))
                       ("what is after is done already" 4 1 (0 5.0) (1 9.0) (2 6.0) (3 7.0))
                       ("the end, with a hole" 2 5 (0 1.0) (1 2.0) (3 3.0) (4 4.0) (5 5.0))
                       ("the last season, and then the special" 5 4 (0 1.0) (1 2.0) (2 3.0) (3 3.0) (4 4.0))
                       ("all of it" 0 5 (0 1.0) (1 2.0) (2 3.0) (3 3.0) (4 4.0) (5 5.0))
                       ("all of it, and the first again" 1 0 (0 9.0) (1 2.0) (2 3.0) (3 3.0) (4 4.0) (5 5.0))
                       ("all of it, and stopped in one again" 2 2 (0 9.0) (1 2.0) (2 nil 30 100) (3 3.0) (4 4.0) (5 5.0))
                       ("done by hand, never played" 2 nil (0 5.0) (1 5.0))
                       ("the file it was left in is gone" 1 "S1/gone.mkv" (0 5.0))))
        (should (equal (list what is) (list what (apply #'next said))))))))

;; Defect: one season twice, or two groups of one name of which one is not seen.
(ert-deftest library-parts-are-in-one-group-of-each-kind ()
  "A season is its number, wherever that is read, and what is in no folder is
in none that a folder can be."
  (pcase-dolist (`(,files . ,groups)
                 '((("Other/Alpha.mkv" "Root.mkv" "S01E01.mkv") (1 "S01E01.mkv") ("Other" "Other/Alpha.mkv") (other "Root.mkv"))
                   (("Season 01/01 - Pilot.mp4" "Season 01/A.Show.S01E02.Two.mkv" "Season 01/E03.mkv")
                    (1 "Season 01/01 - Pilot.mp4" "Season 01/A.Show.S01E02.Two.mkv" "Season 01/E03.mkv"))
                   (("S2/E01.mkv" "Season 2004/E01.mkv" "Specials/01 - Extra.mkv" "X.S00E02.mkv" "X.S01E01.mkv")
                    (1 "X.S01E01.mkv") (2 "S2/E01.mkv") (2004 "Season 2004/E01.mkv") (0 "Specials/01 - Extra.mkv" "X.S00E02.mkv"))))
    (let ((made (library-parts-grouped (library-parts-all-named files))))
      (should (equal (mapcar (lambda (group) (cons (car group) (mapcar #'car (cdr group)))) made) groups))
      (should (equal (library-parts-in-order files) (apply #'append (mapcar #'cdr groups)))))))

(ert-deftest library-parts-are-kept-each ()
  "Each keeps where it was left and is done once most of it played.
The player goes on by itself, and nothing is saved between."
  (library-tests--here
   (library-tests--with '("S/Show/1.mp4" "S/Show/2.mp4") (list (library-tests--source "S" :depth 1))
    (let* ((path (expand-file-name "S/Show/" library-tests--root)) (id (library-id path)) (read nil) (library--left nil))
      (cl-flet ((kept (part) (gethash part (library-parts-kept (library-item id))))
                (plays (index time) (romacs-media--status `((index . ,index) ,@(and time `((time . ,time) (duration . 100)))))))
        (library-parts-read id (lambda (&rest what) (setq read what)))
        (library-tests--await (lambda () read))
        (should (equal read '(("1.mp4" "2.mp4") nil)))
        ;; Left there by a Romacs that kept no parts.
        (library--do "UPDATE items SET place = ? WHERE id = ?"
                     (prin1-to-string `((filename . ,(concat library-scan-mark "2.mp4")) (time . 66) (duration . 100))) id)
        (should (equal (kept "2.mp4") '(nil 66 100 nil)))
        (with-temp-buffer
          (setq major-mode 'romacs-media-mode romacs-media--playlist (vector (concat path "1.mp4") (concat path "2.mp4"))
                romacs-media--source (concat path "1.mp4"))
          (setq-local bookmark-make-record-function #'romacs-media-bookmark-record)
          (library--track id path)
          (plays 0 47) (plays 0 48) (plays 1 nil) (plays 1 70)
          (should (equal (kept "1.mp4") '(nil 48.0 100.0 nil)))
          (plays 0 nil)
          ;; It is still loading: the other is what was played last.
          (library-save)
          (should (equal (kept "1.mp4") '(nil 48.0 100.0 nil)))
          (should (equal (let-alist (plist-get (library-item id) :place) (list .filename .time)) (list (concat path "2.mp4") 70)))
          ;; Going there is not playing it.
          (plays 0 48) (plays 0 94) (plays 0 94)
          (romacs-media--status '((index . 0) (time . 99) (duration . 100) (pause . t)))
          (plays 0 94)
          (should-not (car (kept "1.mp4")))
          (plays 0 94.5) (plays 1 nil)
          (should (car (kept "1.mp4")))
          ;; The one it went on to cannot be played.
          (should (library-playing id))
          (romacs-media--status '((track-error . "No such codec")))
          (should-not (library-playing id))
          (set-buffer-modified-p nil))
        ;; What was left before is saved after, once a lock is gone.
        (library--write-place `((filename . ,(concat library-scan-mark "2.mp4")) (time . 11) (duration . 100)) 1.0 id)
        (should (equal (kept "2.mp4") '(nil 70.0 100.0 nil)))
        (library-part-done id '("1.mp4") t)
        (should-not (car (kept "1.mp4"))))))))

;; Defect: the page chooses one episode, and what is opened is the first.
(ert-deftest library-open-goes-on-when-the-last-file-is-gone ()
  "With what the page says is next, from where that one was left."
  (library-tests--here
   (library-tests--with '("S/Show/1.mp4" "S/Show/2.mp4" "S/Show/3.mp4") (list (library-tests--source "S" :depth 1))
    (let* ((path (expand-file-name "S/Show/" library-tests--root)) (id (library-id path)) (shown nil) (told nil))
      (library--write-place `((filename . ,(concat library-scan-mark "3.mp4")) (time . 40) (duration . 100)) 1.0 id)
      (library--write-place `((filename . ,(concat library-scan-mark "4.mp4")) (time . 95) (duration . 100)) 2.0 id)
      (library-part-done id '("2.mp4"))
      (library--do "UPDATE items SET type = 'series'")
      (cl-letf (((symbol-function 'bookmark-jump) (lambda (record &rest _) (setq shown (cdr record))))
                ((symbol-function 'library--track) #'ignore))
        (library-open id nil (lambda (&rest what) (setq told what)))
        (library-tests--await (lambda () told)))
      (should (equal (list (alist-get 'filename shown) (alist-get 'time shown)) (list (concat path "3.mp4") 40.0)))))))

(ert-deftest library-progress-is-told-only-when-known ()
  (cl-flet ((far (&rest place) (library-progress (list :path "/x" :place place))))
    (should (= (far '(page . 5) '(pages . 10)) 0.5))
    (should (= (far '(time . 30) '(duration . 60) '(part . 1) '(parts-count . 4)) 0.375))
    (should-not (or (far '(page . 5)) (far '(time . 30)) (far '(position . 3))))))

(ert-deftest library-manuals-failed-scan-keeps-rows-while-empty-drops-them ()
  "A manuals scan that fails keeps old rows; a real empty one drops them.
A readable Info `dir' and a zero exit from `man -k .' independently
authorize removal of absent rows of their own kind."
  (require 'library-manuals)
  (let* ((bin (make-temp-file "library-manuals-bin-" t))
         (no-info (list (expand-file-name "no-info" bin)))
         (good (expand-file-name "man-good" bin))
         (empty (expand-file-name "man-empty" bin))
         (broken (expand-file-name "man-broken" bin)))
    (unwind-protect
        (progn
          (write-region "#!/bin/sh\necho 'demo (1) - a tool'\n" nil good nil 'silent)
          (write-region "#!/bin/sh\nexit 0\n" nil empty nil 'silent)
          (write-region "#!/bin/sh\necho 'partial (1) - unfinished'\nexit 16\n" nil broken nil 'silent)
          (dolist (script (list good empty broken)) (set-file-modes script #o755))
          (library-tests--here
            (library-tests--with nil `(("Manuals" :scan library-manuals-scan :directories ,no-info :program ,good))
              (should (library-item "man:demo(1)"))
              ;; Failed man (non-zero exit) with no readable Info dir keeps old rows.
              (setq library-sources `(("Manuals" :scan library-manuals-scan :directories ,no-info :program ,broken)))
              (library-tests--refresh)
              (should (library-item "man:demo(1)"))
              ;; Successful Info must refresh without deleting failed man rows.
              (write-region "* Demo: (demo).  A guide.\n" nil (expand-file-name "dir" bin) nil 'silent)
              (setq library-sources `(("Manuals" :scan library-manuals-scan :directories (,bin) :program ,broken)))
              (library-tests--refresh)
              (should (library-item "info:(demo)Top"))
              (should-not (library-item "man:partial(1)"))
              (should (library-item "man:demo(1)"))
              ;; Real empty result (man exits 0 with no output) drops unkept rows.
              (setq library-sources `(("Manuals" :scan library-manuals-scan :directories ,no-info :program ,empty)))
              (library-tests--refresh)
              (should-not (library-item "man:demo(1)"))
              (should (library-item "info:(demo)Top")))))
      (delete-directory bin t))))

(defun library-tests--scan-raw-title (_plist)
  "A scan source returning one row with a raw byte in its title and one clean row."
  (list (list "man:bad(1)" (decode-coding-string "Bad \351 page" 'utf-8) :type 'manual)
        (list "man:good(1)" "Good page" :type 'manual)))

(ert-deftest library-scan-skips-row-with-raw-bytes-in-title-without-aborting ()
  "A row with a raw byte in its title is skipped without failing other sources."
  (library-tests--here
    (library-tests--with '("Books/Clean.pdf")
        (list (library-tests--source "Books")
              '("Manuals" :scan library-tests--scan-raw-title))
      (should (library-tests--at "Books/Clean.pdf"))
      (should (library-item "man:good(1)"))
      (should-not (library-item "man:bad(1)")))))

(ert-deftest library-parts-read-does-not-keep-unkept-and-reports-deleted ()
  "Listing parts leaves an unkept folder unkept and calls THEN if it disappears."
  (library-tests--here
    (library-tests--with '("Shows/Course/1.mp4")
        (list (library-tests--source "Shows" :type 'series :depth 1))
      (let* ((path (file-name-as-directory (expand-file-name "Shows/Course" library-tests--root)))
             (id (plist-get (library-item path) :id))
             (got nil))
        (library-parts-read id (lambda (parts why) (setq got (list parts why))))
        (library-tests--await (lambda () got))
        (should (equal (car got) '("1.mp4")))
        (should-not (caar (library--select "SELECT digest FROM items WHERE id = ?" id)))
        ;; Deleting the item while a probe runs still calls THEN with an error.
        (setq got nil)
        (let ((finish nil))
          (cl-letf (((symbol-function 'isolate-spawn) (lambda (&rest _) (vector nil (cons "dig" '("1.mp4")) #'ignore nil)))
                    ((symbol-function 'isolate-on-done) (lambda (job cb) (setq finish (lambda () (funcall cb job))))))
            (library-parts-read id (lambda (parts why) (setq got (list parts why))))
            (library--do "DELETE FROM items WHERE id = ?" id)
            (funcall finish)
            (should (equal (car got) nil))
            (should (stringp (cadr got)))))))))

(ert-deftest library-scan-runs-in-a-worker ()
  "What a scan needs is there in a worker, which finds and tells files."
  (library-tests--with '("B/Anat/2015-Bones--Ann_Smith.pdf") (list (library-tests--source "B"))
    (should (equal (library-tests--titles "tag:anatomy smith") '("Bones")))
    (let ((told nil))
      (library-open (caar (library--select "SELECT path FROM items")) nil (lambda (&rest what) (setq told what)))
      (library-tests--await (lambda () told))
      (should (bufferp (car told)))
      (kill-buffer (car told)))
    (should-not (member (caar (library--select "SELECT digest FROM items")) '(nil "")))))

(provide 'library-tests)
;;; library-tests.el ends here
