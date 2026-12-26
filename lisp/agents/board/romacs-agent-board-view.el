;;; romacs-agent-board-view.el --- Session sources, rows and board rendering  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Build the board from session summaries and history, a project at a time.  A filter reuses
;; the listing.  Row commands live in romacs-agent-board-mode.el.

;;; Code:
(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'romacs-agent-workers)
(require 'romacs-agent-summary)
(require 'romacs-agent-rows)
(require 'romacs-agent-glyphs)
(require 'romacs-agent-ui-marks)
(require 'romacs-agent-log-core)
(require 'romacs-key-hint)
(require 'romacs-truncate)
(require 'romacs-agent-history-read)
(require 'romacs-agent-board-store)
(require 'romacs-desktop-view)
(require 'romacs-agent-board-row)
(require 'romacs-agent-board-project)
(require 'romacs-agent-board-news)
(require 'romacs-agent-board-order)
(require 'romacs-list)
(require 'romacs-popup)
(require 'romacs-quantity)

;;; Faces and options

(defface romacs-agent-board-header '((t :inherit romacs-popup-title))
  "The agent board's header title."
  :group 'romacs-agent)

;; A band takes its height from a named face, not from a plist.
(defface romacs-agent-board-header-air '((t :height 1.7))
  "The space that makes the board's header taller, below its title."
  :group 'romacs-agent)

(defface romacs-agent-board-filter '((t :inherit romacs-popup-key))
  "Active filter terms shown in the board's header."
  :group 'romacs-agent)

(defconst romacs-agent-board--name "*romacs-agents*")

(defcustom romacs-agent-board-window-limit 64
  "Unloaded root sessions each view of the board lists at first.
It lists more as you scroll.  Set nil to list every one."
  :type '(choice (const :tag "All" nil) integer)
  :group 'romacs-agent)

(defcustom romacs-agent-board-display 'drawer
  "How `romacs-agents' presents the board on graphic displays.
`drawer' floats it as a glass side drawer over the frame; `window' shows
it in the selected window.  A matching `display-buffer-alist' entry
always takes precedence."
  :type '(choice (const :tag "Floating side drawer" drawer)
                 (const :tag "Regular window" window))
  :group 'romacs-agent)

(defcustom romacs-agent-board-drawer-side 'left
  "Which side of the frame the floating board drawer docks to."
  :type '(choice (const left) (const right))
  :group 'romacs-agent)

(defcustom romacs-agent-board-drawer-width 56
  "Width of the floating board drawer: columns (integer) or frame fraction."
  :type '(choice integer float)
  :group 'romacs-agent)

(define-obsolete-variable-alias 'romacs-agent-history-per-project 'romacs-agent-board-history-limit "0.3.0")
(defcustom romacs-agent-board-history-limit 20
  "Transcripts shown in the Settled view before `h' expands all of them."
  :type 'natnum
  :group 'romacs-agent)

;;; The view: what the user chose, kept in the board's buffer

(defvar-local romacs-agent-board--words nil "Filter terms every thread shown matches, or nil.")
(defvar-local romacs-agent-board--all-history nil "Every transcript shows in Settled, not only the newest slice.")
(defvar-local romacs-agent-board--window-size nil "Current unloaded root window size, growing as the user scrolls.")
(defvar-local romacs-agent-board--more-sessions 0 "How many threads of the view lie beyond the current board window.")
(defvar-local romacs-agent-board--has-finished nil "Whether any displayed thread looks finished.")
(defvar-local romacs-agent-board--drawn-source nil
  "The source whose sessions the board shows, drawn whole; `drawing' mid-draw.")

(defvar-local romacs-agent-board--footer-cache nil
  "Cached (KEY . STRING) for the footer, cleared whenever the rows change.")

(defun romacs-agent-board--view ()
  "The board's view, from its buffer's choices, for `romacs-agent-board-rows'."
  (list :settled romacs-agent-board--settled
        :words romacs-agent-board--words
        :project (car romacs-agent-board--project)
        :all-history romacs-agent-board--all-history))

;;; Session sources

(cl-defgeneric romacs-agent-board-source-live (source id)
  "SOURCE's session ID to act on, as it is now, or nil when it is gone.")

(cl-defmethod romacs-agent-board-source-live ((_source romacs-agent-log-local-source) id)
  "Session ID, loaded first when it is not."
  (romacs-agent-get id))

(cl-defgeneric romacs-agent-board-source-machine (_source)
  "The name of the machine SOURCE's sessions run on, nil for this one's."
  nil)

(cl-defgeneric romacs-agent-board-source-history (_source)
  "The harness transcripts the board lists with SOURCE's sessions, newest first."
  nil)

(cl-defmethod romacs-agent-board-source-history ((_source romacs-agent-log-local-source))
  (when romacs-agent-board--settled
    (romacs-agent-history-items)))

;;; Rows

(defun romacs-agent-board--children-of (summaries)
  "Map each parent id in SUMMARIES to its direct child summaries."
  (let ((children (make-hash-table :test #'equal)))
    (dolist (summary (reverse summaries))
      (when-let* ((parent (romacs-agent-summary-parent summary)))
        (push summary (gethash parent children))))
    children))

(defun romacs-agent-board--short-project (dir &optional disambiguate)
  "Short label for abbreviated project directory DIR.
When DISAMBIGUATE is non-nil, prepend its parent directory name."
  (let ((base (file-name-nondirectory dir)))
    (cond ((string-empty-p base) dir)
          ((not disambiguate) base)
          (t (let* ((parent (file-name-directory dir))
                    (up (and parent (file-name-nondirectory (directory-file-name parent)))))
               (if (and up (not (string-empty-p up))) (concat up "/" base) base))))))

(defun romacs-agent-board--project-labels (cwds)
  "Map directories in CWDS to short labels, qualifying shared basenames."
  (let ((counts (make-hash-table :test #'equal))
        (labels (make-hash-table :test #'equal)))
    (dolist (cwd cwds)
      (unless (gethash cwd labels)
        (let ((base (romacs-agent-board--short-project cwd)))
          (puthash cwd base labels)
          (cl-incf (gethash base counts 0)))))
    (maphash (lambda (cwd base)
               (when (> (gethash base counts) 1)
                 (puthash cwd (romacs-agent-board--short-project cwd t) labels)))
             labels)
    labels))

(defun romacs-agent-board--text (summary)
  "What a filter's words match in SUMMARY: title, project, provider, model.
Folded by `romacs-search-fold', as the recorded sessions' index has it."
  (romacs-search-fold
   (string-join (delq nil (list (romacs-agent-summary-title summary)
                                (romacs-agent-summary-cwd summary)
                                (romacs-agent-summary-provider summary)
                                (romacs-agent-summary-model summary)))
                " ")))

(defun romacs-agent-board--search-words (words)
  "What the filter's WORDS look for: (parent . ID) for `parent:ID' as typed,
else the word folded as `romacs-agent-board--text' has its text."
  (mapcar (lambda (word)
            (if (string-prefix-p "parent:" word)
                (cons 'parent (string-remove-prefix "parent:" word))
              (romacs-search-fold word)))
          words))

(defun romacs-agent-board--text-matches-p (text words &optional parent)
  "Whether folded TEXT and PARENT match all WORDS.
WORDS are of `romacs-agent-board--search-words'."
  (cl-every (lambda (word)
              (if (consp word) (equal parent (cdr word)) (string-search word text)))
            words))

(defun romacs-agent-board--matches-p (summary words)
  "Whether SUMMARY matches all WORDS of `romacs-agent-board--search-words'."
  (or (null words)
      (romacs-agent-board--text-matches-p (romacs-agent-board--text summary) words
                                          (romacs-agent-summary-parent summary))))

(defun romacs-agent-board--worker-asks (sessions keys)
  "Index waiting workers in SESSIONS by ancestor ID using their state KEYS."
  (let ((parents (make-hash-table :test #'equal))
        (asks (make-hash-table :test #'equal)))
    (dolist (session sessions)
      (puthash (romacs-agent-summary-id session) (romacs-agent-summary-parent session) parents))
    (dolist (session sessions)
      (let ((key (gethash session keys)))
        (when (memq key '(approval question))
          (let* ((id (romacs-agent-summary-id session))
                 (ask (list key id (romacs-agent-summary-title session)))
                 (parent (gethash id parents)) (seen (list id)))
            (while (and parent (not (member parent seen)))
              (push ask (gethash parent asks))
              (push parent seen)
              (setq parent (gethash parent parents)))))))
    asks))

(defun romacs-agent-board--sorted (summaries keys)
  "SUMMARIES by the rank of their KEYS' group (a table), then the newest first."
  (sort (copy-sequence summaries)
        (lambda (a b)
          (let ((x (romacs-agent-board--rank (gethash a keys)))
                (y (romacs-agent-board--rank (gethash b keys))))
            (if (= x y)
                (> (or (romacs-agent-summary-last-time a) 0) (or (romacs-agent-summary-last-time b) 0))
              (< x y))))))

(defun romacs-agent-board--parent-filter-p (words)
  "Whether WORDS of `romacs-agent-board--search-words' select a parent."
  (and (cl-some #'consp words) t))

(defun romacs-agent-board--child-keys (session children keys)
  "Unsettled state KEYS of SESSION's direct delegated CHILDREN."
  (if-let* ((direct (gethash (romacs-agent-summary-id session) children)))
      (cl-loop for child in direct
               for key = (gethash child keys)
               unless (eq key 'settled)
               collect key)
    (cl-loop for row in (romacs-agent-summary-children-rows session)
             for key = (plist-get row :key)
             when (and (plist-get row :id) (not (eq key 'settled)))
             collect key)))

(defun romacs-agent-board--projects (cwds)
  "Map each raw directory in CWDS to its project's abbreviated directory and
label.  Another machine's are not looked for here."
  (let ((projects (make-hash-table :test #'equal)) (here (romacs-agent-log-local-source-p romacs-agent-board-source)))
    (dolist (cwd cwds)
      (with-memoization (gethash cwd projects)
        (romacs-agent-summary--project-directory (if (and here cwd) (romacs-agent-project-home cwd) cwd))))
    (let ((labels (romacs-agent-board--project-labels (hash-table-values projects))))
      (maphash (lambda (raw cwd) (puthash raw (cons cwd (gethash cwd labels)) projects))
               projects))
    projects))

(defun romacs-agent-board--thread-row (session children asks projects now keys)
  "Project SESSION at NOW using CHILDREN, ASKS, PROJECTS and KEYS."
  (let ((project (gethash (romacs-agent-summary-cwd session) projects))
        (key (gethash session keys)))
    (list :kind 'thread :id (romacs-agent-summary-id session) :summary session
          :worker-asks (gethash (romacs-agent-summary-id session) asks)
          :key key :cwd (car project) :project (cdr project)
          :age (unless (eq key 'working) (romacs-agent-board--age (romacs-agent-summary-last-time session) now))
          :children (romacs-agent-board--child-keys session children keys))))

(defun romacs-agent-board--history-text (item cwd)
  "Folded searchable text for transcript ITEM in project CWD."
  (romacs-search-fold
   (string-join (delq nil (list (plist-get item :title) cwd
                                (when-let* ((h (plist-get item :harness))) (format "%s" h))))
                " ")))

(defun romacs-agent-board--history-rows (history words view projects now)
  "Project newest-first HISTORY for VIEW using PROJECTS at NOW.
WORDS are VIEW's, by `romacs-agent-board--search-words'."
  (let* ((only (plist-get view :project))
         (items (seq-filter (lambda (item)
                              (or (null words)
                                  (romacs-agent-board--text-matches-p
                                   (romacs-agent-board--history-text item (car (gethash (plist-get item :cwd) projects)))
                                   words)))
                            (if only (seq-filter (lambda (item) (equal only (car (gethash (plist-get item :cwd) projects))))
                                                 history)
                              history)))
         (shown (if (plist-get view :all-history) items (seq-take items romacs-agent-board-history-limit))))
    (append (mapcar (lambda (item)
                      (let ((project (gethash (plist-get item :cwd) projects)))
                        (list :kind 'history :id (plist-get item :path) :item item
                              :age (romacs-agent-board--age (plist-get item :mtime) now)
                              :cwd (car project) :project (cdr project))))
                    shown)
            (and (> (length items) (length shown))
                 (list (list :kind 'more :id 'more :count (- (length items) (length shown))))))))

(defun romacs-agent-board--prepare (sessions history)
  "Index SESSIONS, sort roots across all projects, and compute project labels."
  (let ((children (romacs-agent-board--children-of sessions))
        (priorities (make-hash-table :test #'eq))
        (keys (make-hash-table :test #'eq))
        cwds)
    (dolist (session sessions)
      (puthash session (romacs-agent-summary-state-key session) keys)
      (push (romacs-agent-summary-cwd session) cwds))
    (dolist (item history)
      (push (plist-get item :cwd) cwds))
    (let ((asks (romacs-agent-board--worker-asks sessions keys)))
      (dolist (session sessions)
        (puthash session (romacs-agent-board--priority (gethash session keys)
                                                      (gethash (romacs-agent-summary-id session) asks))
                 priorities))
      (let* ((sorted (romacs-agent-board--sorted sessions priorities))
             (roots (seq-filter (lambda (session) (null (romacs-agent-summary-parent session))) sorted)))
        (list sorted children asks roots history (romacs-agent-board--projects cwds) keys)))))

(defun romacs-agent-board--listing-rows (listing view)
  "Project a prepared LISTING into flat rows for VIEW."
  (pcase-let* ((`(,sessions ,children ,asks ,roots ,history ,projects ,keys) listing)
               (now (float-time))
               (words (romacs-agent-board--search-words (plist-get view :words)))
               (settled-view (and (plist-get view :settled) t))
               (only (plist-get view :project))
               (pool (if (romacs-agent-board--parent-filter-p words) sessions roots))
               (threads (cl-loop for session in pool
                                 when (and (eq (eq (gethash session keys) 'settled) settled-view)
                                           (or (null only)
                                               (equal only (car (gethash (romacs-agent-summary-cwd session) projects))))
                                           (romacs-agent-board--matches-p session words))
                                 collect (romacs-agent-board--thread-row session children asks projects now keys))))
    (append threads
            (when settled-view (romacs-agent-board--history-rows history words view projects now)))))

(defun romacs-agent-board-rows (sessions history view)
  "The board's flat rows for SESSIONS and HISTORY in VIEW.
Active view lists unsettled root sessions across projects ordered by
urgency then recency; Settled view lists settled root sessions followed
by harness transcripts.  An explicit `parent:ID' filter term in VIEW's
:words lists that parent's delegated children flat.
Each row is a plist of :kind (`thread', `history' or `more'),
:id, and for threads/history :project and :cwd."
  (romacs-agent-board--listing-rows (romacs-agent-board--prepare sessions history) view))

;;; Lines

(defun romacs-agent-board--line (row width)
  "ROW, WIDTH columns wide."
  (pcase (plist-get row :kind)
    ('section (romacs-agent-board--section-line row width))
    ('fold (romacs-agent-board--fold-line row width))
    ((or 'thread 'history) (romacs-agent-board--thread-line row width))
    ('more (romacs-agent-board--entry (romacs-agent-glyph 'board-closed) (format "%d more" (plist-get row :count))
                                      (romacs-key-hint "\\[romacs-agent-board-history] shows all" 'romacs-ui-card-note)
                                      width))))

(defun romacs-agent-board--looks-finished-p (row)
  "Whether ROW and its displayed workers look finished, without reading the store."
  (and (memq (plist-get row :key) romacs-agent-board--over-keys)
       (cl-every (lambda (key) (memq key romacs-agent-board--over-keys)) (plist-get row :children))))

(defun romacs-agent-board--keys-of (rows)
  "The states of every thread ROWS show."
  (delq nil (mapcar (lambda (row) (and (eq (plist-get row :kind) 'thread) (romacs-agent-board--row-priority row))) rows)))

(defun romacs-agent-board--live-p (rows)
  "Whether one of the threads ROWS show works: the banner moves."
  (and (seq-intersection (romacs-agent-board--keys-of rows) romacs-agent-ui--live-keys) t))

;;; Header

(defun romacs-agent-board--at-work (rows)
  "How many threads of ROWS need the user and how many others work, or nil."
  (let* ((others (cl-remove 'needs rows :key #'romacs-agent-board--own-section))
         (needs (- (length rows) (length others)))
         (working (car (romacs-agent-board--counts others)))
         (said (delq nil (list (and (> needs 0) (propertize (format "%d need%s you" needs (if (= needs 1) "s" ""))
                                                            'face 'romacs-agent-approval))
                               (and (> working 0) (propertize (format "%d working" working) 'face 'romacs-popup-also))))))
    (and said (string-join said (propertize " · " 'face 'romacs-popup-also)))))

(defun romacs-agent-board--calm-p (rows)
  "Whether ROWS, the whole board's and all read, hold nothing for the user."
  (and rows
       (not (or romacs-agent-board--settled romacs-agent-board--words romacs-agent-board--project
                (romacs-agent-board--reading-p)))
       (cl-notany #'romacs-agent-board--needs-you-p rows)))

(defun romacs-agent-board--summary (width rows)
  "What the header of ROWS says at its right, WIDTH columns wide."
  (let* (;; Those the store holds past the ones drawn count too.
         (count (+ (cl-count-if (lambda (r) (memq (plist-get r :kind) '(thread history))) rows)
                   romacs-agent-board--more-sessions))
         (said (or (romacs-agent-board--at-work rows)
                   (propertize (romacs-counted count "session") 'face 'romacs-popup-also))))
    ;; A narrow board has no room for it beside its name.
    (if (and (>= width 48) (romacs-agent-board--calm-p rows))
        (concat (propertize "nothing needs you · " 'face 'romacs-popup-also) said)
      said)))

(defun romacs-agent-board--header (width rows)
  "Name the view and count its ROWS on one line WIDTH columns wide."
  (let* ((machine (and (not (eq romacs-agent-board--drawn-source 'drawing))
                       (romacs-agent-board-source-machine (or romacs-agent-board--drawn-source romacs-agent-board-source))))
         (title (concat " " (propertize (if romacs-agent-board--settled "Settled" "Agents") 'face 'romacs-agent-board-header)
                        (if machine (propertize (concat " · " machine) 'face 'romacs-popup-also) "")
                        (if romacs-agent-board--project
                            (concat (propertize " › " 'face 'romacs-popup-also)
                                    (propertize (cadr romacs-agent-board--project) 'help-echo (car romacs-agent-board--project)))
                          "")
                        (if romacs-agent-board--words
                            (propertize (concat "  / " (string-join romacs-agent-board--words " ")) 'face 'romacs-agent-board-filter)
                          "")
                        (if (romacs-agent-board--reading-p) (propertize "  reading…" 'face 'romacs-agent-dim) "")))
         (right (romacs-agent-board--summary width rows)))
    (concat (romacs-agent-board--band (romacs-truncate title (max 8 (- width (string-width right) 3))) right width)
            ;; Air under it, which stays as the rows scroll below.
            (propertize " " 'face 'romacs-agent-board-header-air 'display '(space :width 1)))))

;;; Drawing

(defun romacs-agent-board--empty ()
  "What the board says with no row: a calm line in the text's own colour,
then a quiet one; the footer names the commands."
  (pcase-let ((`(,said . ,why)
               (cond ((romacs-agent-board--reading-p) '("Reading sessions" . "They show here once read"))
                     (romacs-agent-board--words '("No match" . "No session here has these words"))
                     (romacs-agent-board--settled '("Nothing is settled" . "No settled sessions"))
                     (t '("All settled" . "No active sessions")))))
    (concat (propertize said 'face 'bold) "\n" (propertize why 'face 'romacs-agent-dim))))

(defvar-local romacs-agent-board--listing nil
  "The board's prepared listing as (SOURCE SCOPE . DATA), SCOPE the
sessions it is of (`romacs-agent-board--scope').")

(defun romacs-agent-board--full-needed-p (source)
  "Whether the board lists every session of SOURCE its view has: another
machine's, or this one's when the user asked for no window."
  (or (null romacs-agent-board-window-limit)
      (not (romacs-agent-log-local-source-p source))))

(defun romacs-agent-board--scope (source)
  "What the view shown lists of SOURCE, as (LIMIT GROUP WORDS) for
`romacs-agent-summary-window', or nil for all another machine has."
  (when (romacs-agent-log-local-source-p source)
    (list (and romacs-agent-board-window-limit
               (or romacs-agent-board--window-size romacs-agent-board-window-limit))
          (and romacs-agent-board--settled 'settled)
          (if romacs-agent-board--project
              (cons (cddr romacs-agent-board--project) romacs-agent-board--words)
            romacs-agent-board--words))))

(defun romacs-agent-board--list (source scope)
  "SOURCE's sessions of SCOPE, prepared (`romacs-agent-board--prepare').
Transcripts come after the last settled thread, or once all are asked for;
another machine's, listed for every view at once, always do."
  (let* ((romacs-agent-index-held (romacs-agent-board--now-p))
         (listed (if scope (apply #'romacs-agent-summary-window scope)
                   (list :summaries (romacs-agent-summary nil source) :more 0))))
    (setq romacs-agent-board--more-sessions (plist-get listed :more)
          romacs-agent-board--unread (plist-get listed :unread))
    (when (and (not romacs-agent-index-held) (romacs-agent-board--list-history))
      (setq romacs-agent-board--listing nil))
    (romacs-agent-board--prepare
     (plist-get listed :summaries)
     (and (or (null scope)
              (and romacs-agent-board--settled
                   (or romacs-agent-board--all-history (zerop romacs-agent-board--more-sessions))))
          (romacs-agent-board--history source)))))

(defun romacs-agent-board--history (source)
  "SOURCE's transcripts, those of the listing before when only the view changed."
  (or (and (eq (car romacs-agent-board--listing) source) (nth 6 romacs-agent-board--listing))
      (ignore-error romacs-agent-store-unread (romacs-agent-board-source-history source))))

(defun romacs-agent-board--listing (source)
  "Return the current listing from SOURCE, made once after a change."
  (let ((scope (romacs-agent-board--scope source)) (cached romacs-agent-board--listing))
    (unless (and cached (eq (car cached) source) (equal (cadr cached) scope))
      (setq romacs-agent-board--listing (cl-list* source scope (romacs-agent-board--list source scope))))
    (cddr romacs-agent-board--listing)))

(defun romacs-agent-board--draw-soon ()
  "Draw this board for what threads did: paced, but at once from a new source."
  (let* ((buffer (current-buffer))
         (draw (lambda () (with-current-buffer buffer (romacs-agent-board--redraw)))))
    (if (eq romacs-agent-board-source romacs-agent-board--drawn-source)
        (romacs-agent-board--draw-paced draw)
      (funcall draw))))

(defvar-local romacs-agent-board--drawn-look nil "Snapshot of `romacs-agent-board--look' at the last draw.")

(defun romacs-agent-board--font-changed ()
  "Measure and draw the board's text afresh, at once while it shows."
  (setq romacs-agent-board--small-width nil)
  (when-let* ((buffer (get-buffer romacs-agent-board--name)))
    (with-current-buffer buffer
      (setq romacs-agent-board--drawn-look nil)
      (when (romacs-agent-board--shown) (romacs-agent-board--draw-soon)))))

(add-hook 'after-setting-font-hook #'romacs-agent-board--font-changed)
(add-hook 'romacs-agent-glyph-alist-changed-hook #'romacs-agent-board--font-changed)

(defun romacs-agent-board--look ()
  "What a line shows that its row does not hold: a change draws all anew."
  (cl-list* romacs-agent-glyphs romacs-agent-board--settled (car romacs-agent-board--project) romacs-agent-glyph-alist))

(defun romacs-agent-board--look-snapshot ()
  "Copy `romacs-agent-board--look', whose glyphs may be edited in place."
  (mapcar (lambda (part)
            (if (consp part)
                (cons (car part) (if (stringp (cdr part)) (copy-sequence (cdr part)) (cdr part)))
              part))
          (romacs-agent-board--look)))

(defvar-local romacs-agent-board--wanted nil
  "Where a restored board returns once the store is read, as (ID . AT):
to the row ID, while point is still on the row AT, nil for none.")

(defun romacs-agent-board--more-to-read-p ()
  "Whether rows of the view may still come from the store or transcripts."
  (or romacs-agent-board--unread (romacs-agent-board--reading-p)))

(defun romacs-agent-board--row-id ()
  "The id of the row at point, or the one it is to return to."
  (let ((id (plist-get (romacs-list-row) :id)))
    (pcase romacs-agent-board--wanted
      (`(,wanted . ,(pred (equal id))) wanted)
      (_ id))))

(defun romacs-agent-board--return (id)
  "Go to the row ID here and in the windows; nil when it does not show."
  (when-let* ((at (romacs-list-goto id)))
    (romacs-desktop-view-goto at)
    (romacs-list-highlight)
    at))

(defun romacs-agent-board--await (id)
  "Return to the row ID now, or once more is read: from the row this draw
left point on, unless the user moves off it.  With nil, give up."
  (setq romacs-agent-board--wanted
        (and id (not (romacs-agent-board--return id)) (romacs-agent-board--more-to-read-p)
             (cons id (plist-get (romacs-list-row) :id)))))

(defvar-local romacs-agent-board--lost nil
  "Windows whose selection vanished, as (WINDOW REPLACEMENT LOST-ID).")

(defun romacs-agent-board--window-id (window)
  (save-excursion
    (goto-char (window-point window))
    (plist-get (romacs-list-row) :id)))

(defun romacs-agent-board--paint (buffer rows width reuse)
  "Render ROWS in BUFFER at WIDTH with REUSE, guarding displaced selections."
  (let ((before (mapcar (lambda (win) (cons win (romacs-agent-board--window-id win)))
                        (romacs-list-windows buffer))))
    (romacs-list-render buffer rows width reuse)
    (setq romacs-agent-board--lost
          (cl-loop for (win . old) in before
                   for entry = (assq win romacs-agent-board--lost)
                   for now = (romacs-agent-board--window-id win)
                   for lost = (if (and old (not (equal now old))) old
                                (and (equal old (cadr entry)) (nth 2 entry)))
                   when lost collect (list win now lost)))))

(defvar-local romacs-agent-board--rows nil
  "The threads and transcripts of the view drawn, those folded too.")

(defun romacs-agent-board--shown-rows (rows at)
  "ROWS as the board shows them, the one named AT among them: by project,
but for one project alone, and for Settled, by time."
  (setq romacs-agent-board--rows rows)
  (if (or romacs-agent-board--settled romacs-agent-board--project) rows
    ;; What a filter finds shows, all of it.
    (let ((romacs-agent-board-finished-limit (unless romacs-agent-board--words romacs-agent-board-finished-limit)))
      (romacs-agent-board--arranged rows (romacs-agent-board--sections) (unless romacs-agent-board--words romacs-agent-board--folds) at))))

(defun romacs-agent-board--first-thread ()
  "The id of the first thread shown, or nil."
  (plist-get (seq-find (lambda (row) (eq (plist-get row :kind) 'thread)) (romacs-list-shown-rows)) :id))

(defun romacs-agent-board--render (buffer &optional columns refresh)
  "Draw BUFFER's board COLUMNS wide, by default as wide as its windows.
On REFRESH keep unchanged rows of the same source and layout."
  (with-current-buffer buffer
    (let* ((source romacs-agent-board-source)
           (listing (romacs-agent-board--listing source))
           (view (romacs-agent-board--view))
           (rows (romacs-agent-board--in-order
                  (romacs-agent-board--listing-rows listing view)
                  (list source romacs-agent-board--settled romacs-agent-board--words romacs-agent-board--project)))
           (width (or columns (romacs-list-columns buffer)))
           (at (romacs-agent-board--row-id)) (on-row (romacs-list-row))
           (reuse (and refresh (eq source romacs-agent-board--drawn-source)
                       (equal-including-properties (romacs-agent-board--look) romacs-agent-board--drawn-look))))
      (setq romacs-agent-board--drawn-source 'drawing
            romacs-agent-board--has-finished
            (and (not romacs-agent-board--settled) (romacs-agent-log-source-commands-p source)
                 (cl-some #'romacs-agent-board--looks-finished-p rows))
            romacs-agent-board--footer-cache nil)
      (romacs-agent-board--paint buffer (romacs-agent-board--shown-rows rows at) width reuse)
      ;; Opened, it is on a thread, ready to open, not on a heading.
      (unless on-row (when-let* ((first (romacs-agent-board--first-thread))) (romacs-agent-board--return first)))
      (when romacs-agent-board--wanted (romacs-agent-board--await (and (equal at (car romacs-agent-board--wanted)) at)))
      ;; Another turn may have held the board, a filter being typed, and the
      ;; draw have waited for it: these ROWS are then of the view before.
      (if (not (and (eq listing (cddr romacs-agent-board--listing)) (equal view (romacs-agent-board--view))))
          (romacs-agent-board--render buffer columns)
        (romacs-agent-board--show-news rows)
        (unless reuse (setq romacs-agent-board--drawn-look (romacs-agent-board--look-snapshot)))
        (setq romacs-agent-board--drawn-source source
              header-line-format (romacs-agent-board--header width rows))
        (force-mode-line-update)
        (when (or romacs-agent-board--unread (romacs-agent-board--history-wanted-p))
          (romacs-agent-board--catch-up))))))

(defun romacs-agent-board--catch-up ()
  "Know what others recorded once the current board has painted, and draw it."
  (romacs-agent-board--know-soon #'romacs-agent-board--draw-read))

(defun romacs-agent-board--windows-at-top ()
  "The windows that show the board from its start, point on its first row."
  (let ((first (get-text-property (point-min) 'romacs-list-row)))
    (seq-filter (lambda (window)
                  (and (= (window-start window) (point-min))
                       (eq (get-text-property (window-point window) 'romacs-list-row) first)))
                (romacs-list-windows (current-buffer)))))

(defun romacs-agent-board--draw-read ()
  "Draw the current board again, more of it read.  A Settled view still at
the top of what it drew while it was read stays there, its newest thread
selected, not the one that stood first meanwhile; a restored one is on its
way to its row."
  (let ((top (and romacs-agent-board--settled (romacs-agent-board--reading-p)
                  (not romacs-agent-board--wanted) (romacs-agent-board--windows-at-top))))
    (setq romacs-agent-board--listing nil romacs-agent-board--unread nil)
    (when (romacs-list-windows (current-buffer)) (romacs-agent-board--redraw))
    (when top
      (dolist (window top)
        (set-window-point window (point-min))
        (set-window-start window (point-min) t))
      ;; Another window's place is not the selected one's.
      (when (or (memq (selected-window) top) (not (eq (window-buffer) (current-buffer))))
        (goto-char (point-min)))
      (romacs-list-highlight))))

(defun romacs-agent-board--fresh (row)
  "ROW of its session's summary read again, for its live cells."
  (let ((summary (or (romacs-agent-summary-kept (plist-get row :id))
                     (romacs-agent-summary (plist-get row :id) romacs-agent-board-source))))
    (if (or (null summary) (eq summary (plist-get row :summary))) row
      (plist-put (copy-sequence row) :summary summary))))

(defun romacs-agent-board--shown ()
  "The board's buffer, while it shows and is not a restored one to fill."
  (when-let* ((buffer (get-buffer romacs-agent-board--name))
              ((not (with-current-buffer buffer (romacs-desktop-view-recipe))))
              ((romacs-list-windows buffer)))
    buffer))

(defun romacs-agent-board--refresh ()
  "Invalidate the listing and draw it again while the board shows."
  (let ((shown (romacs-agent-board--shown)))
    (when-let* ((buffer (or shown (get-buffer romacs-agent-board--name))))
      (with-current-buffer buffer
        (setq romacs-agent-board--listing nil)
        (when shown
          (romacs-agent-board--draw-soon)
          (romacs-agent-board--catch-up))))))

(defun romacs-agent-board--redraw (&optional listing-changed)
  "Draw the board, keeping unchanged rows; make the listing again when
LISTING-CHANGED is non-nil.  A restored one not read yet stays as it is."
  (when listing-changed (setq romacs-agent-board--listing nil))
  (unless (romacs-desktop-view-recipe)
    (romacs-agent-board--render (current-buffer) nil t)))

(provide 'romacs-agent-board-view)
;;; romacs-agent-board-view.el ends here
