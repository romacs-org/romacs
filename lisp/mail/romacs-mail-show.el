;;; romacs-mail-show.el --- Mail thread viewer -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Thread view for `romacs-mail': messages oldest first, collapsed except
;; unread ones and the last, full-width header strips, tag chips, clickable
;; attachments via `part', and live `changed' refreshes.  The shared message
;; library owns decoded bodies and quoted text.  Long quotes fold to one line.
;; The same mode shows one message opened from a thread tree; `romacs-mail-show'
;; opens a thread the way `romacs-mail-thread-view' says.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'keymap-popup)
(require 'romacs-key-hint)
(require 'romacs-mail)
(require 'romacs-mail-commands)
(require 'romacs-mail-desktop)
(require 'romacs-mail-find)
(require 'romacs-mail-html)
(require 'romacs-mail-message)

(declare-function romacs-mail-compose "romacs-mail-send" (&optional to subject other-headers continue switch-function yank-action send-actions return-action))
(declare-function romacs-mail-reply "romacs-mail-send" (message &optional all))
(declare-function romacs-mail-forward "romacs-mail-send" (message))
(declare-function romacs-mail-search "romacs-mail-search" (query))
(declare-function romacs-mail-tree "romacs-mail-tree" (thread-id &optional query))

(defvar-local romacs-mail-show--thread-id nil
  "Name of a mail in the thread this buffer is of.")
(defvar-local romacs-mail-show--number nil
  "The index's number for that thread, by which `changed' events name it.")
(defvar-local romacs-mail-show--messages nil
  "List of message hash tables currently displayed, oldest first.")
(defvar-local romacs-mail-show--message-id nil
  "Name of the one mail this buffer is of, or nil for a whole thread.")
(defvar-local romacs-mail-show--tree nil
  "The tree buffer this message buffer was opened from, or nil.")
(defvar-local romacs-mail-show--tree-ops nil
  "Plist of callbacks from `romacs-mail-show--tree': :step :last-p :target :thread :read.")
(defvar-local romacs-mail-show--expanded nil
  "Hash table mapping a mail to non-nil when expanded.")
(defvar-local romacs-mail-show--visit nil
  "Identity of the current selection, preserved across tag refreshes.")
(defvar-local romacs-mail-show--rendering nil
  "Non-nil while `romacs-mail-show--render' is in progress.")
(defvar-local romacs-mail-show--pending-refresh nil
  "Non-nil when a refresh arrived while rendering and must run once it ends,
`read' when it is to mark messages read.")
(defvar-local romacs-mail-show--last-width nil
  "Window body width in columns used for the last header render.")

(defvar romacs-mail-tree--by-id)
(defun romacs-mail-show--tree-op (key)
  "Return tree callback KEY while `romacs-mail-show--tree' has this message."
  (when-let* (((and (buffer-live-p romacs-mail-show--tree) (not (romacs-desktop-view-recipe))))
              (rows (buffer-local-value 'romacs-mail-tree--by-id romacs-mail-show--tree))
              ((gethash romacs-mail-show--message-id rows)))
    (plist-get romacs-mail-show--tree-ops key)))

;;; Message expansion

(defun romacs-mail-show--initial-expanded (messages)
  "The table of MESSAGES' names that start expanded: the unread and the last."
  (let ((table (make-hash-table :test #'equal)))
    (cl-loop for (msg . rest) on messages
             when (or (null rest) (member "unread" (romacs-mail-message-tags msg)))
             do (puthash (romacs-mail-name msg) t table))
    table))

;;; Rendering

(defun romacs-mail-show--sig-badge (msg sig-status sig-info)
  "Return a compact inline signature badge for MSG with full text in `help-echo'."
  (if (not (eq (gethash "signed" msg) t))
      ""
    (let* ((face (romacs-mail-show--sig-face sig-status))
           (icon (romacs-mail-icon (if (eq sig-status 'bad) 'error 'mail-signed) face))
           (label (if (eq sig-status 'bad) "bad sig" "signed"))
           (tip (or (and (stringp sig-info) (not (string-empty-p sig-info)) sig-info)
                    (format "PGP signature: %s" (or sig-status 'unknown)))))
      (propertize (concat "  " (if (string-empty-p icon) "" (concat icon " "))
                          (propertize label 'face face))
                  'help-echo tip))))

(defun romacs-mail-show--fit-meta (msg sig-status sig-info date att-count budget)
  "Fit date, encryption, signature, and attachment badges into BUDGET cols;
a bad-signature warning gets priority."
  (let* ((parts `((date . ,(concat "  " (propertize date 'face 'romacs-mail-date)))
                  (enc . ,(if (eq (gethash "encrypted" msg) t)
                              (concat " " (romacs-mail-icon 'mail-encrypted 'romacs-working-waiting)) ""))
                  (sig . ,(romacs-mail-show--sig-badge msg sig-status sig-info))
                  (att . ,(romacs-mail-show--attach-badge att-count))))
         (used 0) (kept nil))
    (dolist (k (if (eq sig-status 'bad) '(sig enc date att) '(date enc sig att)))
      (let ((w (string-width (alist-get k parts))))
        (when (and (> w 0) (<= (+ used w) budget)) (setq used (+ used w)) (push k kept))))
    (mapconcat (lambda (k) (if (memq k kept) (alist-get k parts) "")) '(date enc sig att) "")))

(defun romacs-mail-show--attach-badge (att-count)
  "Return compact attachment badge for ATT-COUNT (omitting count when 1)."
  (if (<= att-count 0) ""
    (concat "  " (romacs-mail-icon 'mail-attach 'romacs-mail-attach-mark)
            (when (> att-count 1)
              (propertize (format " %d" att-count) 'face 'romacs-mail-count)))))

(defun romacs-mail-show--window-width ()
  "Return target column width for fitting message header strips."
  (let ((win (get-buffer-window (current-buffer))))
    (max 20 (- (if win (window-body-width win) (frame-width)) 4))))

(defun romacs-mail-show--build-header-line (msg expanded sig-status sig-info max-w)
  "Build a single-line header strip for MSG fitting inside MAX-W columns.
Shows bold sender name with muted address, date, crypto/attachment badges,
and tag chips when collapsed."
  (pcase-let* ((one romacs-mail-show--message-id)
               (from (or (gethash "from" msg) ""))
               (`(,name . ,addr) (romacs-mail-split-from from))
               (date (cond ((and (or one expanded) (>= max-w 44))
                            (romacs-mail-full-date (gethash "date" msg)))
                           ((< max-w 44) (romacs-mail-compact-date (gethash "date" msg)))
                           (t (romacs-mail-relative-date (gethash "date" msg)))))
               (tags (romacs-mail-message-tags msg))
               (atts (gethash "attachments" msg))
               (att-count (if (vectorp atts) (length atts) 0))
               (prefix (concat " " (romacs-mail-glyph (if expanded 'open 'closed) 'romacs-mail-count) " "))
               (meta (romacs-mail-show--fit-meta msg sig-status sig-info date att-count (max 0 (- max-w (string-width prefix) 4))))
               (room (max 4 (- max-w (string-width prefix) (string-width meta))))
               (primary (or name addr from))
               (chips-budget (- room (string-width primary) 2))
               (chips (if (and (not expanded) tags (>= chips-budget 4))
                          (romacs-mail-format-tags-bounded tags nil chips-budget)
                        ""))
               (chips-tail (if (string-empty-p chips) "" (concat "  " chips)))
               (sender-room (max 4 (- room (string-width chips-tail))))
               (addr-str (if (and name addr (<= (+ (string-width name) 2 (string-width addr)) sender-room))
                             (concat "  " (propertize addr 'face 'romacs-mail-muted))
                           ""))
               (name-fit (romacs-mail-truncate-width primary (max 4 (- sender-room (string-width addr-str)))))
               (name-face (if (or expanded (member "unread" tags))
                              (list 'bold (romacs-mail-author-face from))
                            (romacs-mail-author-face from))))
    (concat prefix (propertize name-fit 'face name-face) addr-str meta chips-tail "\n")))

(defun romacs-mail-show--insert-header (msg expanded sig-status sig-info max-w)
  "Insert the single-line summary header strip for MSG sized to MAX-W columns."
  (let ((id (romacs-mail-name msg))
        (strip-face (if expanded 'romacs-mail-header-strip-open 'romacs-mail-header-strip))
        (start (point)))
    (insert (romacs-mail-show--build-header-line msg expanded sig-status sig-info max-w))
    (add-face-text-property start (point) strip-face t)
    (add-text-properties start (point)
                         (list 'romacs-mail-header t 'romacs-mail-message msg
                               'romacs-mail-message-id id 'mouse-face 'highlight))))

(defun romacs-mail-show--insert-field (label value)
  "Insert a message detail header line for LABEL and VALUE when non-empty."
  (when (and (stringp value) (not (string-empty-p value)))
    (insert "  "
            (propertize (concat label ": ") 'face 'romacs-mail-header-label)
            (propertize value 'face 'romacs-mail-header-value)
            "\n")))

(defun romacs-mail-show--insert-tags (msg)
  "Insert a line of MSG's tags as chips, when it has any."
  (when-let* ((tags (romacs-mail-message-tags msg)))
    (insert "  " (propertize "Tags: " 'face 'romacs-mail-header-label)
            (romacs-mail-format-tags tags) "\n")))

(defun romacs-mail-show--insert-attachments (msg)
  "Insert interactive attachment rows for MSG."
  (let ((atts (gethash "attachments" msg)))
    (when (and (vectorp atts) (> (length atts) 0))
      (seq-doseq (att atts)
        (let* ((part (gethash "part" att))
               (name (or (gethash "name" att) (format "part-%s" part)))
               (ctype (or (gethash "type" att) "application/octet-stream"))
               (size (gethash "size" att))
               (size-str (if (integerp size) (file-size-human-readable size) ""))
               (icon (romacs-mail-icon 'mail-attach 'romacs-mail-attachment))
               (start (point)))
          (insert "  "
                  (if (string-empty-p icon) "" (concat icon " "))
                  (propertize name 'face 'romacs-mail-attachment)
                  "  "
                  (propertize (format "%s (%s)" ctype size-str) 'face 'romacs-mail-muted)
                  "\n")
          (add-text-properties start (point)
                               (list 'romacs-mail-attachment
                                     (list :message msg :part part :name name)
                                     'mouse-face 'highlight)))))))

(defun romacs-mail-show--insert-message (msg max-w)
  "Insert MSG into the thread buffer according to its expanded state."
  (let* ((id (romacs-mail-name msg))
         (expanded (gethash id romacs-mail-show--expanded))
         (data (romacs-mail-show--message-data msg nil))
         (sig-status (plist-get data :sig-status))
         (sig-info (plist-get data :sig-info))
         (start (point)))
    (romacs-mail-show--insert-header msg expanded sig-status sig-info max-w)
    (when expanded
      (romacs-mail-show--insert-field "To" (gethash "to" msg))
      (romacs-mail-show--insert-field "Cc" (gethash "cc" msg))
      (romacs-mail-show--insert-tags msg)
      (romacs-mail-show--insert-attachments msg)
      (romacs-mail-html-insert-row msg data #'romacs-mail-html-open)
      (insert (romacs-ui-rule) "\n")
      (romacs-mail-show--insert-body (or (plist-get data :text) "") id)
      (insert "\n"))
    (put-text-property start (point) 'romacs-mail-message msg)
    (put-text-property start (point) 'romacs-mail-message-id id)))

(defun romacs-mail-show--warm-cache (messages)
  "Pre-decode all expanded messages in MESSAGES before mutating the buffer."
  (dolist (msg messages)
    (when (and romacs-mail-show--expanded
               (gethash (romacs-mail-name msg) romacs-mail-show--expanded))
      (romacs-mail-show--message-data msg t))))

(defun romacs-mail-show--flush-pending (buf)
  "Schedule a deferred refresh for BUF when one arrived during rendering."
  (when-let* ((pending (and (buffer-live-p buf) (buffer-local-value 'romacs-mail-show--pending-refresh buf))))
    (with-current-buffer buf (setq romacs-mail-show--pending-refresh nil))
    (run-at-time 0 nil (lambda ()
                         (when (buffer-live-p buf)
                           (with-current-buffer buf
                             (romacs-mail-show--fetch (eq pending 'read))))))))

(defconst romacs-mail-show--header-hints
  '(romacs-mail-show-open-or-toggle romacs-mail-show-help romacs-mail-show-reply
    romacs-mail-show-reply-all romacs-mail-show-archive-then-next romacs-mail-show-forward)
  "Commands the thread header line names as space permits, in order.")

(defun romacs-mail-show--header-line (subject max-w)
  "Build thread header line for SUBJECT with whole key hints fitting MAX-W."
  (let* ((icon (romacs-mail-icon 'mail 'romacs-mail-section))
         (prefix (if (string-empty-p icon) " " (concat " " icon " ")))
         (avail (- max-w (string-width prefix)))
         (whole (ceiling (* 1.1 (string-width subject))))
         (subject (if (<= (+ whole 3 24) avail)
                      subject
                    (romacs-mail-truncate-width subject (max 8 (floor (* 0.6 avail) 1.1)))))
         (subj-str (concat prefix (romacs-mail-message-subject-heading subject)))
         (room (- avail (ceiling (* 1.1 (string-width subject))) 3))
         (hints (if (> room 6)
                    (romacs-key-hints romacs-mail-show--header-hints 'romacs-mail-muted room)
                  "")))
    (if (string-empty-p hints) subj-str (concat subj-str "   " hints))))

(defun romacs-mail-show--text (state width)
  "The text this view has as STATE (`romacs-mail-show--render'), WIDTH wide.
Bodies are decoded and laid out in a buffer apart."
  (let ((view (current-buffer)) (keys (current-local-map)))
    (with-temp-buffer
      (use-local-map keys) ; Key hints name the view's.
      (dolist (var '(romacs-mail-show--message-id romacs-mail-show--messages romacs-mail-show--expanded
                     romacs-mail-show--open-folds romacs-mail-show--body-cache romacs-mail-author-palette))
        (set (make-local-variable var) (alist-get var state (buffer-local-value var view))))
      (romacs-mail-show--warm-cache romacs-mail-show--messages)
      (dolist (msg romacs-mail-show--messages) (romacs-mail-show--insert-message msg width))
      (buffer-string))))

(defun romacs-mail-show--swap (text header state)
  "Have this view show TEXT under HEADER and be as STATE, in one step.
Return nil once it is."
  (let ((inhibit-quit t) (inhibit-read-only t))
    (with-silent-modifications
      (erase-buffer)
      (insert text))
    (setq header-line-format header)
    (pcase-dolist (`(,var . ,value) state) (set (make-local-variable var) value))
    (goto-char (point-min))
    nil))

(defun romacs-mail-show--open (thread &optional one)
  "Have this buffer be of THREAD, or of its message ONE: neither is read yet."
  (romacs-mail-point-reset)
  (romacs-mail-show--swap
   (propertize (if one "Loading message...\n" "Loading thread...\n") 'face 'romacs-mail-muted)
   (romacs-mail-show--header-line "(no subject)" (romacs-mail-show--window-width))
   `((romacs-mail-show--thread-id . ,thread) (romacs-mail-show--message-id . ,one)
     (romacs-mail-show--number) (romacs-mail-show--messages) (romacs-mail-show--expanded))))

(defun romacs-mail-show--render (&optional keep state)
  "Show this view's messages, point on the message KEEP, else where it was
in its own (`romacs-mail-show--replace').
STATE has values by variable that the view gets with the text they show
in: drawing ends with both changed or neither.  Return non-nil when it
did; not while another drawing decodes, which is then followed by a
refresh, nor once the buffer is of other mail."
  (if romacs-mail-show--rendering
      (progn (setq romacs-mail-show--pending-refresh (or romacs-mail-show--pending-refresh t)) nil)
    (let ((buf (current-buffer)) (of (cons romacs-mail-show--thread-id romacs-mail-show--message-id))
          (romacs-mail-show--rendering t))
      (unwind-protect
          (let* ((width (romacs-mail-show--window-width))
                 (messages (alist-get 'romacs-mail-show--messages state romacs-mail-show--messages))
                 (text (romacs-mail-show--text state width)))
            (when (equal of (cons romacs-mail-show--thread-id romacs-mail-show--message-id))
              (romacs-mail-show--replace
               keep text
               (romacs-mail-show--header-line (or (and messages (gethash "subject" (car messages))) "(no subject)") width)
               `(,@state (romacs-mail-show--last-width . ,width)))
              t))
        (romacs-mail-show--flush-pending buf)))))

(defun romacs-mail-show--replace (keep text header state)
  "Show TEXT, HEADER and STATE, the selected window's point on the message
KEEP.  Every other point, or each without KEEP, and each window's start
stay where they were in their own message while it is there."
  (let* ((here (if keep (list keep 0 0) (romacs-mail-desktop-at (point))))
         (windows (mapcar (lambda (w) (list w (romacs-mail-desktop-at (window-start w))
                                            (if (eq w (selected-window)) here (romacs-mail-desktop-at (window-point w)))))
                          (get-buffer-window-list nil nil t))))
    (cl-flet ((find (at) (or (romacs-mail-desktop-find at) (point-min))))
      (romacs-mail-show--swap text header state)
      (goto-char (find here))
      (pcase-dolist (`(,w ,start ,at) windows)
        (set-window-start w (find start) t)
        (set-window-point w (find at))))
    (when romacs-mail-show-terms (romacs-mail-show-mark-terms romacs-mail-show-terms))
    (romacs-mail-point-drawn)))

;;; Loading and live refresh

(defun romacs-mail-show--state (msgs how)
  "What this view is once it shows MSGS, open as HOW says when restored."
  (let ((names (mapcar #'romacs-mail-name msgs)))
    `((romacs-mail-show--messages . ,msgs)
      (romacs-mail-show--thread-id . ,(or (car (member romacs-mail-show--thread-id names)) (car names)))
      (romacs-mail-show--message-id . ,(and romacs-mail-show--message-id (car names)))
      (romacs-mail-show--number . ,(gethash "thread" (car msgs)))
      (romacs-mail-show--expanded . ,(cond (how (romacs-mail-desktop-expanded how))
                                           (romacs-mail-show--expanded)
                                           (t (romacs-mail-show--initial-expanded msgs))))
      (romacs-mail-author-palette . ,(if (buffer-live-p romacs-mail-show--tree)
                                         (buffer-local-value 'romacs-mail-author-palette romacs-mail-show--tree)
                                       (romacs-mail-author-palette msgs))))))

(defun romacs-mail-show--mark-read (msgs)
  "Mark those of MSGS, now shown, read that are not: no other of their
thread, which can have come since."
  (when-let* ((unread (seq-filter (lambda (m) (member "unread" (romacs-mail-message-tags m))) msgs)))
    (romacs-mail-tag-query (romacs-mail-names-terms (mapcar #'romacs-mail-name unread)) nil '("unread"))
    (when-let* ((on-read (and romacs-mail-show--message-id (romacs-mail-show--tree-op :read))))
      (funcall on-read romacs-mail-show--message-id))))

(defun romacs-mail-show--auto-open (msgs)
  "Open the HTML of MSGS when that is asked for, unless another mail is chosen."
  (when-let* ((buf (current-buffer)) (visit romacs-mail-show--visit) (win (get-buffer-window buf)))
    (romacs-mail-html-maybe-auto-open
     msgs (lambda (m) (romacs-mail-show--message-data m t))
     (list :buffer buf :window win
           :valid-p (lambda () (eq visit (buffer-local-value 'romacs-mail-show--visit buf)))))))

(defun romacs-mail-show--asks ()
  "What `show' is asked for: this view's message, or its thread by those it
knows to be in it, some of which can be gone."
  (if romacs-mail-show--message-id
      (romacs-agent-rpc-object "message" romacs-mail-show--message-id)
    (let ((names (delete-dups `(,romacs-mail-show--thread-id
                                ,@(mapcar #'romacs-mail-name romacs-mail-show--messages)
                                ,@(when-let* ((row (plist-get (cdr (romacs-desktop-view-recipe)) :row))) (list row))))))
      (romacs-agent-rpc-object "thread" (if (cdr names) (vconcat names) (car names))))))

(defun romacs-mail-show--fetch (&optional mark-read)
  "Read this view's mail asynchronously, then show it.
When MARK-READ is non-nil, remove `unread' if any message shown is unread."
  (when mark-read (setq romacs-mail-show--visit (cons romacs-mail-show--thread-id romacs-mail-show--message-id)))
  (romacs-mail-view-request
   "show" (romacs-mail-show--asks)
   (lambda (result err)
     (let ((msgs (and (hash-table-p result) (append (gethash "messages" result) nil))))
       (romacs-mail-show--take msgs (or err (unless msgs (romacs-mail--error "not_found" "no messages"))) mark-read)))))

(defun romacs-mail-show--take (msgs err mark-read)
  "Show MSGS, a reply, or say ERR.  MARK-READ is `romacs-mail-show--fetch''s."
  (let ((how (when-let* ((recipe (romacs-desktop-view-recipe)))
               (romacs-mail-desktop-now (cdr recipe) (mapcar #'romacs-mail-name msgs)))))
    (when how (romacs-mail-point-reset (plist-get how :row)))
    (cond
     (err (let ((inhibit-quit t))
            (when (romacs-mail-desktop-failed err romacs-mail-show--messages)
              (setq romacs-mail-show--messages nil romacs-mail-show--number nil))))
     ((romacs-mail-show--render nil (romacs-mail-show--state msgs how))
      (when how (romacs-mail-desktop-goto how))
      (romacs-desktop-view-settle)
      (romacs-mail-rename-for-subject "*romacs-mail-message:" "Message" (gethash "subject" (car msgs)))
      (when mark-read
        (romacs-mail-show--mark-read msgs)
        (romacs-mail-show--auto-open msgs)))
     ((and mark-read romacs-mail-show--rendering) (setq romacs-mail-show--pending-refresh 'read)))))

(defun romacs-mail-show--on-changed (params)
  "Refresh open thread buffers whose thread number is in `changed' PARAMS,
all when it names none, and those whose mail was not found until now."
  (let ((ids (append (and (hash-table-p params) (gethash "threads" params)) nil)))
    (dolist (buf (buffer-list))
      (with-current-buffer buf
        (when (and (derived-mode-p 'romacs-mail-show-mode) (not (romacs-desktop-view-refill))
                   romacs-mail-show--number (or (null ids) (member romacs-mail-show--number ids)))
          (romacs-mail-show--fetch))))))

(defun romacs-mail-show--on-reconnect ()
  "Read every open thread buffer again after a reconnect, unless one has
just asked.  The index there is now has numbers of its own."
  (dolist (buf (buffer-list))
    (with-current-buffer buf
      (when (derived-mode-p 'romacs-mail-show-mode)
        (setq romacs-mail-show--number nil)
        (unless (or (romacs-mail-view-asked-p "show") (romacs-desktop-view-refill) (null romacs-mail-show--messages))
          (romacs-mail-show--fetch))))))

(defun romacs-mail-show--resized (window)
  "Refit the header strips of the thread in WINDOW when its width changes."
  (with-current-buffer (window-buffer window)
    (when (and romacs-mail-show--messages
               (not romacs-mail-show--rendering)
               romacs-mail-show--last-width
               (get-buffer-window)
               (/= (romacs-mail-show--window-width) romacs-mail-show--last-width))
      (romacs-mail-show--render))))

(add-hook 'romacs-mail-changed-functions #'romacs-mail-show--on-changed)
(add-hook 'romacs-mail-reconnect-functions #'romacs-mail-show--on-reconnect)

;;; Commands

(defun romacs-mail-show--current-message ()
  "Return `romacs-mail-point''s message hash table, or signal `user-error'."
  (or (romacs-mail-point) (user-error "No message at point")))

(defun romacs-mail-show--thread ()
  "The mail naming the thread shown, or a `user-error' when none is."
  (or (and romacs-mail-show--messages romacs-mail-show--thread-id)
      (user-error "This mail has not been read yet")))

(defun romacs-mail-show--thread-terms ()
  "The query of the messages of the thread shown, or a refusal.
A message opened from a tree is of what that showed then, and itself.
One message shown alone, its tree gone, says nothing of the others."
  (romacs-mail-show--thread)
  (cond ((not romacs-mail-show--message-id) (romacs-mail-names-terms (mapcar #'romacs-mail-name romacs-mail-show--messages)))
        ((romacs-mail-show--tree-op :thread) (funcall (romacs-mail-show--tree-op :thread) romacs-mail-show--message-id))
        (t (user-error "%s" (substitute-command-keys "Only this mail shows; press \\[romacs-mail-show-toggle-view] to see its thread first")))))

(defun romacs-mail-show-next ()
  "Move point to the next message header in the thread.
In a message opened from a tree, show the tree's next matching message."
  (interactive nil romacs-mail-show-mode)
  (if-let* ((step (romacs-mail-show--tree-op :step)))
      (funcall step 1 romacs-mail-show--message-id (current-buffer))
    (romacs-mail-show--next)))

(defun romacs-mail-show-previous ()
  "Move point to the previous message header in the thread.
In a message opened from a tree, show the tree's previous matching message."
  (interactive nil romacs-mail-show-mode)
  (if-let* ((step (romacs-mail-show--tree-op :step)))
      (funcall step -1 romacs-mail-show--message-id (current-buffer))
    (romacs-mail-show--previous)))

(defun romacs-mail-show--next ()
  "Move point to the next message header in the thread."
  (let ((cur (get-text-property (point) 'romacs-mail-message-id))
        (pos (point)))
    (while (and (< pos (point-max))
                (let ((at-id (get-text-property pos 'romacs-mail-message-id)))
                  (or (null at-id) (equal at-id cur)
                      (not (get-text-property pos 'romacs-mail-header)))))
      (setq pos (or (next-single-property-change pos 'romacs-mail-header) (point-max))))
    (when (< pos (point-max))
      (goto-char pos))))

(defun romacs-mail-show--previous ()
  "Move point to the previous message header in the thread."
  (let ((cur (get-text-property (point) 'romacs-mail-message-id))
        (pos (point)))
    (while (and (> pos (point-min))
                (let ((prev (or (previous-single-property-change pos 'romacs-mail-header)
                                (point-min))))
                  (setq pos prev)
                  (let ((at-id (get-text-property pos 'romacs-mail-message-id)))
                    (or (null at-id) (equal at-id cur)
                        (not (get-text-property pos 'romacs-mail-header)))))))
    (when (get-text-property pos 'romacs-mail-header)
      (goto-char pos))))

(defun romacs-mail-show-toggle ()
  "Fold or unfold the quote at point, or collapse or expand the message."
  (interactive nil romacs-mail-show-mode)
  (if-let* ((fold (get-text-property (point) 'romacs-mail-fold)))
      (romacs-mail-show--toggle-fold fold)
    (let ((name (romacs-mail-name (romacs-mail-show--current-message)))
          (expanded (copy-hash-table romacs-mail-show--expanded)))
      (puthash name (not (gethash name expanded)) expanded)
      (romacs-mail-show--render name `((romacs-mail-show--expanded . ,expanded))))))

(defun romacs-mail-show--toggle-fold (key)
  "Show the quote folded under KEY, or fold it, the window staying put.
Point goes to the fold's first line."
  (let* ((folds (if romacs-mail-show--open-folds (copy-hash-table romacs-mail-show--open-folds)
                  (make-hash-table :test #'equal))))
    (puthash key (not (gethash key folds)) folds)
    (romacs-mail-show--render nil `((romacs-mail-show--open-folds . ,folds)))
    (goto-char (or (romacs-mail-desktop-start key 'romacs-mail-fold) (point)))
    (when-let* ((win (get-buffer-window (current-buffer)))) (set-window-point win (point)))))

(defun romacs-mail-show-next-button ()
  "Move to the next HTML view, fold, or attachment line."
  (interactive nil romacs-mail-show-mode)
  (let ((pos (pos-eol)) (found nil))
    (while (and (not found) (< pos (point-max)))
      (setq pos (min (point-max) (1+ pos)))
      (when (or (get-text-property pos 'romacs-mail-attachment)
                (get-text-property pos 'romacs-mail-html)
                (get-text-property pos 'romacs-mail-fold-line))
        (setq found pos))
      (setq pos (save-excursion (goto-char pos) (pos-eol))))
    (if found (goto-char found) (message "No more buttons"))))

(declare-function romacs-media-play "romacs-media" (source))

(defun romacs-mail-show-open-or-toggle (&optional play)
  "Open the HTML view or attachment at point, or fold or toggle.
Opens HTML in the browser on an HTML row, fetches an attachment via daemon
`part', folds or unfolds a quote, else toggles the message at point.
With a prefix argument PLAY, play the attachment as audio or video."
  (interactive "P" romacs-mail-show-mode)
  (romacs-mail-point)
  (let ((att (get-text-property (point) 'romacs-mail-attachment)))
    (cond
     ((get-text-property (point) 'romacs-mail-html) (romacs-mail-html-open))
     (att
      (romacs-mail-request-part
       (plist-get att :message) (plist-get att :part)
       (lambda (result err)
         (if err
             (romacs-mail--notify (format "Attachment failed: %s" (romacs-mail-error-text err)) 'error)
           (when-let* ((path (and (hash-table-p result) (gethash "path" result))))
             (if play (romacs-media-play path) (find-file path)))))))
     (t (romacs-mail-show-toggle)))))

(defun romacs-mail-show--at-point ()
  "The message at point, as `romacs-mail-point-function' gives it, or the one
this buffer is of, also before its body comes.  A thread's end has none."
  (if-let* ((msg (or (get-text-property (point) 'romacs-mail-message)
                     (and romacs-mail-show--message-id (car romacs-mail-show--messages)))))
      (list (romacs-mail-name msg) msg (gethash "subject" msg))
    (and romacs-mail-show--message-id (list romacs-mail-show--message-id nil nil))))

(defun romacs-mail-show--view-context ()
  "This view and the message at point, else the last, as
`romacs-mail-context-function' has it."
  (let ((msg (or (get-text-property (point) 'romacs-mail-message) (car (last romacs-mail-show--messages)))))
    (list :kind "show" :buffer (buffer-name) :thread romacs-mail-show--thread-id
          :message (or romacs-mail-show--message-id (and msg (romacs-mail-name msg)))
          :subject (and msg (gethash "subject" msg)) :from (and msg (gethash "from" msg)))))

(defun romacs-mail-show--target ()
  "What mail commands act on: the message at point or, before its body comes,
the one opened from a tree.  One message shown is all: its thread is not seen."
  (romacs-mail-point)
  (let* ((of-tree (romacs-mail-show--tree-op :target))
         (target (if of-tree (funcall of-tree romacs-mail-show--message-id) (romacs-mail-show--own-target))))
    (if romacs-mail-show--message-id (plist-put target :all (plist-get target :query)) target)))

(defun romacs-mail-show--own-target ()
  "What the shared mail commands act on in a thread: the message at point."
  (let* ((msg (romacs-mail-show--current-message))
         (thread (romacs-mail-term 'thread (romacs-mail-show--thread))))
    (list :query (romacs-mail-term 'id (romacs-mail-name msg))
          :tags (romacs-mail-message-tags msg)
          :all (romacs-mail-names-terms (mapcar #'romacs-mail-name romacs-mail-show--messages))
          :with-message (lambda (fn) (romacs-mail-with-file msg fn))
          :stash (list :id (format "<%s>" (gethash "message_id" msg)) :from (gethash "from" msg)
                       :to (gethash "to" msg) :subject (gethash "subject" msg)
                       :path (gethash "path" msg) :tags (romacs-mail-message-tags msg)
                       :query thread))))

(defun romacs-mail-show-archive-then-next ()
  "Archive the message at point, then move to the next one."
  (interactive nil romacs-mail-show-mode)
  (romacs-mail-archive)
  (romacs-mail-show-next))

(defun romacs-mail-show-archive-then-next-or-exit ()
  "Archive the message at point, then move to the next one, or quit after the last."
  (interactive nil romacs-mail-show-mode)
  (let ((last (if-let* ((last-p (romacs-mail-show--tree-op :last-p)))
                  (funcall last-p romacs-mail-show--message-id)
                (eq (romacs-mail-show--current-message) (car (last romacs-mail-show--messages))))))
    (romacs-mail-archive)
    (if last (romacs-mail-show-quit) (romacs-mail-show-next))))

(defun romacs-mail-show-archive-thread ()
  "Archive every message of the thread."
  (interactive nil romacs-mail-show-mode)
  (romacs-mail-tag-named (romacs-mail-show--thread-terms) '("archived") '("inbox" "unread") t))

(defun romacs-mail-show-archive-thread-then-exit ()
  "Archive every message of the thread, then quit."
  (interactive nil romacs-mail-show-mode)
  (romacs-mail-show-archive-thread)
  (romacs-mail-show-quit))

(defun romacs-mail-show-reply ()
  "Reply to the message at point."
  (interactive nil romacs-mail-show-mode)
  (require 'romacs-mail-send)
  (romacs-mail-with-file (romacs-mail-show--current-message) #'romacs-mail-reply))

(defun romacs-mail-show-reply-all ()
  "Reply to all recipients of the message at point."
  (interactive nil romacs-mail-show-mode)
  (require 'romacs-mail-send)
  (romacs-mail-with-file (romacs-mail-show--current-message) (lambda (msg) (romacs-mail-reply msg t))))

(defun romacs-mail-show-forward ()
  "Forward the message at point."
  (interactive nil romacs-mail-show-mode)
  (require 'romacs-mail-send)
  (romacs-mail-with-file (romacs-mail-show--current-message) #'romacs-mail-forward))

(defun romacs-mail-html-open (&optional remote-media)
  "Open the message at point's HTML part in `romacs-browser'.
With prefix argument REMOTE-MEDIA, allow remote images, styles, and media."
  (interactive "P" romacs-mail-show-mode)
  (let* ((msg (romacs-mail-show--current-message))
         (data (romacs-mail-show--message-data msg t)))
    (unless (romacs-mail-html-has-html-p msg data)
      (user-error "Message has no HTML part"))
    (romacs-mail-html-open-message msg (and remote-media t) (plist-get data :html))))

(defun romacs-mail-show-signature ()
  "Show full PGP signature verification details for the message at point."
  (interactive nil romacs-mail-show-mode)
  (let* ((msg (romacs-mail-show--current-message))
         (data (romacs-mail-show--message-data msg t))
         (status (plist-get data :sig-status))
         (info (plist-get data :sig-info)))
    (cond
     ((not (eq (gethash "signed" msg) t))
      (message "Message is not signed"))
     ((and (stringp info) (not (string-empty-p info)))
      (romacs-mail--notify info (if (eq status 'bad) 'error nil)
                           'mail-signed (romacs-mail-show--sig-face status)))
     (t (message "PGP signature status: %s" (or status 'unknown))))))

(defun romacs-mail-show-toggle-view ()
  "Show this thread the other way: as a tree, or flat."
  (interactive nil romacs-mail-show-mode)
  (let ((thread (romacs-mail-show--thread)) (tree romacs-mail-show--tree))
    (if (buffer-live-p tree)
        (progn
          (romacs-mail-show-quit)
          (romacs-mail-show-flat thread t))
      (require 'romacs-mail-tree)
      (romacs-mail-tree thread))))

(defun romacs-mail-show-quit ()
  "Quit this window; return to the thread tree with its current row."
  (interactive nil romacs-mail-show-mode)
  (let* ((tree romacs-mail-show--tree)
         (live (buffer-live-p tree))
         (tree-win (and live (get-buffer-window tree)))
         (tree-point (and live (with-current-buffer tree (point)))))
    (quit-window)
    (cond ((and tree-win (window-live-p tree-win)) (select-window tree-win))
          ((and live (eq (current-buffer) tree)) (goto-char tree-point) (romacs-mail-find-mark-row)))))

(defun romacs-mail-show-refresh ()
  "Reload the current thread from the daemon, clearing the decode cache."
  (interactive nil romacs-mail-show-mode)
  (unless (romacs-desktop-view-refill)
    (when romacs-mail-show--body-cache (clrhash romacs-mail-show--body-cache))
    (romacs-mail-show--fetch)))

(keymap-popup-define romacs-mail-show-mode-map
  "Mail Thread"
  :parent special-mode-map
  :group "Read"
  "n" ("Next message" romacs-mail-show-next)
  "p" ("Previous message" romacs-mail-show-previous)
  "RET" ("Open or fold" romacs-mail-show-open-or-toggle)
  "TAB" ("Next button" romacs-mail-show-next-button)
  :group "View"
  "H" ("View HTML" romacs-mail-html-open)
  "T" ("Tree / flat view" romacs-mail-show-toggle-view)
  "$" ("Signature details" romacs-mail-show-signature)
  :group "Tag"
  "a" ("Archive & next" romacs-mail-show-archive-then-next)
  "x" ("Archive, next or quit" romacs-mail-show-archive-then-next-or-exit)
  "A" ("Archive thread" romacs-mail-show-archive-thread)
  "X" ("Archive thread, quit" romacs-mail-show-archive-thread-then-exit)
  "+" ("Add tags" romacs-mail-add-tag)
  "-" ("Remove tags" romacs-mail-remove-tag)
  "*" ("Tag all shown" romacs-mail-tag-all)
  "k" ("Tag menu" romacs-mail-tag-jump)
  :group "Message"
  "d" ("Delete" romacs-mail-delete)
  "c" ("Copy" :keymap romacs-mail-stash-map)
  "V" ("Raw message" romacs-mail-view-raw)
  "w" ("Save attachment" romacs-mail-save-attachment)
  "|" ("Pipe message" romacs-mail-pipe-message)
  :group "Compose"
  "r" ("Reply" romacs-mail-show-reply)
  "R" ("Reply all" romacs-mail-show-reply-all)
  "f" ("Forward" romacs-mail-show-forward)
  "m" ("New message" romacs-mail-compose)
  :group "Mail"
  "s" ("Search" romacs-mail-search)
  "t" ("Search by tag" romacs-mail-search-by-tag)
  "j" ("Saved search" romacs-mail-jump)
  "G" ("Sync" romacs-mail-sync)
  "=" ("Refresh" romacs-mail-show-refresh)
  "?" ("Help" romacs-mail-show-help)
  "q" ("Quit" romacs-mail-show-quit))
;; Keys that repeat another's command: bound, not listed in the menu.
(keymap-set romacs-mail-show-mode-map "N" #'romacs-mail-show-next)
(keymap-set romacs-mail-show-mode-map "P" #'romacs-mail-show-previous)
(keymap-set romacs-mail-show-mode-map "g" #'romacs-mail-show-refresh)

(defun romacs-mail-show-help ()
  "Open the floating glass command menu for `romacs-mail-show-mode'."
  (interactive nil romacs-mail-show-mode)
  (keymap-popup romacs-mail-show-mode-map))

(define-derived-mode romacs-mail-show-mode special-mode "Mail-Show"
  "Major mode for viewing a mail thread.
\\{romacs-mail-show-mode-map}"
  :interactive nil
  (setq-local desktop-save-buffer #'romacs-desktop-view-save
              word-wrap t
              truncate-lines nil
              romacs-mail-target-function #'romacs-mail-show--target
              romacs-mail-context-function #'romacs-mail-show--view-context
              romacs-mail-show--body-cache (make-hash-table :test #'equal)
              revert-buffer-function (lambda (&rest _) (romacs-mail-show-refresh)))
  (add-hook 'window-size-change-functions #'romacs-mail-show--resized nil t)
  (setq-local romacs-mail-point-row-function #'romacs-mail-desktop-start)
  (romacs-mail-point-guard #'romacs-mail-show--at-point))

;; Across a restart: `romacs-mail-show--take' takes the reply.
(romacs-desktop-view-define 'romacs-mail-show-mode
  :save (lambda ()
          (when romacs-mail-show--thread-id
            `((,romacs-mail-show--thread-id ,@(and romacs-mail-show--message-id (list romacs-mail-show--message-id)))
              :terms ,romacs-mail-show-terms
              ,@(romacs-mail-desktop-place romacs-mail-show--messages romacs-mail-show--expanded))))
  :fill (lambda (what how)
          (pcase-let ((`(,thread ,one) (romacs-mail-desktop-names what)))
            (setq romacs-mail-show--thread-id thread romacs-mail-show--message-id one
                  romacs-mail-show-terms (plist-get how :terms)))
          (romacs-mail-show--fetch))
  :refresh #'romacs-mail-show-refresh)

;;;###autoload
(defun romacs-mail-show (thread &optional query single terms)
  "Display the thread of the mail THREAD as `romacs-mail-thread-view' says.
THREAD is the name or Message-ID of any of its messages.  QUERY marks matches in
tree view; SINGLE (one message) opens flat with TERMS."
  (interactive "sMessage-ID: ")
  (if (or single (eq romacs-mail-thread-view 'flat))
      (romacs-mail-show-flat thread nil terms)
    (require 'romacs-mail-tree)
    (romacs-mail-tree thread query)))

(defun romacs-mail-show-flat (thread &optional keep-unread terms)
  "Display the thread of the mail THREAD whole in `romacs-mail-show-mode'.
With KEEP-UNREAD leave unread messages unread; mark TERMS when non-nil."
  (interactive "sMessage-ID: ")
  (let ((buf (get-buffer-create (format "*romacs-mail-thread: %s*" thread))))
    (with-current-buffer buf
      (romacs-mail-desktop-enter 'romacs-mail-show-mode)
      (setq romacs-mail-show-terms terms
            romacs-mail-show--body-cache (make-hash-table :test #'equal))
      (romacs-mail-show--open thread)
      (romacs-mail-show--fetch (not keep-unread)))
    (pop-to-buffer-same-window buf)))

(defun romacs-mail-show-message-in (buffer message tree &optional terms ops)
  "Show the mail MESSAGE alone in BUFFER, opened from TREE,
TERMS marked (`romacs-mail-show-terms').  OPS is the plist of tree callbacks
(:step :last-p :target :thread :read).  Marks the message read once it shows."
  (with-current-buffer buffer
    (romacs-mail-desktop-enter 'romacs-mail-show-mode)
    (setq romacs-mail-show--tree tree romacs-mail-show-terms terms)
    (when ops (setq romacs-mail-show--tree-ops ops))
    (unless (equal romacs-mail-show--message-id message)
      (romacs-mail-show--open message message))
    (romacs-mail-show--fetch t)))

(provide 'romacs-mail-show)
;;; romacs-mail-show.el ends here
