;;; library-query.el --- What a Library search says  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A search is text.  Its grammar:
;;
;;   QUERY = TERM...                all of them hold, in any order
;;   TERM  = [-]FIELD:VALUE[,VALUE...] | [-]WORD | [-]"A PHRASE"
;;   FIELD = type | tag | year | is | in
;;   VALUE = a name, "a name" or, of a year, 2015, >2015, <=2015, 2010..2015
;;
;; `-' leaves out what the term finds and a comma is "or".  A word is
;; looked for anywhere in the title and the author.  Any text parses: what
;; is half typed or names nothing is told as :unknown and filters nothing.
;;
;; Everything here is pure: text in, plain data out.  What the database has
;; is passed in (library.el does), and SQL goes out as text and values.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defconst library--fields-regexp
  (let ((field "[a-z-]+=\\(?:[^%&]\\|%[[:xdigit:]]\\{2\\}\\)*")) (format "\\`%s\\(?:&%s\\)*\\'" field field))
  "What the fields of a well formed link match, case and all.")

(defun library-link-parts (path &optional strict)
  "Split PATH into (ID . FIELDS), or nil if incomplete.
With STRICT, reject malformed fields.  Following a link uses what it can."
  (when (string-match "\\`\\([^:\n\r]+\\)\\(?:::\\([^:\n\r]+\\)\\)?\\'" path)
    (let ((case-fold-search nil) (fields (match-string 2 path)))
      (when (or (not strict) (not fields) (string-match-p library--fields-regexp fields))
        (cons (match-string 1 path) fields)))))

(defun library-link-id (path)
  "Return the item ID of Library PATH."
  (car (library-link-parts path t)))

;;;###autoload
(defcustom library-types
  '((book :label "Book" :plural "Books" :icon library-book)
    (paper :label "Paper" :plural "Papers" :icon library-paper :names ("article"))
    (course :label "Course" :plural "Courses" :icon library-course :parts ("folder" "lesson") :page t)
    (series :label "Series" :plural "Series" :icon library-series :names ("show" "tv") :parts ("season" "episode") :page t)
    (audiobook :label "Audiobook" :plural "Audiobooks" :icon library-audiobook :parts ("folder" "chapter"))
    (film :label "Film" :plural "Films" :icon library-film :names ("movie"))
    (music :label "Music" :plural "Music" :icon library-music :names ("album") :parts ("folder" "track"))
    (manual :label "Manual" :plural "Manuals" :icon library-manual)
    (web :label "Web page" :plural "Web pages" :icon library-web :names ("page"))
    (video :label "Video" :plural "Videos" :icon library-video :names ("clip")))
  "The types of items, in the order they are shown: each (TYPE . PLIST).
:label and :plural name it, :icon is an icon role or a string such as an
emoji, and :names are other names a search may use for it.  Its label and
plural are names of it too.  :parts is for one whose folders hold many things
to play: what the folders in it, and those things, are called, one of each.
Such an item goes on with the next of them once one is done.
With :page such an item opens on a page of them, and else goes on at once."
  :type '(alist :key-type symbol :value-type plist)
  :group 'library)

(defun library-type-get (type prop)
  "PROP, :label, :plural or :icon, of TYPE, also when `library-types' lacks it."
  (or (plist-get (alist-get type library-types) prop)
      (if (eq prop :icon) 'document
        (if type (capitalize (symbol-name type)) "Other"))))

(defun library-type-parts (type)
  "What the folders in an item of TYPE, and what is in them, are called, or nil."
  (plist-get (alist-get type library-types) :parts))

;;;; Names

