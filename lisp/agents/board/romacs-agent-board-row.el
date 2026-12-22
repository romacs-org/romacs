;;; romacs-agent-board-row.el --- A board row's cells and lines  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A thread or transcript drawn as a two-line card: its state's mark, title
;; and time, then its project, what it does, its model and context.  A rail
;; in the project's hue runs down both lines.
;; Rows are made in romacs-agent-board-view.el.

;;; Code:
(require 'cl-lib)
(require 'subr-x)
(require 'romacs-agent-summary)
(require 'romacs-agent-rows)
(require 'romacs-agent-glyphs)
(require 'romacs-agent-ui-marks)
(require 'romacs-list)
(require 'romacs-popup)
(require 'romacs-truncate)
(require 'romacs-ui)

;;; Faces

(defface romacs-agent-unread '((t :weight bold))
  "A session whose last turn ended since its chat was shown.")

(defface romacs-agent-board-project '((t :inherit romacs-popup-also :weight bold))
  "The project in a board item's subtitle, its own hue over this face."
  :group 'romacs-agent)

(defface romacs-agent-board-meta '((t :inherit romacs-agent-dim))
  "Secondary metadata (model, context) in a board item's subtitle."
  :group 'romacs-agent)

(defface romacs-agent-board-settled '((t :inherit romacs-popup-also))
  "A settled or idle thread's title, quieter than active items yet legible."
  :group 'romacs-agent)

(defconst romacs-agent-board--text-column 3
  "Where a card's title and subtitle start: past its mark, a space (the
mark is wide in some fonts) and its project's rail.")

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
  "ROW's state: its 1-cell HUD mark when glyphs are on, else its word."
  (when-let* ((key (plist-get row :key)))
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
      ('failed (propertize "failed" 'face 'romacs-agent-error))
      ('watching (let* ((unit (romacs-agent-summary-watch-unit (plist-get row :summary)))
                        (label (and unit (nth 2 (romacs-agent-ui--state-of 'watching unit)))))
                   (propertize (or label "watching") 'face 'romacs-agent-running)))
      ('working (propertize "working" 'face 'romacs-agent-running)))))

(defun romacs-agent-board-doing (row)
  "ROW's worker rollup, active tool, or concise status cue."
  (let ((children (plist-get row :children)))
    (or (and children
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
              (used (romacs-agent-summary-context-used summary))
              (window (romacs-agent-summary-context-window summary))
              ((and (numberp used) (numberp window) (> window 0)))
              (pct (round (* 100.0 (/ used (float window)))))
              ((>= pct romacs-agent-board--context-threshold)))
    (propertize (format "%d%%" pct)
                'face (if (>= pct 85) 'warning 'romacs-agent-board-meta))))

(defun romacs-agent-board-instance (row)
  "ROW's harness and model; its account on hover."
  (let* ((summary (plist-get row :summary))
         (harness (romacs-agent-summary-harness summary))
         (model (or (romacs-agent-summary-model summary)
                    (romacs-agent-summary-selected-model summary)))
         (short (if (and model harness) (string-remove-prefix (concat (symbol-name harness) "-") model) model))
         (icon (and romacs-agent-glyphs (fboundp 'romacs-agent-ui--harness-icon)
                    (romacs-agent-ui--harness-icon harness)))
         (text (if icon
                   (concat icon (if (and short (not (string-empty-p short))) (concat " " short) ""))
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
                'face 'romacs-popup-also)))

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
  "The face of ROW's project: its hue, when it has one, over the common face."
  (if-let* ((hue (plist-get row :hue))) (list hue 'romacs-agent-board-project) 'romacs-agent-board-project))

(defun romacs-agent-board-project (row)
  "ROW's project in its hue, its directory on hover."
  (when-let* ((name (plist-get row :project)))
    (propertize name 'face (romacs-agent-board--project-face row) 'help-echo (plist-get row :cwd))))

(defun romacs-agent-board--subtitle (row parts)
  "ROW's second line: its project, then PARTS, nil ones left out."
  (string-join (delq nil (cons (romacs-agent-board-project row) parts))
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

(defun romacs-agent-board--lead (mark row gutter)
  "MARK, then ROW's rail in its project's hue, up to the text column.
GUTTER columns come before the line."
  (let ((column (1- romacs-agent-board--text-column)))
    (concat (romacs-agent-board--align-pad mark column (+ gutter column))
            (romacs-ui-rail (romacs-agent-board--project-face row)))))

(defun romacs-agent-board--align-right (left right width &optional right-margin)
  "Place RIGHT flush against WIDTH's right edge (less RIGHT-MARGIN) after LEFT."
  (let* ((margin (or right-margin 1))
         (rw (string-width right))
         (extra (ceiling (* 0.65 (cl-count-if (lambda (c) (>= c #x2500)) right))))
         (target (+ rw extra margin))
         (gap (max 1 (- width (string-width left) target))))
    (concat left
            (propertize (make-string gap ?\s) 'display `(space :align-to (- right ,target)))
            right)))

(defun romacs-agent-board--state-cell (row width)
  "State mark for ROW padded to WIDTH columns."
  (romacs-list-cell (romacs-agent-board-state row) width))

(defun romacs-agent-board--live-cell (fn row width live)
  "Format FN on ROW to WIDTH, marking it live when LIVE is non-nil."
  (let ((cell (romacs-list-cell (funcall fn row) width)))
    (if live (propertize cell 'romacs-list-live (list fn width)) cell)))

(defun romacs-agent-board--thread-glyph-line (row width)
  "Thread ROW with 1-cell HUD mark, crisp title, and subtitle, WIDTH cols wide."
  (let* ((gutter (if romacs-list-selection-bar 1 0))
         (live (eq (plist-get row :key) 'working))
         (title-col romacs-agent-board--text-column)
         (time-w 4)
         (head (romacs-agent-board--lead (or (romacs-agent-board-state row) "") row gutter))
         (title (romacs-truncate (romacs-agent-board-title row) (max 8 (- width title-col time-w 2))))
         (time (romacs-agent-board--live-cell #'romacs-agent-board--time-cell row time-w live))
         (line1 (romacs-agent-board--align-right (concat head title) time width 1))
         (lead2 (romacs-agent-board--lead "" row gutter))
         (sub-w (max 8 (- width title-col 2)))
         (sub (if live
                  (romacs-agent-board--live-cell #'romacs-agent-board--subtitle-text row sub-w t)
                (romacs-truncate (romacs-agent-board--subtitle-text row) sub-w))))
    (concat line1 "\n" lead2 sub)))

(defun romacs-agent-board--thread-plain-line (row width)
  "Thread ROW rendered as plain text when `romacs-agent-glyphs' is nil."
  (let* ((lead (if romacs-list-selection-bar "" " "))
         (state-w (romacs-agent-board-state-width))
         (head (concat lead (romacs-agent-board--state-cell row state-w) " "))
         (live (eq (plist-get row :key) 'working))
         (time-w 4)
         (title-w (max 8 (- width (string-width head) 1 time-w)))
         (time (romacs-agent-board--live-cell #'romacs-agent-board--time-cell row time-w live))
         (line1 (concat head (romacs-list-cell (romacs-agent-board-title row) title-w) " " time))
         (sub-lead (concat lead "  "))
         (sub-w (max 8 (- width (string-width sub-lead))))
         (sub (romacs-agent-board--live-cell #'romacs-agent-board--subtitle-text row sub-w live)))
    (concat (if (<= (string-width line1) width) line1 (romacs-truncate line1 width))
            "\n" sub-lead sub)))

(defun romacs-agent-board--thread-line (row width)
  "Thread ROW rendered as two lines WIDTH columns wide."
  (if romacs-agent-glyphs
      (romacs-agent-board--thread-glyph-line row width)
    (romacs-agent-board--thread-plain-line row width)))

(defun romacs-agent-board--history-line (row width)
  "Transcript ROW rendered as two lines WIDTH columns wide."
  (let* ((gutter (if romacs-list-selection-bar 1 0))
         (item (plist-get row :item))
         (glyph (propertize (romacs-agent-glyph 'board-history) 'face 'romacs-agent-dim))
         (title-col (if romacs-agent-glyphs romacs-agent-board--text-column (+ (if romacs-list-selection-bar 0 1) (romacs-agent-board-state-width) 1)))
         (head (if romacs-agent-glyphs
                   (romacs-agent-board--lead glyph row gutter)
                 (concat (if romacs-list-selection-bar "" " ")
                         (romacs-list-cell glyph (romacs-agent-board-state-width)) " ")))
         (raw-title (or (plist-get item :title) ""))
         (title (propertize (romacs-truncate raw-title (max 8 (- width title-col 6)))
                            'face 'romacs-agent-board-settled 'help-echo raw-title))
         (age (romacs-agent-board--right-cell
               (propertize (plist-get row :age) 'face 'romacs-popup-also) 4))
         (line1 (romacs-agent-board--align-right (concat head title) age width 1))
         (sub-lead (if romacs-agent-glyphs
                       (romacs-agent-board--lead "" row gutter)
                     (concat (if romacs-list-selection-bar "" " ") "  ")))
         (harness (when-let* ((h (plist-get item :harness))) (propertize (format "%s" h) 'face 'romacs-agent-board-meta)))
         (sub (romacs-agent-board--subtitle row (list harness))))
    (concat line1 "\n" sub-lead (romacs-truncate sub (max 8 (- width (string-width sub-lead) 2))))))

(provide 'romacs-agent-board-row)
;;; romacs-agent-board-row.el ends here
