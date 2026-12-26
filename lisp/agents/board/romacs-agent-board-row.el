;;; romacs-agent-board-row.el --- The board's lines  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Every thread has one shape, so that the box at point never changes its
;; size and a part is always found in its corner: after its state's mark
;; its title, and since when at the right; under it, small, the harness
;; and model it runs on, and what it does at the right.  What it is about
;; shows on hover.  Threads that need the user have a card's fill, the
;; only one there is, and name their project and what is asked.  Titles
;; are in the text's own weight and dim at rest: headings alone are bold.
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
(require 'romacs-markdown)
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
  "What a thread on the board does, since when, and what it runs on."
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

(defconst romacs-agent-board--doing-columns 14
  "The most columns what a thread does takes: its title and time come first.")

(defconst romacs-agent-board--doing-most 32
  "The most it takes beside a note that leaves room.")

(defconst romacs-agent-board--time-columns 4 "The columns of a thread's time.")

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
  "TEXT small, in FACE's colour, by default the text's own.
What has a face of its own keeps it."
  (let ((text (copy-sequence text)) (at 0) (face (if face (list face 'romacs-agent-board-small) 'romacs-agent-board-small)))
    (while (setq at (text-property-any at (length text) 'face nil text))
      (put-text-property at (next-single-property-change at 'face text (length text)) 'face face text))
    text))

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

(defun romacs-agent-board--band (left right width)
  "LEFT and RIGHT on a header or mode line of WIDTH columns, which would
read a `%' of theirs as a construct."
  (replace-regexp-in-string "%" (lambda (sign) (concat sign sign))
                            (romacs-agent-board--align-right left right width) t t))

(defun romacs-agent-board--one-line (text)
  "TEXT, which anyone may have written, on one line."
  (subst-char-in-string ?\n ?\s text))

(defun romacs-agent-board--cut (text width)
  "TEXT in at most WIDTH columns, right after its last word an ellipsis in
the face of what it cuts: in the full size it would widen and push down a
line of small text."
  (if (<= (string-width text) width) text
    (let ((kept (string-trim-right (truncate-string-to-width text (1- width)))))
      (concat kept (propertize "…" 'face (get-text-property (max 0 (1- (length kept))) 'face kept))))))

(defun romacs-agent-board--right-cell (text width)
  "Right-align small TEXT inside WIDTH columns."
  (let ((cut (romacs-agent-board--cut text width)))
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
  "ROW's title: in the text's own colour, dim at rest.  On hover it is
whole, with what the thread is about."
  (let* ((title (if-let* ((summary (plist-get row :summary))) (romacs-agent-summary-title summary)
                  (plist-get (plist-get row :item) :title)))
         (text (if (string-blank-p (or title "")) "Untitled" (romacs-agent-board--one-line title))))
    (romacs-agent-board--level
     (propertize text 'help-echo (string-join (delq nil (list text (romacs-agent-board--about row))) "\n")
                 'face (if (memq (plist-get row :key) '(nil settled idle ended detached))
                           'romacs-agent-board-settled 'default)))))

(defun romacs-agent-board--level (text)
  "TEXT with its wide letters and emoji small: at full size the fonts they
come from are taller than the board's own and would raise their row."
  (dotimes (at (length text) text)
    (when (> (char-width (aref text at)) 1)
      (add-face-text-property at (1+ at) 'romacs-agent-board-small nil text))))

(defun romacs-agent-board--workers (row)
  "How many of ROW's workers still go on, in words, or nil."
  (let ((live (cl-count-if (lambda (key) (memq key romacs-agent-ui--live-keys)) (plist-get row :children))))
    (when (> live 0) (format "%d worker%s" live (if (= live 1) "" "s")))))

(defun romacs-agent-board-doing (row)
  "What goes on in ROW, in a word or two: its workers, its tool, what it
waits on; nil when its mark says it all.  Without marks, its state's word
stands for them, but in Settled, where all have one."
  (let* ((key (plist-get row :key)) (summary (plist-get row :summary))
         (state (romacs-agent-ui--state-of key (and summary (romacs-agent-summary-watch-unit summary))))
         (text (if (romacs-agent-board--tone row) (romacs-agent-board--asked-tool row)
                 (or (romacs-agent-board--workers row)
                     (pcase key
                       ('working (if-let* ((tool (romacs-agent-summary-active-tool summary)))
                                     (romacs-agent-rows-name tool)
                                   (if romacs-agent-glyphs "thinking" "working")))
                       ('watching (nth 2 state))
                       ((or 'waiting 'queued 'limited) (symbol-name key))
                       (_ (unless (or romacs-agent-glyphs romacs-agent-board--settled) (nth 2 state))))))))
    ;; Its mark says its state in colour, so its words are quiet, but for a
    ;; limit: nothing goes on there until the user or a clock does something.
    (and text (propertize text 'face (if (eq key 'limited) '(romacs-agent-limited romacs-agent-board-small)
                                       'romacs-agent-board-meta)))))

(defun romacs-agent-board-context (row)
  "How full ROW's context is when it meets the display threshold.
Returns nil below `romacs-agent-board--context-threshold' percent."
  (when-let* ((summary (plist-get row :summary))
              (pct (romacs-agent-context-share (romacs-agent-summary-context-used summary)
                                               (romacs-agent-summary-context-window summary)))
              ((>= pct romacs-agent-board--context-threshold)))
    (format "%d%%" pct)))

(defun romacs-agent-board-instance (row)
  "ROW's harness and model, the harness by name where it has no icon or
the model is not known; its account on hover."
  (let* ((summary (plist-get row :summary))
         (harness (romacs-agent-summary-harness summary))
         (model (or (romacs-agent-summary-model summary) (romacs-agent-summary-selected-model summary)))
         (icon (and romacs-agent-glyphs (fboundp 'romacs-agent-ui--harness-icon) (romacs-agent-ui--harness-icon harness)))
         ;; An icon the font lacks is the name already.
         (name (and harness (not (and icon (or model (equal icon (symbol-name harness))))) (symbol-name harness)))
         (text (romacs-agent-ui--instance name harness model nil)))
    (propertize (string-join (delq nil (list icon (and (not (string-empty-p text)) text))) " ")
                'help-echo (format "account %s" (romacs-agent-summary-provider summary)))))

(defun romacs-agent-board-time (row)
  "How long ROW's turn has run, else how long ago it last did something."
  (let* ((summary (plist-get row :summary))
         (start (and (eq (plist-get row :key) 'working) (romacs-agent-summary-turn-start summary))))
    (propertize (or (and (not start) (plist-get row :age))
                    (romacs-agent-board--age (or start (romacs-agent-summary-last-time summary)) (float-time)))
                'face 'romacs-agent-board-meta)))

(defun romacs-agent-board--worker-asks-p (row)
  "Whether ROW stands on a card for what a worker of its asks: its own
request comes first, as it is what `romacs-agent-board-approve' allows."
  (and (plist-get row :worker-asks) (not (memq (plist-get row :key) '(approval question)))))

(defun romacs-agent-board--asked-tool (row)
  "The name of the tool ROW asks to run, or nil."
  (when-let* (((not (romacs-agent-board--worker-asks-p row)))
              (tool (cadr (romacs-agent-summary-ask (plist-get row :summary)))))
    (romacs-agent-rows-name tool)))

(defun romacs-agent-board--reply (row)
  "The first line of ROW's last reply, as plain text, or nil."
  (when-let* ((summary (plist-get row :summary)) (said (romacs-agent-summary-said summary)))
    (substring-no-properties (romacs-markdown-plain-string said))))

(defun romacs-agent-board--objective (row)
  "What ROW said it is after, when its title does not say it, or nil."
  (when-let* ((summary (plist-get row :summary)) (objective (romacs-agent-summary-objective summary))
              ((not (member objective (list "" (romacs-agent-summary-title summary))))))
    objective))

(defun romacs-agent-board--ask (row)
  "What ROW asks of the user, or why it stopped, in a line."
  (let ((summary (plist-get row :summary)) (key (plist-get row :key)))
    (cond ((romacs-agent-board--worker-asks-p row) (concat "a worker asks: " (or (nth 2 (car (plist-get row :worker-asks))) "")))
          ((and (memq key '(failed unstarted))
                (or (romacs-agent-summary-failure-reason summary) (romacs-agent-board--reply row))))
          ((cddr (romacs-agent-summary-ask summary)))
          ((eq (romacs-agent-summary-user-wait-kind summary) 'plan) "presents its plan")
          (t (nth 2 (romacs-agent-ui--state-of key))))))

(defun romacs-agent-board--about (row)
  "What ROW is about: while it goes on what it is after, once over what it
last said, or nil."
  (let ((over (memq (plist-get row :key) (cons 'settled romacs-agent-board--over-keys))))
    (or (and over (romacs-agent-board--reply row))
        (romacs-agent-board--objective row)
        (romacs-agent-board--reply row))))

(defun romacs-agent-board--runs-on (row)
  "What ROW runs on; a transcript of no known thread says it is one."
  (if (plist-get row :summary) (romacs-agent-board-instance row)
    (nth 2 (romacs-agent-ui--state-of 'history))))

(defun romacs-agent-board--note (row)
  "What ROW's second line says, whole and small, as (PROJECT . TEXT): its
project where no heading says it, or nil, and what it asks of the user or
runs on."
  (let* ((tone (romacs-agent-board--tone row))
         (text (romacs-agent-board--one-line (if tone (romacs-agent-board--ask row) (romacs-agent-board--runs-on row)))))
    (cons (when (or tone (romacs-agent-board--names-project-p row))
            (romacs-agent-board--small (concat (plist-get row :project) " · ") 'romacs-ui-card-note))
          (romacs-agent-board--small text (unless tone 'romacs-ui-card-note)))))

(defun romacs-agent-board--note-in (note room)
  "NOTE, as `romacs-agent-board--note' answers it, in ROOM columns.
Its project is cut to what the rest leaves, but for a third; a text that
is cut is whole on hover."
  (pcase-let* ((`(,project . ,text) note)
               (most (max (/ room 3) (- room (string-width text) 3)))
               (project (if project (concat (romacs-agent-board--cut (substring project 0 -3) most) (substring project -3)) "")))
    (romacs-agent-board--cut
     (concat project (if (> (+ (string-width project) (string-width text)) room)
                         (propertize text 'help-echo (substring-no-properties text))
                       text))
     room)))

;;; Boxes

(defun romacs-agent-board--heading-p (row)
  "Whether ROW is the heading of what shows under it: one line, and no stop.
All else, a folded section too, is an entry of two lines in one box."
  (and (eq (plist-get row :kind) 'section) (not (plist-get row :closed))))

(defun romacs-agent-board--tone (row)
  "The tone of ROW's card: `warning' when it or a worker of its waits for
the user, `error' when it failed or never started, else nil."
  (pcase (romacs-agent-board--row-priority row)
    ((or 'approval 'question) 'warning)
    ((or 'failed 'unstarted) 'error)))

(defun romacs-agent-board--box (row face &optional edge)
  "The `romacs-block' of ROW: a box in FACE, with an outline when EDGE."
  (romacs-ui-row-box (plist-get row :id) face :edge edge :card (not (romacs-agent-board--heading-p row))
                     :spaced (and (eq (plist-get row :kind) 'section) (not (plist-get row :first)))))

(defun romacs-agent-board--selected-box (row &optional _window)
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

(defconst romacs-agent-board--indent
  (propertize (make-string romacs-agent-board--text-column ?\s)
              'face 'romacs-ui-row-tall 'display `(space :align-to ,romacs-agent-board--text-column))
  "The columns before a second line, with air below it.")

(defun romacs-agent-board--names-project-p (row)
  "Whether ROW's line names its project, as neither heading nor header does:
Settled is by time alone, and what needs the user is of every project."
  (and (not romacs-agent-board--project)
       (or romacs-agent-board--settled (eq (plist-get row :section) 'needs))))

(defun romacs-agent-board--cell (function row width)
  "FUNCTION's small text of ROW at the right of WIDTH columns, asked again
while ROW works."
  (cl-flet ((cell (row) (romacs-agent-board--right-cell (or (funcall function row) "") width)))
    (if (eq (plist-get row :key) 'working)
        (propertize (cell row) 'romacs-list-live (list #'cell width))
      (cell row))))

(defun romacs-agent-board--title-line (row width)
  "The first line of ROW, WIDTH columns wide: its mark, title and time."
  (let* ((time (romacs-agent-board--cell #'romacs-agent-board-time row romacs-agent-board--time-columns))
         (room (max 8 (- width romacs-agent-board--text-column 2 (romacs-agent-board--columns romacs-agent-board--time-columns)))))
    (romacs-agent-board--align-right
     (concat (romacs-agent-board--lead (romacs-agent-board-state row))
             (propertize (romacs-agent-board--cut (romacs-agent-board-title row) room) 'romacs-agent-board-title t))
     time width t)))

(defun romacs-agent-board--note-line (row width)
  "The second line of ROW, WIDTH columns wide: what it runs on, and what
it does at the right, where a tool that comes and goes moves nothing."
  (let* ((doing (romacs-agent-board-doing row))
         (note (romacs-agent-board--note row))
         (whole (romacs-agent-board--small-room (- width romacs-agent-board--text-column 1)))
         ;; A name may take what a short note leaves free, but no more than that.
         (most (max (min romacs-agent-board--doing-columns (/ width 3))
                    (min romacs-agent-board--doing-most (- whole 2 (string-width (concat (car note) (cdr note)))))))
         (columns (cond ((eq (plist-get row :key) 'working) most) (doing (min most (string-width doing))) (t 0)))
         (room (- whole columns (if (zerop columns) 0 2))))
    (romacs-agent-board--align-right
     (concat romacs-agent-board--indent (romacs-agent-board--note-in note room))
     (romacs-agent-board--cell #'romacs-agent-board-doing row columns) width t)))

(defun romacs-agent-board--thread-line (row width)
  "Thread or transcript ROW, WIDTH columns wide, on a card when it needs the user."
  (let ((text (concat (romacs-agent-board--title-line row width) "\n" (romacs-agent-board--note-line row width))))
    (if-let* ((tone (romacs-agent-board--tone row)))
        (romacs-ui-on-block text (romacs-agent-board--box row (romacs-ui-surface-face tone)))
      text)))

(defconst romacs-agent-board--count-words
  '((:counts ("working" romacs-agent-running) ("limited" romacs-agent-limited) ("done" romacs-ui-card-note))
    (:asks ("waiting" romacs-agent-approval) ("failed" romacs-agent-failed) ("done" romacs-agent-done)))
  "What the counts of a section say, in which face: a project's `:counts',
and `:asks', those of what needs the user.")

(defun romacs-agent-board--counts-text (row)
  "What is in the section ROW, small, each count in its state's colour."
  (string-join (cl-loop with key = (if (plist-get row :asks) :asks :counts)
                        for n in (plist-get row key)
                        for (word face) in (cdr (assq key romacs-agent-board--count-words))
                        when (> n 0) collect (romacs-agent-board--small (format "%d %s" n word) face))
               (romacs-agent-board--small " · " 'romacs-ui-card-note)))

(defun romacs-agent-board--first (mark title width)
  "MARK and TITLE of what is no thread, in WIDTH columns, where a thread has them."
  (concat (romacs-agent-board--lead (propertize mark 'face 'romacs-agent-dim))
          (romacs-agent-board--cut title (- width romacs-agent-board--text-column 1))))

(defun romacs-agent-board--entry (mark title note width)
  "An entry that is no thread, WIDTH columns wide: MARK and TITLE, NOTE under them."
  (concat (romacs-agent-board--first mark title width)
          "\n"
          ;; Through the thread's own layout, so that the two lines sit alike.
          (romacs-agent-board--align-right
           (concat romacs-agent-board--indent
                   (romacs-agent-board--cut (romacs-agent-board--small note)
                                            (romacs-agent-board--small-room (- width romacs-agent-board--text-column 1))))
           "" width t)))

(defun romacs-agent-board--section-line (row width)
  "The heading of the section ROW, WIDTH columns wide, under a blank line
but for the first, right under the header's rule.  Folded, it is an entry
that says what is in it."
  (let ((name (propertize (if (eq (plist-get row :section) 'needs) "Needs you" (or (plist-get row :project) ""))
                          'face 'romacs-agent-board-heading 'help-echo (plist-get row :cwd))))
    (concat (if (plist-get row :first) "" "\n")
            (if (romacs-agent-board--heading-p row)
                (concat (romacs-agent-board--first (romacs-agent-glyph 'board-open) name width)
                        ;; Its letters clear the box of the entry under it.
                        (propertize " " 'face '(:height 1.2) 'display '(space :width 1)))
              (romacs-agent-board--entry (romacs-agent-glyph 'board-closed) name
                                         (romacs-agent-board--counts-text row) width)))))

(defun romacs-agent-board--fold-line (row width)
  "The line of ROW, the finished threads a project folds, WIDTH columns wide."
  (let ((count (plist-get row :count)))
    (romacs-agent-board--entry
     (romacs-agent-glyph 'board-closed)
     (propertize (if (zerop count) "Show fewer" (format "%d more" count)) 'face 'romacs-agent-board-settled)
     (propertize (if (zerop count) "Only the newest"
                   (mapconcat (lambda (row) (substring-no-properties (romacs-agent-board-title row))) (plist-get row :hidden) " · "))
                 'face 'romacs-agent-board-meta)
     width)))

(provide 'romacs-agent-board-row)
;;; romacs-agent-board-row.el ends here
