;;; romacs-mail-find.el --- Finding mail: the query reader and hit lines -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; What every mail view uses to find mail (doc/mail-protocol.org):
;;
;; - `romacs-mail-find-read-query' reads a query, completing the term at
;;   point: `from:'/`to:' over the people of the index by name or address
;;   (the daemon's `addresses', fetched as one types), `tag:', `folder:',
;;   `date:' presets, and the prefixes themselves.  The daemon matched the
;;   people already, so the table filters its own candidates and a style
;;   of its own shows them as they are (`romacs-mail-find--style').  An
;;   ON-CHANGE function hears the query once typing rests: a search shown
;;   as it is typed.
;; - `romacs-mail-find-hit-text' draws a hit line (`hits', `filter') with
;;   its words in `romacs-mail-match'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-mail)
(require 'romacs-quantity)
(require 'romacs-ui-field-read)

(declare-function romacs-complete-refresh "romacs-complete" (minibuffer))
(declare-function romacs-list-columns "romacs-list" (buffer))
(defvar romacs-complete-preselect)
(defvar romacs-complete-loading)
(defvar romacs-complete-position)
(defvar romacs-complete-count-format)
(defvar romacs-mail-query-history)

(defconst romacs-mail-find-slice 20
  "The rows a mail list grows by at once: each is fitted by its pixels.")

(defconst romacs-mail-find-measure 120
  "The columns of Mail's home and of a list of threads (`romacs-measure'), whose
field stays where it is from one to the other.  A subject of 75 is whole there.")

(defconst romacs-mail-find-live-delay 0.12
  "Idle seconds after a key before the query typed so far is acted on.")

(defconst romacs-mail-find--keywords
  '(("from:" . "sender, a name or an address") ("to:" . "recipient, also in Cc") ("tag:" . "inbox, unread")
    ("subject:" . "a word in it") ("date:" . "today, 2w, 2026-11..") ("folder:" . "Work/INBOX")
    ("thread:" . "a conversation, by a Message-ID") ("id:" . "one mail, by its Message-ID"))
  "Query prefixes offered for a term being typed, and what each takes.")

(defconst romacs-mail-find--dates
  '("today" "yesterday" "7d.." "30d.." "1y.." "2y..1y")
  "`date:' values offered.")

;;; Daemon capabilities

