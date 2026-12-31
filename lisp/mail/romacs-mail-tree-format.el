;;; romacs-mail-tree-format.el --- Pure formatting for mail thread trees -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Reply-graph layout, state cells, rows and summaries for `romacs-mail-tree-mode'.
;; `romacs-mail-tree-rows' supplies the visible rows and requests each page.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-mail)
(require 'romacs-mail-find)
(require 'romacs-mail-message)
(require 'romacs-quantity)

(defconst romacs-mail-tree--state-width 7
  "Columns reserved for unread, search and secondary marks.")
(defconst romacs-mail-tree--author-width 20
  "Columns reserved for the sender name in a wide tree.")
(defconst romacs-mail-tree--narrow-author-width 9
  "Columns reserved for the sender name in a narrow tree.")
(defconst romacs-mail-tree--graph-col 36
  "Column where the reply graph starts in a wide tree (7+1+6+1+20+1).")
(defconst romacs-mail-tree--narrow-graph-col 25
  "Column where the reply graph starts in a narrow tree (7+1+6+1+9+1).")
(defconst romacs-mail-tree--columns
  '(("State" 1 7) ("Date" 2 6 :align right) ("Thread" 5 nil))
  "Display columns of `romacs-mail-tree-mode'.
The Thread cell carries the sender, a `:align-to' anchor fixing the
graph's pixel origin, the drawn graph, snippet, and right-aligned tags.")
(defconst romacs-mail-tree--narrow-width 90
  "Columns under which a tree is narrow: first names and fewer tags.")
(defconst romacs-mail-tree--max-lane 60
  "The rightmost lane a graph draws in: its rails are a fixnum's bits.")
(defconst romacs-mail-tree--state-tags '("unread" "flagged" "replied" "attachment" "spam")
  "Tags the state column shows as glyphs, never as chips.")

(defun romacs-mail-tree--unread-p (row)
  "Return non-nil when tree ROW is unread."
  (member "unread" (romacs-mail-message-tags row)))

(defun romacs-mail-tree--depth (row)
  "Return the depth of tree ROW."
  (or (gethash "depth" row) 0))

(defun romacs-mail-tree--name (row)
  "Return the display name of tree ROW's sender."
  (let ((name (gethash "name" row)))
    (if (and (stringp name) (not (string-empty-p name)) (not (equal name "Unknown")))
        name
      (or (gethash "from" row) "?"))))

(defun romacs-mail-tree--narrow-p (width)
  "Return non-nil when a tree WIDTH columns wide is narrow."
  (< width romacs-mail-tree--narrow-width))

(defface romacs-mail-tree-node '((t :inherit romacs-mail-muted))
  "A read message's node in a tree graph: a clear dim ring in its foreground."
  :group 'romacs-mail)

(defface romacs-mail-tree-match-node '((t :inherit romacs-mail-flag-mark))
  "A search match's node in a tree graph: a dot with a halo."
  :group 'romacs-mail)

(defconst romacs-mail-tree--node-faces
  '((match . romacs-mail-tree-match-node) (filled . romacs-mail-unread-mark) (ring . romacs-mail-tree-node))
  "The face of each kind of node in a tree graph.")

(cl-defstruct (romacs-mail-tree-place (:constructor romacs-mail-tree--place) (:copier nil))
  "Where a row sits in its thread's graph.
LANE is its node's lane; PARENT the lane of the row it replies under (nil
for a root), its own for a single reply, the one left of it for one of
several; CONT whether that parent's rail goes on below; CHILD whether a
reply shows below it; RAILS the lanes crossing its row, as bits; UP the
index of the row it replies under."
  (lane 0) parent cont child (rails 0) up)

(defun romacs-mail-tree--ups (rows)
  "Return a vector of the index each of ROWS replies under, or nil: the
nearest row above it that is shallower."
  (let ((ups (make-vector (length rows) nil)) (stack nil))
    (dotimes (i (length rows))
      (let ((depth (romacs-mail-tree--depth (aref rows i))))
        (while (and stack (>= (caar stack) depth)) (pop stack))
        (aset ups i (cdar stack))
        (push (cons depth i) stack)))
    ups))

(defun romacs-mail-tree--topology (rows)
  "Return a vector of each of ROWS' `romacs-mail-tree-place'.
A single reply goes on down its parent's lane; each of several forks into
the lane right of the parent's, whose rail runs down to the last of them."
  (let* ((n (length rows)) (ups (romacs-mail-tree--ups rows))
         (kids (make-vector n 0)) (last (make-vector n nil))
         (places (make-vector n nil)) (open 0))
    (dotimes (i n)
      (when-let* ((up (aref ups i))) (cl-incf (aref kids up)) (aset last up i)))
    (dotimes (i n)
      (let* ((up (aref ups i))
             (from (and up (romacs-mail-tree-place-lane (aref places up))))
             (fork (and up (> (aref kids up) 1)))
             (lane (cond ((not up) 0) (fork (min romacs-mail-tree--max-lane (1+ from))) (t from)))
             (bit (if from (ash 1 from) 0)))
        (aset places i (romacs-mail-tree--place
                        :lane lane :parent from :up up :child (> (aref kids i) 0)
                        :cont (and fork (not (eql (aref last up) i)))
                        :rails (logand open (lognot bit))))
        (when (and fork (eql (aref last up) i)) (setq open (logand open (lognot bit))))
        (when (> (aref kids i) 1) (setq open (logior open (ash 1 lane))))))
    places))

(defun romacs-mail-tree--path (places index from)
  "Return the (UP . ROW) steps of PLACES from row INDEX up toward its root:
ROW replies under UP.  They stop at the first from above row FROM: those
further up light nothing from there down."
  (let ((steps nil) up)
    (while (setq up (and (>= index from) (romacs-mail-tree-place-up (aref places index))))
      (push (cons up index) steps)
      (setq index up))
    steps))

(defun romacs-mail-tree--lit (places path i)
  "Return (RAILS . BRANCH), what of row I of PLACES the selected row's PATH
lights: the lanes, as bits, of the rails from each UP down past I to its
ROW, and whether I is a ROW, its branch from its UP lit."
  (let ((rails 0) (branch nil))
    (pcase-dolist (`(,up . ,row) path)
      (cond ((= i row) (setq branch t))
            ((and (<= up i) (< i row))
             (setq rails (logior rails (ash 1 (romacs-mail-tree-place-lane (aref places up))))))))
    (cons rails branch)))

(defun romacs-mail-tree--graph-col (narrow)
  "Return the column where the reply graph starts for NARROW or wide layout."
  (if narrow romacs-mail-tree--narrow-graph-col romacs-mail-tree--graph-col))

(defun romacs-mail-tree--graph-budget (room-px)
  "Return the maximum pixel width for the reply graph inside ROOM-PX,
always reserving room for the message preview."
  (let* ((room-px (max 0 room-px))
         (preview (min (floor room-px 2) 64))
         (avail (max 0 (- room-px preview))))
    (min avail (max 120 (min 220 (floor (* 0.25 room-px)))))))

(defun romacs-mail-tree--pad (step)
  "Return total horizontal stretch padding (left + right) in pixels for STEP."
  (if (< step 6) 6 10))

(defun romacs-mail-tree--step (places room-px)
  "Return the pixels from lane to lane of PLACES' graph in ROOM-PX of room,
or nil when the graph cannot fit within its budget without clipping."
  (let* ((top (seq-reduce (lambda (top place) (max top (romacs-mail-tree-place-lane place))) places 0))
         (budget (romacs-mail-tree--graph-budget room-px))
         (wide (floor (max 0 (- budget 10)) (1+ top)))
         (fit (if (>= wide 6) wide (min 5 (floor (max 0 (- budget 6)) (1+ top))))))
    (and (>= fit 3) (min 16 fit))))

(defun romacs-mail-tree--node (unread match)
  "Use a filled node for UNREAD even on a search MATCH."
  (cond (unread 'filled) (match 'match) (t 'ring)))

(defun romacs-mail-tree--spec (place step node)
  "The `(tree ...)' display spec drawing PLACE in lanes STEP apart, with NODE."
  (pcase-let (((cl-struct romacs-mail-tree-place lane parent cont child rails) place))
    `(tree :width ,(+ (romacs-mail-tree--pad step) (* (1+ lane) step)) :step ,step :lane ,lane :parent ,parent
           :cont ,cont :child ,child :rails ,rails :node ,node
           :rail-face romacs-mail-rail :active-face romacs-mail-tree-active
           :node-face ,(alist-get node romacs-mail-tree--node-faces))))

(defun romacs-mail-tree--fallback (place node)
  "The text PLACE's graph with NODE shows as without a window system."
  (pcase-let (((cl-struct romacs-mail-tree-place lane parent cont rails) place))
    (concat (mapconcat (lambda (k) (cond ((eql k parent) (if cont "├─" "╰─"))
                                         ((/= 0 (logand rails (ash 1 k))) "│ ")
                                         (t "  ")))
                       (number-sequence 0 (1- lane)) "")
            (if (and parent (eql parent lane)) "↳" "")
            (propertize (pcase node ('match "◆") ('filled "●") (_ "○"))
                        'face (alist-get node romacs-mail-tree--node-faces))
            " ")))

(defun romacs-mail-tree--graph-cell (place step node)
  "PLACE's graph with NODE, lanes STEP pixels apart: drawn as vectors on a
window system, its `romacs-mail-graph' text the rails in characters.
When STEP is nil, omit the graph so preview text keeps its room."
  (if (null step)
      ""
    (let ((text (romacs-mail-tree--fallback place node)))
      (add-face-text-property 0 (length text) 'romacs-mail-rail t text)
      (add-text-properties 0 (length text) `(romacs-mail-graph t display ,(romacs-mail-tree--spec place step node)) text)
      text)))

(defun romacs-mail-tree--graph-width (graph char-px)
  "The columns GRAPH takes: its drawn pixels in columns CHAR-PX wide on a
window system, else its text's."
  (cond ((length= graph 0) 0)
        (char-px (ceiling (plist-get (cdr (get-text-property 0 'display graph)) :width) char-px))
        (t (string-width graph))))

(defun romacs-mail-tree--state-cell (unread hidden match tags)
  "Show UNREAD, HIDDEN unread replies, search MATCH and other TAGS.
An open ring means only the folded replies have unread mail."
  (let ((dot (cond (unread (romacs-mail-glyph 'unread 'romacs-mail-unread-mark))
                   ((and hidden (> (cdr hidden) 0))
                    (propertize "○" 'face 'romacs-mail-unread-mark 'help-echo "Unread replies inside"))))
        (hit (and match (romacs-mail-glyph 'hit 'romacs-mail-hit-mark))))
    (romacs-ui-state-slots (list dot hit (romacs-mail-find-secondary-mark tags)))))

(defun romacs-mail-tree--thread-cell (lead hit snippet chips room &optional lead-w char-px)
  "Format Thread cell with LEAD, HIT or SNIPPET, and right-aligned CHIPS.
Fits within ROOM columns, LEAD taking LEAD-W of them (else its text's),
each CHAR-PX wide."
  (let* ((room (max 1 (or room 80)))
         (lead-w (or lead-w (string-width lead)))
         (chips-w (if (and chips (not (string-empty-p chips))) (string-width chips) 0))
         (show-chips (and (> chips-w 0) (>= (- room lead-w chips-w 2) 14)))
         (body-room (max 1 (- room lead-w (if show-chips (+ chips-w 2) 0))))
         (body (if hit
                   (romacs-mail-find-excerpt hit body-room)
                 (romacs-mail-truncate-width snippet body-room))))
    (if show-chips
        (concat lead body
                (romacs-mail-find-chips-pad chips-w char-px (max 2 (- room lead-w (string-width body) chips-w)))
                chips)
      (concat lead body))))

(defun romacs-mail-tree--unread-label (count)
  "The unread COUNT for a thread or fold, nil when all have been read."
  (when (> count 0)
    (propertize (format "%d unread" count) 'face '(bold default))))

(defun romacs-mail-tree--unread-badge (label)
  "Pair the unread dot with LABEL."
  (concat (romacs-mail-glyph 'unread 'romacs-mail-unread-mark) " " label))

(defun romacs-mail-tree--fold-mark (hidden room)
  "Mark HIDDEN replies (TOTAL . UNREAD), shortening the label in little ROOM."
  (let* ((total (car hidden))
         (unread (cdr hidden))
         (label (romacs-mail-tree--unread-label unread))
         (fold (concat (romacs-mail-glyph 'closed 'romacs-mail-count)
                       (propertize (format " %d " total) 'face 'romacs-mail-count
                                   'help-echo (concat (romacs-counted total "reply" "replies") " folded")))))
    (cond ((null label) fold)
          ((< room (+ (string-width fold) (string-width label) 8))
           (concat fold (romacs-mail-tree--unread-badge (propertize (number-to-string unread) 'face '(bold default))) " "))
          (t (concat fold " " (romacs-mail-tree--unread-badge label) "  ")))))

(defun romacs-mail-tree--snippet-face (searching context unread)
  "Emphasize UNREAD previews even on CONTEXT rows while SEARCHING."
  (cond (unread '(bold default))
        (context 'romacs-mail-context)
        (searching 'default)
        (t 'romacs-mail-snippet)))

(defun romacs-mail-tree--fit-author-px (text limit-px)
  "Trim propertized TEXT with `…' until its pixel width in the current
buffer fits in LIMIT-PX, preserving face and highlight properties."
  (if (<= (romacs-mail-find-pixel-width text) limit-px)
      text
    (let ((w (1- (string-width text)))
          (face (get-text-property 0 'face text))
          (out text))
      (while (and (> w 1) (> (romacs-mail-find-pixel-width out) limit-px))
        (setq out (truncate-string-to-width text w nil nil (propertize "…" 'face face))
              w (1- w)))
      out)))

(defun romacs-mail-tree--format-author (row ctx unread &optional prefix context)
  "Format the Author column for ROW using CTX, UNREAD, rendered PREFIX,
and CONTEXT (dimmed for read ancestors of a match)."
  (let* ((from (or (gethash "from" row) ""))
         (narrow (plist-get ctx :narrow))
         (author-w (if narrow romacs-mail-tree--narrow-author-width romacs-mail-tree--author-width))
         (char-px (plist-get ctx :char-px))
         (author (if (and context (not unread)) 'romacs-mail-context (romacs-mail-author-face from)))
         (name (romacs-mail-tree--name row))
         (display (romacs-mail-truncate-width (if narrow (car (split-string name)) name) author-w))
         (face (if unread (list 'bold author) author))
         (styled (romacs-mail-highlight (propertize display 'face face) (plist-get ctx :terms))))
    (if (not char-px)
        styled
      (let* ((target-px (* (romacs-mail-tree--graph-col narrow) char-px))
             (prefix-px (if prefix (romacs-mail-find-pixel-width prefix)
                          (* (- (romacs-mail-tree--graph-col narrow) author-w 1) char-px)))
             (limit-px (max char-px (- target-px prefix-px char-px))))
        (romacs-mail-tree--fit-author-px styled limit-px)))))

(defun romacs-mail-tree--padded-prefix (state-cell date-cell)
  "Return STATE-CELL and right-aligned DATE-CELL padded to their exact
rendered column widths, matching `romacs-insert-rows'."
  (let ((state-w romacs-mail-tree--state-width))
    (concat state-cell (make-string (max 0 (- state-w (string-width state-cell))) ?\s) " "
            (make-string (max 0 (- 6 (string-width date-cell))) ?\s) date-cell " ")))

(defun romacs-mail-tree--author-anchor (author narrow char-px)
  "Return the `:align-to' spacer placing the reply graph at a fixed pixel
origin after AUTHOR, in columns CHAR-PX wide, padded cleanly in text for
non-GUI runs."
  (let* ((author-w (if narrow romacs-mail-tree--narrow-author-width romacs-mail-tree--author-width))
         (pad (make-string (max 1 (1+ (- author-w (string-width author)))) ?\s)))
    (propertize pad 'display `(space :align-to ,(romacs-mail-find-align (romacs-mail-tree--graph-col narrow) char-px)))))

(defun romacs-mail-tree--format-lead (row ctx graph hidden unread)
  "Lead ROW with GRAPH, HIDDEN reply count and any changed subject.
Use UNREAD for the subject face and CTX for search terms and the root."
  (concat graph (when hidden
                  (romacs-mail-tree--fold-mark
                   hidden (- (or (plist-get ctx :room) 80)
                             (romacs-mail-tree--graph-width graph (plist-get ctx :char-px)))))
          (when (and (eq (gethash "subject_changed" row) t)
                     (not (equal (gethash "id" row) (plist-get ctx :root))))
            (let* ((subject (or (gethash "subject" row) ""))
                   (title (if (string-empty-p subject) "(no subject)" subject)))
              (concat (romacs-mail-highlight (romacs-mail-find-subject title unread) (plist-get ctx :terms))
                      (propertize " · " 'face 'romacs-mail-muted))))))

(defun romacs-mail-tree--format-thread (row ctx lead graph tags context)
  "Fit ROW's LEAD, hit or snippet, and TAGS to the space in CTX.
Count GRAPH by its drawn width and omit tag chips on CONTEXT rows."
  (let* ((face (romacs-mail-tree--snippet-face (plist-get ctx :searching) context (member "unread" tags)))
         (found (plist-get ctx :found))
         (hit (and found (romacs-mail-find-hit-text (gethash (gethash "id" row) found) face)))
         (snippet (unless hit
                    (romacs-mail-highlight (propertize (or (gethash "snippet" row) "") 'face face)
                                           (plist-get ctx :terms))))
         (chips (unless context
                  (romacs-mail-format-tags-bounded
                   tags (append romacs-mail-tree--state-tags (plist-get ctx :common))
                   (if (plist-get ctx :narrow) 12 24))))
         (width (and graph (not (string-empty-p graph))
                     (+ (- (string-width lead) (string-width graph))
                        (romacs-mail-tree--graph-width graph (plist-get ctx :char-px))))))
    (romacs-mail-tree--thread-cell lead hit snippet chips (plist-get ctx :room) width (plist-get ctx :char-px))))

(defun romacs-mail-tree--format-row (row ctx place &optional hidden context)
  "Return tree ROW as a list row vector, its graph drawn at PLACE.
CTX is a plist: :now, :narrow, :room, :searching, :terms, :found, :common,
:root, :step (pixels between lanes) and :char-px (a column's pixels on a
window system).  HIDDEN counts folded replies (total . unread).
CONTEXT marks rows shown only for their matching replies."
  (let* ((tags (romacs-mail-message-tags row))
         (unread (member "unread" tags))
         (match (and (plist-get ctx :searching) (not context)))
         (step (plist-get ctx :step))
         (graph (and place (romacs-mail-tree--graph-cell place step (romacs-mail-tree--node unread match))))
         (lead (romacs-mail-tree--format-lead row ctx graph hidden unread))
         (state (romacs-mail-tree--state-cell unread hidden match tags))
         (date (propertize (romacs-mail-compact-date (gethash "date" row) (plist-get ctx :now))
                           'face (if context 'romacs-mail-rail 'romacs-mail-date)))
         (author (romacs-mail-tree--format-author
                  row ctx unread (romacs-mail-tree--padded-prefix state date) context))
         (thread (romacs-mail-tree--format-thread row ctx lead graph tags context)))
    (vector (gethash "id" row) state date author thread
            (concat author (romacs-mail-tree--author-anchor author (plist-get ctx :narrow) (plist-get ctx :char-px)) thread))))

(defun romacs-mail-tree--header-title (subject narrow parts keys truncated room)
  "Fit SUBJECT and summary PARTS in ROOM, with KEYS for a NARROW or wide tree.
TRUNCATED is the number of messages shown in an incomplete thread."
  (let* ((unread (car parts))
         (notice (and truncated (propertize (format "  first %d shown" truncated) 'face 'romacs-mail-count)))
         (warning (and notice (<= (+ (string-width notice) (string-width (or unread ""))) room) notice))
         (lead (romacs-mail-tree--header-lead subject narrow unread keys (- room (length warning))))
         (count (and parts (not truncated) (concat "  " (cadr parts)))))
    (concat lead (or warning (and count (<= (+ (string-width lead) (string-width count)) room) count)))))

(defun romacs-mail-tree--header-lead (subject narrow unread keys room)
  "Fit UNREAD, navigation KEYS and SUBJECT into ROOM for a NARROW or wide tree."
  (let* ((icon (unless narrow (romacs-mail-icon 'mail 'romacs-mail-section)))
         (prefix (if (length> icon 0) (concat " " icon " ") " "))
         (full (and unread (romacs-mail-tree--unread-badge unread)))
         (badge (cond ((null unread) "")
                      ((<= (string-width full) room) full)
                      ((<= (string-width unread) room) unread)
                      (t "")))
         (lead (if (and (length> badge 0) (length> keys 0) (<= (+ (string-width badge) 8 (string-width keys)) room))
                   (concat badge "  " keys) badge))
         (spare (- room (string-width lead)))
         (margin (if (string-empty-p lead) "" (make-string (min 2 (max 0 spare)) ?\s)))
         (gap (if (string-empty-p lead) "" " "))
         (left (min (if narrow (if unread 32 24) 54) (- spare (length margin) (length gap) (string-width prefix)))))
    (concat margin lead
            (when (> left 1)
              (concat gap prefix (propertize (romacs-mail-truncate-width subject left)
                                         'face 'romacs-mail-header-subject))))))

(defun romacs-mail-tree--summary-parts (summary &optional now)
  "Return SUMMARY as (UNREAD COUNT DETAILS), years relative to NOW.
UNREAD is nil when all messages are read.  COUNT is the message count.
DETAILS the top authors and the date span.  SUMMARY is what
`romacs-mail-tree--summary' returns."
  (let* ((count (plist-get summary :count))
         (unread (plist-get summary :unread))
         (first (plist-get summary :first))
         (last (plist-get summary :last))
         (others (plist-get summary :others))
         (sep (propertize " · " 'face 'romacs-mail-muted))
         ;; One style at both ends: days, with the year when not this one.
         (day (lambda (secs)
                (format-time-string (if (equal (format-time-string "%Y" secs)
                                               (format-time-string "%Y" (or now (float-time))))
                                        "%b %-d" "%b %-d %Y")
                                    secs)))
         (span (and first (let ((a (funcall day first)) (b (funcall day last)))
                            (if (equal a b) b (concat a " – " b))))))
    (list
     (romacs-mail-tree--unread-label unread)
     (propertize (romacs-counted count "message") 'face 'romacs-mail-count)
     (concat (propertize (string-join (plist-get summary :authors) ", ") 'face 'romacs-mail-author)
             (if (> others 0) (propertize (format " +%d" others) 'face 'romacs-mail-muted) "")
             (if span (concat sep (propertize span 'face 'romacs-mail-date)) "")))))

(defun romacs-mail-tree--remap-faces ()
  "Give the current tree its own looks for a subject and a hit’s mark."
  (face-remap-set-base 'romacs-mail-header-subject 'bold 'romacs-mail-subject)
  (face-remap-set-base 'romacs-mail-hit-mark '(:height 0.75) 'romacs-mail-muted))

(provide 'romacs-mail-tree-format)
;;; romacs-mail-tree-format.el ends here