(defun library-query--plain (char)
  "CHAR without accents, or nil when it is one."
  (pcase (get-char-code-property char 'decomposition)
    (`(,(and base (pred integerp) (guard (/= base char))) . ,_) (library-query--plain base))
    (_ (cond ((eq (get-char-code-property char 'general-category) 'Mn) nil)
             ((eq char ?’) ?\')
             ((eq char ?ς) ?σ)
             (t char)))))

(defun library-query-fold (text)
  "TEXT as it is searched: without case or accents."
  (let ((text (downcase text)))
    (if (string-match-p "\\`[[:ascii:]]*\\'" text) text
      (concat (delq nil (mapcar #'library-query--plain text))))))

(defun library-query-tag (name)
  "The tag called NAME: folded, one word, its parts joined by hyphens."
  (string-trim (replace-regexp-in-string "[-_,\"[:space:]]+" "-" (library-query-fold name)) "-" "-"))

(defun library-query-type-names (type)
  "Every name a search may use for TYPE, folded."
  (let ((entry (alist-get type library-types)))
    (mapcar #'library-query-fold
            (delq nil `(,(symbol-name type) ,(plist-get entry :label)
                        ,(plist-get entry :plural) ,@(plist-get entry :names))))))

(defconst library-query-fields '("type" "tag" "year" "is" "in") "The names of the fields.")
(defconst library-query-states '("reading" "done" "new") "The values of the field `is'.")

;;;; Tokens

(defun library-query--piece (text at)
  "The value in TEXT at AT, up to a comma or a space: (BEG END VALUE)."
  (if (eq (string-match "\"\\(\\(?:[^\"\\]\\|\\\\.\\)*\\)\\\\?\\(?:\"\\|\\'\\)" text at) at)
      (list at (match-end 0) (replace-regexp-in-string "\\\\\\(.\\)" "\\1" (match-string 1 text)))
    (string-match "[^,[:space:]]*" text at)
    (list at (match-end 0) (match-string 0 text))))

(defun library-query--pieces (text at)
  "The values in TEXT from AT with commas between them."
  (let ((pieces (list (library-query--piece text at))))
    (while (eq ?, (ignore-errors (aref text (cadar pieces))))
      (push (library-query--piece text (1+ (cadar pieces))) pieces))
    (nreverse pieces)))

(defun library-query--token (text at)
  "The token of TEXT at AT, a plist.
:beg and :end, :not when negated, :field and its :pieces, or the one of a
word; :phrase when that is quoted; :foreign when the field is no field."
  (let* ((not (and (eq (aref text at) ?-) (eql (string-match-p "-[^[:space:]]" text at) at) t))
         (from (if not (1+ at) at))
         (stop (string-match-p "[^[:alpha:]]" text from))
         (field (and stop (> stop from) (eq (aref text stop) ?:) (downcase (substring text from stop)))))
    (if (member field library-query-fields)
        (let ((pieces (library-query--pieces text (1+ stop))))
          (list :beg at :end (cadar (last pieces)) :not not :field field :pieces pieces))
      (let* ((phrase (eq (aref text from) ?\"))
             (piece (if phrase (library-query--piece text from)
                      (string-match "[^[:space:]]+" text from)
                      (list from (match-end 0) (match-string 0 text)))))
        (list :beg at :end (cadr piece) :not not :phrase phrase :pieces (list piece)
              ;; `matrix:' is a word of a title, `foo:bar' a field there is not.
              :foreign (and field (not phrase) (not (string-suffix-p ":" (nth 2 piece)))))))))

(defun library-query--tokens (text)
  "The tokens of TEXT, in order."
  (let ((at 0) (tokens nil))
    (while (setq at (string-match-p "[^[:space:]]" text at))
      (push (library-query--token text at) tokens)
      (setq at (plist-get (car tokens) :end)))
    (nreverse tokens)))

;;;; Values

(defun library-query-named (text names whole)
  "Those of NAMES, each (VALUE . ITS NAMES), that TEXT names.
It is the one so named, else those whose name starts so, unless WHOLE."
  (let ((one (seq-filter (lambda (name) (member text (cdr name))) names)))
    (mapcar #'car (or one (and (not whole)
                               (seq-filter (lambda (name) (seq-some (lambda (n) (string-prefix-p text n)) (cdr name)))
                                           names))))))

(defun library-query--year (text)
  "The years TEXT names: ((LOW . HIGH)), an end nil when open, or nil.
Of a year half typed they are all that start so."
  (cl-flet ((year (group) (and (match-string group text) (string-to-number (match-string group text)))))
    (cond ((string-match "\\`[12][0-9]\\{0,3\\}\\'" text)
           (let ((rest (- 4 (length text))) (start (string-to-number text)))
             (list (cons (* start (expt 10 rest)) (1- (* (1+ start) (expt 10 rest)))))))
          ((string-match "\\`\\([<>]\\)\\(=?\\)\\([0-9]\\{4\\}\\)\\'" text)
           (let ((up (equal (match-string 1 text) ">")) (edge (if (equal (match-string 2 text) "=") 0 1)) (year (year 3)))
             (list (if up (cons (+ year edge) nil) (cons nil (- year edge))))))
          ((string-match "\\`\\([0-9]\\{4\\}\\)?\\.\\.\\([0-9]\\{4\\}\\)?\\'" text)
           (let ((low (year 1)) (high (year 2)))
             (and (or low high)
                  (list (if (and low high (> low high)) (cons high low) (cons low high)))))))))

(defun library-query--values (field text whole known)
  "The values TEXT names of FIELD, or nil.
Of WHOLE names alone, unless nil.  KNOWN is `library-query-parse''s."
  (cond ((equal (library-query-fold text) "") nil)
        ((equal field "year") (library-query--year text))
        ((equal field "type")
         (library-query-named (library-query-fold text)
                               (mapcar (lambda (type) (cons (car type) (library-query-type-names (car type)))) library-types)
                               whole))
        ((equal field "is")
         (library-query-named (library-query-fold text) (mapcar (lambda (state) (list state state)) library-query-states) whole))
        ((equal field "tag") (let ((tag (library-query-tag text)))
                               (cond ((equal tag "") nil) (known (funcall known field tag whole)) (t (list tag)))))
        (known (funcall known field (library-query-fold text) whole))
        (t (list text))))

(defun library-query--word (token)
  "The term TOKEN, a word or phrase, is, or nil when it says nothing."
  (pcase-let* ((`(,_ ,_ ,text) (car (plist-get token :pieces)))
               (text (if (plist-get token :phrase) (string-trim text) (string-trim text "[,:]+" "[,:]+")))
               (folded (library-query-fold text)))
    (unless (or (plist-get token :foreign) (member text '("" "-")) (equal folded ""))
      (list :field nil :not (plist-get token :not) :values (list folded)
            :beg (plist-get token :beg) :end (plist-get token :end)))))

(defun library-query--term (token known)
  "What TOKEN says: (TERM . UNKNOWN), TERM nil when that is nothing.
UNKNOWN are the spans that say nothing.  KNOWN is `library-query-parse''s."
  (let ((field (plist-get token :field)) (whole (cons (plist-get token :beg) (plist-get token :end)))
        (values nil) (unknown nil))
    (if (null field) (let ((term (library-query--word token))) (cons term (unless term (list whole))))
      (pcase-dolist (`(,beg ,end ,text) (plist-get token :pieces))
        (if-let* ((found (if (and (equal field "in") (equal text "") (= (- end beg) 2)) (list "") ; in:""
                           (library-query--values field text (plist-get token :not) known))))
            (setq values (append values found))
          (when (< beg end) (push (cons beg end) unknown))))
      (cons (and values (list :field field :not (plist-get token :not) :values (delete-dups values)
                              :beg (car whole) :end (cdr whole)))
            (if values unknown (list whole))))))

(defun library-query-parse (text &optional known)
  "What the search TEXT says, a plist; no TEXT is an error.
:text is TEXT.  :terms are the terms that filter, each a plist :field (nil
of a word), :not when it leaves out, :values, any of which will do, and
:beg and :end in TEXT.  :unknown are the parts that filter nothing, being
half typed or no name of anything, each (BEG . END).  :words are the words
and phrases a match has, folded, to mark them.

KNOWN, called with \"tag\" or \"in\", a name as it is folded and whether that
must be a WHOLE name, returns the names there are that it stands for: the
one so named, else, unless WHOLE, those it begins.  For none it is unknown.
Tags that begin with TEXT may be one value, (begins . TEXT), however many.
`library-query' passes it; without it any name is taken as it is."
  (let ((parsed (mapcar (lambda (token) (library-query--term token known)) (library-query--tokens text))))
    (let ((terms (delq nil (mapcar #'car parsed))))
      (list :text text :terms terms :unknown (sort (mapcan (lambda (one) (copy-sequence (cdr one))) parsed) :key #'car)
            :words (delete-dups (cl-loop for term in terms
                                         unless (or (plist-get term :field) (plist-get term :not))
                                         append (copy-sequence (plist-get term :values))))))))

;;;; SQL

(defun library-query--marks (values) (mapconcat (lambda (_) "?") values ","))

(defun library-query--years (years)
  "The condition that a year is in one of YEARS, each (LOW . HIGH)."
  (cons (mapconcat (pcase-lambda (`(,low . ,high))
                     (cond ((and low high) "year BETWEEN ? AND ?") (low "year >= ?") (t "year <= ?")))
                   years " OR ")
        (cl-loop for (low . high) in years append (delq nil (list low high)))))

(defun library-query--tags (values)
  "The condition that a tag is one of VALUES or begins as one says."
  (let ((names (seq-filter #'stringp values)) (starts (mapcar #'cdr (seq-filter #'consp values))))
    (cons (string-join (append (and names (list (format "tag IN (%s)" (library-query--marks names))))
                               (mapcar (lambda (_) "(tag >= ? AND tag < ? || char(1114111))") starts))
                       " OR ")
          (append names (mapcan (lambda (start) (list start start)) starts)))))

(defun library-query--state (state)
  "SQL for the reading STATE of an item."
  (pcase state
    ("reading" "(opened IS NOT NULL AND done IS NULL)")
    ("done" "done IS NOT NULL")
    (_ "(opened IS NULL AND done IS NULL)")))

(defun library-query--condition (term)
  "What an item TERM finds meets, its :not aside: (SQL . VALUES)."
  (let ((values (plist-get term :values)))
    (pcase (plist-get term :field)
      ('nil (cons "instr(words, ?)" values))
      ("type" (cons (format "type IN (%s)" (library-query--marks values)) (mapcar #'symbol-name values)))
      ;; The empty name is what those of no source have.
      ("in" (let ((names (remove "" values)))
              ;; SQLite reads every item for an empty IN with an OR.
              (cons (string-join (append (and names (list (format "source IN (%s)" (library-query--marks names))))
                                         (and (member "" values) '("source IS NULL")))
                                 " OR ")
                    names)))
      ("year" (library-query--years values))
      ("is" (list (mapconcat #'library-query--state values " OR ")))
      ("tag" (pcase-let ((`(,sql . ,values) (library-query--tags values)))
               (cons (format "EXISTS (SELECT 1 FROM tags WHERE tags.path = items.path AND (%s))" sql) values))))))

(defun library-query-where (query)
  "What the items QUERY finds meet: (WHERE . ARGS), SQL over `items'.
WHERE is nil when QUERY filters nothing."
  (let ((conditions (mapcar (lambda (term)
                              (pcase-let ((`(,sql . ,values) (library-query--condition term)))
                                ;; What is not known, as a year, is none of those left out.
                                (cons (format (if (plist-get term :not) "NOT ifnull((%s), 0)" "(%s)") sql) values)))
                            (plist-get query :terms))))
    (cons (and conditions (mapconcat #'car conditions " AND ")) (mapcan (lambda (one) (copy-sequence (cdr one))) conditions))))

(defun library-query-drivers (query)
  "The parts of QUERY an index answers: each (SQL . VALUES).
SQL selects the paths of all items that part finds, so if they are few,
the rest of QUERY needs to look only at them."
  (cl-loop for term in (plist-get query :terms) for field = (plist-get term :field)
           unless (or (null field) (plist-get term :not)
                      (and (equal field "is") (member "new" (plist-get term :values))))
           collect
           (pcase field
             ("tag" (let ((condition (library-query--tags (plist-get term :values))))
                      (cons (concat "SELECT path FROM tags WHERE " (car condition)) (cdr condition))))
             ;; States are disjoint.  OR would scan every item instead of the two partial indexes.
             ("is" (list (mapconcat (lambda (state) (concat "SELECT path FROM items WHERE " (library-query--state state)))
                                    (plist-get term :values) " UNION ALL ")))
             (_ (let ((condition (library-query--condition term)))
                  (cons (concat "SELECT path FROM items WHERE " (car condition)) (cdr condition)))))))

;;;; Completion

(defun library-query--quoted (value)
  "VALUE as it is written in a search."
  (if (string-match-p "\\`\\'\\|[,\"[:space:]]" value) (format "\"%s\"" (replace-regexp-in-string "[\"\\]" "\\\\\\&" value)) value))

(defun library-query-term (field value)
  "What is typed to find the items whose FIELD, as \"tag\", is VALUE.
The VALUE nil of \"in\" is no source, as `library-count-by' has it."
  (concat field ":" (library-query--quoted (or value ""))))

(defun library-query--matching (typed candidates)
  "Those of CANDIDATES TYPED names, those it begins first.
Each is ((NAME...) VALUE COUNT ICON); the names are dropped."
  (let ((first nil) (inner nil))
    (dolist (candidate candidates)
      (cond ((seq-some (lambda (name) (string-prefix-p typed name)) (car candidate)) (push (cdr candidate) first))
            ((seq-some (lambda (name) (string-search typed name)) (car candidate)) (push (cdr candidate) inner))))
    (nconc (nreverse first) (nreverse inner))))

(defun library-query-candidates (text pos values)
  "What may stand at POS in the search TEXT: (BEG END CANDIDATES), or nil.
BEG to END is what a candidate replaces, each (VALUE COUNT ICON).  VALUES,
called with a field and what is typed of its value, folded, returns the
field's candidates, the most used first, each ((NAME...) VALUE COUNT ICON).
Those that do not have it in a NAME are dropped here."
  (let* ((token (seq-find (lambda (token) (<= (plist-get token :beg) pos (plist-get token :end))) (library-query--tokens text)))
         (field (plist-get token :field))
         (piece (seq-find (pcase-lambda (`(,beg ,end ,_)) (<= beg pos end)) (plist-get token :pieces))))
    (cond ((and field piece)
           (let ((typed (library-query-fold (string-trim-left (substring text (car piece) pos) "\"")))
                 (others (mapcar #'caddr (remq piece (plist-get token :pieces)))))
             (list (car piece) (cadr piece)
                   (seq-remove (lambda (candidate) (member (car candidate) others))
                               (mapcar (pcase-lambda (`(,value . ,rest)) (cons (library-query--quoted value) rest))
                                       (library-query--matching typed (funcall values field typed)))))))
          ((and token (or field (plist-get token :phrase) (null piece))) nil)
          (t (let* ((beg (if piece (car piece) pos)) (typed (downcase (substring text beg pos))))
               (list beg (if piece (cadr piece) pos)
                     (cl-loop for name in library-query-fields
                              when (string-prefix-p typed name) collect (list (concat name ":") nil nil))))))))

(provide 'library-query)
;;; library-query.el ends here
