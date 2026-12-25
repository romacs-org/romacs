;;; romacs-mail-find.el --- Finding mail: the query reader and hit lines -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; What every mail view uses to find mail (doc/mail-protocol.org):
;;
;; - `romacs-mail-find-read-query' reads a query, completing its last
;;   term: `from:'/`to:' over the people of the index by name or address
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

(declare-function romacs-complete-refresh "romacs-complete" (minibuffer))
(declare-function romacs-list-columns "romacs-list" (buffer))
(defvar romacs-complete-preselect)
(defvar romacs-complete-position)
(defvar romacs-complete-count-format)
(defvar romacs-mail-query-history)

(defconst romacs-mail-find-slice 20
  "The rows a mail list grows by at once: each is fitted by its pixels.")

(defconst romacs-mail-find-live-delay 0.12
  "Idle seconds after a key before the query typed so far is acted on.")

(defconst romacs-mail-find--keywords
  '("from:" "to:" "tag:" "subject:" "date:" "folder:" "thread:" "id:")
  "Query prefixes offered for a term being typed.")

(defconst romacs-mail-find--dates
  '("today" "yesterday" "7d.." "30d.." "1y.." "2y..1y")
  "`date:' values offered.")

(defconst romacs-mail-find--tag-field "\\`\\(-?\\(?:tag\\|is\\):\\)\\(.*\\)"
  "A query term that takes a tag: its key, then the text typed for one.")

;;; Daemon capabilities

