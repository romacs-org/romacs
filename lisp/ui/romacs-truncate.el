;;; romacs-truncate.el --- Truncate text within its width  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `truncate-string-to-width' with an ellipsis wider than END-COLUMN
;; returns all of its string and the ellipsis.  A caller whose width can
;; be that narrow uses `romacs-truncate', which leaves the ellipsis out.

;;; Code:

(require 'mule-util)
(require 'subr-x)

;;; Whole characters

;; What is drawn as one character can be several: a mark on its letter, a
;; flag's two halves, people joined into one emoji.  `string-width' knows
;; the width of a whole one only, so a text is measured one at a time.

(defconst romacs-truncate--not-plain "[^ -~\u00a1-\u00a8\u00aa-\u00ac\u00af-\u02ff\u0370-\u0482\u048a-\u052f\u2010-\u2027]"
  "A character that may join the one beside it, or take other than one column.")

(defun romacs-truncate--walk (text width step)
  "Step over TEXT's whole characters while WIDTH columns show them.
They are those that cursor motion deletes, from TEXT's start for a STEP of
1, from its end for -1.  Return (SHOWN . OVER): where the last one shown
ends, and where the first without room does, nil when there is room for all."
  (let* ((caller (current-buffer)) (forward (> step 0))
         (at (if forward 0 (length text))) (last (- (length text) at))
         (shown at) (used 0) over)
    (with-work-buffer
      (insert (substring-no-properties text))
      (while (not (or over (= at last)))
        (goto-char (1+ at))
        (let* ((next (+ at (romacs--grapheme-char-count step)))
               ;; A tab's width, among others, is the caller's.
               (columns (with-current-buffer caller
                          (string-width (substring text (min at next) (max at next))))))
          (if (> (+ used columns) width) (setq over next)
            (when (> columns 0) (setq used (+ used columns) shown next))
            (setq at next)))))
    (cons shown over)))

(defun romacs-truncate--settled (text)
  "Where TEXT's whole characters begin, whatever comes before TEXT.
Its first can be a part, a mark or a joiner goes with what is before it,
and a row of flags pairs up from its start."
  (let ((at 0) (length (length text)) settled)
    (with-work-buffer
      (insert (substring-no-properties text))
      (while (not (or settled (= at length)))
        (goto-char (1+ at))
        (setq at (+ at (romacs--grapheme-char-count 1)))
        (let ((last (aref text (1- at))))
          (setq settled (not (or (zerop (char-width last)) (<= #x1f1e6 last #x1f1ff)))))))
    at))

(defun romacs-truncate--plain-p (text)
  "Whether each character of TEXT stands alone and takes one column."
  (and (not (string-match-p romacs-truncate--not-plain text))
       (= (string-width text) (length text))))

(defun romacs-truncate--cut (text width more)
  "Where to cut TEXT to show its start in WIDTH columns, nil if it all fits.
With MORE to come after TEXT, `more' if that is needed to tell."
  (let ((probe (min (length text) (1+ width))))
    (if (romacs-truncate--plain-p (substring text 0 probe))
        (cond ((> probe width) width) (more 'more))
      (pcase-let ((`(,shown . ,over) (romacs-truncate--walk text width 1)))
        ;; The last one of a part can go on after it.
        (cond ((and over (not (and more (= over (length text))))) shown) (more 'more))))))

(defun romacs-truncate--cut-start (text width more)
  "Where to cut TEXT to show its end in WIDTH columns, nil if it all fits.
With MORE to come before TEXT, `more' if that is needed to tell."
  (let* ((length (length text)) (probe (min length (1+ width))))
    (if (romacs-truncate--plain-p (substring text (- length probe)))
        (cond ((> probe width) (- length width)) (more 'more))
      (pcase-let ((`(,shown . ,over) (romacs-truncate--walk text width -1)))
        (cond ((and over (not (and more (< over (romacs-truncate--settled text))))) shown) (more 'more))))))

(defun romacs-truncate--widening (length width try)
  "What TRY says of a part of a text LENGTH characters long, given how many
the part has and whether the text has more.  A part begins at what WIDTH
columns mostly take, and doubles while TRY says `more'."
  (let ((part (+ width 32)) (answer 'more))
    (while (eq answer 'more)
      (setq answer (funcall try (min part length) (< part length))
            part (* 2 part)))
    answer))

(defun romacs-truncate--end (string width &optional from)
  "Where what WIDTH columns show of STRING ends, nil if it all fits.
FROM is where a whole character of STRING begins, its start by default."
  (let* ((from (or from 0)) (width (max 0 width))
         (cut (romacs-truncate--widening
               (- (length string) from) width
               (lambda (part more)
                 (romacs-truncate--cut (substring string from (+ from part)) width more)))))
    (and cut (+ from cut))))

(defun romacs-truncate--end-before (string width dots)
  "Where STRING ends with DOTS after it in WIDTH columns, nil if it all fits."
  (when-let* ((end (romacs-truncate--end string (- width (string-width dots)))))
    (and (romacs-truncate--end string (- width (string-width (substring string 0 end))) end) end)))

;;; Cutting to a width

;;;###autoload
(defun romacs-truncate-head (string width)
  "The start of STRING in at most WIDTH columns, no joined character split.
A STRING that fits is returned itself."
  (if-let* ((end (romacs-truncate--end string width))) (substring string 0 end) string))

(defun romacs-truncate--tail (string width)
  "The end of STRING in at most WIDTH columns, no joined character split.
A STRING that fits is returned itself."
  (let* ((width (max 0 width)) (length (length string))
         (start (romacs-truncate--widening
                 length width
                 (lambda (part more)
                   (let ((cut (romacs-truncate--cut-start (substring string (- length part)) width more)))
                     (if (integerp cut) (+ (- length part) cut) cut))))))
    (if start (substring string start) string)))

(defun romacs-truncate--dots (width)
  "The ellipsis of a text cut to WIDTH columns, empty without room for more."
  (let ((dots (truncate-string-ellipsis)))
    (if (> width (string-width dots)) dots "")))

(defun romacs-truncate--elide (string width)
  "The start of STRING and an ellipsis in at most WIDTH columns."
  (let ((dots (romacs-truncate--dots width)))
    (concat (romacs-truncate-head string (- width (string-width dots))) dots)))

;;;###autoload
(defun romacs-truncate (string width &optional padding)
  "STRING in at most WIDTH columns, a cut one ending in an ellipsis when
WIDTH leaves room for more than that.  PADDING, a character, fills a
shorter STRING to WIDTH."
  (let* ((dots (romacs-truncate--dots width))
         (end (romacs-truncate--end-before string width dots))
         (cut (if end (concat (substring string 0 end) dots) string)))
    (if padding (concat cut (make-string (max 0 (- width (string-width cut))) padding)) cut)))

;;;###autoload
(defun romacs-truncate-start (string width)
  "The end of STRING in at most WIDTH columns, a cut one starting with an
ellipsis when WIDTH leaves room for more than that."
  (if (eq (romacs-truncate--tail string width) string) string
    (let ((dots (romacs-truncate--dots width)))
      (concat dots (romacs-truncate--tail string (- width (string-width dots)))))))

;;;###autoload
(defun romacs-truncate-mark (string end dots)
  "STRING up to END, then DOTS in the face of the character they follow."
  (let ((face (get-text-property (max 0 (1- end)) 'face string)))
    (concat (substring string 0 end) (if face (propertize dots 'face face) dots))))

(defconst romacs-truncate--separators "\\(?:[ \t]+[^[:alnum:] \t]+\\)*[ \t:,;·]*"
  "What an ellipsis does not follow.  A sign that ends a word, as in C++, stays.")

(defun romacs-truncate--word-end (head next half)
  "Where the last whole word of HEAD ends, NEXT the character after HEAD.
HEAD's end, inside a word, if none ends past HALF its columns."
  (let ((space (and (not (memq next '(?\s ?\t ?\n)))
                    (string-match-p "[[:space:]]+[^[:space:]]*\\'" head))))
    (if (and space (> (string-width (substring head 0 space)) half)) space (length head))))

;;;###autoload
(defun romacs-truncate-words (string width)
  "STRING in at most WIDTH columns, cut after a word if one ends past half
of them, without the separators there.  The ellipsis has the face of what
it follows."
  (let* ((dots (romacs-truncate--dots width)) (end (romacs-truncate--end-before string width dots)))
    (if (or (null end) (string-empty-p dots)) (substring string 0 end)
      (let* ((head (substring string 0 end))
             (words (substring head 0 (romacs-truncate--word-end head (aref string end) (/ width 2))))
             (said (string-trim-right words romacs-truncate--separators)))
        ;; A row that is only its key so far, a sign, keeps it.
        (when (string-empty-p said) (setq said (string-trim-right words)))
        (romacs-truncate-mark string (length said) dots)))))

;;;###autoload
(defun romacs-truncate-hang (line columns wrap)
  "LINE's rows in COLUMNS, a list, as WRAP, called with both, breaks it.
Those after the first start with the `wrap-prefix' LINE has, if a string."
  (let* ((rows (or (funcall wrap line columns) (list "")))
         (prefix (and (length> line 0) (get-text-property 0 'wrap-prefix line)))
         (room (- columns (if (stringp prefix) (string-width prefix) columns))))
    (cond ((or (null (cdr rows)) (<= room 0)) rows)
          ;; Rows that break inside a word do not join with spaces.
          ((seq-some (lambda (word) (> (string-width word) columns)) (split-string line))
           (setq rows (funcall wrap line room))
           (cons (car rows) (mapcar (lambda (row) (concat prefix row)) (cdr rows))))
          (t (cons (car rows) (mapcar (lambda (row) (concat prefix row))
                                      (funcall wrap (string-join (cdr rows) " ") room)))))))

;;;###autoload
(defun romacs-truncate-middle (name width)
  "NAME in at most WIDTH columns, its middle elided and its extension kept."
  (if (eq (romacs-truncate-head name width) name) name
    (let* ((extension (file-name-extension name t))
           (stem (file-name-sans-extension name))
           (dots (truncate-string-ellipsis))
           (room (- width (string-width extension) (string-width dots))))
      (if (< room 2) (romacs-truncate name width)
        (concat (romacs-truncate-head stem (ceiling room 2)) dots
                (romacs-truncate--tail stem (/ room 2)) extension)))))

;;; One line of a longer text

(defconst romacs-truncate--said "[^ \t\n\r\f]" "A character that says something.")

;;;###autoload
(defun romacs-first-line (text &optional width)
  "TEXT's first line that says something, trimmed, or the empty string.
WIDTH cuts it to as many columns.  No more than 4096 characters of a line
are read, however long TEXT is."
  (let* ((text (or text ""))
         (from (or (string-match-p romacs-truncate--said text) (length text)))
         (head (substring text from (min (length text) (+ from 4096))))
         (line (string-trim-right (substring head 0 (string-search "\n" head)))))
    (if width (romacs-truncate line width) line)))

;;;###autoload
(defun romacs-one-line (text width)
  "TEXT on one line of at most WIDTH columns, a space for each run of blanks.
No more of TEXT is read than WIDTH shows, however long it is."
  (let* ((text (or text "")) (width (max 0 width))
         (from (or (string-match-p romacs-truncate--said text) (length text)))
         line cut)
    (setq cut (romacs-truncate--widening
               (- (length text) from) width
               (lambda (part more)
                 (let ((to (+ from part)))
                   (setq line (string-join (split-string (substring text from to)) " "))
                   (romacs-truncate--cut line width (and more (string-match-p romacs-truncate--said text to)))))))
    (if cut (romacs-truncate--elide line width) line)))

(provide 'romacs-truncate)
;;; romacs-truncate.el ends here
