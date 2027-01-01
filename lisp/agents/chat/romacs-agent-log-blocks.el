;;; romacs-agent-log-blocks.el --- Streaming, reasoning fold, and tool/task blocks  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Owns streaming text and reasoning fold display, subagent block
;; flushing, and tool/task call block rendering.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-agent-glyphs)
(require 'romacs-agent-drivers)
(require 'romacs-agent-rows)
(require 'romacs-agent-log-core)
(require 'romacs-agent-log-faces)
(require 'romacs-agent-log-stream)
(require 'romacs-agent-log-quote)
(require 'romacs-agent-log-fit)
(require 'romacs-agent-log-thinking)
(require 'romacs-markdown)
(require 'romacs-markdown-links)
(require 'romacs-quantity)
(require 'romacs-truncate)
(require 'vc-file-row)

;;; Streaming and reasoning

(defun romacs-agent-log--stream-of (kind)
  "The stream of KIND at the end: the one there, or a new one, the other
kind's closed."
  (let ((stream romacs-agent-log--stream))
    (if (and stream (eq (romacs-agent-log-stream-kind stream) kind)) stream
      (romacs-agent-log--close-stream)
      (setq romacs-agent-log--stream (romacs-agent-log-stream--make :kind kind)))))

(defun romacs-agent-log--stream-open (stream)
  "Give STREAM its line at the end, a blank line between the agent's words
and its thinking or work, after a quote and between replies."
  (when (memq romacs-agent-log--root-kind (if (eq (romacs-agent-log-stream-kind stream) 'text) '(text thinking tool quote) '(text quote)))
    (romacs-agent-log--apart))
  ;; Its text goes before its line's newline: the separator is never on it.
  (let* ((thinking (eq (romacs-agent-log-stream-kind stream) 'thinking))
         (start (copy-marker romacs-agent-log--end))
         (nl (if thinking
                 (progn
                   (romacs-agent-log--ensure-thinking-display)
                   ;; An ellipsis before it has its face.
                   (apply #'propertize "\n" 'face 'romacs-agent-log-thinking romacs-agent-log--thinking-shown))
               "\n")))
    (romacs-agent-log--put nl)
    (setf (romacs-agent-log-stream-start stream) start
          (romacs-agent-log-stream-at stream) (copy-marker start t))
    (setq romacs-agent-log--root-kind (romacs-agent-log-stream-kind stream))
    (funcall romacs-agent-log--entry-function romacs-agent-log--root-kind (marker-position start))))

(defun romacs-agent-log--stream-root (kind text &optional at)
  "Stream TEXT of KIND at the transcript's end, tagged with transcript
coordinate AT when given."
  (pcase-let* ((`(,lead ,body ,trail) (romacs-agent-log--stream-split text))
               (stream (romacs-agent-log--stream-of kind))
               (held (+ (romacs-agent-log-stream-held stream) lead)))
    (if (string-empty-p body)
        (setf (romacs-agent-log-stream-held stream) held)
      (let* ((first (not (romacs-agent-log-stream-start stream)))
             (chunk (romacs-agent-log--stream-chunk kind first held body))
             (thinking (eq kind 'thinking)))
        (when at (put-text-property 0 (length chunk) 'romacs-agent-log-at at chunk))
        (when thinking (add-text-properties 0 (length chunk) romacs-agent-log--thinking-shown chunk))
        (when first (romacs-agent-log--stream-open stream))
        (romacs-agent-log--writing
          (save-excursion (goto-char (romacs-agent-log-stream-at stream))
                          (let* ((beg (point)) (folded (and thinking (not first) (romacs-agent-log--thinking-tail-p beg))))
                            (when folded (add-text-properties 0 (length chunk) (romacs-agent-log--tail-properties beg) chunk))
                            (insert (romacs-agent-log--sealed chunk))
                            (when (and first romacs-agent-log--page-harness)
                              (put-text-property beg (1+ beg) 'romacs-agent-log-writer romacs-agent-log--page-harness))
                            (cond ((not thinking) (romacs-agent-log--part-paragraphs stream beg (point)))
                                  ((not folded)
                                   (romacs-agent-log--fold-thought (marker-position (romacs-agent-log-stream-start stream)) (point)
                                                                   (romacs-agent-log-fit-known-width))))))
          ;; Its line was blank as it was put.
          (when first (romacs-agent-log--sync-gap)))
        (when (eq kind 'text) (romacs-agent-log-faces-soon))
        (setf (romacs-agent-log-stream-held stream) trail)))))

(defun romacs-agent-log--subagent-state (block)
  "Return or create the current text-message state for subagent BLOCK."
  (unless romacs-agent-log--subagent-msgs
    (setq romacs-agent-log--subagent-msgs (make-hash-table :test #'eq)))
  (or (gethash block romacs-agent-log--subagent-msgs)
      (puthash block (list nil 0 0 nil nil nil nil (list 'prose)) romacs-agent-log--subagent-msgs)))

(defun romacs-agent-log--subagent-record (state text raw-base insert-pos rendered depth)
  "Record (RAW-BEG RAW-END BUF-BEG BUF-END) spans for RENDERED from TEXT."
  (let ((bar-len (if (zerop depth) 0 (+ (* 2 (1- depth)) (length (romacs-agent-glyph 'subagent)) 1)))
        (raw-lines nil) (buf-lines nil) (pos 0))
    (dolist (line (split-string text "\n"))
      (unless (string-blank-p line)
        (push (cons (+ raw-base pos) (+ raw-base pos (length line))) raw-lines))
      (setq pos (+ pos (length line) 1)))
    (setq raw-lines (nreverse raw-lines) pos 0)
    (dolist (line (split-string rendered "\n"))
      (when (> (length line) bar-len)
        (unless (string-blank-p (substring line bar-len))
          (push (cons (+ insert-pos pos bar-len) (+ insert-pos pos (length line))) buf-lines)))
      (setq pos (+ pos (length line) 1)))
    (setq buf-lines (nreverse buf-lines))
    (let ((spans (nth 3 state)))
      (while (and raw-lines buf-lines)
        (pcase-let* ((`(,rb . ,re) (pop raw-lines))
                     (`(,bb . ,be) (pop buf-lines))
                     (len (min (- re rb) (- be bb))))
          (when (> len 0)
            (push (list rb (+ rb len) (copy-marker bb) (copy-marker (+ bb len))) spans))))
      (setf (nth 3 state) spans
            (nth 4 state) t))))

(defun romacs-agent-log--subagent-annotate (state)
  "Sync `romacs-markdown-link-target' across STATE's spans in linear time."
  (pcase-let ((`(,chunks ,_ ,_ ,spans ,dirty ,has-link) state))
    (when (and dirty spans has-link)
      (let ((raw (apply #'concat (reverse chunks)))
            (ordered (reverse spans)))
        (save-restriction
          (widen)
          (romacs-agent-log--writing
            (pcase-dolist (`(,_ ,_ ,mb ,me) ordered)
              (let ((b (marker-position mb)) (e (marker-position me)))
                (when (and b e (< b e))
                  (remove-text-properties b e '(romacs-markdown-link-target nil)))))
            (let ((tail ordered))
              (pcase-dolist (`(,lbeg ,lend ,label ,dest) (romacs-markdown-links-in-string raw))
                (unless (string-empty-p dest)
                  (while (and tail (<= (nth 1 (car tail)) lbeg))
                    (setq tail (cdr tail)))
                  (let ((target (cons label dest))
                        (cur tail))
                    (while (and cur (< (nth 0 (car cur)) lend))
                      (pcase-let* ((`(,rb ,re ,mb ,_me) (car cur))
                                   (b (marker-position mb))
                                   (s (and b (+ b (max 0 (- lbeg rb)))))
                                   (e (and b (+ b (- (min lend re) rb)))))
                        (when (and s e (< s e))
                          (put-text-property s e 'romacs-markdown-link-target target)))
                      (setq cur (cdr cur))))))))))
      (setf (nth 4 state) nil))))

(defun romacs-agent-log--subagent-sync (&optional beg end)
  "Sync dirty in-progress subagent messages overlapping BEG..END (or all if nil)."
  (when romacs-agent-log--subagent-msgs
    (maphash (lambda (block state)
               (when (nth 4 state)
                 (let ((bstart (marker-position (romacs-agent-log-call-start block)))
                       (bunder (marker-position (romacs-agent-log-call-under block))))
                   (when (or (not (and beg end))
                             (and bstart bunder (< bstart end) (> bunder beg)))
                     (romacs-agent-log--subagent-annotate state)))))
             romacs-agent-log--subagent-msgs)))

(setq romacs-agent-log--subagent-sync-function #'romacs-agent-log--subagent-sync)

(defun romacs-agent-log--take-line (block tail)
  "Finish BLOCK's pending line with TAIL and clear its chunks."
  (let ((chunks (romacs-agent-log-call-held block)))
    (setf (romacs-agent-log-call-held block) nil)
    (if chunks (apply #'concat (nreverse (cons tail chunks))) tail)))

(defun romacs-agent-log--stream-under (block kind text depth)
  "Stream TEXT of KIND under BLOCK's call, DEPTH deep, in whole lines,
the rest held for what follows."
  (unless (eq (romacs-agent-log-call-kind block) kind)
    (romacs-agent-log--flush block)
    (setf (romacs-agent-log-call-kind block) kind))
  (let* ((state (and (eq kind 'text) (romacs-agent-log--subagent-state block)))
         (raw-base (and state (nth 2 state))))
    (when state
      (push text (nth 0 state))
      (setf (nth 1 state) (+ (nth 1 state) (length text))
            (nth 4 state) t)
      (when (and (not (nth 5 state)) (or (string-search "[" text) (string-search "<" text)))
        (setf (nth 5 state) t)))
    (pcase-let ((`(,lines . ,rest) (romacs-agent-log--whole-lines text)))
      (when lines
        (when state (setf (nth 2 state) (- (nth 1 state) (length rest))))
        (romacs-agent-log--under block kind (romacs-agent-log--take-line block lines) depth state raw-base))
      (unless (string-empty-p rest)
        (push rest (romacs-agent-log-call-held block))))))

(defun romacs-agent-log--stream (event kind text)
  "Stream TEXT, KIND `text' or `thinking', at the end, or under EVENT's
parent call."
  (pcase-let ((`(,block . ,depth) (romacs-agent-log--where event)))
    (if block (romacs-agent-log--stream-under block kind text depth)
      (romacs-agent-log--stream-root kind text (plist-get event :at)))))

(defun romacs-agent-log--put-subagent-thinking (block rendered)
  "Insert subagent thinking batch RENDERED under BLOCK, folding the whole run."
  (romacs-agent-log--ensure-thinking-display)
  (let* ((under (romacs-agent-log-call-under block)) (before (marker-position under))
         (start (romacs-agent-log-call-thinking-start block))
         ;; Before the last line's newline.
         (folded (and start (romacs-agent-log--thinking-tail-p (1- before)))))
    (add-text-properties 0 (length rendered) romacs-agent-log--thinking-shown rendered)
    (when folded
      (let ((marks (romacs-agent-log--tail-properties (1- before))))
        (add-text-properties 0 (1- (length rendered)) marks rendered)
        (romacs-agent-log--writing (add-text-properties (1- before) before marks))))
    (unless start (setf (romacs-agent-log-call-thinking-start block) (copy-marker before)))
    (romacs-agent-log--put rendered block)
    (unless folded
      (romacs-agent-log--fold-thought (marker-position (romacs-agent-log-call-thinking-start block)) (1- under)
                                      (romacs-agent-log-fit-known-width)))))

(defun romacs-agent-log--prose (state text)
  "TEXT, whole lines of a subagent's message, as put under its call: the
blank lines before it, those STATE holds and its own, kept as written,
none at the message's start; its blank lines at the end held in STATE.
Nil when TEXT has no words."
  (pcase-let ((`(,lead ,body ,trail) (romacs-agent-log--stream-split (concat text "\n")))
              (owed (nth 6 state)))
    (if (string-empty-p body)
        (progn (when owed (setf (nth 6 state) (+ owed lead))) nil)
      (setf (nth 6 state) (1- trail))
      (concat (make-string (if owed (+ owed lead) 0) ?\n) body "\n"))))

(defun romacs-agent-log--under (block kind text depth &optional state raw-base)
  "Put TEXT, whole lines of KIND, under BLOCK, DEPTH deep.  A message's
text, its STATE given, keeps its Markdown as written behind bars that are
decoration, its run tagged `romacs-agent-log-prose' by message."
  (if (eq kind 'thinking)
      (unless (string-blank-p text)
        (romacs-agent-log--put-subagent-thinking
         block (romacs-agent-log--indent
                (propertize (concat (replace-regexp-in-string "\n\n\n+" "\n\n" (string-trim text "\n+" "[ \t\n]+")) "\n")
                            'face 'romacs-agent-log-thinking)
                depth)))
    (let ((state (or state (list nil 0 0 nil nil nil nil (list 'prose)))))
      (when-let* ((prose (romacs-agent-log--prose state text)))
        (let ((insert-pos (marker-position (romacs-agent-log-call-under block)))
              (rendered (romacs-agent-log--indent prose depth t)))
          (put-text-property 0 (length rendered) 'romacs-agent-log-prose (nth 7 state) rendered)
          (romacs-agent-log--put rendered block)
          (when raw-base
            (romacs-agent-log--subagent-record state text raw-base insert-pos rendered depth)))))))

(defun romacs-agent-log--flush (block)
  "Put what BLOCK holds of a subagent's text under it."
  (let* ((held (romacs-agent-log-call-held block))
         (state (and romacs-agent-log--subagent-msgs (gethash block romacs-agent-log--subagent-msgs)))
         (raw-base (and state (nth 2 state))))
    (when held
      (when state (setf (nth 2 state) (nth 1 state)))
      (romacs-agent-log--under block (romacs-agent-log-call-kind block) (romacs-agent-log--take-line block "")
                               (1+ (romacs-agent-log-call-depth block)) state raw-base))
    (when state (romacs-agent-log--subagent-annotate state)))
  (romacs-agent-log--close-subagent-msg block)
  (romacs-agent-log--close-subagent-thinking block))

(defun romacs-agent-log--line (event kind text &optional face)
  "Draw TEXT, in FACE, as EVENT's entry of KIND, where EVENT goes."
  (pcase-let ((`(,at . ,depth) (romacs-agent-log--where event)))
    (if at (romacs-agent-log--flush at) (romacs-agent-log--close-stream))
    (romacs-agent-log--put-row (romacs-agent-log--indent
                                (romacs-agent-log--entry (if face (propertize text 'face face) text) kind event)
                                depth)
                               at)))

(defun romacs-agent-log--note (event text &optional kind)
  "Draw note line TEXT for EVENT, marking it openable when EVENT has `:journal'.
Its entry's KIND is `note' unless given."
  (if (plist-get event :journal)
      (romacs-agent-log--line event (or kind 'note)
                              (propertize (concat "· " text)
                                          'face 'romacs-agent-log-note
                                          'romacs-agent-log-journal t))
    (romacs-agent-log--line event (or kind 'note) (concat "· " text) 'romacs-agent-log-note)))

;;; Tool and task blocks

(defun romacs-agent-log--fitted-line (line)
  "LINE of a tool's output, to be cut to the width there is once it is put."
  (propertize (romacs-truncate line romacs-agent-log-fit-widest) 'romacs-agent-log-fit #'romacs-agent-log--fit-line))

(defun romacs-agent-log--lines (text limit)
  "TEXT's first LIMIT lines, each to be cut to the width there is, and how
many it has: (SHOWN . COUNT)."
  (pcase-let ((`(,lines . ,count)
               ;; A character is a column at least: read no more of a line
               ;; than its width needs, and one more for the ellipsis.
               (romacs-agent-rows-glimpse (or text "") limit (1+ romacs-agent-log-fit-widest) " \t\n\r")))
    (cons (mapconcat #'romacs-agent-log--fitted-line lines "\n") count)))

(defun romacs-agent-log--more (count limit whole)
  "Describe what a LIMIT-line preview leaves out of WHOLE, if anything.
Use its size when the preview stopped before finding the line COUNT."
  (cond ((not count) (romacs-agent-log--omission nil (romacs-agent-rows-size whole)))
        ((> count limit) (romacs-agent-log--omission (- count limit)))))

(defun romacs-agent-log--output (output face full)
  "OUTPUT under its call, its mark first, its first lines in FACE, then how
many more there are.  FULL, (INPUT . OUTPUT), is what RET on it shows."
  (pcase-let ((`(,shown . ,count) (romacs-agent-log--lines output romacs-agent-log-output-lines)))
    ;; OUTPUT may be part of what the call answered: past what the chat
    ;; reads, the answer's size, never the part's count.
    (unless (romacs-agent-rows-readable-p (cdr full)) (setq count nil))
    (let* ((more (romacs-agent-log--more count romacs-agent-log-output-lines (cdr full)))
           (prefix (concat "  " (romacs-agent-glyph 'output) " "))
           (hang (concat "\n" (romacs-agent-glyph-hang prefix)))
           (shown (propertize (replace-regexp-in-string "\n" hang (if (string-empty-p shown) "(no output)" shown) t t)
                              'face face))
           (shown (if (eq face 'romacs-agent-log-output) (romacs-agent-log-faces-output shown) shown))
           (text (concat (propertize prefix 'face 'romacs-agent-log-rule)
                         shown
                         (if more (concat hang more) "")
                         "\n")))
      (propertize text 'romacs-agent-log-full full))))

(defun romacs-agent-log--call-row (name input &optional failed)
  "The row of a call of tool NAME with INPUT, a table, as it starts: its
renderer's, else its name and a brief.  FAILED leaves the fallback mark off."
  (let* ((input (if (hash-table-p input) input (make-hash-table :test #'equal)))
         (renderer (romacs-agent-rows-get name))
         (row (and renderer
                   (condition-case err (funcall (plist-get renderer :row) input)
                     (error (message "The row of %s failed: %s" name (error-message-string err)) nil)))))
    (or row (concat (unless failed (concat (romacs-agent-glyph 'tool) " ")) name
                    ;; One line of it, its own description when it gives
                    ;; one: RET shows all of it.
                    (let* ((described (gethash "description" input))
                           (brief (romacs-first-line (if (stringp described) described (romacs-agent-rows--brief input)) 48)))
                      (cond ((string-empty-p brief) "")
                            ((stringp described) (concat " " brief))
                            (t (concat "(" brief ")"))))))))

(defun romacs-agent-log--one-line (text)
  "TEXT on one line, no longer than any page: it says what a call is, and RET
shows all of it.  A bounded part of TEXT is read, its end for the outcome."
  (let* ((limit romacs-agent-log-fit-widest) (size (length text))
         (row (replace-regexp-in-string "[ \t]*[\n\r]+[ \t]*" " " (substring text 0 (min size 480)) t t)))
    (if (and (<= size 480) (<= (string-width row) limit)) row
      (let ((outcome (romacs-agent-log--outcome (substring text (- size (min size limit))) limit)))
        (concat (string-trim-right (truncate-string-to-width row (- limit (string-width outcome) 1))) "…" outcome)))))

(defconst romacs-agent-log--outcome-regexp " · [^·\n\r]+\\'\\| +\\+[0-9]+\\(?: −[0-9]+\\)?\\'"
  "What a row says last: its lines, or those changed.")

(defun romacs-agent-log--outcome (row limit)
  "What ROW, cut to LIMIT columns, says last: its outcome, unless that is long."
  (let ((outcome (if (string-match romacs-agent-log--outcome-regexp row) (match-string 0 row) "")))
    (if (<= (string-width outcome) (/ limit 2)) outcome "")))

(defun romacs-agent-log--row-width (row)
  "The columns ROW takes: a block of a bar, drawn from another font, up to two."
  (+ (string-width row) (cl-count-if (lambda (char) (<= #x2580 char #x25ff)) row)))

(defun romacs-agent-log--row-cut (row limit)
  "What ROW leaves out to fit LIMIT columns, (FROM . TO), nil when it fits."
  (when (> (romacs-agent-log--row-width row) limit)
    (let ((outcome (romacs-agent-log--outcome row limit)))
      (cons (length (string-trim-right (truncate-string-to-width row (- limit (romacs-agent-log--row-width outcome) 1))))
            (- (length row) (length outcome))))))

(defun romacs-agent-log--line-cut (line limit)
  "What LINE leaves out to fit LIMIT columns, (FROM . TO), nil when it fits."
  (when (> (string-width line) limit)
    (cons (length (truncate-string-to-width line (1- limit))) (length line))))

(defun romacs-agent-log--box-width (at)
  "The columns the box of the card at AT, if any, takes of its lines."
  (let ((pad (get-text-property at 'line-prefix)))
    (if (stringp pad) (* 2 (string-width pad)) 0)))

(defun romacs-agent-log--fit-line (at width)
  "Fit the line of output at AT to WIDTH and return its end."
  (romacs-agent-log--fit-cut at (- width (romacs-agent-log--box-width at)) #'romacs-agent-log--line-cut))

(defun romacs-agent-log--fit-row (at width)
  "Fit the tool's row at AT, its outcome in it, to WIDTH and return its end."
  (if-let* ((file (get-text-property at 'romacs-agent-log-file)))
      (romacs-agent-log--fit-file at width (car file) (cdr file))
    (romacs-agent-log--fit-cut at width #'romacs-agent-log--row-cut)))

(defun romacs-agent-log--fit-file (at width entry rows)
  "Keep ENTRY's counts and bar aligned with ROWS when fitting AT to WIDTH."
  (save-excursion
    (goto-char at)
    (let ((beg (pos-bol)) (end (pos-eol)))
      (setf (vc-file-rows-layout rows) (vc-file-rows-layout-in rows (1- width)))
      (unless (equal (vc-file-rows-layout rows) (get-text-property beg 'romacs-agent-log-file-layout))
        (romacs-agent-log--writing
          (remove-list-of-text-properties (text-property-any beg end 'vc-file-part 'path) end '(display))
          (vc-file-row-fit entry rows 0 beg end)
          (put-text-property beg end 'romacs-agent-log-file-layout (vc-file-rows-layout rows))))
      end)))

(defun romacs-agent-log--fit-cut (at width out)
  "Fit the line at AT to WIDTH and return its end: an ellipsis over what OUT
says to leave out, called with its text and room.  The text stays whole."
  (save-excursion
    (goto-char at)
    (let* ((end (pos-eol))
           (beg (if (get-text-property (pos-bol) 'romacs-agent-log-fit) (pos-bol)
                  (next-single-property-change (pos-bol) 'romacs-agent-log-fit nil end)))
           ;; One column stays free: a row as wide as its window wraps.
           (cut (funcall out (buffer-substring-no-properties beg end)
                         (max 12 (- width 1 (string-width (buffer-substring-no-properties (pos-bol) beg))))))
           (cut (and cut (cons (+ beg (car cut)) (+ beg (cdr cut)))))
           (from (text-property-any beg end 'romacs-agent-log-cut t))
           (now (and from (cons from (next-single-property-change from 'romacs-agent-log-cut nil end)))))
      (unless (equal cut now)
        (romacs-agent-log--writing
          (when now (remove-list-of-text-properties (car now) (cdr now) '(romacs-agent-log-cut display)))
          (when cut (add-text-properties (car cut) (cdr cut) '(romacs-agent-log-cut t display "…")))))
      end)))

(defun romacs-agent-log--style-tool-row (row &optional failed)
  "Dim ROW, on one line, while keeping the renderer's outcome faces.
Mark FAILED calls in the error face."
  (let ((text (romacs-agent-log--one-line
               (if failed (concat (romacs-agent-glyph 'denied) " "
                                  (string-remove-prefix (concat (romacs-agent-glyph 'shell) " ") row)) row))))
    (add-face-text-property 0 (length text)
                            (if failed 'romacs-agent-log-tool-failed 'romacs-agent-log-tool)
                            (not failed) text)
    (propertize text 'romacs-agent-log-fit #'romacs-agent-log--fit-row)))

(defun romacs-agent-log--put-row (text &optional block)
  "Put TEXT, a tool's row and what is under it or either alone, at the end
or under BLOCK, cut to the width there is."
  (let ((at (marker-position (if block (romacs-agent-log-call-under block) romacs-agent-log--end))))
    (romacs-agent-log--put text block)
    ;; Most of what is put has nothing to cut.
    (when (text-property-not-all 0 (length text) 'romacs-agent-log-fit nil text)
      (save-restriction
        (widen)
        (romacs-agent-log-fit--range (cons at (+ at (length text))) (romacs-agent-log-fit-known-width))))))

(defun romacs-agent-log--replace-tool-row (block row &optional failed)
  "Replace BLOCK's row text with ROW, styling it for FAILED."
  (save-excursion
    (let* ((start (marker-position (romacs-agent-log-call-start block)))
           (at (+ start (romacs-agent-log-call-indent block)))
           (text (romacs-agent-log--style-tool-row row failed)))
      (dolist (property '(romacs-agent-log-seq romacs-agent-log-at romacs-agent-log-full romacs-agent-log-tool))
        (when-let* ((value (get-text-property at property)))
          (put-text-property 0 (length text) property value text)))
      ;; Its first character says an entry starts there.
      (put-text-property 0 1 'romacs-agent-log-entry (get-text-property at 'romacs-agent-log-entry) text)
      (romacs-agent-log--writing
        (goto-char at)
        (delete-region at (line-end-position))
        (insert (romacs-agent-log--sealed text))
        (romacs-agent-log--fit-row at (romacs-agent-log-fit-known-width))
        ;; At the top level it is where the row went in: it moved past it.
        (set-marker (romacs-agent-log-call-start block) start)))))

(defun romacs-agent-log--ended-row (block output)
  "BLOCK's row, its call ended well with OUTPUT, rewritten to say what came
of it (`romacs-agent-rows-ended'), after its mark."
  (let* ((name (romacs-agent-log-call-name block))
         (input (let ((input (romacs-agent-log-call-input block))) (if (hash-table-p input) input (make-hash-table :test #'equal))))
         (row (or (romacs-agent-log-call-row block) (romacs-agent-log--call-row name input)))
         (ended (condition-case err (romacs-agent-rows-ended name input row output)
                  (error (message "The row of %s failed: %s" name (error-message-string err)) nil))))
    (when ended (romacs-agent-log--replace-tool-row block ended))))

(defun romacs-agent-log--title-hang (block)
  "Spaces as wide as the marks before the other session's name on BLOCK's row."
  (let* ((start (+ (romacs-agent-log-call-start block) (romacs-agent-log-call-indent block)))
         (end (save-excursion (goto-char start) (pos-eol)))
         (at start))
    (while (and (< at end) (not (memq 'romacs-agent-message (ensure-list (get-text-property at 'face)))))
      (setq at (next-single-property-change at 'face nil end)))
    (if (= at end) "  " (romacs-agent-glyph-hang (buffer-substring-no-properties start at)))))

(defun romacs-agent-log--sent-words (block words full)
  "Quote the first lines of WORDS, what BLOCK's call sent another session,
under its row's title, a blank line before what comes next; RET on them
shows FULL."
  (let* ((depth (romacs-agent-log-call-depth block))
         (indent (romacs-agent-log--title-hang block)))
    (romacs-agent-log--put
     (romacs-agent-log--indent
      (concat (propertize (romacs-agent-log-quote words depth indent)
                          'romacs-agent-log-full full 'wrap-prefix (concat (romacs-agent-log--card-indent depth) indent))
              "\n")
      depth)
     block)
    (when (zerop depth)
      (if (= (romacs-agent-log-call-under block) romacs-agent-log--end) (romacs-agent-log--ended-in 'quote)
        (unless (eq (char-after (romacs-agent-log-call-under block)) ?\n) (romacs-agent-log--put "\n" block))))))

(defun romacs-agent-log--failure (output)
  "A failed call's OUTPUT as its error says it, normalized by its driver."
  (let* ((text (or output ""))
         (cleaner (and romacs-agent-log--session
                       (romacs-agent--harness-get romacs-agent-log--session :tool-error))))
    (string-trim (if cleaner (funcall cleaner text) text))))

(defun romacs-agent-log--failed-text (output full)
  "What goes under a call that failed with OUTPUT: why, RET showing FULL.
Anything else, a command's output or a subagent's report, is RET away:
a call that ended well is its row (while a command runs, its last lines
show)."
  (romacs-agent-log--output (romacs-agent-log--failure (romacs-agent-rows-clip output)) 'romacs-agent-log-denied full))

(defun romacs-agent-log--live-line (line)
  "Fit the latest progress update in LINE, retaining a pending CRLF's text."
  (when (string-search "\r" line)
    (setq line (with-work-buffer
                 (insert line)
                 (skip-chars-backward "\r")
                 (buffer-substring (point) (progn (skip-chars-backward "^\r") (point))))))
  (romacs-agent-log--fitted-line line))

(defun romacs-agent-log--live-place (pos live under growth)
  "Where POS in LIVE..UNDER will be after GROWTH more lines, from the end."
  (when (and pos (< live pos under))
    (save-excursion
      (goto-char pos)
      (cons (+ growth (count-lines (pos-bol) under)) (- pos (pos-bol))))))

(defun romacs-agent-log--live-position (place under lines)
  "Return the position of PLACE if still among the LINES above UNDER."
  (when (and place (<= (car place) lines))
    (save-excursion
      (goto-char under)
      (forward-line (- (car place)))
      (min (pos-eol) (+ (point) (cdr place))))))

(defun romacs-agent-log--live-text (shown total depth)
  "The running command's SHOWN lines out of TOTAL, indented to DEPTH."
  (let* ((prefix (concat "  " (romacs-agent-glyph 'running) " "))
         (hang (romacs-agent-glyph-hang prefix))
         (header (if (> total (length shown))
                     (format "running: %d lines so far, the last %d\n" total (length shown))
                   (format "running: %s so far\n" (romacs-counted total "line")))))
    (romacs-agent-log--indent
     (concat (propertize (concat prefix header) 'face 'romacs-agent-log-note)
             (propertize (concat hang (string-join shown (concat "\n" hang)) "\n") 'face 'romacs-agent-log-output))
     depth)))

(defun romacs-agent-log--live (block text)
  "BLOCK's output streamed so far grows by TEXT: its last lines show under
its call, in place of those shown before."
  (let* ((limit romacs-agent-log-output-lines)
         (st (romacs-agent-log--live-state block limit))
         (before (+ (romacs-agent-log-call-count block) (if (aref st 4) 0 1)))
         (count (+ (romacs-agent-log-call-count block)
                   (romacs-agent-log--live-push st text)))
         ;; Lines whole and the one under way.
         (total (+ count (if (aref st 4) 0 1)))
         (shown (mapcar #'romacs-agent-log--live-line (romacs-agent-log--live-shown st limit)))
         (under (romacs-agent-log-call-under block))
         (live (or (romacs-agent-log-call-live block) (copy-marker under))))
    (setf (romacs-agent-log-call-live block) live
          (romacs-agent-log-call-count block) count)
    (romacs-agent-log--writing
      (let ((cursor (romacs-agent-log--live-place (point) live under (- total before)))
            (selection (romacs-agent-log--live-place (mark t) live under (- total before))))
        (delete-region live under)
        (romacs-agent-log--put-row (romacs-agent-log--live-text shown total (romacs-agent-log-call-depth block)) block)
        (when-let* ((pos (romacs-agent-log--live-position cursor under (length shown)))) (goto-char pos))
        (when-let* ((pos (romacs-agent-log--live-position selection under (length shown))))
          (set-marker (mark-marker) pos))))))

(defun romacs-agent-log--tool (event block)
  "Draw tool EVENT for BLOCK, nil before the call opens."
  (pcase (plist-get event :state)
    ('started (romacs-agent-log--tool-started event))
    ((or 'completed 'failed)
     (when romacs-agent-log--current
       (remhash (plist-get event :id) romacs-agent-log--current)
       (when (zerop (hash-table-count romacs-agent-log--current))
         (setq romacs-agent-log--current nil)))
     (if (and block (not (romacs-agent-log-call-ended block)))
         (romacs-agent-log--tool-ended block event)
       (romacs-agent-log--tool-unseen event)))))

(defun romacs-agent-log--work-apart ()
  "Have a blank line between words, the agent's or a quote's, and work it
does next.  One call follows another closely."
  (when (memq romacs-agent-log--root-kind '(text quote)) (romacs-agent-log--apart)))

(defun romacs-agent-log--tool-started (event)
  "Draw EVENT's call as it starts, open for what comes under it."
  (pcase-let ((`(,parent . ,depth) (romacs-agent-log--where event)))
    (if parent (romacs-agent-log--flush parent)
      (romacs-agent-log--close-stream)
      (romacs-agent-log--work-apart))
    (let* ((id (plist-get event :id))
           (input (plist-get event :input))
           (name (romacs-agent-rows-name (plist-get event :name)))
           (row (romacs-agent-log--call-row name input))
           (place (lambda () (copy-marker (if parent (romacs-agent-log-call-under parent) romacs-agent-log--end))))
           (start (funcall place)))
      (romacs-agent-log--put-row (romacs-agent-log--indent
                                  (propertize (romacs-agent-log--entry (romacs-agent-log--style-tool-row row) 'tool event)
                                              'romacs-agent-log-full (list input) 'romacs-agent-log-tool name)
                                  depth)
                                 parent)
      ;; Its row in place: what an earlier call puts after it, at the
      ;; same place, goes before it.
      (set-marker-insertion-type start t)
      (when (and id (zerop depth))
        (unless romacs-agent-log--current (setq romacs-agent-log--current (make-hash-table :test #'equal)))
        (puthash id t romacs-agent-log--current))
      (unless romacs-agent-log--blocks (setq romacs-agent-log--blocks (make-hash-table :test #'equal)))
      (puthash id (romacs-agent-log-call--make :id id :name name :input input :row row :depth depth
                                               :parent (and parent (romacs-agent-log-call-id parent))
                                               :start start :under (funcall place)
                                               :indent (1- (length (romacs-agent-log--indent "x" depth))))
               romacs-agent-log--blocks)
      (when-let* ((subagent (romacs-agent-ui--subagent-meta romacs-agent-log--session event)))
        (unless romacs-agent-log--subagents
          (setq romacs-agent-log--subagents (make-hash-table :test #'equal)))
        (puthash id subagent romacs-agent-log--subagents))
      (when-let* ((early (alist-get id romacs-agent-log--early nil nil #'equal)))
        (setf (alist-get id romacs-agent-log--early nil t #'equal) nil)
        (romacs-agent-log--live (romacs-agent-log--block id) early)))))

(defun romacs-agent-log--block-subagent (block)
  "Normalized subagent metadata retained for open call BLOCK, or nil."
  (and block romacs-agent-log--subagents
       (gethash (romacs-agent-log-call-id block) romacs-agent-log--subagents)))

(defun romacs-agent-log--goes-on-p (block)
  "Whether BLOCK's call stays open as it ends: work its harness runs under
it (a subagent, a command in the background) goes on."
  (and (or (romacs-agent-log--block-subagent block)
           (romacs-agent-log-call-task block))
       (not (romacs-agent-log-call-task-ended block))))

(defun romacs-agent-log--tool-ended (block event)
  "Draw BLOCK's call ended, as EVENT says: its row says what came of it,
RET on it shows all."
  (let ((output (or (plist-get event :output) ""))
        (failed (eq (plist-get event :state) 'failed))
        (start (romacs-agent-log-call-start block)))
    (romacs-agent-log--flush block)
    ;; What streamed as it ran gives way to the whole output.
    (when-let* ((live (romacs-agent-log-call-live block)))
      (romacs-agent-log--writing (delete-region live (romacs-agent-log-call-under block)))
      (set-marker live nil)
      ;; What a call that goes on streams next starts under its output.
      (setf (romacs-agent-log-call-live block) nil))
    ;; Some calls fill their input in only as they end.
    (when-let* ((input (plist-get event :input)))
      (setf (romacs-agent-log-call-input block) input
            (romacs-agent-log-call-row block) nil))
    (let ((full (cons (romacs-agent-log-call-input block) output)))
      (romacs-agent-log--writing
        (put-text-property start (save-excursion (goto-char start) (forward-line 1) (point)) 'romacs-agent-log-full full))
      (if failed
          (progn
            (romacs-agent-log--replace-tool-row
             block (romacs-agent-log--call-row (romacs-agent-log-call-name block) (car full) t) t)
            (romacs-agent-log--put-row (romacs-agent-log--indent (romacs-agent-log--failed-text output full)
                                                                 (romacs-agent-log-call-depth block))
                                       block))
        (romacs-agent-log--ended-row block output)
        (when-let* ((sent (romacs-agent-rows-sent (romacs-agent-log-call-name block) (car full))))
          (romacs-agent-log--sent-words block sent full))))
    (if (romacs-agent-log--goes-on-p block)
        (setf (romacs-agent-log-call-ended block) t)
      (romacs-agent-log--close-block block))))

(defun romacs-agent-log--unseen-row (name output failed)
  "The row of a call of NAME never drawn, ended with OUTPUT, FAILED or not."
  (let ((row (if failed (format "%s failed" name)
               (or (plist-get (romacs-agent-rows-texts name nil output) :ended)
                   (concat (romacs-agent-glyph 'tool) " " name " ended" (romacs-agent-rows-outcome output))))))
    (romacs-agent-log--style-tool-row row failed)))

(defun romacs-agent-log--tool-unseen (event)
  "Draw EVENT's call, ended but never drawn (it ended after the turn, or
before this chat's first record): at the end, with its output."
  (romacs-agent-log--close-stream)
  (romacs-agent-log--work-apart)
  (let* ((output (or (plist-get event :output) ""))
         (failed (eq (plist-get event :state) 'failed))
         (full (cons nil output)))
    (romacs-agent-log--put-row
     (propertize (concat (romacs-agent-log--entry
                          (romacs-agent-log--unseen-row (romacs-agent-rows-name (plist-get event :name)) output failed)
                          'tool event)
                         (if failed (romacs-agent-log--failed-text output full) ""))
                 'romacs-agent-log-full full))))

(defun romacs-agent-log--task-block (event)
  "The call EVENT, a task's, is under: by its tool's id, else its task's."
  (or (romacs-agent-log--block (plist-get event :id))
      (when-let* ((task (plist-get event :task)) (blocks romacs-agent-log--blocks))
        (catch 'found
          (maphash (lambda (_ block) (when (equal (romacs-agent-log-call-task block) task) (throw 'found block))) blocks)
          nil))))

(defun romacs-agent-log--task-text (event block subagent)
  "What task EVENT says in the transcript under BLOCK, its call, if any.
SUBAGENT progress belongs to the live view."
  (let ((state (plist-get event :state)))
    (pcase state
      ('backgrounded "moved to the background")
      ('progress (let ((activity (plist-get event :activity)))
                   (and activity (not subagent)
                        (not (and block (equal activity (romacs-agent-log-call-activity block))))
                        (format "now: %s" activity))))
      ;; Its summary, but a subagent's: its call's output, drawn, is its report.
      ((or 'completed 'failed 'stopped)
       (unless (and subagent (not block) (not (plist-get event :summary)))
         (concat (symbol-name state)
                 (when-let* ((summary (and (not (and subagent block (romacs-agent-log-call-ended block)))
                                           (plist-get event :summary))))
                   (concat ": " summary))))))))

(defun romacs-agent-log--task (session event block)
  "Draw SESSION's task EVENT under BLOCK or at the end if it is gone.
When the task ends, close an ended call or wait for its result."
  (let* ((state (plist-get event :state))
         (subagent (or (plist-get event :subagent)
                       (and block (romacs-agent-log--block-subagent block))
                       (plist-get (romacs-agent-ui-worker session (plist-get event :id)) :subagent)))
         (text (romacs-agent-log--task-text event block subagent)))
    (when block
      (when (and text (eq state 'progress)) (setf (romacs-agent-log-call-activity block) (plist-get event :activity)))
      (when (and (eq state 'started) (plist-get event :task)) (setf (romacs-agent-log-call-task block) (plist-get event :task))))
    (cond ((not text))
          ((not block) (romacs-agent-log--note event (concat (if subagent "subagent " "task ") text)))
          (t (romacs-agent-log--flush block)
             ;; Its bar is its mark.
             (romacs-agent-log--put (romacs-agent-log--indent (propertize (concat text "\n") 'face 'romacs-agent-log-note)
                                                              (1+ (romacs-agent-log-call-depth block)))
                                    block)))
    (when (and block (memq state '(completed failed stopped)))
      (if (romacs-agent-log-call-ended block)
          (romacs-agent-log--close-block block)
        (setf (romacs-agent-log-call-task-ended block) t)))))

(defun romacs-agent-log--draw-call (session event)
  "Draw SESSION's tool or task EVENT.  Return the ID of a call opened or closed.
A task can identify its call by task ID alone and outlive its tool result."
  (let* ((task (eq (plist-get event :type) 'task))
         (block (if task (romacs-agent-log--task-block event)
                  (romacs-agent-log--block (plist-get event :id))))
         (id (if block (romacs-agent-log-call-id block) (plist-get event :id))))
    (if task (romacs-agent-log--task session event block)
      (romacs-agent-log--tool event block))
    (unless (eq (null block) (null (romacs-agent-log--block id))) id)))

(defun romacs-agent-log--tool-output (event)
  "Draw EVENT, output a call streams as it runs, under its call; before
its call (Codex's first line can be), held for it, its last 64K, until
its turn ends."
  (when-let* ((text (plist-get event :text)))
    (if-let* ((block (romacs-agent-log--block (plist-get event :id))))
        (romacs-agent-log--live block text)
      (let* ((id (plist-get event :id))
             (held (concat (alist-get id romacs-agent-log--early nil nil #'equal) text)))
        (setf (alist-get id romacs-agent-log--early nil nil #'equal)
              (romacs-agent-log--live-clip held))))))

(provide 'romacs-agent-log-blocks)
;;; romacs-agent-log-blocks.el ends here