(defun romacs-mail-find-capable-p (method)
  "Non-nil when the connected daemon serves request METHOD, or says so of it."
  (let* ((conn romacs-mail--conn)
         (hello (and conn (romacs-mail--conn-hello conn)))
         (caps (and (hash-table-p hello) (gethash "capabilities" hello))))
    (and (vectorp caps) (seq-contains-p caps method #'equal))))

;;; Tags and folders the index has

(defvar romacs-mail--tag-counts nil
  "Alist of (TAG . THREADS) for every tag, as the daemon's `tags' last said.")

(defvar romacs-mail--folders nil
  "Every folder `folder:' takes, as the daemon's `tags' last said.")

(defvar romacs-mail--tags-stale t
  "Non-nil when mail changed since the tags were last read.")

(defvar romacs-mail-tags-functions nil
  "Functions called with no argument once the tags were read anew.")

(defun romacs-mail-tags-refresh (&optional done)
  "Read every tag and folder from the daemon.
Then run `romacs-mail-tags-functions', and call DONE, if given, with the
error or nil."
  (setq romacs-mail--tags-stale nil)
  (romacs-mail-request
   "tags" (romacs-agent-rpc-object "utc_offset" (romacs-mail-utc-offset))
   (lambda (result err)
     (if (or err (not (hash-table-p result)))
         (setq romacs-mail--tags-stale t)
       (setq romacs-mail--tag-counts
             (mapcar (lambda (h) (cons (gethash "tag" h) (gethash "threads" h)))
                     (gethash "tags" result))
             romacs-mail--folders (append (gethash "folders" result) nil))
       (run-hooks 'romacs-mail-tags-functions))
     (when done (funcall done err)))))

(defun romacs-mail-known-tags ()
  "Every tag of the index as last read, reading them anew when mail changed."
  (when romacs-mail--tags-stale (romacs-mail-tags-refresh))
  (mapcar #'car romacs-mail--tag-counts))

(defun romacs-mail--tags-changed (_params)
  "Mark the tag list stale: mail changed."
  (setq romacs-mail--tags-stale t))

(add-hook 'romacs-mail-changed-functions #'romacs-mail--tags-changed)

;;; Terms (pure)

(defun romacs-mail-find--field-start (string)
  "Index in STRING where its last term starts: after the last blank
outside double quotes."
  (let ((start 0) (quoted nil))
    (dotimes (i (length string))
      (pcase (aref string i)
        (?\" (setq quoted (not quoted)))
        ((or ?\s ?\t) (unless quoted (setq start (1+ i))))))
    start))

(defun romacs-mail-find--field-end (string suffix)
  "Index in SUFFIX, the text after STRING, where STRING's last term ends:
at the first blank outside double quotes."
  (let ((quoted (cl-oddp (cl-count ?\" string :start (romacs-mail-find--field-start string))))
        (end nil))
    (dotimes (i (length suffix))
      (unless end
        (pcase (aref suffix i)
          (?\" (setq quoted (not quoted)))
          ((or ?\s ?\t) (unless quoted (setq end i))))))
    (or end (length suffix))))

(defun romacs-mail-find--matching (text candidates)
  "CANDIDATES holding TEXT anywhere, case folded, in their order."
  (let ((case-fold-search t) (re (regexp-quote text)))
    (seq-filter (lambda (c) (string-match-p re c)) candidates)))

(defun romacs-mail-find--candidates (field people tags folders)
  "Completions of query term FIELD, PEOPLE the daemon's for its text.
TAGS and FOLDERS are all those of the index.
A `from:'/`to:' term completes to an address of PEOPLE (hash tables
with \"name\" and \"address\"); `tag:', `folder:' and `date:' to their
values; anything else to the prefixes it is part of."
  (cond
   ((string-match "\\`\\(-?\\(?:from\\|to\\):\\)" field)
    (let ((key (match-string 1 field)))
      (mapcar (lambda (p) (concat key (gethash "address" p))) people)))
   ((string-match romacs-mail-find--tag-field field)
    (let ((key (match-string 1 field)))
      (mapcar (lambda (tag) (concat key tag))
              (romacs-mail-find--matching (match-string 2 field) tags))))
   ((string-match "\\`\\(-?folder:\\)\\(.*\\)" field)
    (let ((key (match-string 1 field)))
      (mapcar (lambda (f) (concat key (if (string-match-p "[[:space:]\"]" f) (format "%S" f) f)))
              (romacs-mail-find--matching (match-string 2 field) folders))))
   ((string-match "\\`\\(-?date:\\)\\(.*\\)" field)
    (let ((key (match-string 1 field)))
      (mapcar (lambda (d) (concat key d))
              (seq-filter (lambda (d) (string-prefix-p (match-string 2 field) d)) romacs-mail-find--dates))))
   ((string-match-p ":" field) nil)
   (t (seq-filter (lambda (k) (and (not (equal k field)) (string-prefix-p field k)))
                  romacs-mail-find--keywords))))

(defun romacs-mail-find--people-text (field)
  "The text a `from:'/`to:' FIELD asks people for, or nil."
  (and (string-match "\\`-?\\(?:from\\|to\\):\\(.+\\)" field)
       (match-string 1 field)))

(defun romacs-mail-find-query-tags (query)
  "Return positive `tag:NAME' values searched by QUERY."
  (let ((tags nil)
        (pos 0)
        (q (or query "")))
    (while (string-match "\\(?:\\`\\|[[:space:](\"]\\)tag:\\([^[:space:])\"]+\\)" q pos)
      (let ((tag (match-string 1 q)))
        (unless (member tag tags) (push tag tags)))
      (setq pos (match-end 0)))
    (nreverse tags)))

;;; People, fetched as they are typed

(defvar-local romacs-mail-find--people nil
  "In a query minibuffer: hash table from typed text to the people found
for it, or `wait' while asked.")

(defun romacs-mail-find--people (text minibuffer)
  "The people for TEXT, as hash tables, or nil until the daemon answers;
then MINIBUFFER's completions are shown again."
  (let* ((table (with-current-buffer minibuffer
                  (or romacs-mail-find--people
                      (setq romacs-mail-find--people (make-hash-table :test #'equal)))))
         (found (gethash text table)))
    (cond
     ((eq found 'wait) nil)
     (found (append found nil))
     (t
      (puthash text 'wait table)
      (romacs-mail-request
       "addresses" (romacs-agent-rpc-object "text" text "limit" 30)
       (lambda (result err)
         (puthash text (or (and (not err) (hash-table-p result) (gethash "addresses" result)) []) table)
         (when (and (fboundp 'romacs-complete-refresh) (buffer-live-p minibuffer))
           (romacs-complete-refresh minibuffer))))
      nil))))

;;; The completion table

(defun romacs-mail-find--people-rows (cands names typed)
  "CANDS as (CANDIDATE PREFIX SUFFIX) rows: a person's name first, in the
text's face, padded so their addresses line up, then the candidate
dimmed; TYPED marked in both.  NAMES maps a candidate to its name."
  (let ((width (apply #'max 0 (mapcar (lambda (c) (string-width (gethash c names ""))) cands)))
        (terms (and (not (string-empty-p typed)) (list typed))))
    (mapcar (lambda (cand)
              (let ((name (gethash cand names "")))
                (if (= width 0)
                    (list cand "" "")
                  (list (romacs-mail-highlight (propertize cand 'face 'completions-annotations) terms)
                        (concat (romacs-mail-highlight name terms)
                                (make-string (+ 2 (- width (string-width name))) ?\s))
                        ""))))
            cands)))

(defun romacs-mail-find--table ()
  "A completion table over the last term of a query, in the minibuffer
that asks it."
  (let ((names (make-hash-table :test #'equal)) (typed ""))
    (lambda (string pred action)
      (let* ((minibuffer (current-buffer))
             (start (romacs-mail-find--field-start string))
             (field (substring string start)))
        (pcase action
          ('metadata
           `(metadata (category . romacs-mail-query)
                      (display-sort-function . identity)
                      (affixation-function . ,(lambda (cands) (romacs-mail-find--people-rows cands names typed)))))
          (`(boundaries . ,suffix)
           `(boundaries ,start . ,(romacs-mail-find--field-end string suffix)))
          (_
           (let* ((text (romacs-mail-find--people-text field))
                  (people (and text (romacs-mail-find--people text minibuffer)))
                  (tags (and (string-match-p romacs-mail-find--tag-field field) (romacs-mail-known-tags)))
                  (all (romacs-mail-find--candidates field people tags romacs-mail--folders)))
             (setq typed (or text ""))
             (dolist (p people)
               (puthash (concat (substring field 0 (1+ (string-search ":" field))) (gethash "address" p))
                        (gethash "name" p) names))
             (pcase action
               ('nil (if (member field all) t field))
               ('t (if pred (seq-filter pred all) all))
               ('lambda (and (member field all) t))))))))))

;; The table matched its candidates itself (the daemon, people by name):
;; this style shows them unfiltered, wherever the user's styles would
;; not find "Stefan" in "from:monnier@...".
(defun romacs-mail-find--style-try (string _table _pred point)
  "Leave STRING as typed, point at POINT."
  (cons string point))

(defun romacs-mail-find--style-all (string table pred point)
  "Every completion TABLE gives for STRING's last term before POINT."
  (let* ((before (substring string 0 point))
         (bounds (completion-boundaries before table pred ""))
         (all (all-completions before table pred)))
    (when all (nconc all (car bounds)))))

(add-to-list 'completion-styles-alist
             '(romacs-mail-find--style romacs-mail-find--style-try romacs-mail-find--style-all
                                       "Mail query terms as their table found them."))
(add-to-list 'completion-category-defaults '(romacs-mail-query (styles romacs-mail-find--style)))

(defun romacs-mail-find-read-query (prompt &optional initial on-change allow-empty)
  "Read a mail query with PROMPT, completing its last term; INITIAL is its
start.  ON-CHANGE, when given, is called with the query typed so far
each time typing rests (`romacs-mail-find-live-delay'), including empty
input when ALLOW-EMPTY is non-nil.  RET takes the query as typed; a
completion is taken with the completion UI's insert."
  (let ((sent (if initial (string-trim initial) (and allow-empty ""))))
    (minibuffer-with-setup-hook
        (lambda ()
          (setq-local romacs-complete-preselect 'prompt)
          (romacs-mail-find-status "")
          (when on-change
            ;; As icomplete does: wait out the delay after each command,
            ;; given up at the next key, so no timer is involved.
            (add-hook 'post-command-hook
                      (lambda ()
                        (let ((query (string-trim (minibuffer-contents-no-properties))))
                          (unless (or (and (not allow-empty) (string-empty-p query))
                                      (equal query sent))
                            (when (sit-for romacs-mail-find-live-delay)
                              (setq sent query)
                              (funcall on-change query)))))
                      90 t)))
      (romacs-mail-find-over-window
       (lambda () (string-trim (completing-read prompt (romacs-mail-find--table)
                                                nil nil initial 'romacs-mail-query-history)))))))

(defun romacs-mail-find-over-window (read)
  "Call READ, a minibuffer read, with its prompt over the header line of
the window it filters, none of its rows covered, and no candidate count:
`romacs-mail-find-status' tells what the typed text finds."
  (let ((romacs-complete-position 'window)
        (romacs-complete-count-format nil))
    (funcall read)))

;;; What the text typed finds

(defvar-local romacs-mail-find--status nil
  "In a mail reader's minibuffer: the overlay telling what its text finds.")

(defun romacs-mail-find-status (text &optional minibuffer)
  "Show TEXT before MINIBUFFER's prompt (the current buffer's by default):
what the query typed so far finds, as `romacs-counted' says it,
or \"...\" while that is asked."
  (let ((minibuffer (or minibuffer (current-buffer))))
    (when (buffer-live-p minibuffer)
      (with-current-buffer minibuffer
        (unless (overlayp romacs-mail-find--status)
          (setq romacs-mail-find--status (make-overlay (point-min) (point-min)))
          (overlay-put romacs-mail-find--status 'priority 10))
        (overlay-put romacs-mail-find--status 'before-string
                     (if (string-empty-p text) ""
                       (concat (propertize text 'face 'romacs-mail-count) "  ")))))))

(defun romacs-mail-find-combine-query (base filter)
  "Combine BASE query and optional FILTER into the effective mail query."
  (let ((base (string-trim (or base "*")))
        (filter (and filter (string-trim filter))))
    (cond
     ((or (null filter) (string-empty-p filter)) (if (string-empty-p base) "*" base))
     ((or (string-empty-p base) (equal base "*")) filter)
     (t (format "(%s) and (%s)" base filter)))))

(defun romacs-mail-find-escape-header (text)
  "Escape literal `%' in header-line TEXT so `format-mode-line' keeps it literal."
  (replace-regexp-in-string "%" "%%" text t t))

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

(defun romacs-mail-find-search-lead (icon base filter badge-face p-str b-str avail)
  "Build search header-line lead (ICON, BASE, FILTER, P-STR, B-STR) in AVAIL."
  (let* ((icon-str (if (or (string-empty-p icon) (and filter (< avail 9))) " " (concat " " icon " ")))
         (lead-avail (max 0 (- avail (string-width icon-str))))
         (min-badge (if filter (min lead-avail 8) 0))
         (suffix (cond ((<= (+ (string-width p-str) (string-width b-str)) (- lead-avail min-badge))
                        (concat p-str b-str))
                       ((<= (string-width p-str) (- lead-avail min-badge)) p-str)
                       (t "")))
         (rem (max 0 (- lead-avail (string-width suffix))))
         (base-room (if filter (max 0 (min (/ rem 2) (- rem min-badge))) rem))
         (base-fit (if (> base-room 0) (romacs-mail-truncate-width base base-room) ""))
         (badge (if filter (romacs-mail-find-compact-filter filter (- rem (string-width base-fit)) badge-face) "")))
    (concat icon-str (propertize base-fit 'face 'romacs-mail-header-subject) badge suffix)))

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
  (let* ((win (and (buffer-live-p buf) (get-buffer-window buf)))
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
window, its matches kept filled above it.  The one current-row mark of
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
`romacs-mail-match', above a selected row's band, which would hide their
fill."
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
