;;; romacs-agent-log-activity.el --- Active workers beside the composer -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The live part of the chat is one EWOC, just above its divider.
;; Worker state belongs to the session.  This view only holds its rendered
;; lines and their bounds, so they never become part of a replayed transcript.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'seq)
(require 'ewoc)
(require 'romacs-agent-log-core)
(require 'romacs-agent-selection)
(require 'romacs-agent-status)
(require 'romacs-agent-workers)
(require 'romacs-agent-glyphs)
(require 'romacs-icons-roles)
(require 'romacs-working)

(defface romacs-agent-log-subagent '((t :inherit font-lock-keyword-face :weight bold))
  "The name and animation of a running harness subagent in chat.
Its colour is derived from the theme (`romacs-working-colour').")

(defun romacs-agent-log-activity--derive ()
  "Make the subagent face's colour one that is not nearly the theme's error."
  (romacs-faces-derive 'romacs-agent-log-subagent
                       (list :weight 'bold :foreground (romacs-working-colour 'font-lock-keyword-face))))
(add-hook 'romacs-chrome-faces-functions #'romacs-agent-log-activity--derive)
(romacs-agent-log-activity--derive)

(defface romacs-agent-log-delegated-work '((t :inherit font-lock-type-face))
  "The animation of a thread delegated by Romacs.")

(defface romacs-agent-log-delegated-title
  '((t :inherit default :weight bold))
  "The title that opens a thread delegated by Romacs.")

(defface romacs-agent-log-activity-idle '((t :inherit shadow))
  "The secondary words of a delegated thread's state."
  :group 'romacs-agent)

(defvar-local romacs-agent-log-activity--view nil
  "The live chat's (EWOC START . END), or nil.")

(defvar-local romacs-agent-log-activity--nodes nil
  "Heading, tool id or (session . ID) to EWOC node.
Node data holds (KEY TEXT ORDER-ROW ROW).  ROW is what TEXT says.
ORDER-ROW supplies the sort key only and can outlive a change of ROW.")
(defvar-local romacs-agent-log-activity--rows nil
  "The ranked worker snapshot last drawn here.")
(defvar-local romacs-agent-log-activity--groups nil
  "Rows at their last change of order, by heading.")
(defvar-local romacs-agent-log-activity--format nil
  "Width, truncation style and key bindings used in job hover text.")

(defvar romacs-agent-log-activity--buffers (make-hash-table :test #'eq)
  "Live buffers currently displaying an activity view.")

(defconst romacs-agent-log-activity--cols 4
  "How many columns a native subagent's thread fills.")

(defconst romacs-agent-log-activity--delegated-states
  '((working chip-working "Working") (approval chip-you "Needs approval") (question chip-you "Asks you")
    (watching watching "Job") (waiting waiting "Workers") (queued message "Queued") (limited limited "Limit")
    (idle task-idle "Idle") (completed completed nil) (failed failure "Failed"))
  "The glyph roles and labels for delegated threads.")

(defvar romacs-agent-log-activity--ordered (make-hash-table :test #'eq :weakness 'key)
  "Delegated thread groups by the worker row snapshot that produced them.")

(defun romacs-agent-log-activity--thread (row)
  "The id of the delegated session worker ROW is, or nil for a harness's
own subagent: a row as the session's record has it, or as its summary does."
  (or (plist-get row :id) (and-let* ((child (plist-get row :session))) (romacs-agent-id child))))

(defun romacs-agent-log-activity-delegated-rows (rows)
  "Return the live and inactive delegated groups for worker snapshot ROWS."
  (when rows
    (or (gethash rows romacs-agent-log-activity--ordered)
        (puthash rows (romacs-agent-log-activity--order rows) romacs-agent-log-activity--ordered))))

(defun romacs-agent-log-activity--order (rows)
  "Group unsettled delegated ROWS as (LIVE . INACTIVE), newest inactive first."
  (let (live inactive)
    (dolist (row rows)
      (when (and (romacs-agent-log-activity--thread row) (not (eq (plist-get row :key) 'settled)))
        (if (memq (plist-get row :key) romacs-agent-ui--live-keys)
            (push row live)
          (push (plist-put (copy-sequence row) :key (plist-get row :inactive)) inactive))))
    (cons (nreverse live)
          (sort (nreverse inactive) (lambda (a b) (> (or (plist-get a :time) 0) (or (plist-get b :time) 0)))))))

(defun romacs-agent-log-activity--delegated-label (row)
  "Return the short activity label for delegated thread ROW."
  (let ((unit (plist-get row :unit)))
    (if unit (romacs-agent-watch-label unit)
      (nth 2 (assq (plist-get row :key) romacs-agent-log-activity--delegated-states)))))

(defun romacs-agent-log-activity--model (row)
  "What delegated thread ROW runs on, as HARNESS@MODEL, or nil if not known."
  (when-let* ((harness (plist-get row :harness))
              (model (plist-get row :model))
              ((stringp model))
              ((not (string-empty-p model))))
    (format "%s@%s" harness (romacs-agent-ui--instance nil harness model nil))))

(defun romacs-agent-log-activity--running-p (row)
  "Whether session worker ROW belongs in the live subagent view."
  (and (plist-get row :subagent) (equal (plist-get row :state) "running")))

(defun romacs-agent-log-activity--command-p (row)
  "Whether session worker ROW is a command its harness runs in the
background: no subagent, no thread, shown (not :hidden), running."
  (and (plist-get row :tool) (not (plist-get row :subagent)) (not (plist-get row :hidden))
       (equal (plist-get row :state) "running")))

(defun romacs-agent-log-activity--before-p (a b)
  "Whether A started before B, using their tool ids to break a tie."
  (let ((x (or (plist-get a :started) 0))
        (y (or (plist-get b :started) 0)))
    (if (= x y) (string< (plist-get a :tool) (plist-get b :tool)) (< x y))))

(defun romacs-agent-log-activity--silent-p (row)
  "Whether nothing was heard lately of what worker ROW does."
  (romacs-agent-ui-silent-p (if-let* ((session (plist-get row :session))) (romacs-agent-last-time session)
                              (or (plist-get row :time) (plist-get row :started)))))

(defun romacs-agent-log-activity--mark (row cols face)
  "The mark of COLS columns in FACE for ROW at work: it moves unless silent."
  (propertize (romacs-working-mark cols face (romacs-agent-log-activity--silent-p row))
              'romacs-agent-worker (romacs-agent-log-activity--id row)))

(defun romacs-agent-log-activity--marked-p (text)
  "Whether TEXT, a worker's, starts with the mark of one at work."
  (get-text-property 0 'romacs-agent-worker text))

(defun romacs-agent-log-activity--lead (row width)
  "What comes before the title of ROW, no thread, when WIDTH has room for it."
  (when (> width (+ romacs-agent-log-activity--cols 8))
    (concat (romacs-agent-log-activity--mark row romacs-agent-log-activity--cols 'romacs-agent-log-subagent) "⠀⠀")))

(defun romacs-agent-log-activity--note (text face)
  "TEXT in FACE over the note's, after the dot that parts it from what it follows."
  (let ((note (copy-sequence text)))
    (add-face-text-property 0 (length note) face t note)
    (concat (propertize " · " 'face 'romacs-agent-log-note) note)))

(defun romacs-agent-log-activity--line (title activity prefix width face &optional activity-face model)
  "Draw TITLE in FACE and ACTIVITY after PREFIX, within WIDTH, wrapping
under TITLE in a narrower window.
With ACTIVITY-FACE, make room for the inactive state word before the title.
MODEL comes last, and only where all of it fits in what these leave."
  (let* ((room (max 1 (- width (string-width (or prefix "")) 1)))
         (title-width (if (> room 14) (min 40 (/ room 2)) room))
         (name (romacs-agent-log-activity--clip
                title (if (and activity-face activity)
                          (max 1 (min title-width (- room 3 (string-width activity)))) title-width)))
         (action (- room (string-width name) 3))
         (note-face (or activity-face 'romacs-agent-log-note))
         (doing (and activity (> action 2) (romacs-agent-log-activity--clip activity action)))
         (left (- action (if doing (+ (string-width doing) 3) 0))))
    (concat (propertize (concat prefix (propertize name 'face face)
                                (and doing (romacs-agent-log-activity--note doing note-face))
                                (and model (<= (string-width model) left)
                                     (romacs-agent-log-activity--note model note-face)))
                        'help-echo (string-join (delq nil (list title activity model)) " · ")
                        'wrap-prefix (make-string (string-width (or prefix "")) ?\s)))))

(defun romacs-agent-log-activity--subagent-line (row width &optional default)
  "Draw the native subagent ROW within WIDTH columns, titled DEFAULT
\(\"Subagent\") when it has no title."
  (concat (romacs-agent-log-activity--line (or (plist-get row :title) default "Subagent")
                                  (or (plist-get row :activity-row) (plist-get row :activity) "Working")
                                  (romacs-agent-log-activity--lead row width)
                                  width 'romacs-agent-log-subagent)
          "\n"))

(defun romacs-agent-log-activity--slot (row)
  "Draw the state of thread ROW, with a fixed gap before the icon."
  (concat (if-let* ((key (plist-get row :key)) ((eq key 'working)))
              (romacs-agent-log-activity--mark row 2 'romacs-agent-log-delegated-work)
            (let ((glyph (romacs-agent-glyph (nth 1 (assq key romacs-agent-log-activity--delegated-states))))
                  (face (pcase key
                          ('failed 'romacs-agent-error)
                          ((or 'approval 'question) 'romacs-working-waiting)
                          ((or 'watching 'completed) 'default)
                          (_ 'shadow))))
              (propertize glyph 'face face)))
          (propertize " " 'display '(space :align-to 2) 'romacs-grid-align 2)
          " "))

(defun romacs-agent-log-activity-delegated-line (row width)
  "Draw a delegated thread ROW in WIDTH columns, without a newline."
  (let* ((id (romacs-agent-log-activity--thread row))
         (key (plist-get row :key))
         (unit (plist-get row :unit))
         (name (or (plist-get row :title) "Delegated thread"))
         (icon (propertize (or (romacs-icon 'romacs) (romacs-agent-glyph 'romacs)) 'face 'romacs-agent-log-note))
         (prefix (concat (romacs-agent-log-activity--slot row) icon " "))
         (face (if (memq key romacs-agent-ui--live-keys) 'romacs-agent-log-delegated-title 'default))
         (state-face (if (eq key 'failed) 'romacs-agent-error 'romacs-agent-log-activity-idle))
         (line (romacs-agent-log-activity--line name (romacs-agent-log-activity--delegated-label row)
                                               prefix width face state-face
                                               (romacs-agent-log-activity--model row))))
    (when unit
      (add-text-properties
       0 (length line)
       (list 'romacs-agent-log-job-unit unit 'help-echo
             (format "%s · %s (%s)" name unit
                     (substitute-command-keys
                      "\\<romacs-agent-log-transcript-map>\\[romacs-agent-log-copy-job-unit] copies unit")))
       line))
    (propertize line 'romacs-agent-log-delegated-thread id)))

(defun romacs-agent-log-activity--clip (text width)
  "A single line of TEXT that fits WIDTH."
  (let ((line (if (string-match-p "  \\|[^ -~]" text)
                  (replace-regexp-in-string "[[:space:]]+" " " text)
                text)))
    ;; The caller can add a face to the result, even when it fits.
    (if (<= (string-width line) width) (copy-sequence line)
      (truncate-string-to-width line width nil nil (truncate-string-ellipsis)))))

(defun romacs-agent-log-activity--heading (title count width)
  "Draw TITLE and COUNT within WIDTH when COUNT is positive."
  (when (> count 0)
    (concat (propertize (truncate-string-to-width (format "%s (%d)" title count) (max 1 (1- width)))
                        'face 'romacs-agent-log-note)
            "\n")))

(defun romacs-agent-log-activity-bounds ()
  "The active view's (START . END) markers, or nil."
  (cdr romacs-agent-log-activity--view))

(defun romacs-agent-log-activity--untrack ()
  "Remove the current buffer from tracked active-activity buffers."
  (remhash (current-buffer) romacs-agent-log-activity--buffers)
  (remove-hook 'kill-buffer-hook #'romacs-agent-log-activity--teardown t)
  (remove-hook 'change-major-mode-hook #'romacs-agent-log-activity--teardown t))

(defun romacs-agent-log-activity--teardown ()
  "Release the live activity view and remove this buffer from tracking."
  (setq romacs-agent-log-activity--nodes nil
        romacs-agent-log-activity--rows nil romacs-agent-log-activity--format nil
        romacs-agent-log-activity--groups nil)
  (pcase romacs-agent-log-activity--view
    (`(,_ewoc ,start . ,end)
     (set-marker start nil)
     (set-marker end nil)))
  (setq romacs-agent-log-activity--view nil)
  (romacs-agent-log-activity--untrack))

(defun romacs-agent-log-activity--track ()
  "Register the current buffer as displaying live activity."
  (let ((buffer (current-buffer)))
    (unless (gethash buffer romacs-agent-log-activity--buffers)
      (puthash buffer t romacs-agent-log-activity--buffers)
      (add-hook 'kill-buffer-hook #'romacs-agent-log-activity--teardown nil t)
      (add-hook 'change-major-mode-hook #'romacs-agent-log-activity--teardown nil t))))

(defun romacs-agent-log-activity-buffers ()
  "Return live buffers currently registered with an activity view.
Dead or stale entries are pruned."
  (when (> (hash-table-count romacs-agent-log-activity--buffers) 0)
    (let (live stale)
      (maphash (lambda (buffer _)
                 (if (and (buffer-live-p buffer)
                          (buffer-local-value 'romacs-agent-log-activity--view buffer))
                     (push buffer live)
                   (push buffer stale)))
               romacs-agent-log-activity--buffers)
      (dolist (buffer stale)
        (remhash buffer romacs-agent-log-activity--buffers))
      live)))

(defun romacs-agent-log--separator-field (text)
  "TEXT as read-only chrome, including its boundary with the composer."
  (propertize (romacs-agent-log--sealed text) 'field 'romacs-agent-log-separator))

(defun romacs-agent-log-activity-clear ()
  "Remove the live view, including its leading gap, inside a chat write."
  (when-let* ((bounds (romacs-agent-log-activity-bounds)))
    (delete-region (1- (car bounds)) (cdr bounds))
    (romacs-agent-log-activity--teardown)))

(defun romacs-agent-log-activity--id (row)
  "The key for ROW, distinguishing a delegated session from a tool."
  (or (plist-get row :tool) (cons 'session (romacs-agent-log-activity--thread row))))

(defun romacs-agent-log-activity--line-text (row width)
  "Draw one visible ROW at WIDTH including its newline."
  (if (plist-get row :tool)
      (romacs-agent-log-activity--subagent-line row width (unless (plist-get row :subagent) "Command"))
    (concat (romacs-agent-log-activity-delegated-line row width) "\n")))

(defun romacs-agent-log-activity--replace (ewoc node text row)
  "Have NODE in EWOC say ROW, and redraw it if its sealed TEXT differs."
  (let* ((data (ewoc-data node)) (old (nth 1 data)))
    (setf (nth 3 data) row)
    (unless (equal-including-properties old text)
      (setf (nth 1 data) text)
      (ewoc-invalidate ewoc node)
      (when (and (romacs-agent-log-activity--marked-p old) (romacs-agent-log-activity--marked-p text)
                 (not (eq (romacs-working-mark-silent-p old) (romacs-working-mark-silent-p text))))
        (romacs-working-turn (ewoc-location node) (next-single-property-change 0 'romacs-film text))))))

(defun romacs-agent-log-activity--remove (ewoc node)
  "Remove NODE from EWOC."
  (remhash (car (ewoc-data node)) romacs-agent-log-activity--nodes)
  (ewoc-delete ewoc node))

(defun romacs-agent-log-activity--put (ewoc before key text &optional row)
  "Keep or insert KEY with TEXT before BEFORE in EWOC, with ROW's sort key."
  (let ((old (gethash key romacs-agent-log-activity--nodes)))
    (if (and old (eq old before))
        (progn
          (setf (nth 2 (ewoc-data old)) row)
          (romacs-agent-log-activity--replace ewoc old text row)
          (ewoc-next ewoc old))
      (when old (ewoc-delete ewoc old))
      (let ((data (list key text row row)))
        (puthash key (if before (ewoc-enter-before ewoc before data) (ewoc-enter-last ewoc data))
                 romacs-agent-log-activity--nodes))
      before)))

(defun romacs-agent-log-activity--groups (rows)
  "Visible ROWS in chat order.  Only delegated threads follow menu rank."
  (let (threads native commands)
    (dolist (row rows)
      (pcase (romacs-agent-log-activity--group row)
        ('Threads (push row threads))
        ('Subagents (push row native))
        ('Commands (push row commands))))
    (list (cons 'Threads (nreverse threads))
          (cons 'Subagents (sort native #'romacs-agent-log-activity--before-p))
          (cons 'Commands (sort commands #'romacs-agent-log-activity--before-p)))))

(defun romacs-agent-log-activity--open (at)
  "Create the view at AT, after a gap separating it from transcript markers."
  (goto-char at)
  (let ((gap (romacs-agent-log--separator-field "\n")))
    (insert gap)
    (let* ((bounds (cons (point-marker) (copy-marker (point) t)))
           (ewoc (ewoc-create (lambda (item) (insert (cadr item))) nil gap t)))
      (setq romacs-agent-log-activity--view (cons ewoc bounds)
            romacs-agent-log-activity--nodes (make-hash-table :test #'equal))
      (romacs-agent-log-activity--track)
      ewoc)))

(defun romacs-agent-log-activity--group (row)
  "ROW's heading if visible."
  (cond ((romacs-agent-log-activity--running-p row) 'Subagents)
        ((romacs-agent-log-activity--command-p row) 'Commands)
        ((and (romacs-agent-log-activity--thread row)
              (memq (plist-get row :key) romacs-agent-ui--live-keys)) 'Threads)))

(defun romacs-agent-log-activity--same-position (old row)
  "Whether OLD and ROW share a heading and sort key."
  (and (eq (romacs-agent-log-activity--group old) (romacs-agent-log-activity--group row))
       (if (plist-get row :tool)
           (equal (plist-get old :started) (plist-get row :started))
         (and (eq (plist-get old :key) (plist-get row :key))
              (equal (plist-get old :time) (plist-get row :time))))))

(defun romacs-agent-log-activity--title (title rows width)
  "Sealed TITLE with the count of ROWS at WIDTH."
  (romacs-agent-log--separator-field
   (romacs-agent-log-activity--heading (symbol-name title) (length rows) width)))

(defun romacs-agent-log-activity--sync (groups width at)
  "Reconcile a membership or order change in GROUPS at WIDTH, starting at AT."
  (if (not (seq-some #'cdr groups))
      (romacs-agent-log-activity-clear)
    (let* ((ewoc (or (car romacs-agent-log-activity--view) (romacs-agent-log-activity--open at)))
           (keep (make-hash-table :test #'equal))
           (node (ewoc-nth ewoc 0)))
      (setq romacs-agent-log-activity--groups groups)
      ;; Drop only departures: the others keep their places.
      (pcase-dolist (`(,title . ,rows) groups)
        (when rows (puthash title t keep))
        (dolist (row rows) (puthash (romacs-agent-log-activity--id row) t keep)))
      (while node
        (let ((next (ewoc-next ewoc node)))
          (unless (gethash (car (ewoc-data node)) keep)
            (romacs-agent-log-activity--remove ewoc node))
          (setq node next)))
      (setq node (ewoc-nth ewoc 0))
      (pcase-dolist (`(,title . ,rows) groups)
        (when rows
          (setq node (romacs-agent-log-activity--put
                      ewoc node title (romacs-agent-log-activity--title title rows width)))
          (dolist (row rows)
            (setq node (romacs-agent-log-activity--put
                        ewoc node (romacs-agent-log-activity--id row)
                        (romacs-agent-log--separator-field (romacs-agent-log-activity--line-text row width))
                        row))))))))

(defun romacs-agent-log-activity--after (title)
  "The first node of the next visible group after TITLE."
  (let ((tail (memq (assq title romacs-agent-log-activity--groups) romacs-agent-log-activity--groups)))
    (seq-some (lambda (group) (gethash (car group) romacs-agent-log-activity--nodes)) (cdr tail))))

(defun romacs-agent-log-activity--count (ewoc group width)
  "Update just GROUP's heading in EWOC, at WIDTH."
  (let* ((title (car group)) (rows (cdr group))
         (node (gethash title romacs-agent-log-activity--nodes)))
    (if rows
        (romacs-agent-log-activity--put ewoc (or node (romacs-agent-log-activity--after title))
                                        title (romacs-agent-log-activity--title title rows width))
      (when node (romacs-agent-log-activity--remove ewoc node)))))

(defun romacs-agent-log-activity--move (ewoc node row width)
  "Place ROW in EWOC at WIDTH, keeping NODE if its neighbours still fit."
  (let* ((old (and node (nth 2 (ewoc-data node))))
         (from (assq (romacs-agent-log-activity--group old) romacs-agent-log-activity--groups))
         (title (romacs-agent-log-activity--group row))
         (to (assq title romacs-agent-log-activity--groups))
         (rest (if (eq from to) (remq old (cdr to)) (cdr to)))
         (at (cond ((null to) 0)
                   ((eq title 'Threads) (romacs-agent-ui-thread-position rest row))
                   (t (romacs-agent-ui-worker-position rest row #'romacs-agent-log-activity--before-p)))))
    (when at
      (when node
        (unless to (romacs-agent-log-activity--remove ewoc node))
        (unless (eq from to)
          (setcdr from (remq old (cdr from)))
          (romacs-agent-log-activity--count ewoc from width)))
      (when to
        (let* ((next (nth at rest))
               (before (if next (gethash (romacs-agent-log-activity--id next) romacs-agent-log-activity--nodes)
                         (romacs-agent-log-activity--after title))))
          (setcdr to (romacs-agent-summary--insert-worker rest at row))
          (unless (eq from to) (romacs-agent-log-activity--count ewoc to width))
          (romacs-agent-log-activity--put
           ewoc (if (and node (eq from to) (eq before (ewoc-next ewoc node))) node before)
           (romacs-agent-log-activity--id row)
           (romacs-agent-log--separator-field (romacs-agent-log-activity--line-text row width)) row)))
      (when (zerop (hash-table-count romacs-agent-log-activity--nodes))
        (romacs-agent-log-activity-clear))
      t)))

(defun romacs-agent-log-activity--redraw (node row width)
  "Have NODE say ROW at WIDTH."
  (romacs-agent-log-activity--replace
   (car romacs-agent-log-activity--view) node
   (romacs-agent-log--separator-field (romacs-agent-log-activity--line-text row width)) row))

(defun romacs-agent-log-activity--update (change width)
  "Apply one CHANGE at WIDTH, looking up only its own node on progress."
  (let* ((old (car change)) (row (cdr change))
         (ewoc (car romacs-agent-log-activity--view))
         (node (gethash (romacs-agent-log-activity--id (or row old)) romacs-agent-log-activity--nodes)))
    (if (romacs-agent-log-activity--same-position old row)
        (progn
          (when node (romacs-agent-log-activity--redraw node row width))
          t)
      (save-excursion (romacs-agent-log-activity--move ewoc node row width)))))

(defun romacs-agent-log-activity--anchor (pos)
  "Save POS in the activity by worker and offset into its line.
When a line has no worker property, keep a marker one character
inside it.  A marker at its start would stick to the previous row
when EWOC deletes and reinserts that row."
  (when (and romacs-agent-log-activity--view
             (<= (cadr romacs-agent-log-activity--view) pos)
             (< pos (cddr romacs-agent-log-activity--view)))
    (save-excursion
      (goto-char pos)
      (let* ((start (line-beginning-position))
             (id (or (get-text-property start 'romacs-agent-worker)
                     (when-let* ((thread (get-text-property start 'romacs-agent-log-delegated-thread)))
                       (cons 'session thread)))))
        (cons (or id (and (= start (1- (cddr romacs-agent-log-activity--view))) 'footer)
                  (copy-marker (1+ start)))
              (- pos start))))))

(defun romacs-agent-log-activity--resolve (anchor)
  "Find ANCHOR after a change, leaving a departed row to normal marker motion."
  (when anchor
    (let* ((id (car anchor))
           (node (and romacs-agent-log-activity--nodes (gethash id romacs-agent-log-activity--nodes))))
      (cond ((eq id 'footer)
             (and romacs-agent-log-activity--view (1- (cddr romacs-agent-log-activity--view))))
            ((or node (markerp id))
             (save-excursion
               (goto-char (if node (ewoc-location node) id))
               (unless (bolp) (backward-char))
               (min (+ (point) (cdr anchor)) (line-end-position))))))))

(defun romacs-agent-log-activity--anchors ()
  "Keep point and scroll positions only for windows looking into this view."
  (let (saved)
    (when-let* ((bounds (romacs-agent-log-activity-bounds)))
      (dolist (win (get-buffer-window-list nil nil t))
        (let ((start (window-start win)) (pos (window-point win)))
          (when (or (<= (car bounds) start (cdr bounds)) (<= (car bounds) pos (cdr bounds)))
            (push (list win (romacs-agent-log-activity--anchor start)
                        (romacs-agent-log-activity--anchor pos)) saved)))))
    saved))

(defun romacs-agent-log-activity--restore (saved)
  "Restore SAVED positions touched by EWOC."
  (dolist (entry saved)
    (let ((win (car entry))
          (start (romacs-agent-log-activity--resolve (nth 1 entry)))
          (pos (romacs-agent-log-activity--resolve (nth 2 entry))))
      (when (and start (/= start (window-start win))) (set-window-start win start t))
      (when (and pos (/= pos (window-point win))) (set-window-point win pos)))))

(defun romacs-agent-log-activity-set (session width at)
  "Show SESSION's active workers at AT within WIDTH, inside a chat write."
  (let* ((rows (romacs-agent-children-rows session))
         (style (list width truncate-string-ellipsis (romacs--keymap-generation)))
         (same (equal style romacs-agent-log-activity--format))
         (change (and same (romacs-agent-ui-worker-change session romacs-agent-log-activity--rows))))
    (unless (and same (eq rows romacs-agent-log-activity--rows))
      (let ((saved (romacs-agent-log-activity--anchors)))
        (unless (and change
                     (cl-loop for item in change
                              always (and romacs-agent-log-activity--view
                                          (romacs-agent-log-activity--update item width))))
          (save-excursion (romacs-agent-log-activity--sync (romacs-agent-log-activity--groups rows) width at)))
        (when saved (romacs-agent-log-activity--restore saved)))
      (setq romacs-agent-log-activity--rows rows romacs-agent-log-activity--format style))))

(defun romacs-agent-log-activity--stale-p (data)
  "Whether the mark in node DATA moves while its worker is silent, or stands."
  (not (eq (romacs-working-mark-silent-p (nth 1 data)) (romacs-agent-log-activity--silent-p (nth 3 data)))))

(defun romacs-agent-log-activity-tick ()
  "Redraw the workers shown that fell silent or were heard again.
Whether any is at work, so that this is to be asked again."
  (let ((working nil) (stale nil))
    (when romacs-agent-log-activity--view
      (maphash (lambda (_key node)
                 (let ((data (ewoc-data node)))
                   (when (romacs-agent-log-activity--marked-p (nth 1 data))
                     (setq working t)
                     (when (romacs-agent-log-activity--stale-p data) (push node stale)))))
               romacs-agent-log-activity--nodes))
    (when stale
      (let ((saved (romacs-agent-log-activity--anchors)))
        (save-excursion
          (dolist (node stale)
            (romacs-agent-log-activity--redraw node (nth 3 (ewoc-data node)) (car romacs-agent-log-activity--format))))
        (when saved (romacs-agent-log-activity--restore saved))))
    working))

(provide 'romacs-agent-log-activity)
;;; romacs-agent-log-activity.el ends here
