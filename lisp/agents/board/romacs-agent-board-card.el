;;; romacs-agent-board-card.el --- More of the board's thread at point  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A card beside the board's drawer says more of the thread at point than
;; its two lines have room for: what it is after, its call, its workers
;; and theirs, what it waits on, asks or came to.  It takes neither focus
;; nor keys, and authorises nothing: the row alone is acted on.  It opens
;; once point rests on a thread and then follows it in place, asked again
;; every second while it shows.  Without room beside the drawer there is none.

;;; Code:
(require 'cl-lib)
(require 'subr-x)
(require 'romacs-agent-board-now)
(require 'romacs-agent-board-row)
(require 'romacs-agent-board-view)
(require 'romacs-floater)
(require 'romacs-list)
(require 'romacs-markdown)
(require 'romacs-popup)
(require 'romacs-quantity)
(require 'romacs-truncate)
(require 'romacs-ui)

(defcustom romacs-agent-board-card t
  "Whether a card beside the agent board says more of the thread at point.
It shows beside the floating drawer alone, where the frame has room."
  :type 'boolean
  :group 'romacs-agent)

(defcustom romacs-agent-board-card-delay 0.2
  "Seconds point rests on a thread before the board's card opens."
  :type 'number
  :group 'romacs-agent)

(defconst romacs-agent-board-card--buffer " *romacs-agent-board-card*")
(defconst romacs-agent-board-card--columns '(32 . 52) "The least and most columns of the card.")
(defconst romacs-agent-board-card--least-lines 6 "The least lines worth a card.")
(defconst romacs-agent-board-card--inset 2
  "The columns before the card's text, the drawer over the edge of the first.")
(defconst romacs-agent-board-card--rest-lines 8
  "The lines a card has however little it says, so that short ones keep still.")

(defface romacs-agent-board-card-label '((t :inherit (bold romacs-ui-card-note)))
  "The heading of a part of the board's card."
  :group 'romacs-agent)

;;; What it says

(defun romacs-agent-board-card--lines (text width most)
  "TEXT in at most MOST lines of WIDTH columns, its own breaks kept.
No more of a long TEXT is read than can fill them."
  (let* ((from (or (string-match-p "[^ \t\r\n]" text) (length text)))
         (to (min (length text) (+ from (* 4 most width)))) (cut (< to (length text)))
         (text (replace-regexp-in-string "\n\\(?:[ \t]*\n\\)+" "\n\n" (string-trim-right (substring text from to))))
         (lines (cl-loop for line in (split-string text "\n")
                         append (split-string (string-fill (string-trim-right line) width) "\n")))
         (shown (take most lines)))
    (when (or cut (nthcdr most lines))
      (setq shown (append (butlast shown) (list (concat (romacs-truncate-head (car (last shown)) (1- width)) "…")))))
    (mapconcat (lambda (line) (romacs-truncate line width)) shown "\n")))

(defun romacs-agent-board-card--part (label text &optional face)
  "A part of the card: LABEL in FACE, by default quiet, over TEXT; nil without TEXT."
  (when (and text (not (string-blank-p text)))
    (concat (propertize label 'face (if face (list 'bold face) 'romacs-agent-board-card-label)) "\n" text)))

(defun romacs-agent-board-card--state (row)
  "ROW's state in a word, in its colour; one that only waits has none."
  (let ((key (romacs-agent-board--row-priority row)))
    (pcase key
      ((or 'waiting 'watching 'queued) (propertize (if (eq key 'queued) "queued" "waiting") 'face 'romacs-ui-card-note))
      (_ (pcase-let ((`(,_ ,_ ,face ,_ ,word) (assq (romacs-agent-ui--chip-kind key) romacs-agent-ui--marks)))
           (propertize word 'face face))))))

(defun romacs-agent-board-card--head (row width)
  "ROW's title over what it runs on, where and its state, WIDTH columns wide."
  (let* ((state (romacs-agent-board-card--state row))
         (on (concat (substring-no-properties (romacs-agent-board-instance row)) " · " (or (plist-get row :project) ""))))
    (concat (propertize (romacs-agent-board-card--lines (substring-no-properties (romacs-agent-board-title row)) width 2)
                        'face 'romacs-popup-title)
            "\n"
            (propertize (romacs-truncate on (- width (string-width state) 2)) 'face 'romacs-ui-card-note)
            (propertize " " 'display `(space :align-to ,(- (+ romacs-agent-board-card--inset width) (string-width state)))) state "\n"
            (romacs-ui-rule :align-to (+ romacs-agent-board-card--inset width)))))

(defun romacs-agent-board-card--ask (row width)
  "What ROW needs of the user or why it failed, WIDTH columns wide, or nil."
  (when-let* ((tone (romacs-agent-board--tone row)))
    (let* ((own (romacs-agent-board--ask-text (romacs-agent-board--request row)))
           (key (romacs-agent-board--row-priority row))
           (text (romacs-agent-board-card--lines
                  (if (and own (eq key (plist-get row :key)) (not (string-blank-p own))) own (romacs-agent-board--ask row))
                  width 6)))
      ;; Its state says already that it failed.
      (if (eq tone 'error) text
        (romacs-agent-board-card--part (nth 2 (romacs-agent-ui--state-of key)) text 'romacs-agent-approval)))))

(defun romacs-agent-board-card--call (row width)
  "ROW's call whole, or as much as three lines of WIDTH columns hold, over
what it said if it failed; nil when ROW made none this turn."
  (when-let* (((eq (plist-get row :key) 'working)) ((not (romacs-agent-board--over-p row)))
              (call (romacs-agent-board-call (plist-get row :summary))))
    (let ((mark (romacs-agent-board--call-mark (car call))) (said (cddr call)))
      (romacs-agent-board-card--part
       ;; Of another machine's only the name is known, not whether it runs.
       (if (eq (car call) 'started) "Now" "Last call")
       (concat (propertize (romacs-agent-board-card--lines (cadr call) (- width 3) 3) 'face (if mark 'romacs-ui-card-note 'default))
               (when mark (propertize (concat " " mark) 'face 'romacs-ui-card-note))
               (when said (concat "\n" (romacs-agent-board-card--lines said width 2))))))))

(defun romacs-agent-board-card--worker (worker width lastp)
  "WORKER's name over what it does, small and quiet, WIDTH columns wide.
Unless LASTP, air under it sets it apart from the next."
  (concat (romacs-agent-board-mark (plist-get worker :key)) " "
          (romacs-truncate (or (romacs-agent-board--worker-title worker) "Subagent") (- width 2)) "\n "
          (if lastp " " (propertize " " 'face 'romacs-ui-row-tall 'display '(space :width 1)))
          (propertize (romacs-agent-board--call-text (romacs-agent-board-worker-doing worker)
                                                     (- (romacs-agent-board--small-room (- width 2)) 2))
                      'face 'romacs-agent-board-meta)))

(defun romacs-agent-board-card--workers (row width room)
  "ROW's workers in at most ROOM lines of WIDTH columns, or nil without any."
  (when-let* ((workers (romacs-agent-board-workers row)))
    ;; Two lines and some air each, under the heading; one line says how many more.
    (let* ((count (length workers)) (shown (min count (max 1 (floor (- room 2) 2.4)))))
      (romacs-agent-board-card--part
       (romacs-counted count "worker")
       (concat (string-join (cl-loop for worker in workers for at from 1 to shown
                                     collect (romacs-agent-board-card--worker worker width (= at count)))
                            "\n")
               (when (> count shown) (propertize (format "\n+%d more" (- count shown)) 'face 'romacs-ui-card-note)))))))

(defun romacs-agent-board-card--waits (row width)
  "What holds ROW back that is no worker, WIDTH columns wide, or nil."
  (let ((summary (plist-get row :summary)))
    (cl-flet ((lines (texts)
                (mapconcat (lambda (text) (concat (propertize "· " 'face 'romacs-ui-card-note) (romacs-truncate text (- width 2))))
                           (take 4 texts) "\n")))
      (pcase (plist-get row :key)
        ('watching (romacs-agent-board-card--part "Waiting on" (lines (romacs-agent-board-jobs row))))
        ('queued (let ((queued (delq nil (mapcar (lambda (entry) (plist-get entry :line)) (romacs-agent-summary-queued summary)))))
                   (if queued (romacs-agent-board-card--part "Next in its queue" (lines queued))
                     (concat (romacs-counted (or (romacs-agent-summary-queue-length summary) 1) "message") " queued"))))
        ('limited (let ((resets (plist-get (romacs-agent-summary-limited summary) :resets)))
                    (if (numberp resets) (format-time-string "Resets %b %-d, %H:%M" resets) "Its reset is not known")))))))

(defun romacs-agent-board-card--result (row width)
  "What ROW's last turn came to, WIDTH columns wide, unless another runs."
  (when-let* ((key (plist-get row :key)) ((not (memq key '(working approval question failed unstarted))))
              ((not (romacs-agent-board--over-p row)))
              (reply (romacs-agent-summary-reply (plist-get row :summary))))
    (romacs-agent-board-card--part
     "Last reply"
     (romacs-agent-board-card--lines (substring-no-properties (romacs-markdown-plain-string (substring reply 0 (min (length reply) 1200))))
                                     width (if (romacs-agent-board-active-p row) 4 14)))))

(defun romacs-agent-board-card-text (row width room)
  "What the card says of ROW, a thread, in about ROOM lines of WIDTH columns.
Its parts keep their order; one with nothing to say is left out."
  (let* ((aim (when-let* ((aim (romacs-agent-board--objective row)))
                (propertize (romacs-agent-board-card--lines aim width 3) 'face 'romacs-ui-card-note)))
         (before (delq nil (list aim (romacs-agent-board-card--ask row width) (romacs-agent-board-card--call row width))))
         (after (delq nil (list (romacs-agent-board-card--waits row width) (romacs-agent-board-card--result row width))))
         (taken (cl-loop for part in (append before after) sum (+ 2 (cl-count ?\n part))))
         (workers (romacs-agent-board-card--workers row width (max 4 (- room taken 4)))))
    (concat (romacs-agent-board-card--head row width) "\n"
            (string-join (append before (and workers (list workers)) after) "\n\n"))))

;;; Where it goes

(defun romacs-agent-board-card--place (root drawer padding)
  "Where a card goes beside DRAWER on ROOT, as (LEFT TOP COLUMNS LINES).
ROOT is (WIDTH BOTTOM CHAR-WIDTH CHAR-HEIGHT), DRAWER (SIDE LEFT TOP
RIGHT), PADDING what the card has between its edge and text, all in
pixels.  Nil when no card worth showing fits."
  (pcase-let* ((`(,width ,bottom ,cw ,ch) root) (`(,side ,left ,top ,right) drawer)
               (pads (* 2 padding))
               ;; It lies over the drawer's edge: one line parts the two, and
               ;; no sliver of the text behind shows between them.
               (gap -8)
               (room (- (if (eq side 'right) left (- width right)) gap romacs-layer-margin pads))
               (columns (min (cdr romacs-agent-board-card--columns) (/ room cw)))
               (lines (/ (- bottom top pads) ch)))
    (when (and (>= columns (car romacs-agent-board-card--columns)) (>= lines romacs-agent-board-card--least-lines))
      (list (if (eq side 'right) (- left gap pads (* columns cw)) (+ right gap)) top columns lines))))

(defun romacs-agent-board-card--drawer ()
  "The frame of the board's drawer, nil when it does not show as one."
  (when (romacs-popup-drawer-p romacs-agent-board--name)
    (plist-get (romacs-floater-info romacs-agent-board--name) :frame)))

(defun romacs-agent-board-card--room (frame)
  "The place beside the board's drawer FRAME (`romacs-agent-board-card--place')."
  (let* ((root (frame-parent frame)) (at (frame-position frame)))
    (romacs-agent-board-card--place
     (list (frame-native-width root) (romacs-chrome-bottom root) (frame-char-width root) (frame-char-height root))
     (list (car (frame-parameter frame 'romacs-popup-drawer)) (car at) (cdr at) (+ (car at) (frame-native-width frame)))
     (romacs-popup-padding 'card))))

;;; Showing it

(defvar romacs-agent-board-card--timer nil "What opens the card, then asks it again while it shows.")
(defvar romacs-agent-board-card--made nil
  "The text last made of a thread at rest, as ((SUMMARY KEY PROJECT PLACE) . TEXT).")

(defun romacs-agent-board-card--at (seconds &optional repeat)
  "Update the card in SECONDS, and each REPEAT after, instead of when it was to."
  (when romacs-agent-board-card--timer (cancel-timer romacs-agent-board-card--timer))
  (setq romacs-agent-board-card--timer
        (and seconds (run-at-time seconds repeat #'romacs-agent-board-card--update))))

(defun romacs-agent-board-card--shown-p ()
  "Whether the card shows, over whichever frame is selected."
  (plist-get (romacs-floater-info romacs-agent-board-card--buffer) :visible))

(defun romacs-agent-board-card--beside-drawer-p ()
  "Whether the card shows over the frame that the board's drawer is on."
  (when-let* (((romacs-agent-board-card--shown-p)) (drawer (romacs-agent-board-card--drawer)))
    (eq (frame-parent (plist-get (romacs-floater-info romacs-agent-board-card--buffer) :frame)) (frame-parent drawer))))

(defun romacs-agent-board-card-hide ()
  "Hide the card and forget what would open it."
  (romacs-agent-board-card--at nil)
  (when (romacs-agent-board-card--shown-p) (romacs-floater-hide romacs-agent-board-card--buffer)))

(defun romacs-agent-board-card--row ()
  "The thread at point in the board's drawer, as it is now, or nil when
the card has none to show or something else floats over the board."
  (when-let* ((frame (and romacs-agent-board-card (zerop (minibuffer-depth)) (not (romacs-popup--panel-shown-p))
                          (romacs-agent-board-card--drawer)))
              (window (frame-root-window frame)))
    (with-current-buffer (window-buffer window)
      (when-let* ((row (save-excursion (goto-char (window-point window)) (romacs-list-row)))
                  ((eq (plist-get row :kind) 'thread))
                  ((not (assq window romacs-agent-board--lost))))
        (romacs-agent-board--fresh row)))))

(defun romacs-agent-board-card--draw (text place)
  "Show TEXT at PLACE, touching nothing that is as it was."
  (pcase-let ((`(,left ,top ,columns ,lines) place) (buffer (get-buffer-create romacs-agent-board-card--buffer)))
    (with-current-buffer buffer
      (unless (and (equal-including-properties (buffer-string) text) (romacs-agent-board-card--beside-drawer-p)
                   (equal place (get 'romacs-agent-board-card--draw 'place)))
        (setq-local cursor-type nil mode-line-format nil truncate-lines t)
        (let ((inhibit-read-only t)) (erase-buffer) (insert text) (goto-char (point-min)))
        (put 'romacs-agent-board-card--draw 'place place)
        (romacs-popup-show 'card buffer :anchor (cons left top) :columns columns
                           :lines (min lines (max romacs-agent-board-card--rest-lines
                                                  (cdr (romacs-layer-text-size buffer columns lines)))))))))

(defun romacs-agent-board-card--page (row place)
  "The text of ROW's card at PLACE, clear of its edges.
That of a thread at rest is kept while its summary and its project's name are the same: why one
failed may have to be read from its files."
  (let ((of (and (not (romacs-agent-board-active-p row)) (list (plist-get row :summary) (plist-get row :key) (plist-get row :project) place))))
    (if (and of (eq (car of) (caar romacs-agent-board-card--made)) (equal (cdr of) (cdar romacs-agent-board-card--made)))
        (cdr romacs-agent-board-card--made)
      (let ((text (replace-regexp-in-string
                   "^" (make-string romacs-agent-board-card--inset ?\s)
                   (romacs-agent-board-card-text row (- (nth 2 place) romacs-agent-board-card--inset 1) (nth 3 place)) t t)))
        (setq romacs-agent-board-card--made (and of (cons of text)))
        text))))

(defun romacs-agent-board-card--refresh ()
  "Show the card of the thread at point now, or hide it when it has none."
  (let* ((row (romacs-agent-board-card--row))
         (place (and row (romacs-agent-board-card--room (romacs-agent-board-card--drawer)))))
    (if (not place) (romacs-agent-board-card-hide)
      (romacs-agent-board-card--draw
       (with-current-buffer romacs-agent-board--name (romacs-agent-board-card--page row place)) place)
      ;; Repeating, as the list's ticker: one set anew each time never lets
      ;; `romacs_wait_idle' see the session at rest.
      (unless (and romacs-agent-board-card--timer (eql (timer--repeat-delay romacs-agent-board-card--timer) 1))
        (romacs-agent-board-card--at 1 1)))))

(defun romacs-agent-board-card--update ()
  "Refresh the card; one that cannot be drawn goes, and says why once."
  (condition-case err (romacs-agent-board-card--refresh)
    (error (romacs-agent-board-card-hide)
           (message "The board's card: %s" (error-message-string err)))))

(defun romacs-agent-board-card-follow ()
  "Follow the board's point once this command is over: at once while the
card shows, else when point has rested."
  (cond ((not (and romacs-agent-board-card (romacs-agent-board-card--drawer))) (romacs-agent-board-card-hide))
        ((romacs-agent-board-card--shown-p) (romacs-agent-board-card--at 0))
        (t (romacs-agent-board-card--at romacs-agent-board-card-delay))))

(defun romacs-agent-board-card--floater-gone (_frame buffer)
  "Hide the card with BUFFER when that is the board."
  (when (equal (buffer-name buffer) romacs-agent-board--name) (romacs-agent-board-card-hide)))

(add-hook 'romacs-floater-hide-functions #'romacs-agent-board-card--floater-gone)
(add-hook 'minibuffer-setup-hook #'romacs-agent-board-card-hide)

(provide 'romacs-agent-board-card)
;;; romacs-agent-board-card.el ends here
