;;; romacs-layer-text.el --- A toast's text and place as they fit  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What a message toast (romacs-layer.el) shows of its text: rows wrapped
;; at words, file names abbreviated, an ellipsis past the rows it may
;; take.  Text in, text out, measured in the root frame's columns.
;; Also the rows its window wraps that text into, and where its box is
;; clear of others: of what is asked too.

;;; Code:

(require 'romacs-chrome)
(require 'romacs-truncate)

(defcustom romacs-layer-toast-lines 2
  "Most rows a toast shows; longer text ends in an ellipsis
(*Messages* has it all)."
  :type 'natnum :group 'romacs-layer)

(defconst romacs-layer--toast-tab-width 8
  "The tab stops of a toast's text: its buffer's `tab-width', and its
shaping's, whatever the buffer the message came from.")

(defconst romacs-layer--toast-padding 10
  "A glass toast's padding: its `child-frame-border-width'.")

(defconst romacs-layer--toast-path-regexp
  "\\(?:\\`\\|[[:space:]\n\r\"'`(]\\)\\(\\(?:/\\|~[^/[:space:]\n\r\"'`)]*/\\)[^[:space:]\n\r\"'`)]*\\)"
  "A file name in a message: an absolute or home-relative one (`~/',
`~USER/'), after a space, a quote or a parenthesis.  A newline is no
`[:space:]' in a program's buffer, where a message may start.")

(defun romacs-layer--toast-width (string)
  "STRING's width in the root frame's columns as the display paints it:
a glyph the font draws wider than a cell counts as
painted, which `string-width' does not know; ASCII, and anything where
the display cannot measure, by `string-width'."
  (or (and (string-match-p "[^[:ascii:]]" string) (display-graphic-p) (fboundp 'string-pixel-width)
           (ignore-errors (ceiling (string-pixel-width string) (float (frame-char-width (romacs-chrome-root-frame))))))
      (string-width string)))

(defun romacs-layer--toast-shorten (name room)
  "NAME, a file name, at most ROOM columns where it can be: its
directories dropped from the front behind an ellipsis, then, for a basename
wider than that, the basename's middle, keeping its end."
  (if (<= (romacs-layer--toast-width name) room) name
    (let* ((head (if (string-match "\\`\\(?:/\\|~[^/]*/\\)" name) (match-string 0 name) ""))
           (dots (truncate-string-ellipsis))
           (base (file-name-nondirectory name))
           (dirs (split-string (substring (or (file-name-directory name) head) (length head)) "/" t))
           (fixed (+ (romacs-layer--toast-width head) (romacs-layer--toast-width (concat dots "/")) (romacs-layer--toast-width base)))
           (widths (mapcar (lambda (d) (1+ (romacs-layer--toast-width d))) dirs))
           (total (apply #'+ widths)))
      ;; Drop directories from the front, each measured once.
      (while (and dirs (> (+ fixed total) room))
        (setq total (- total (pop widths)) dirs (cdr dirs)))
      (if (<= (+ fixed total) room)
          (concat head dots "/" (mapconcat (lambda (d) (concat d "/")) dirs "") base)
        (let* ((lead (concat head dots "/"))
               (left (- room (romacs-layer--toast-width lead) (romacs-layer--toast-width dots)))
               (suffix (romacs-layer--toast-tail base (max 1 (/ (* 2 left) 3))))
               (front (truncate-string-to-width base (max 0 (- left (romacs-layer--toast-width suffix))))))
          (concat lead front dots suffix))))))

(defun romacs-layer--toast-tail (string columns)
  "The longest end of STRING at most COLUMNS wide as painted (one
character at least)."
  (let ((i (length string)) (used 0))
    (while (and (> i 0) (<= (+ used (char-width (aref string (1- i)))) columns))
      (setq used (+ used (char-width (aref string (1- i)))) i (1- i)))
    (substring string (min i (max 0 (1- (length string)))))))

(defun romacs-layer--untab (line)
  "LINE with each tab as the spaces to its next stop
\(`romacs-layer--toast-tab-width'), as the toast's window shows it."
  (if (not (string-search "\t" line)) line
    (pcase-let* ((width romacs-layer--toast-tab-width) (`(,first . ,parts) (split-string line "\t")) (column (string-width first)))
      ;; In parts of LINE, which keep their properties.
      (apply #'concat first
             (mapcan (lambda (part)
                       (let ((blanks (- width (% column width))))
                         (setq column (+ column blanks (string-width part)))
                         (list (make-string blanks ?\s) part)))
                     parts)))))

(defun romacs-layer--toast-path-word-p (word)
  "Whether WORD, a word of a message, is a file name (a quote or a
parenthesis before it allowed)."
  (string-match-p "\\`[\"'`(]?\\(?:/\\|~[^/[:space:]]*/\\)" word))

(defun romacs-layer--toast-rows (line columns &optional most whole)
  "LINE's rows as a window COLUMNS wide wraps it at words: a list of
strings, only the first MOST if given.  A file name too wide for a row is
shortened to fit (`romacs-layer--toast-shorten') unless WHOLE; another word
too wide is broken across rows, as the window breaks it."
  (let ((words (split-string line " ")) (most (or most most-positive-fixnum)) rows (row nil) (used 0))
    ;; A line one file name's directories make too wide for a row: cut
    ;; them there, so the line keeps one row with its basename whole.
    (let ((total -1) (widest -1) path)
      (cl-loop for tail on words
               ;; The other words alone are too wide: no cut gives one row.
               until (or whole (> (- total widest) columns))
               for width = (romacs-layer--toast-width (car tail))
               do (setq total (+ total 1 width))
               when (and (> width widest) (romacs-layer--toast-path-word-p (car tail)))
               do (setq path tail widest width))
      (when (and path (> total columns))
        (let* ((word (car path))
               (room (- columns (- total widest)))
               (lead (if (string-match "\\`[\"'`(]" word) (match-string 0 word) ""))
               (base (file-name-nondirectory (substring word (length lead)))))
          (when (>= room (+ (length lead) (romacs-layer--toast-width (concat (truncate-string-ellipsis) "/")) (romacs-layer--toast-width base)))
            (setcar path (concat lead (romacs-layer--toast-shorten (substring word (length lead)) (- room (length lead)))))))))
    (dolist (word words)
      (when (length< rows most)
        (let* ((word (if (and (not whole) (> (romacs-layer--toast-width word) columns) (romacs-layer--toast-path-word-p word))
                         (let ((lead (if (string-match "\\`[\"'`(]" word) (match-string 0 word) "")))
                           (concat lead (romacs-layer--toast-shorten (substring word (length lead)) (- columns (length lead)))))
                       word))
               (width (romacs-layer--toast-width word)))
          (cond
           ((and row (<= (+ used 1 width) columns))
            (setq row (concat row " " word) used (+ used 1 width)))
           (t (when row (push row rows))
              ;; A row takes one character even where that is too wide for it.
              (while (and (length< rows most) (length> word 1) (> (romacs-layer--toast-width word) columns))
                (let ((piece (substring word 0 (max 1 (length (truncate-string-to-width word columns))))))
                  (push piece rows)
                  (setq word (substring word (length piece)))))
              (setq row word used (romacs-layer--toast-width word)))))))
    (take most (nreverse (if row (cons row rows) rows)))))