(defun romacs-mail-find-capable-p (method)
  "Non-nil when the connected daemon serves request METHOD, or says so of it."
  (let* ((conn romacs-mail--conn)
         (hello (and conn (romacs-mail--conn-hello conn)))
         (caps (and (hash-table-p hello) (gethash "capabilities" hello))))
    (and (vectorp caps) (seq-contains-p caps method #'equal))))

;;; Tags and folders the index has

(defvar romacs-mail--tag-counts nil "Alist of (TAG . THREADS) for every tag, as the daemon's `tags' last said.")
(defvar romacs-mail--folders nil "Every folder `folder:' takes, as the daemon's `tags' last said.")
(defvar romacs-mail--tags-conn nil "The connection to the daemon that said so.")
(defvar romacs-mail--tags-asked 0 "The last reading of the tags and folders asked for, each by its number.")
(defvar romacs-mail--tags-read 0 "The reading of them that is shown.")
(defvar romacs-mail--tags-old 0 "The last reading of them that failed, or that mail changed since.")

(defvar romacs-mail-tags-functions nil
  "Functions called with no argument once the tags were read anew.")

(defun romacs-mail-tags-refresh (&optional done)
  "Read every tag and folder from the daemon.
Then run `romacs-mail-tags-functions', and DONE, if given, with the error."
  (let ((reading (cl-incf romacs-mail--tags-asked)))
    (romacs-mail-request
     "tags" (romacs-agent-rpc-object "utc_offset" (romacs-mail-utc-offset))
     (lambda (result err)
       (unwind-protect
           (cond ((or err (not (hash-table-p result)))
                  (when (= reading romacs-mail--tags-asked) (setq romacs-mail--tags-old reading)))
                 ((> reading romacs-mail--tags-read)
                  (setq romacs-mail--tags-read reading romacs-mail--tags-conn romacs-mail--conn
                        romacs-mail--tag-counts (mapcar (lambda (h) (cons (gethash "tag" h) (gethash "threads" h))) (gethash "tags" result))
                        romacs-mail--folders (append (gethash "folders" result) nil))
                  (run-hooks 'romacs-mail-tags-functions)))
         (when done (funcall done err)))))))

(defun romacs-mail-known-tags ()
  "Every tag as last read, which are read anew when mail or the daemon changed."
  (when (or (<= romacs-mail--tags-asked romacs-mail--tags-old)
            (and (= romacs-mail--tags-asked romacs-mail--tags-read) (not (eq romacs-mail--tags-conn romacs-mail--conn))))
    (romacs-mail-tags-refresh))
  (mapcar #'car romacs-mail--tag-counts))

(defun romacs-mail--tags-changed (_params)
  "Have the tags and folders be read anew: mail changed."
  (setq romacs-mail--tags-old romacs-mail--tags-asked))

(add-hook 'romacs-mail-changed-functions #'romacs-mail--tags-changed)

;;; Terms (pure)

;; The text of a query is cut here alone, and as the daemon cuts it: `tokenize'
;; in crates/romacs-mail/src/query/parser.rs.

(defconst romacs-mail-find--fields '("tag" "is" "from" "to" "subject" "date" "folder" "id" "thread")
  "The keys a term can have, each with a colon after it.")

(defconst romacs-mail-find--word-end "[ \t\n\r()\"]" "What ends a word: a blank, a parenthesis or a quote.")

(defun romacs-mail-find--quote-end (string start)
  "Index after the quoted text of STRING that starts at START, or nil when
that has no end: a backslash takes what is after it as it is."
  (let ((at (1+ start)) (end (length string)))
    (while (and (< at end) (/= (aref string at) ?\"))
      (setq at (+ at (if (eq (aref string at) ?\\) 2 1))))
    (and (< at end) (1+ at))))

(defun romacs-mail-find--parts (term)
  "TERM as (KEY . VALUE), KEY with its colon and any `-' before it, or
\(nil . TERM) when it has none."
  (let ((colon (string-search ":" term)))
    (if (and colon (member (downcase (string-remove-prefix "-" (substring term 0 colon))) romacs-mail-find--fields))
        (cons (substring term 0 (1+ colon)) (substring term (1+ colon)))
      (cons nil term))))

(defun romacs-mail-find--key (term &optional prefix-only)
  "The key of TERM alone, as `romacs-mail-find--fields' has it, or nil.
With PREFIX-ONLY, require that the key has no value yet."
  (pcase-let ((`(,key . ,value) (romacs-mail-find--parts term)))
    (when (and key (or (not prefix-only) (string-empty-p value)))
      (downcase (string-trim key "-" ":")))))

(defun romacs-mail-find--term-end (string start)
  "Index in STRING after its term that starts at START: a word, a quoted
text, or a key with either."
  (let ((end (if (eq (aref string start) ?\") start
               (or (string-match romacs-mail-find--word-end string start) (length string)))))
    (if (and (< end (length string)) (eq (aref string end) ?\")
             (or (= end start)
                 (romacs-mail-find--key (substring string start end) t)))
        (or (romacs-mail-find--quote-end string end) (length string))
      end)))

(defun romacs-mail-find--scan (string)
  "Return (GROUP . TERMS) at the end of query STRING.
GROUP is the enclosing address key, if any.  TERMS are (START . END)
pairs, most recent first."
  (let ((at 0) terms groups)
    (while (setq at (string-match "[^ \t\n\f\r]" string at))
      (pcase (aref string at)
        (?\(
         (let ((key (and (eq (cdar terms) at) (romacs-mail-find--key (substring string (caar terms) at) t))))
           (push (if (member key '("from" "to")) key (car groups)) groups))
         (setq at (1+ at)))
        (?\) (pop groups) (setq at (1+ at)))
        (_ (push (cons at (setq at (romacs-mail-find--term-end string at))) terms))))
    (cons (car groups) terms)))

(defun romacs-mail-find--term-at (string point)
  "Where the term of STRING that is typed at POINT is, as (START . END):
nothing yet, where only a term after POINT starts."
  (or (seq-find (pcase-lambda (`(,start . ,end)) (< start point (1+ end))) (cdr (romacs-mail-find--scan string)))
      (cons point point)))

(defun romacs-mail-find--field (string)
  "Return (INHERITED-PREFIX . TERM) for completion at the end of STRING.
Inside an address group only names and addresses can be completed, and nothing
starts right after a parenthesis that closes."
  (pcase-let* ((`(,group . ,terms) (romacs-mail-find--scan string))
               (term (if (eq (cdar terms) (length string)) (substring string (caar terms)) "")))
    (unless (or (and group (or (romacs-mail-find--key term) (member (downcase term) '("and" "or" "not" "*"))))
                (and (string-empty-p term) (string-suffix-p ")" string)))
      (cons (and group (concat group ":")) term))))

(defun romacs-mail-find--unquoted (value)
  "What VALUE, a term's as typed, says: without quotes, the last not typed yet too."
  (if (not (string-prefix-p "\"" value)) value
    (let ((end (romacs-mail-find--quote-end value 0)))
      (replace-regexp-in-string "\\\\\\(\\(?:.\\|\n\\)?\\)" "\\1" (substring value 1 (and end (1- end)))))))

(defun romacs-mail-find-term (key value)
  "The term of KEY, with its colon, that finds VALUE: quoted where it would be
cut.  An address that does not read as a whole one, its domain without a dot
or a blank or a quote in it, is put in angle brackets."
  (let ((value (if (and (member (romacs-mail-find--key key) '("from" "to")) (string-match-p "[ \t\n\r\"]\\|@[^.@]*\\'" value))
                   (concat "<" value ">")
                 value)))
    (concat key (if (string-match-p romacs-mail-find--word-end value) (romacs-mail-quote value) value))))

(defun romacs-mail-find--matching (text candidates)
  "CANDIDATES holding TEXT anywhere, whatever its case or accents, in their order."
  (seq-filter (lambda (c) (romacs-search-folded text c)) candidates))

(defun romacs-mail-find--candidates (field people tags folders)
  "Completions of query term FIELD, PEOPLE the daemon's for its text.
TAGS and FOLDERS are all those of the index.
A `from:'/`to:' term completes to an address of PEOPLE (hash tables
with \"name\" and \"address\"); `tag:', `folder:' and `date:' to their
values; anything else to the prefixes it is part of."
  (pcase-let* ((`(,key . ,value) (romacs-mail-find--parts field)) (text (romacs-mail-find--unquoted value)))
    (if (null key)
        (and (not (string-search ":" field))
             (seq-filter (lambda (k) (and (not (equal k field)) (string-prefix-p field k)))
                         (mapcar #'car romacs-mail-find--keywords)))
      (mapcar (lambda (value) (romacs-mail-find-term key value))
              (pcase (romacs-mail-find--key field)
                ((or "from" "to") (mapcar (lambda (p) (gethash "address" p)) people))
                ((or "tag" "is") (romacs-mail-find--matching text tags))
                ("folder" (romacs-mail-find--matching text folders))
                ("date" (seq-filter (lambda (d) (string-prefix-p text d)) romacs-mail-find--dates)))))))

(defun romacs-mail-find--people-text (field)
  "The text a `from:'/`to:' FIELD asks people for, or nil.  Those asked for
by none are the ones with the most mail."
  (and (member (romacs-mail-find--key field) '("from" "to"))
       ;; The brackets of `romacs-mail-find-term' are no part of it.
       (string-trim (romacs-mail-find--unquoted (cdr (romacs-mail-find--parts field))) "<" ">")))

(defun romacs-mail-find-query-tags (query)
  "Return positive `tag:NAME' values searched by QUERY."
  (let ((query (or query "")))
    (seq-uniq (cl-loop for (start . end) in (nreverse (cdr (romacs-mail-find--scan query)))
                       for (key . value) = (romacs-mail-find--parts (substring query start end))
                       when (and key (equal (downcase key) "tag:") (not (string-empty-p value)))
                       collect (romacs-mail-find--unquoted value)))))

;;; How a query looks

(defun romacs-mail-find--marks-of (query)
  "What tells QUERY's parts apart, as (BEG END) each: a term's key, and `and',
`or' and `not'."
  (cl-loop for (beg . end) in (cdr (romacs-mail-find--scan query))
           for term = (substring query beg end) for key = (car (romacs-mail-find--parts term))
           if key collect (list beg (+ beg (length key)))
           else if (member (downcase term) '("and" "or" "not")) collect (list beg end)))

(defun romacs-mail-find-coloured (query &optional face)
  "QUERY in FACE, its keys and operators in the accent, as while it is typed."
  (let ((query (if face (propertize query 'face face) (copy-sequence query))))
    (pcase-dolist (`(,beg ,end) (romacs-mail-find--marks-of query) query)
      (put-text-property beg end 'face 'romacs-ui-accent query))))

(defun romacs-mail-find--draw (query)
  "Draw QUERY, typed over a field, as `romacs-mail-find-coloured' has it, which
adds no column to it."
  (pcase-dolist (`(,beg ,end) (romacs-mail-find--marks-of query) 0)
    (romacs-ui-field-overlay (+ (minibuffer-prompt-end) beg) (+ (minibuffer-prompt-end) end) 'face 'romacs-ui-accent)))

;;; People, fetched as they are typed

(defvar-local romacs-mail-find--people nil
  "Map (FIELD . TEXT) to people, `wait', or the edit tick of a miss.")

(defun romacs-mail-find--people-reply (mini table asked result err)
  "Cache RESULT or ERR for ASKED in TABLE.  Refresh MINI only for its own reply."
  (when (and (buffer-live-p mini) (eq table (buffer-local-value 'romacs-mail-find--people mini)))
    (with-current-buffer mini
      (unless err (setq romacs-mail-reader-errors nil))
      (let ((people (and (not err) (hash-table-p result) (gethash "addresses" result))))
        (puthash asked (if (length> people 0) people (buffer-chars-modified-tick)) table))
      (when (or (car asked) (equal asked romacs-complete-loading))
        (unless (car asked) (setq-local romacs-complete-loading (and err 'failed)))
        (when err (romacs-mail-report-error err))
        (when (fboundp 'romacs-complete-refresh) (romacs-complete-refresh mini))))))

(defun romacs-mail-find-forget-people ()
  "Discard this reader's lookups and ignore its late replies."
  (mapc #'kill-local-variable '(romacs-mail-reader-errors romacs-mail-find--people)))

(defun romacs-mail-find--people (field text)
  "Ask for TEXT in FIELD (from, to or nil).  Retry misses after an edit."
  (unless romacs-mail-find--people
    (setq-local romacs-mail-reader-errors nil romacs-mail-find--people (make-hash-table :test #'equal)))
  (let* ((table romacs-mail-find--people) (asked (cons field text)) (found (gethash asked table))
         (ready (or (vectorp found) (eql found (buffer-chars-modified-tick)))))
    (unless field (setq-local romacs-complete-loading (unless ready asked)))
    (unless (or ready (eq found 'wait))
      (puthash asked 'wait table)
      (let ((reply (apply-partially #'romacs-mail-find--people-reply (current-buffer) table asked))
            (params (apply #'romacs-agent-rpc-object "text" text "limit" 30 (and field (list "field" field)))))
        (condition-case err (romacs-mail-request "addresses" params reply)
          (error (funcall reply nil (romacs-mail--error "addresses" (error-message-string err)))))))
    (setq found (gethash asked table))
    (when (vectorp found) (append found nil))))
;;; The completion table

(defun romacs-mail-find--people-rows (cands names typed)
  "Prefix CANDS with aligned NAMES and mark TYPED in names and addresses."
  (let* ((labels (mapcar (lambda (c) (gethash (string-remove-suffix " " c) names "")) cands))
         (width (apply #'max 0 (mapcar #'string-width labels)))
         (terms (and (not (string-empty-p typed)) (list typed))))
    (cl-mapcar (lambda (cand name)
                 (if (= width 0)
                     (list cand "" "")
                   (list (romacs-mail-highlight (propertize cand 'face 'completions-annotations) terms 'romacs-complete-match)
                         (concat (romacs-mail-highlight name terms 'romacs-complete-match)
                                 (make-string (+ 2 (- width (string-width name))) ?\s))
                         "")))
               cands labels)))

(defun romacs-mail-find--rows (cands names typed)
  "CANDS as (CANDIDATE PREFIX SUFFIX) rows: a query prefix with what it takes
after it, others as `romacs-mail-find--people-rows' has them of NAMES and
TYPED."
  (if (not (assoc (car cands) romacs-mail-find--keywords)) (romacs-mail-find--people-rows cands names typed)
    ;; Of them all: only some are in view.
    (let ((width (seq-max (mapcar (lambda (field) (string-width (car field))) romacs-mail-find--keywords))))
      (mapcar (lambda (cand)
                (list (propertize cand 'face 'romacs-ui-accent) ""
                      (concat (make-string (+ 3 (- width (string-width cand))) ?\s)
                              (propertize (alist-get cand romacs-mail-find--keywords "" nil #'equal) 'face 'romacs-ui-muted))))
              cands))))

(defun romacs-mail-find--quoted-as (term candidate)
  "CANDIDATE, a term to have in place of TERM, its value in quotes if that one's
is: they can be all that separates it from the next term."
  (pcase-let ((`(,key . ,value) (romacs-mail-find--parts candidate)))
    (if (and (string-prefix-p "\"" (cdr (romacs-mail-find--parts term))) (not (string-prefix-p "\"" value)))
        (concat key (romacs-mail-quote value))
      candidate)))

(defun romacs-mail-find--table ()
  "A completion table over the last term of a query, in the minibuffer
that asks it."
  (let ((names (make-hash-table :test #'equal)) (typed ""))
    (lambda (string pred action)
      (pcase action
        ('metadata
         `(metadata (category . romacs-mail-query) (display-sort-function . identity)
                    (affixation-function . ,(lambda (cands) (romacs-mail-find--rows cands names typed)))
                    (romacs-complete-term-prefix-p . ,(lambda (c) (assoc c romacs-mail-find--keywords)))))
        (`(boundaries . ,suffix)
         (let ((term (romacs-mail-find--term-at (concat string suffix) (length string))))
           `(boundaries ,(car term) . ,(- (cdr term) (length string)))))
        (_
         (when-let* ((input (romacs-mail-find--field string)))
           ;; Format a full term, omitting the inherited prefix only
           ;; from what replaces the member in the query.
           (let* ((prefix (car input)) (term (cdr input))
                  (field (concat prefix term))
                  (key (romacs-mail-find--key field))
                  (text (romacs-mail-find--people-text field))
                  (people (and text (romacs-mail-find--people key text)))
                  (tags (and (member key '("tag" "is")) (romacs-mail-known-tags)))
                  (all (romacs-mail-find--candidates field people tags romacs-mail--folders)))
             (setq all (mapcar (lambda (cand) (romacs-mail-find--quoted-as term (substring cand (length prefix)))) all))
             (setq typed (or text ""))
             (cl-loop for cand in all for person in people do (puthash cand (gethash "name" person) names))
             (pcase action
               ('nil (if (member term all) t term))
               ('t (if pred (seq-filter pred all) all))
               ('lambda (and (member term all) t))))))))))

;; The table matched its candidates itself (the daemon, people by name):
;; this style shows them unfiltered, wherever the user's styles would
;; not find "Stefan" in "from:monnier@...".
(defun romacs-mail-find--style-try (string _table _pred point)
  "Leave STRING as typed, point at POINT."
  (cons string point))

(defun romacs-mail-find--keep-suffix (candidate offset suffix)
  "Keep SUFFIX intact when inserting CANDIDATE at OFFSET within a term.
If insertion would merge text, try separating the terms by a space.
Offer no replacement when even that would lose text."
  (condition-case nil
      (if (equal suffix (completion--merge-suffix candidate offset suffix))
          candidate
        (let ((spaced (concat candidate " ")))
          (and (equal suffix (completion--merge-suffix spaced offset suffix)) spaced)))
    ;; A long typed name can put OFFSET past the merge's entire input.
    (args-out-of-range nil)))

(defun romacs-mail-find--style-all (string table pred point)
  "Every completion TABLE gives for STRING's last term before POINT, but for
that term itself where it is the only one: it is typed already."
  (let* ((before (substring string 0 point))
         (bounds (completion-boundaries before table pred (substring string point)))
         (start (car bounds)) (end (+ point (cdr bounds)))
         ;; Check operators through END even when point is inside one.
         (input (romacs-mail-find--field (substring string 0 end))) (more (< end (length string))))
    ;; An empty cut immediately before a term has no room to insert.
    (unless (or (null input)
                (and more (= start point) (= end (car (romacs-mail-find--term-at string (1+ end))))))
      (let* ((term (substring string start end))
             ;; The table knows what is before point alone, and quotes may come after.
             (all (mapcar (lambda (cand) (romacs-mail-find--quoted-as term cand)) (all-completions before table pred))))
        (when (equal all (list term)) (setq all nil))
        (when more
          (let ((suffix (substring string end)) (offset (- point start)))
            (setq all (delq nil (mapcar (lambda (cand) (romacs-mail-find--keep-suffix cand offset suffix)) all)))))
        (when all (nconc all start))))))

(add-to-list 'completion-styles-alist
             '(romacs-mail-find--style romacs-mail-find--style-try romacs-mail-find--style-all
                                       "Mail query terms as their table found them."))
(add-to-list 'completion-category-defaults '(romacs-mail-query (styles romacs-mail-find--style)))

(defconst romacs-mail-find--hints '("words" "from:ann" "tag:inbox" "bud*")
  "What may be typed, said where a query is asked for and nothing is, first
things first.")

(defun romacs-mail-find--hint (&optional narrows)
  "Examples of a query's terms, muted: as many as this prompt has room for.
What NARROWS another, which is before it, needs fewer: after the first, only
what leaves room for the count of that."
  (let ((room (romacs-ui-field-room)) (count (if narrows (+ 3 (string-width (or romacs-mail-find--note ""))) 0)) (hint ""))
    (cl-loop for part in (if narrows '("filter by words" "from:ann") romacs-mail-find--hints)
             for longer = (if (string-empty-p hint) part (concat hint ", " part))
             while (<= (string-width longer) (if (string-empty-p hint) room (- room count))) do (setq hint longer))
    (propertize hint 'face 'romacs-ui-muted)))

(defun romacs-mail-find--hint-while-empty ()
  "Say after this prompt what may be typed, while nothing is."
  (let ((overlay (make-overlay (point-max) (point-max) nil t t)))
    (cl-flet ((draw (&rest _)
                (let ((hint (if (= (minibuffer-prompt-end) (point-max)) (romacs-mail-find--hint) "")))
                  (put-text-property 0 (min 1 (length hint)) 'cursor t hint)
                  (overlay-put overlay 'after-string hint))))
      (draw)
      (add-hook 'post-command-hook #'draw nil t)
      ;; Until it is placed, its width is that of the last prompt.
      (add-hook 'window-size-change-functions #'draw nil t))))

(defun romacs-mail-find--when-typed (function sent allow-empty)
  "Have this minibuffer call FUNCTION with its query each time typing rests,
unless that is SENT, the last one, or empty and not ALLOW-EMPTY."
  ;; As icomplete does: wait out the delay after each command, given up at the
  ;; next key, so no timer is involved.
  (add-hook 'post-command-hook
            (lambda ()
              (let ((query (string-trim (minibuffer-contents-no-properties))))
                (unless (or (and (not allow-empty) (string-empty-p query)) (equal query sent))
                  (when (sit-for romacs-mail-find-live-delay)
                    (setq sent query)
                    (funcall function query)))))
            90 t))

(defun romacs-mail-find-read-query (prompt &optional initial on-change allow-empty field)
  "Read a mail query, completing the term at point; INITIAL is its start.
It is read with PROMPT over the header line of the selected window or, with
FIELD, in the field at that one's top (`romacs-ui-field-reach'): after that, if
it is a text.
ON-CHANGE, when given, is called with the query typed so far each time
typing rests (`romacs-mail-find-live-delay'), including empty input when
ALLOW-EMPTY is non-nil.  RET takes the query as typed; a completion is
taken with the completion UI's insert."
  (minibuffer-with-setup-hook
      (lambda ()
        (setq-local romacs-complete-preselect 'prompt
                    completion-styles nil) ; but the table's own, also while that has no answer
        (setq romacs-mail-find--note (and field ""))
        (romacs-mail-find-status "")
        (unless field (romacs-mail-find--hint-while-empty))
        (when on-change
          (romacs-mail-find--when-typed on-change (if initial (string-trim initial) (and allow-empty "")) allow-empty)))
    (string-trim
     (if field
         (romacs-ui-field-read (romacs-mail-find--table) 'romacs-mail-query-history initial
                               :lead (and (stringp field) field) :hint (lambda () (romacs-ui-field-hint (romacs-mail-find--hint (stringp field))))
                               :draw #'romacs-mail-find--draw :keys (lambda () romacs-mail-find--keys)
                               ;; With nothing typed there is only what that narrows.
                               :note (lambda () (when (and romacs-mail-find--note
                                                           (or (stringp field) (not (string-empty-p (minibuffer-contents-no-properties)))))
                                               (list (romacs-mail-find-count-fitting romacs-mail-find--note (romacs-ui-field-note-room))))))
       (romacs-mail-find-over-window
        (lambda () (completing-read prompt (romacs-mail-find--table) nil nil initial 'romacs-mail-query-history)))))))

(defun romacs-mail-find-over-window (read)
  "Call READ, a minibuffer read, with its prompt over the header line of
the window it filters, none of its rows covered, and no candidate count:
`romacs-mail-find-status' tells what the typed text finds."
  (let ((romacs-complete-position 'window)
        (romacs-complete-count-format nil))
    (funcall read)))

;;; What the text typed finds

(defconst romacs-mail-find--keys
  '((romacs-complete-insert . "complete") (exit-minibuffer . "search") (abort-minibuffers . "cancel")
    (minibuffer-keyboard-quit . "cancel") (next-line . "next") (previous-line . "previous"))
  "What the header line says while a query is typed in a field.")

(defvar-local romacs-mail-find--status nil
  "In a mail reader's minibuffer: the overlay telling what its text finds.")

(defvar-local romacs-mail-find--note nil
  "In one over a field, what its text finds, said at its right; else nil.")

(defun romacs-mail-find-count-fitting (count room)
  "COUNT, as `romacs-counted' says it, in fewer than ROOM columns: without its
noun if need be, or nothing."
  (or (seq-find (lambda (text) (< (string-width text) room))
                (list count (if (string-match "\\`[0-9][^ ]*" count) (match-string 0 count) "")))
      ""))

(defun romacs-mail-find-status (text &optional minibuffer error)
  "Show TEXT before MINIBUFFER's prompt (the current buffer's by default), or
at the right of the field it is over: what the query typed so far finds, as
`romacs-counted' says it, or \"...\" while that is asked.  An ERROR, which may
be long, is said after the input, which stays where it was."
  (let ((minibuffer (or minibuffer (current-buffer))))
    (when (buffer-live-p minibuffer)
      (with-current-buffer minibuffer
        (if romacs-mail-find--note
            (progn (setq romacs-mail-find--note (propertize (romacs-mail-truncate-width text 40) 'face 'romacs-ui-muted))
                   (romacs-ui-field-draw-room))
          (unless (overlayp romacs-mail-find--status)
            (setq romacs-mail-find--status (make-overlay (point-min) (point-max) nil nil t))
            (overlay-put romacs-mail-find--status 'priority 10))
          (move-overlay romacs-mail-find--status (point-min) (point-max))
          (overlay-put romacs-mail-find--status 'before-string
                       (cond (error (make-string (string-width (or (overlay-get romacs-mail-find--status 'before-string) "")) ?\s))
                             ((string-empty-p text) "")
                             (t (concat (propertize text 'face 'romacs-mail-count) "  "))))
          (overlay-put romacs-mail-find--status 'after-string
                       (and error (concat (propertize "  " 'cursor t)
                                          (propertize (romacs-mail-truncate-width error 40) 'face 'romacs-mail-count)))))))))

(defun romacs-mail-find-combine-query (base filter)
  "Combine BASE query and optional FILTER into the effective mail query."
  (let ((base (string-trim (or base "*")))
        (filter (and filter (string-trim filter))))
    (cond
     ((or (null filter) (string-empty-p filter)) (if (string-empty-p base) "*" base))
     ((or (string-empty-p base) (equal base "*")) filter)
     (t (concat (romacs-mail-find--in-brackets base) " " (romacs-mail-find--in-brackets filter))))))

(defconst romacs-mail-find--plain
  (format "\\`-?\\(?:%s:\\)?[[:alnum:]][[:alnum:]._@+/-]*\\*?\\'" (regexp-opt romacs-mail-find--fields t))
  "A single term that can stand beside others without grouping.")

(defun romacs-mail-find--plain-p (query)
  "Whether QUERY is nothing but plain terms, blanks between them."
  (let ((case-fold-search t))
    (seq-every-p (lambda (term) (and (string-match-p romacs-mail-find--plain term) (not (member (downcase term) '("and" "or" "not")))))
                 (split-string query " " t))))

(defun romacs-mail-find--torn-p (query)
  "Whether QUERY has an unmatched quote or parenthesis."
  (let ((depth 0) (at 0) next)
    (while (and at (>= depth 0) (setq next (string-match-p "[()\"]" query at)))
      (if (eq (aref query next) ?\")
          (setq at (romacs-mail-find--quote-end query next))
        (cl-incf depth (if (eq (aref query next) ?\() 1 -1))
        (setq at (1+ next))))
    (or (null at) (/= depth 0))))

(defun romacs-mail-find--in-brackets (query)
  "Group QUERY unless plain.  Force refusal before a torn part can join another."
  (cond ((romacs-mail-find--plain-p query) query)
        ((romacs-mail-find--torn-p query) (concat ") " query))
        ((concat "(" query ")"))))

(defun romacs-mail-find-filter-badge (filter &optional max-w face)
  "Format active FILTER for a mail header line, cut to MAX-W columns in FACE."
  (if (and (stringp filter) (not (string-empty-p filter)))
      (let ((text (if max-w (romacs-mail-truncate-width filter (max 1 max-w)) filter)))
        (concat "  " (propertize "/" 'face 'romacs-mail-selected-mark) " "
                (propertize text 'face (or face 'romacs-mail-header-subject))))
    ""))

(defun romacs-mail-find-compact-filter (filter budget &optional face)
  "Format FILTER as a `/FILTER' badge fitting within BUDGET columns in FACE."
  (cond ((>= budget 5) (romacs-mail-find-filter-badge filter (- budget 4) face))
        ((>= budget 3)
         (concat " " (propertize "/" 'face 'romacs-mail-selected-mark)
                 (propertize (romacs-mail-truncate-width filter (- budget 2))
                             'face (or face 'romacs-mail-header-subject))))
        (t "")))

(defun romacs-mail-find--only-badge (only budget &optional compact)
  "Format author-only filter ONLY within BUDGET columns, COMPACT when tight."
  (cond ((and (not compact) (>= budget 8))
         (concat "  " (propertize (concat "only " (romacs-mail-truncate-width only (- budget 7)))
                                  'face 'romacs-mail-header-subject)))
        ((>= budget 3)
         (concat " " (propertize (concat "@" (romacs-mail-truncate-width only (- budget 2)))
                                 'face 'romacs-mail-header-subject)))
        (t "")))

(defun romacs-mail-find-min-badge-width (filter only query avail)
  "Minimum columns to reserve for active FILTER, ONLY, or QUERY within AVAIL."
  (min avail (cond ((and filter only) 15) (only 10) ((or filter query) 8) (t 0))))

(defun romacs-mail-find-header-badges (filter only query matches budget)
  "Format tree filter badges for FILTER, ONLY, QUERY and MATCHES within BUDGET.
MATCHES is how many messages match, or a string to say in its place."
  (let* ((budget (max 0 (or budget 48)))
         (add-count (lambda (text)
                      (if matches
                          (let ((cnt (if (stringp matches) (concat " " matches)
                                     (propertize (concat " " (romacs-counted matches "match" "matches"))
                                                 'face 'romacs-mail-count))))
                            (if (<= (+ (string-width text) (string-width cnt)) budget)
                                (concat text cnt)
                              text))
                        text))))
    (cond
     ((and filter only)
      (let* ((compact (< budget 13))
             (f-str (if compact (romacs-mail-find-compact-filter filter (min 4 (/ budget 2)))
                      (romacs-mail-find-filter-badge filter (max 1 (/ (- budget 11) 2)))))
             (o-str (romacs-mail-find--only-badge only (- budget (string-width f-str)) compact)))
        (funcall add-count (concat f-str o-str))))
     (filter (funcall add-count (romacs-mail-find-compact-filter filter budget)))
     (only (romacs-mail-find--only-badge only budget))
     (query
      (let* ((lead (concat "  " (romacs-mail-icon 'search 'romacs-mail-header-subject) " "))
             (q-room (min 30 (- budget (string-width lead))))
             (marked (and matches
                          (propertize (format " · %d marked" matches) 'face 'romacs-mail-count))))
        (if (>= q-room 1)
            (let ((base (concat lead (propertize (romacs-mail-truncate-width query q-room)
                                                 'face 'romacs-mail-header-subject))))
              (if (and marked (<= (+ (string-width base) (string-width marked)) budget))
                  (concat base marked)
                base))
          "")))
     (t ""))))

(defun romacs-mail-find-pixel-width (text)
  "Return TEXT's pixel width as the current buffer shows it, zoomed as that
is, without capping to the selected window's body width."
  (let ((buffer (current-buffer)))
    (if (string-empty-p text)
        0
      (with-work-buffer
        (work-buffer--prepare-pixelwise text buffer)
        (car (buffer-text-pixel-size nil nil 100000))))))

(defun romacs-mail-find-truncate-px (text max-px)
  "Truncate TEXT so its width in the current buffer does not exceed MAX-PX,
using `…'."
  (if (<= (romacs-mail-find-pixel-width text) max-px)
      text
    (let* ((target (max 0 (- max-px (romacs-mail-find-pixel-width "…"))))
           (lo 0) (hi (length text)))
      (while (< lo hi)
        (let ((mid (/ (+ lo hi 1) 2)))
          (if (<= (romacs-mail-find-pixel-width (substring text 0 mid)) target)
              (setq lo mid)
            (setq hi (1- mid)))))
      (concat (substring text 0 lo) "…"))))

(defun romacs-mail-find-first-name (authors)
  "The first word of the first of AUTHORS (as the daemon joins them)."
  (or (car (split-string (car (split-string authors "," t)) "[ \t]" t)) ""))

;;; Search and tree rows

(defun romacs-mail-find-buffer-metrics (buf)
  "Return (WIDTH . CHAR-PX) for mail list BUF: its columns and the pixels
each takes in the list's font, nil without a window system."
  (let* ((win (and (buffer-live-p buf) (get-buffer-window buf 'visible)))
         (width (if (buffer-live-p buf) (romacs-list-columns buf) 100))
         (char-px (and win (display-graphic-p (window-frame win))
                       (window-font-width win))))
    (cons width char-px)))

(defun romacs-mail-find-secondary-mark (tags &optional attachments)
  "Return the highest priority state mark for TAGS and ATTACHMENTS count."
  (cond ((member "spam" tags) (romacs-mail-icon 'mail-spam 'romacs-mail-spam-mark))
        ((member "flagged" tags) (romacs-mail-icon 'mail-flag 'romacs-mail-flag-mark))
        ((or (and (integerp attachments) (> attachments 0)) (member "attachment" tags))
         (romacs-mail-icon 'mail-attach 'romacs-mail-attach-mark))
        ((member "replied" tags) (romacs-mail-glyph 'replied 'romacs-mail-replied-mark))))

(defun romacs-mail-find-subject (subject unread)
  "Style SUBJECT for a thread or message according to UNREAD."
  (propertize subject 'face (if unread 'romacs-mail-subject-unread 'romacs-mail-subject)))

(defun romacs-mail-find-fit-subject (subject count-str budget char-px)
  "Fit SUBJECT and COUNT-STR within BUDGET columns (using CHAR-PX when graphic).
The list is the current buffer."
  (let* ((cnt-w (string-width count-str))
         (subj-budget (max 4 (- budget cnt-w)))
         (fitted (if (and char-px (> char-px 0))
                     (let ((max-px (max char-px (- (* budget char-px)
                                                   (romacs-mail-find-pixel-width count-str)))))
                       (romacs-mail-find-truncate-px subject max-px))
                   (romacs-mail-truncate-width subject subj-budget))))
    (concat fitted count-str)))

(defun romacs-mail-find-align (columns char-px)
  "COLUMNS of a list, CHAR-PX wide each, as `:align-to' takes them: it counts
the frame's columns, so pixels where the list's font is another."
  (if (memql char-px (list nil (frame-char-width))) columns (list (* columns char-px))))

(defun romacs-mail-find-chips-pad (width char-px &optional spaces)
  "Align WIDTH columns of chips to the right, with SPACES fallback spaces.
CHAR-PX is the font cell width."
  (propertize (make-string (or spaces 1) ?\s)
              'display `(space :align-to (- right ,(romacs-mail-find-align (1+ width) char-px)))))

;;; Hit lines

(defun romacs-mail-find-hit-text (hit face)
  "HIT's snippet in FACE, its spans in `romacs-mail-match'; nil without one.
HIT is a hash table with \"snippet\" and \"spans\" (character offsets)."
  (when-let* ((snippet (and (hash-table-p hit) (gethash "snippet" hit))))
    (let ((text (propertize snippet 'face face)))
      (seq-doseq (span (or (gethash "spans" hit) []))
        (let ((start (aref span 0)) (end (aref span 1)))
          (when (<= 0 start end (length text))
            (add-face-text-property start end 'romacs-mail-match nil text))))
      text)))

;;; Excerpts and the selected row

(defun romacs-mail-find--first-match (text)
  "Index in TEXT of its first character in `romacs-mail-match', or 0."
  (let ((pos 0) (n (length text)))
    (while (and (< pos n) (not (memq 'romacs-mail-match (ensure-list (get-text-property pos 'face text)))))
      (setq pos (next-single-property-change pos 'face text n)))
    (if (< pos n) pos 0)))

(defun romacs-mail-find-excerpt (text width)
  "TEXT in WIDTH columns, around its first word in `romacs-mail-match':
keeps the start when the match fits within WIDTH, else cuts a third of
the way before it with `…' where cut, its faces kept."
  (if (<= (string-width text) width)
      text
    (let* ((first (romacs-mail-find--first-match text))
           (match-end (next-single-property-change first 'face text (length text)))
           (at (string-width (substring text 0 first)))
           (end-col (string-width (substring text 0 match-end)))
           (start (if (<= end-col (max 1 (- width 2)))
                      0
                    (max 0 (min (- (string-width text) (1- width)) (- at (/ width 3))))))
           (face (get-text-property 0 'face text)))
      (if (= start 0)
          (truncate-string-to-width text width nil nil (propertize "…" 'face face))
        (concat (propertize "…" 'face face)
                (truncate-string-to-width text (+ start (1- width)) start nil (propertize "…" 'face face)))))))

(defvar-local romacs-mail-find--marks nil "(LINE . GLYPH) overlays marking the row at point.")

(defvar-local romacs-mail-find--lifted nil
  "Overlays keeping the selected row's matches above its band.")

(defun romacs-mail-find-track-row ()
  "Follow the selected row when point, window focus or the list changes."
  (romacs-faces-remap-matches '(romacs-mail-match))
  (add-hook 'post-command-hook #'romacs-mail-find-mark-row nil t)
  (add-hook 'window-selection-change-functions #'romacs-mail-find-mark-row nil t)
  (add-hook 'romacs-list-highlight-hook #'romacs-mail-find-mark-row nil t))

(defun romacs-mail-find-disable-hl-line ()
  "Leave the row highlight to `romacs-mail-find-mark-row'.
A minibuffer filter can move point without running a list command,
leaving the default highlight on the previous row."
  (hl-line-mode -1))

(defun romacs-mail-find-mark-row (&rest _)
  "Mark the row at point of a mail list: a stronger line and the
`selected' glyph in its gutter, dimmer while the focus is in another
window, its matches above it.  The one current-row mark of
the search list and the tree: they turn `hl-line-mode' off."
  (let ((bol (pos-bol)))
    (if (not (get-text-property bol 'romacs-list-id))
        (when romacs-mail-find--marks
          (delete-overlay (car romacs-mail-find--marks))
          (delete-overlay (cdr romacs-mail-find--marks)))
      (unless romacs-mail-find--marks
        (setq romacs-mail-find--marks (cons (make-overlay 1 1) (make-overlay 1 1)))
        (overlay-put (car romacs-mail-find--marks) 'priority -40))
      ;; A read typed for this list (a live search, a filter) moves its row.
      (let ((focused (or (eq (window-buffer (selected-window)) (current-buffer))
                         (and (minibufferp (window-buffer (selected-window)))
                              (eq (window-buffer (minibuffer-selected-window)) (current-buffer))))))
        (move-overlay (car romacs-mail-find--marks) bol (min (point-max) (1+ (pos-eol))))
        (overlay-put (car romacs-mail-find--marks) 'face
                     (if focused 'romacs-mail-selected 'romacs-mail-selected-away))
        (setq romacs-mail-find--lifted (romacs-mail-find-lift-matches bol (pos-eol) romacs-mail-find--lifted))
        (move-overlay (cdr romacs-mail-find--marks) bol (min (pos-eol) (1+ bol)))
        (overlay-put (cdr romacs-mail-find--marks) 'display
                     (romacs-mail-glyph 'selected (if focused 'romacs-mail-selected-mark 'romacs-mail-context)))))))

(defun romacs-mail-find-lift-matches (start end old)
  "Delete OLD overlays; return new ones over the text from START to END in
`romacs-mail-match', above a selected row's band."
  (mapc #'delete-overlay old)
  (let ((pos start) (lifted nil))
    (while (< pos end)
      (let ((next (next-single-property-change pos 'face nil end)))
        (when (memq 'romacs-mail-match (ensure-list (get-text-property pos 'face)))
          (let ((ov (make-overlay pos next)))
            (overlay-put ov 'face 'romacs-mail-match)
            (overlay-put ov 'priority 10)
            (push ov lifted)))
        (setq pos next)))
    lifted))

(provide 'romacs-mail-find)
;;; romacs-mail-find.el ends here
