;;; romacs-agent-board-row.el --- A board row's cells and lines  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A thread or transcript drawn as a two-line card: its state's mark, title
;; and time, then its project, what it does, its model and context.  A rail
;; in the project's hue runs down both lines.  Only a thread that waits for
;; the user or failed stands on a box, and the one at point: the rest is
;; plain text, so what needs you is what stands out.
;; Rows are made in romacs-agent-board-view.el.

;;; Code:
(require 'cl-lib)
(require 'subr-x)
(require 'romacs-agent-summary)
(require 'romacs-agent-rows)
(require 'romacs-agent-workers)
(require 'romacs-agent-board-project)
(require 'romacs-agent-glyphs)
(require 'romacs-agent-ui-marks)
(require 'romacs-list)
(require 'romacs-popup)
(require 'romacs-truncate)
(require 'romacs-ui)
(require 'romacs-ui-card)

;;; Faces

(defface romacs-agent-unread '((t :weight bold))
  "A session whose last turn ended since its chat was shown.")

(defface romacs-agent-board-project '((t :inherit romacs-popup-also))
  "The project in a board item's subtitle, its own hue over this face."
  :group 'romacs-agent)

(defface romacs-agent-board-meta '((t :inherit romacs-ui-card-note))
  "Secondary metadata (time, model, context) of a board item, legible on its
box."
  :group 'romacs-agent)

(defface romacs-agent-board-settled '((t :inherit romacs-ui-card-note))
  "A settled or idle thread's title, quieter than active items yet legible."
  :group 'romacs-agent)

(defface romacs-agent-board-row '((t :inherit romacs-ui-surface-selected))
  "The box of the board's item at point, when no state fills it."
  :group 'romacs-agent)

(defconst romacs-agent-board--context-threshold 60
  "Minimum context fill percentage shown in a board item's subtitle.")

(defun romacs-agent-board--age (time now)
  "Return the age of TIME at NOW as a compact label."
  (if (not (numberp time)) ""
    (let ((seconds (max 0 (- now time))))
      (cond ((< seconds 60) "now")
            ((< seconds 3600) (format "%dm" (/ seconds 60)))
            ((< seconds 86400) (format "%dh" (/ seconds 3600)))
            (t (format "%dd" (/ seconds 86400)))))))

;;; Cells and subtitles

(defun romacs-agent-board-state (row)
  "ROW's state: its 1-cell HUD mark when glyphs are on, else its word.
A worker that waits for the user makes it ROW's."
  (when-let* ((key (if (plist-get row :worker-asks) 'approval (plist-get row :key))))
    (let* ((state (romacs-agent-ui--state-of key (romacs-agent-summary-watch-unit (plist-get row :summary))))
           (word (nth 2 state)))
      (if romacs-agent-glyphs
          (let ((mark (if (eq key 'settled)
                          (propertize (romacs-agent-glyph 'board-settled) 'face 'romacs-agent-dim)
                        (romacs-agent-ui--mark (romacs-agent-ui--chip-kind key)))))
            (if word (propertize mark 'help-echo word) mark))
        (romacs-agent-ui--label state)))))

(defun romacs-agent-board-state-width ()
  "The state column's width: 1 cell with monochrome glyphs, else up to 9."
  (if romacs-agent-glyphs
      1
    (min 9 (apply #'max 1 (mapcar (lambda (state) (string-width (or (romacs-agent-ui--label state) "")))
                                  romacs-agent-ui--states)))))

(defun romacs-agent-board-title (row)
  "ROW's title: bold unread, crisp active, softer when idle or settled."
  (let* ((summary (plist-get row :summary))
         (key (plist-get row :key))
         (text (or (romacs-agent-summary-title summary) "")))
    (propertize text
                'help-echo text
                'face (cond ((eq key 'settled) 'romacs-agent-board-settled)
                            ((romacs-agent--unseen-p (romacs-agent-summary-seen-seq summary)
                                                     (romacs-agent-summary-done-seq summary))
                             'romacs-agent-unread)
                            ((memq key '(idle ended detached)) 'romacs-agent-board-settled)
                            (t 'default)))))

(defun romacs-agent-board--status-word (row)
  "Short semantic status cue for ROW when glyph mode hides the state word."
  (when romacs-agent-glyphs
    (pcase (plist-get row :key)
      ('approval (propertize "approval" 'face 'romacs-agent-approval))
      ('question (propertize "question" 'face 'romacs-agent-approval))
      ('failed (propertize "failed" 'face 'romacs-agent-failed))
      ('watching (let* ((unit (romacs-agent-summary-watch-unit (plist-get row :summary)))
                        (label (and unit (nth 2 (romacs-agent-ui--state-of 'watching unit)))))
                   (propertize (or label "watching") 'face 'romacs-agent-running)))
      ('working (propertize "working" 'face 'romacs-agent-running)))))

(defun romacs-agent-board-doing (row)
  "ROW's worker rollup, active tool, or concise status cue."
  (let ((children (plist-get row :children)))
    (or (and (plist-get row :worker-asks)
             (propertize "Worker needs you" 'face 'romacs-agent-approval))
        (and children
             (if romacs-agent-glyphs
                 (romacs-agent-ui--kind-counts children)
               (romacs-agent-ui--rollup children)))
        (and (eq (plist-get row :key) 'working)
             (when-let* ((tool (romacs-agent-summary-active-tool (plist-get row :summary))))
               (propertize (romacs-agent-rows-name tool) 'face 'romacs-agent-running)))
        (and children romacs-agent-glyphs
             (let ((n (length children)))
               (propertize (format "%s %d" (romacs-agent-glyph 'delegate) n)
                           'face 'romacs-agent-board-meta
                           'help-echo (format "%d delegated thread%s" n (if (= n 1) "" "s")))))
        (romacs-agent-board--status-word row))))

(defun romacs-agent-board-context (row)
  "How full ROW's context is when it meets the display threshold.
Returns nil below `romacs-agent-board--context-threshold' percent."
  (when-let* ((summary (plist-get row :summary))
              (pct (romacs-agent-context-share (romacs-agent-summary-context-used summary)
                                               (romacs-agent-summary-context-window summary)))
              ((>= pct romacs-agent-board--context-threshold)))
    (propertize (format "%d%%" pct)
                'face (if (>= pct 85) 'romacs-ui-warning 'romacs-agent-board-meta))))

(defun romacs-agent-board-instance (row)
  "ROW's harness and model; its account on hover."
  (let* ((summary (plist-get row :summary))
         (harness (romacs-agent-summary-harness summary))
         (model (or (romacs-agent-summary-model summary)
                    (romacs-agent-summary-selected-model summary)))
         (short (romacs-agent-ui--instance nil harness model nil))
         (icon (and romacs-agent-glyphs (fboundp 'romacs-agent-ui--harness-icon)
                    (romacs-agent-ui--harness-icon harness)))
         (text (if icon
                   (concat icon (if (string-empty-p short) "" (concat " " short)))
                 (romacs-agent-ui--instance (and harness (symbol-name harness)) harness model nil))))
    (propertize text 'face 'romacs-agent-board-meta
                'help-echo (format "account %s" (romacs-agent-summary-provider summary)))))

(defun romacs-agent-board--span (seconds)
  "SECONDS, compactly."
  (cond ((< seconds 60) (format "%ds" seconds))
        ((< seconds 3600) (format "%dm" (/ seconds 60)))
        (t (format "%dh" (/ seconds 3600)))))

(defun romacs-agent-board-time (row)
  "How long ROW's turn has run, else how long ago it last did something."
  (let* ((summary (plist-get row :summary)) (start (romacs-agent-summary-turn-start summary)))
    (propertize (if (and (eq (plist-get row :key) 'working) (numberp start))
                    (romacs-agent-board--span (max 0 (floor (- (float-time) start))))
                  (or (plist-get row :age)
                      (romacs-agent-board--age (romacs-agent-summary-last-time summary) (float-time))))
                'face 'romacs-agent-board-meta)))

(defun romacs-agent-board--right-cell (text width)
  "Right-align TEXT inside WIDTH columns."
  (let* ((text (or text ""))
         (cut (if (<= (string-width text) width) text (romacs-truncate text width)))
         (pad (max 0 (- width (string-width cut)))))
    (concat (make-string pad ?\s) cut)))

(defun romacs-agent-board--time-cell (row)
  "Right-aligned 4-column time cell for ROW."
  (romacs-agent-board--right-cell (romacs-agent-board-time row) 4))

(defun romacs-agent-board--project-face (row)
  "The face of ROW's project: its hue, quiet at rest, over the common face."
  (if-let* ((hue (plist-get row :hue)))
      (list (if (romacs-agent-board--at-rest-p row) (romacs-ui-hue-quiet hue) hue)
            'romacs-agent-board-project)
    'romacs-agent-board-project))

(defun romacs-agent-board-project (row)
  "ROW's project in its hue, its directory on hover."
  (when-let* ((name (plist-get row :project)))
    (propertize name 'face (romacs-agent-board--project-face row) 'help-echo (plist-get row :cwd))))

(defun romacs-agent-board--subtitle (row parts)
  "Show ROW's project unless shown alone, then the non-nil PARTS."
  (string-join (delq nil (cons (unless (plist-get row :alone) (romacs-agent-board-project row)) parts))
               (propertize " · " 'face 'romacs-agent-board-meta)))

(defun romacs-agent-board--subtitle-text (row)
  "Second-line subtitle for thread ROW: project, activity/rollup, model, context."
  (let ((instance (romacs-agent-board-instance row)))
    (romacs-agent-board--subtitle row (list (romacs-agent-board-doing row)
                                            (and (not (string-empty-p instance)) instance)
                                            (romacs-agent-board-context row)))))

;;; Lines (2-line todo cards)

(defun romacs-agent-board--align-pad (text col &optional align-col)
  "Pad TEXT to width COL, snapping visually to ALIGN-COL (default COL)."
  (let ((n (max 1 (- col (string-width text)))))
    (concat text (propertize (make-string n ?\s) 'display `(space :align-to ,(or align-col col))))))

(defun romacs-agent-board--rail-column ()
  "Where a card's rail stands: past its margin, its state and a space (a
mark is wide in some fonts)."
  (+ 2 (romacs-agent-board-state-width)))

(defun romacs-agent-board--text-column ()
  "Where a card's title and subtitle start: past its rail."
  (1+ (romacs-agent-board--rail-column)))

(defun romacs-agent-board--margin (state)
  "The space before STATE.  Marks are drawn two columns wide: a narrower
one stands in the middle of them, under the others."
  (let ((spare (if (and (display-graphic-p) (= (string-width state) 1))
                   (- (* 2 (frame-char-width)) (string-pixel-width state))
                 0)))
    (if (< spare 4) " "
      (propertize " " 'display `(space :width (,(+ (frame-char-width) (/ spare 2))))))))

(defun romacs-agent-board--lead (state)
  "STATE past a margin, up to the text column."
  (let* ((text (romacs-agent-board--text-column))
         (width (- text 2))
         ;; A mark two columns wide takes the space after it.
         (cell (if (> (string-width state) width) (romacs-truncate state (1- width)) state)))
    (concat (romacs-agent-board--margin cell) (romacs-agent-board--align-pad cell (1- text) text))))

;;; Boxes

(defun romacs-agent-board--tone (row)
  "The tone of ROW's box: `warning' when it or a worker of its waits for
the user, `error' when it failed or never started, else nil."
  (cond ((or (plist-get row :worker-asks) (memq (plist-get row :key) '(approval question))) 'warning)
        ((memq (plist-get row :key) '(failed unstarted)) 'error)))

(defun romacs-agent-board--on-box (row face &optional edge)
  "The `romacs-block' of ROW: a box in FACE, none when nil, with an outline
when EDGE, and on it the rail in its project's hue.  The box stands a
little lower than its lines, which puts their words in its middle, and
clear of the next row's."
  (let* ((id (plist-get row :id))
         (rail `(romacs-block :id ,id :rail ,(romacs-agent-board--project-face row)
                              :radius 1 :left ,(romacs-agent-board--rail-column) :bleed (0 -7 . -5))))
    (if face (list `(romacs-block :id ,id :face ,face :edge ,edge :radius 8 :bleed (0 -2 . 0)) rail)
      rail)))

(defun romacs-agent-board--surface (row)
  "The surface ROW stands on away from point: its tone's, if it has one."
  (when-let* ((tone (romacs-agent-board--tone row)))
    (romacs-ui-surface-face tone)))

(defun romacs-agent-board--selected-box (row)
  "The `romacs-block' of ROW at point: the fill still says its state, the
outline that point is here."
  (let ((tone (romacs-agent-board--tone row)))
    (romacs-agent-board--on-box row (if tone (romacs-ui-selected-face tone) 'romacs-agent-board-row) t)))

(defun romacs-agent-board--card (row width state title time subtitle)
  "ROW's two lines, WIDTH wide: STATE, TITLE and TIME over SUBTITLE.
TIME and SUBTITLE are cut to fit already."
  (let ((title (romacs-truncate title (max 8 (- width (romacs-agent-board--text-column) 6)))))
    (romacs-ui-on-block
     (concat (romacs-agent-board--align-right
              (concat (romacs-agent-board--lead state) (propertize title 'romacs-agent-board-title t))
              time width)
             "\n" (romacs-agent-board--lead "") subtitle)
     (romacs-agent-board--on-box row (romacs-agent-board--surface row)))))

(defun romacs-agent-board--subtitle-width (width)
  "The columns a subtitle has in a card WIDTH wide."
  (max 8 (- width (romacs-agent-board--text-column) 1)))

(defun romacs-agent-board--align-right (left right width)
  "Place RIGHT after LEFT, one column short of WIDTH's right edge.
Glyphs of RIGHT may be wider than their columns: those are measured."
  (let* ((target (1+ (string-width right)))
         (gap (max 1 (- width (string-width left) target)))
         (taken (if (and (display-graphic-p) (string-match-p "[^[:ascii:]]" right))
                    (list (+ (string-pixel-width right) (frame-char-width)))
                  target)))
    (concat left
            (propertize (make-string gap ?\s) 'display `(space :align-to (- right ,taken)))
            right)))

(defun romacs-agent-board--live-cell (fn row width live)
  "Format FN on ROW to WIDTH, marking it live when LIVE is non-nil."
  (let ((cell (romacs-list-cell (funcall fn row) width)))
    (if live (propertize cell 'romacs-list-live (list fn width)) cell)))

(defun romacs-agent-board--thread-line (row width)
  "Thread ROW as a card WIDTH columns wide."
  (let ((live (eq (plist-get row :key) 'working))
        (room (romacs-agent-board--subtitle-width width)))
    (romacs-agent-board--card
     row width (or (romacs-agent-board-state row) "") (romacs-agent-board-title row)
     (romacs-agent-board--live-cell #'romacs-agent-board--time-cell row 4 live)
     (if live (romacs-agent-board--live-cell #'romacs-agent-board--subtitle-text row room t)
       (romacs-truncate (romacs-agent-board--subtitle-text row) room)))))

(defun romacs-agent-board--history-line (row width)
  "Transcript ROW as a card WIDTH columns wide."
  (let* ((item (plist-get row :item))
         (title (or (plist-get item :title) "")))
    (romacs-agent-board--card
     row width (propertize (romacs-agent-glyph 'board-history) 'face 'romacs-agent-dim)
     (propertize title 'face 'romacs-agent-board-settled 'help-echo title)
     (romacs-agent-board--right-cell (propertize (plist-get row :age) 'face 'romacs-agent-board-meta) 4)
     (romacs-truncate
      (romacs-agent-board--subtitle
       row (list (when-let* ((h (plist-get item :harness))) (propertize (format "%s" h) 'face 'romacs-agent-board-meta))))
      (romacs-agent-board--subtitle-width width)))))

(provide 'romacs-agent-board-row)
;;; romacs-agent-board-row.el ends here