(defun romacs-layer--toast-line (line columns most &optional whole)
  "LINE's rows, those after the first under its `wrap-prefix'; the first
MOST of a line without one.  WHOLE is as in `romacs-layer--toast-rows'."
  (cond
   ;; Whole, a line is narrower than its words, each in whole columns.
   ((<= (romacs-layer--toast-width line) columns) (list line))
   ((get-text-property 0 'wrap-prefix line) (romacs-truncate-hang line columns (lambda (line columns) (romacs-layer--toast-rows line columns nil whole))))
   (t (romacs-layer--toast-rows line columns most whole))))

(defun romacs-layer--toast-abbreviate (text)
  "TEXT, its file names abbreviated (`abbreviate-file-name')."
  (replace-regexp-in-string
   romacs-layer--toast-path-regexp
   (lambda (match) (let ((name (match-string 1 match)))
                     (replace-match (if (file-name-absolute-p name) (abbreviate-file-name name) name)
                                    t t match 1)))
   text t t))

(defun romacs-layer--toast-text (text columns &optional most)
  "TEXT as a toast COLUMNS wide shows it: its file names abbreviated
\(`abbreviate-file-name'), its lines wrapped at words into rows as the
window wraps them, a file name too wide for a row cut in its
directories, and at most MOST rows or `romacs-layer-toast-lines', the last
ending in an ellipsis where more follow, never inside a file name.  TEXT
itself when it fits unchanged; else the rows, one per line."
  (let* ((abbreviated (romacs-layer--toast-abbreviate text))
         (budget (max 1 (or most romacs-layer-toast-lines)))
         ;; A row past the budget says that more follows, and a line has one at least.
         (lines (mapcar #'romacs-layer--untab (take (1+ budget) (split-string abbreviated "\n"))))
         (rows (mapcan (lambda (line) (romacs-layer--toast-line line columns (1+ budget))) lines)))
    (cond
     ((and (equal abbreviated text) (<= (length rows) budget)
           (seq-every-p (lambda (line) (<= (romacs-layer--toast-width line) columns)) lines))
      text)
     ((<= (length rows) budget) (string-join rows "\n"))
     (t
      (let* ((kept (seq-take rows budget))
             (last (car (last kept)))
             (dots (truncate-string-ellipsis))
             (ellipsis (romacs-layer--toast-width dots))
             (words (split-string last " ")))
        ;; The last row, its words dropped from the end until the ellipsis fits;
        ;; a file name is dropped whole, never cut.
        (while (and (cdr words) (> (+ (romacs-layer--toast-width (string-join words " ")) 1 ellipsis) columns))
          (setq words (butlast words)))
        (let* ((row (string-join words " "))
               (row (if (> (+ (romacs-layer--toast-width row) 1 ellipsis) columns)
                        (if (romacs-layer--toast-path-word-p row)
                            (romacs-layer--toast-shorten row (- columns 1 ellipsis))
                          (truncate-string-to-width row (- columns 1 ellipsis)))
                      row)))
          ;; A narrow toast has no room for the ellipsis, or a path for its own.
          (string-join (append (butlast kept)
                               (list (if (> columns (1+ ellipsis))
                                         (concat (truncate-string-to-width row (- columns 1 ellipsis)) " " dots)
                                       (truncate-string-to-width row columns))))
                       "\n")))))))

(defun romacs-layer--toast-columns (text columns)
  "The columns a toast of TEXT takes, at most COLUMNS: its widest line's,
as painted."
  (min columns (max 1 (apply #'max (mapcar #'romacs-layer--toast-width (split-string text "\n"))))))

(defun romacs-layer--painted-height (rows &optional buffer)
  "The pixels of ROWS, strings one under another, painted as in BUFFER.
Without one it is in the frame's font.
A glyph of another font can make a row taller than plain text is.  Without a
host's layout to measure it is a line for each."
  (with-work-buffer
    (work-buffer--prepare-pixelwise (string-join rows "\n") buffer)
    (setq-local line-spacing (if buffer (buffer-local-value 'line-spacing buffer) 0))
    (condition-case nil (cdr (buffer-text-pixel-size nil nil t))
      (error (* (frame-char-height) (length rows))))))

(defun romacs-layer--toast-height (frame text columns)
  "The pixels TEXT, cut to its rows, takes in toast FRAME as its window wraps it.
A glyph of another font can make a row taller than FRAME's line.  Without a
host's layout to measure it is its lines in rows of COLUMNS."
  (let ((ch (frame-char-height frame)))
    (max ch (condition-case nil (cdr (window-text-pixel-size (frame-root-window frame)))
              (error (* ch (apply #'+ (mapcar (lambda (line) (max 1 (ceiling (string-width line) (float columns))))
                                              (split-string text "\n")))))))))

(defun romacs-layer--box (frame)
  "The box of child FRAME on its parent, (LEFT TOP RIGHT BOTTOM) in pixels."
  (pcase-let ((`(,left . ,top) (frame-position frame)))
    (list left top (+ left (frame-pixel-width frame)) (+ top (frame-pixel-height frame)))))

(defun romacs-layer--clear-top (box boxes gap)
  "The top of BOX once moved down, GAP below each of BOXES it meets in turn.
Each is as `romacs-layer--box' has it."
  (pcase-let* ((`(,left ,top ,right ,bottom) box) (height (- bottom top)))
    (pcase-dolist (`(,x ,y ,end ,floor) boxes top)
      (when (and (< left end) (< x right) (< top floor) (< y (+ top height)))
        (setq top (+ floor gap))))))

(defvar romacs-layer--question nil
  "The question the next key answers, or nil.  Its toast stays, on top.")

(defvar romacs-layer--question-depths (make-hash-table :test #'eq :weakness 'key)
  "The `recursion-depth' each question was asked at, by its very string.")

(defun romacs-layer--ask (text)
  "Make TEXT the question the next key answers, and return the last one.
Asked again, that very string is still of the depth it was first asked at."
  (when (and text (not (gethash text romacs-layer--question-depths)))
    (puthash text (recursion-depth) romacs-layer--question-depths))
  (prog1 romacs-layer--question (setq romacs-layer--question text)))

(defun romacs-layer-question-reads-p ()
  "Whether the next key is the question's, not of a prompt or edit begun since."
  (and romacs-layer--question
       (eql (gethash romacs-layer--question romacs-layer--question-depths) (recursion-depth))))

(defvar romacs-layer-question-hook nil
  "Run when a question by key shows, again or anew, and when it has ended.
`romacs-layer-question-reads-p' then says whether one has the next key.")

(defun romacs-layer--question-p (toast)
  "Whether TOAST shows the question the next key answers."
  (and romacs-layer--question (equal romacs-layer--question (nth 3 toast))))

(defvar-local romacs-layer-choice nil "Whether this card offers choices that toasts must leave clear.")

(defun romacs-layer--asked (root &optional card)
  "ROOT's prompt, or t for a question or a choice on CARD."
  (let ((host (romacs--minibuffer-host root)))
    (or (and host (frame-visible-p host) host) (and romacs-layer--question t)
        (and card (buffer-local-value 'romacs-layer-choice (window-buffer (frame-root-window card)))))))

(defun romacs-layer--toast-obstacles (toast root question)
  "The boxes TOAST keeps off on ROOT, from the top down: the prompt and, for a
passive one, QUESTION, that toast's frame, and the cards showing choices."
  (let* ((asked (romacs-layer--asked root))
         (cards (unless (romacs-layer--question-p toast)
                  (seq-filter (lambda (frame)
                                (and (eq (frame-parent frame) root) (eq (frame-parameter frame 'romacs-popup-kind) 'card)
                                     (or asked (romacs-layer--asked root frame)))) (visible-frame-list)))))
    (when (and question (not (romacs-layer--question-p toast))) (push question cards))
    (sort (mapcar #'romacs-layer--box (if (framep asked) (cons asked cards) cards)) :key #'cadr)))

(provide 'romacs-layer-text)
;;; romacs-layer-text.el ends here
