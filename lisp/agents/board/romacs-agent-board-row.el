;;; romacs-agent-board-row.el --- The board's lines  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A thread is one line: its state's mark, its title, and small at the
;; right what it does and since when.  A second, small line says what a
;; thread at work is after, when it said so.  Threads that need the user
;; stand on cards, the only fill there is, with a second line that names
;; the project and what is asked.  Titles are in the text's own weight
;; and dim at rest: headings alone are bold.
;; The rows are made in romacs-agent-board-view.el and put under headings
;; in romacs-agent-board-project.el.

;;; Code:
(require 'cl-lib)
(require 'subr-x)
(require 'romacs-agent-summary)
(require 'romacs-agent-rows)
(require 'romacs-agent-workers)
(require 'romacs-agent-board-order)
(require 'romacs-agent-board-project)
(require 'romacs-agent-glyphs)
(require 'romacs-agent-ui-marks)
(require 'romacs-list)
(require 'romacs-popup)
(require 'romacs-truncate)
(require 'romacs-ui)
(require 'romacs-ui-card)
(defvar romacs-agent-board--settled)

;;; Faces

(defface romacs-agent-board-small '((t :height 0.85))
  "The size of what stands beside a title on the board, or under it."
  :group 'romacs-agent)

(defface romacs-agent-board-meta '((t :inherit (romacs-agent-board-small romacs-ui-card-note)))
  "What a thread on the board does, since when, and what it is after."
  :group 'romacs-agent)

(defface romacs-agent-board-heading '((t :weight bold))
  "A project's heading on the board."
  :group 'romacs-agent)

(defface romacs-agent-board-settled '((t :inherit romacs-ui-card-note))
  "A settled or idle thread's title, quieter than active items yet legible."
  :group 'romacs-agent)

(defface romacs-agent-board-row '((t :inherit romacs-ui-surface-selected))
  "The box of the board's item at point, when no state fills it."
  :group 'romacs-agent)

(defconst romacs-agent-board--context-threshold 60
  "Minimum context fill percentage the board says of the thread at point.")

(defconst romacs-agent-board--text-column 4
  "Where a title starts, past its mark.")

(defun romacs-agent-board--age (time now)
  "Return the age of TIME at NOW as a compact label."
  (if (not (numberp time)) ""
    (let ((seconds (max 0 (- now time))))
      (cond ((< seconds 60) "now")
            ((< seconds 3600) (format "%dm" (/ seconds 60)))
            ((< seconds 86400) (format "%dh" (/ seconds 3600)))
            (t (format "%dd" (/ seconds 86400)))))))

;;; Small text beside large

(defvar romacs-agent-board--small-width nil
  "Pixels a column of small text takes, or nil to measure it anew.")

(defun romacs-agent-board--small-width ()
  "Pixels a column of `romacs-agent-board-small' takes."
  (or romacs-agent-board--small-width
      (setq romacs-agent-board--small-width
            (/ (string-pixel-width (propertize (make-string 20 ?0) 'face 'romacs-agent-board-small)) 20.0))))

(defun romacs-agent-board--small (text &optional face)
  "TEXT small, in FACE's colour, by default the text's own."
  (propertize text 'face (if face (list face 'romacs-agent-board-small) 'romacs-agent-board-small)))

(defun romacs-agent-board--columns (small)
  "The columns of the board's text that SMALL columns of small text take."
  (if (display-graphic-p) (ceiling (* small (romacs-agent-board--small-width)) (frame-char-width)) small))

(defun romacs-agent-board--small-room (columns)
  "The columns of small text that fit in COLUMNS of the board's text."
  (if (display-graphic-p) (floor (* columns (frame-char-width)) (romacs-agent-board--small-width)) columns))

(defun romacs-agent-board--align-right (left right width &optional small)
  "Place RIGHT after LEFT, one column short of WIDTH's right edge.
SMALL: RIGHT is all small text."
  (let* ((columns (string-width right))
         (taken (cond ((not (display-graphic-p)) (1+ columns))
                      (small (list (+ (ceiling (* columns (romacs-agent-board--small-width))) (frame-char-width))))
                      ;; Its glyphs may be wider than their columns.
                      ((string-match-p "[^[:ascii:]]" right) (list (+ (string-pixel-width right) (frame-char-width))))
                      (t (1+ columns))))
         (gap (max 1 (- width (string-width left) columns 1))))
    (concat left (propertize (make-string gap ?\s) 'display `(space :align-to (- right ,taken))) right)))

(defun romacs-agent-board--right-cell (text width)
  "Right-align small TEXT inside WIDTH columns."
  (let ((cut (if (<= (string-width text) width) text (romacs-truncate text width))))
    (concat (propertize (make-string (max 0 (- width (string-width cut))) ?\s) 'face 'romacs-agent-board-small) cut)))

;;; What a thread's line says

(defun romacs-agent-board-state (row)
  "ROW's mark, its word on hover: its state's (`romacs-agent-ui--marks'), but
a dot while it works or is held up.  A worker that waits for the user
makes it ROW's.  Empty when words stand for marks."
  (let* ((key (romacs-agent-board--row-priority row)) (kind (romacs-agent-ui--chip-kind key)))
    (cond ((not romacs-agent-glyphs) "")
          ((eq (plist-get row :kind) 'history) (propertize (romacs-agent-glyph 'board-history) 'face 'romacs-agent-dim))
          ((not (memq kind '(working limited))) (romacs-agent-ui--mark kind))
          (t (propertize (romacs-agent-glyph 'board-mark)
                         'face (nth 2 (assq kind romacs-agent-ui--marks))
                         'help-echo (nth 2 (romacs-agent-ui--state-of key)))))))

(defun romacs-agent-board-title (row)
  "ROW's title: in the text's own colour, dim at rest."
  (let ((text (or (if-let* ((summary (plist-get row :summary))) (romacs-agent-summary-title summary)
                    (plist-get (plist-get row :item) :title))
                  "")))
    (propertize text 'help-echo text
                'face (if (memq (plist-get row :key) '(nil settled idle ended detached))
                          'romacs-agent-board-settled 'default))))

(defun romacs-agent-board--workers (row)
  "How many of ROW's workers still go on, in words, or nil."
  (let ((live (cl-count-if (lambda (key) (memq key romacs-agent-ui--live-keys)) (plist-get row :children))))
    (when (> live 0) (format "%d worker%s" live (if (= live 1) "" "s")))))

(defun romacs-agent-board-doing (row)
  "What goes on in ROW, in a word or two: its workers, its tool, what it
waits on; nil at rest.  Without marks, its state's word stands for them."
  (let* ((key (plist-get row :key)) (summary (plist-get row :summary))
         (state (romacs-agent-ui--state-of key (and summary (romacs-agent-summary-watch-unit summary))))
         (text (or (romacs-agent-board--workers row)
                   (pcase key
                     ('working (if-let* ((tool (romacs-agent-summary-active-tool summary)))
                                   (romacs-agent-rows-name tool) "working"))
                     ('watching (nth 2 state))
                     ((or 'waiting 'queued 'limited) (symbol-name key))
                     (_ (unless romacs-agent-glyphs (nth 2 state)))))))
    ;; Its mark says its state in colour, so its words are quiet.
    (and text (propertize text 'face 'romacs-agent-board-meta))))

(defun romacs-agent-board-context (row)
  "How full ROW's context is when it meets the display threshold.
Returns nil below `romacs-agent-board--context-threshold' percent."
  (when-let* ((summary (plist-get row :summary))
              (pct (romacs-agent-context-share (romacs-agent-summary-context-used summary)
                                               (romacs-agent-summary-context-window summary)))
              ((>= pct romacs-agent-board--context-threshold)))
    (format "%d%%" pct)))

(defun romacs-agent-board-instance (row)
  "ROW's harness and model; its account on hover."
  (let* ((summary (plist-get row :summary))
         (harness (romacs-agent-summary-harness summary))
         (model (or (romacs-agent-summary-model summary) (romacs-agent-summary-selected-model summary)))
         (icon (and romacs-agent-glyphs (fboundp 'romacs-agent-ui--harness-icon) (romacs-agent-ui--harness-icon harness)))
         (text (romacs-agent-ui--instance (and (not icon) harness (symbol-name harness)) harness model nil)))
    (propertize (string-join (delq nil (list icon (and (not (string-empty-p text)) text))) " ")
                'help-echo (format "account %s" (romacs-agent-summary-provider summary)))))

(defun romacs-agent-board-details (row)
  "What the footer says of thread ROW: its harness, model and full context."
  (string-join (delq nil (list (romacs-agent-board-instance row) (romacs-agent-board-context row))) " "))

(defun romacs-agent-board--span (seconds)
  "SECONDS, compactly."
  (cond ((< seconds 60) (format "%ds" seconds))
        ((< seconds 3600) (format "%dm" (/ seconds 60)))
        (t (format "%dh" (/ seconds 3600)))))

(defun romacs-agent-board-time (row)
  "How long ROW's turn has run, else how long ago it last did something."
  (let* ((summary (plist-get row :summary)) (start (and summary (romacs-agent-summary-turn-start summary))))
    (propertize (if (and (eq (plist-get row :key) 'working) (numberp start))
                    (romacs-agent-board--span (max 0 (floor (- (float-time) start))))
                  (or (plist-get row :age)
                      (romacs-agent-board--age (romacs-agent-summary-last-time summary) (float-time))))
                'face 'romacs-agent-board-meta)))

(defun romacs-agent-board--ask (row)
  "What ROW asks of the user, or why it stopped, in a line: its own request
before a worker's, as it is what `romacs-agent-board-approve' allows."
  (let* ((summary (plist-get row :summary)) (ask (romacs-agent-summary-ask summary)))
    (cond ((and (plist-get row :worker-asks) (not (memq (plist-get row :key) '(approval question)))) (concat "a worker asks: " (or (nth 2 (car (plist-get row :worker-asks))) "")))
          ((and (memq (plist-get row :key) '(failed unstarted))
                (or (romacs-agent-summary-failure-reason summary)
                    (car (split-string (or (romacs-agent-summary-reply summary) "") "\n" t "[ \t]+")))))
          ((cadr ask) (string-join (delq nil (list (romacs-agent-rows-name (cadr ask)) (cddr ask))) "  "))
          ((cddr ask))
          ((eq (romacs-agent-summary-user-wait-kind summary) 'plan) "presents its plan")
          (t (nth 2 (romacs-agent-ui--state-of (plist-get row :key)))))))

(defun romacs-agent-board--note (row room)
  "ROW's second line, or nil: its project and what it asks, when it needs
the user; what a thread at work says it is after.  Of ROOM columns a
project's name takes a third at most, for what is asked to show."
  (cond ((romacs-agent-board--tone row)
         (let* ((prefix (concat (romacs-truncate (or (plist-get row :project) "") (/ room 3)) " · "))
                (ask (romacs-agent-board--ask row))
                (text (romacs-agent-board--small ask)))
           (concat (propertize prefix 'face 'romacs-agent-board-meta)
                   (if (> (+ (string-width prefix) (string-width ask)) room)
                       (propertize text 'help-echo ask)
                     text))))
        ((memq (plist-get row :key) '(working waiting))
         (when-let* ((objective (romacs-agent-summary-objective (plist-get row :summary)))
                     ((not (member objective (list "" (romacs-agent-summary-title (plist-get row :summary)))))))
           (propertize objective 'face 'romacs-agent-board-meta 'help-echo objective)))))

;;; Boxes

(defun romacs-agent-board--tone (row)
  "The tone of ROW's card: `warning' when it or a worker of its waits for
the user, `error' when it failed or never started, else nil."
  (pcase (romacs-agent-board--row-priority row)
    ((or 'approval 'question) 'warning)
    ((or 'failed 'unstarted) 'error)))

(defun romacs-agent-board--box (row face &optional edge)
  "The `romacs-block' of ROW: a box in FACE, with an outline when EDGE."
  (romacs-ui-row-box (plist-get row :id) face :edge edge :spaced (eq (plist-get row :kind) 'section)))

(defun romacs-agent-board--selected-box (row)
  "The `romacs-block' of ROW at point: the fill still says its state, the
outline that point is here."
  (let ((tone (romacs-agent-board--tone row)))
    (romacs-agent-board--box row (if tone (romacs-ui-selected-face tone) 'romacs-agent-board-row) t)))

;;; Lines

(defun romacs-agent-board--lead (mark)
  "MARK in the middle of the columns before a title."
  (let* ((text romacs-agent-board--text-column) (columns (string-width mark))
         (before (max 1 (/ (- text columns) 2)))
         (pixels (and (display-graphic-p) (> columns 0)
                      (max 0 (/ (- (* text (frame-char-width)) (string-pixel-width mark)) 2)))))
    (concat (if pixels (propertize (make-string before ?\s) 'display `(space :width (,pixels))) (make-string before ?\s))
            mark
            (propertize (make-string (max 1 (- text before columns)) ?\s) 'display `(space :align-to ,text)))))

(defun romacs-agent-board--status (row)
  "What ROW does and since when, small."
  (let ((doing (if (romacs-agent-board--tone row) nil (romacs-agent-board-doing row))))
    (concat (if doing (concat doing (propertize "  " 'face 'romacs-agent-board-small)) "")
            (romacs-agent-board--right-cell (romacs-agent-board-time row) 4))))

(defun romacs-agent-board--status-cell (row)
  "ROW's status: one that works is asked again in the same columns, so it
has room for another tool's name."
  (let ((status (romacs-agent-board--status row)))
    (if (not (eq (plist-get row :key) 'working)) status
      (let ((width (min 24 (max 12 (string-width status)))))
        (cl-flet ((cell (row) (romacs-agent-board--right-cell (romacs-agent-board--status row) width)))
          (propertize (cell row) 'romacs-list-live (list #'cell width)))))))

(defun romacs-agent-board--thread-line (row width)
  "Thread or transcript ROW, WIDTH columns wide."
  (let* ((status (romacs-agent-board--status-cell row))
         (project (if (and romacs-agent-board--settled (not romacs-agent-board--project))
                      (propertize (concat (or (plist-get row :project) "") " ") 'face 'romacs-agent-board-meta) ""))
         (right (concat project status))
         (room (max 8 (- width romacs-agent-board--text-column 2 (romacs-agent-board--columns (string-width right)))))
         (line (romacs-agent-board--align-right
                (concat (romacs-agent-board--lead (romacs-agent-board-state row))
                        (propertize (romacs-truncate (romacs-agent-board-title row) room) 'romacs-agent-board-title t))
                right width t))
         (small (romacs-agent-board--small-room (- width romacs-agent-board--text-column 1)))
         (note (romacs-agent-board--note row small))
         (text (if (not note) line
                 (concat line "\n" (romacs-agent-board--lead "") (romacs-truncate note small)))))
    (if-let* ((tone (romacs-agent-board--tone row)))
        (romacs-ui-on-block text (romacs-agent-board--box row (romacs-ui-surface-face tone)))
      text)))

(defun romacs-agent-board--counts-text (counts)
  "COUNTS, (WORKING . DONE), small: what works in its colour, what ended quiet."
  (cl-flet ((said (n word face) (and (> n 0) (romacs-agent-board--small (format "%d %s" n word) face))))
    (string-join (delq nil (list (said (car counts) "working" 'romacs-agent-running) (said (cdr counts) "done" 'romacs-ui-card-note)))
                 (propertize "  " 'face 'romacs-agent-board-small))))

(defun romacs-agent-board--section-line (row width)
  "The heading of the section ROW, WIDTH columns wide, under a blank line."
  (let* ((counts (plist-get row :counts))
         (right (if (or (plist-get row :closed) (not counts))
                    (concat (romacs-agent-board--counts-text (or counts '(0 . 0)))
                            (propertize (format "  %d" (plist-get row :total)) 'face 'romacs-agent-board-meta))
                  (romacs-agent-board--counts-text counts)))
         (name (concat " " (propertize (if counts (or (plist-get row :project) "") "Needs you")
                                       'face 'romacs-agent-board-heading 'help-echo (plist-get row :cwd))
                       (if (plist-get row :closed)
                           (propertize (concat " " (romacs-agent-glyph 'board-closed)) 'face 'romacs-agent-dim) ""))))
    (concat "\n" (romacs-agent-board--align-right
                  (romacs-truncate name (max 8 (- width 2 (romacs-agent-board--columns (string-width right)))))
                  right width t))))

(defun romacs-agent-board--fold-line (row)
  "The line of ROW, the finished threads a project folds."
  (concat (romacs-agent-board--lead (propertize (romacs-agent-glyph 'board-closed) 'face 'romacs-agent-dim))
          (propertize (if (zerop (plist-get row :count)) "Show fewer" (format "%d more done" (plist-get row :count)))
                      'face 'romacs-agent-board-meta)))

(provide 'romacs-agent-board-row)
;;; romacs-agent-board-row.el ends here
