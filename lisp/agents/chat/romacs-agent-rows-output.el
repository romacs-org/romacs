;;; romacs-agent-rows-output.el --- Read and summarize tool output -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The chat and tool renderers share one bound on how much of an answer
;; to inspect.  Summaries describe the answer and leave its text intact.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'romacs-agent-ui-marks)
(require 'romacs-quantity)
(require 'romacs-truncate)

;;; Bounded text

(defconst romacs-agent-rows-read-limit (* 1024 1024)
  "The most characters of a tool's output the chat reads on the main VM.
A longer output is read at its first or last this many only, and its
row says its size, not what its renderer would read in it: drawing a
call costs the same however much it answered.  RET shows all of it.")

(defun romacs-agent-rows-readable-p (text)
  "Whether TEXT is short enough for the chat to read whole
\(`romacs-agent-rows-read-limit')."
  (or (not (stringp text)) (<= (length text) romacs-agent-rows-read-limit)))

(defun romacs-agent-rows-clip (text)
  "TEXT as far as the chat reads it: whole, or its first
`romacs-agent-rows-read-limit' characters."
  (if (romacs-agent-rows-readable-p text) text (substring text 0 romacs-agent-rows-read-limit)))

(defun romacs-agent-rows-size (text)
  "How long TEXT is, as a row says it: \"9.7M characters\"."
  (format "%s characters" (file-size-human-readable (length text) 'si)))

(defconst romacs-agent-rows--widest 240
  "The most columns of a value a row is given: no row is drawn wider.")

(defun romacs-agent-rows--lines (text)
  "How many lines TEXT spans, a string's, 0 for none; past
`romacs-agent-rows-read-limit', how many its first part spans."
  (if (or (not (stringp text)) (string-empty-p text)) 0
    (with-temp-buffer
      (insert (romacs-agent-rows-clip text))
      (max 1 (count-lines (point-min) (point-max))))))

(defun romacs-agent-rows-extent (text)
  "How much TEXT holds, as a row says it: its lines, or its size past
`romacs-agent-rows-read-limit'."
  (if (romacs-agent-rows-readable-p text)
      (romacs-counted (romacs-agent-rows--lines text) "line")
    (romacs-agent-rows-size text)))

(defun romacs-agent-rows-glimpse (text limit &optional width blanks)
  "TEXT's first LIMIT lines, and how many lines it
spans without its trailing BLANKS (characters, line breaks unless
given): (LINES . COUNT).  WIDTH, when given, cuts each line to as many
characters, read no further.  TEXT is read as `romacs-agent-rows-clip'
has it, walked by the buffer's own motion, never split whole in Lisp;
past the bound COUNT is nil."
  (with-temp-buffer
    (insert (romacs-agent-rows-clip text))
    (skip-chars-backward (or blanks "\n"))
    (narrow-to-region (point-min) (point))
    (let ((count (count-lines (point-min) (point-max)))
          (cut (lambda (start end) (buffer-substring start (if width (min end (+ start width)) end)))))
      (goto-char (point-min))
      (cons (cl-loop repeat (min limit count)
                     collect (prog1 (funcall cut (line-beginning-position) (line-end-position))
                               (forward-line 1)))
            (and (romacs-agent-rows-readable-p text) count)))))

;;; JSON records

(defun romacs-agent-rows--get (table key)
  "TABLE's KEY when TABLE is a hash table, whatever it holds, else nil."
  (and (hash-table-p table) (gethash key table)))

(defun romacs-agent-rows--field (table key)
  "TABLE's KEY when TABLE is a hash table and KEY holds a string."
  (let ((value (romacs-agent-rows--get table key)))
    (and (stringp value) value)))

(defun romacs-agent-rows--said (table key)
  "TABLE's KEY when it says something: a string, not a blank one."
  (let ((value (romacs-agent-rows--field table key)))
    (and value (not (string-blank-p value)) value)))

(defun romacs-agent-rows--json-value (output)
  "Decode OUTPUT when it fits the read limit, treating false and null as nil."
  (when (and (stringp output) (romacs-agent-rows-readable-p output))
    (ignore-errors (json-parse-string output :null-object nil :false-object nil))))

(defun romacs-agent-rows--json (output)
  "OUTPUT read as a JSON object, or nil; unread past
`romacs-agent-rows-read-limit'."
  (let ((value (romacs-agent-rows--json-value output)))
    (and (hash-table-p value) value)))

(defun romacs-agent-rows--records (output key)
  "Return the object records from OUTPUT's JSON array at KEY, in order."
  (let ((items (romacs-agent-rows--get (romacs-agent-rows--json output) key)))
    (and (vectorp items) (seq-filter #'hash-table-p items))))

;;; Details and summaries

(defun romacs-agent-rows--dim (text)
  (propertize text 'face 'romacs-agent-dim))

(defun romacs-agent-rows--format-part (part)
  "Render one detail PART for `romacs-agent-rows-format-summary', or nil."
  (pcase part
    ((or `nil "") nil)
    ((pred stringp) part)
    (`(:count ,n ,one . ,many) (romacs-counted n one (car many)))
    (`(,text . ,(and (pred integerp) width))
     (when text
       (let ((s (if (stringp text) text (format "%s" text))))
         (unless (string-empty-p s)
           (truncate-string-to-width s width nil nil "…")))))))

(defun romacs-agent-rows-format-summary (head &rest parts)
  "Format a chat row as HEAD followed by dimmed ` · '-separated PARTS.
Each element of PARTS is omitted when nil or empty, kept as a string,
or decoded from a declarative spec:
  (TEXT . WIDTH)        non-empty TEXT truncated to WIDTH columns with `…'
  (:count N ONE [MANY]) singular/plural count via `romacs-counted'."
  (let ((items (delq nil (mapcar #'romacs-agent-rows--format-part parts))))
    (if items
        (concat head (romacs-agent-rows--dim (concat " · " (string-join items " · "))))
      head)))

(defun romacs-agent-rows--spec-part (spec input record)
  "Resolve one declarative SPEC part against INPUT and output RECORD."
  (pcase spec
    (`(:in ,key . ,rest)
     (let ((val (romacs-agent-rows--get input key)))
       (if (car rest) (cons val (car rest)) (and (stringp val) val))))
    (`(:out ,key . ,rest)
     (let ((val (romacs-agent-rows--get record key)))
       (if (car rest) (cons val (car rest)) (and (stringp val) val))))
    (`(:count-out ,key ,one . ,many)
     (let ((val (romacs-agent-rows--get record key)))
       (list :count (cond ((vectorp val) (length val)) ((integerp val) val) (t 0))
             one (car many))))
    (_ spec)))

(defun romacs-agent-rows-format-spec (spec input &optional output)
  "Format a chat row from declarative SPEC `(HEAD . PARTS)' for INPUT and OUTPUT.
Each element of PARTS is passed to `romacs-agent-rows-format-summary' after
expanding:
  (:in KEY [WIDTH])           field KEY from INPUT, truncated to WIDTH if given
  (:out KEY [WIDTH])          field KEY from JSON OUTPUT, truncated to WIDTH
  (:count-out KEY ONE [MANY]) vector length or integer at KEY in JSON OUTPUT."
  (let ((record (and output (romacs-agent-rows--json output))))
    (apply #'romacs-agent-rows-format-summary
           (car spec)
           (mapcar (lambda (part) (romacs-agent-rows--spec-part part input record))
                   (cdr spec)))))

(defun romacs-agent-rows--value-words (value)
  "Describe JSON VALUE in the details of a tool's answer."
  (cond ((stringp value)
         (if (string-search "\n" value)
             (concat "\n" (replace-regexp-in-string "^" "  " (string-trim-right value)))
           value))
        ((numberp value) (number-to-string value))
        ((eq value t) "yes")
        ((vectorp value)
         (if (cl-every (lambda (item) (or (stringp item) (numberp item))) value)
             (mapconcat (lambda (item) (format "%s" item)) value ", ")
           (romacs-counted (length value) "item")))
        ((hash-table-p value) (romacs-counted (hash-table-count value) "field"))))

(defun romacs-agent-rows-words (output)
  "OUTPUT, a tool's answer, as words: a JSON object's keys and values a
line each (a text of several lines in full under its key, a list as its
items, or how many when they are records), any other text as it is."
  (if-let* ((record (romacs-agent-rows--json output)))
      (string-join
       (cl-loop for key being the hash-keys of record using (hash-values value)
                for said = (romacs-agent-rows--value-words value)
                when (and said (not (string-empty-p said)))
                collect (concat (romacs-agent-rows--dim (concat key "  ")) said))
       "\n")
    (or output "")))

(defun romacs-agent-rows--record-said (record)
  "What RECORD, a JSON object a call answered, came to: its status or
state and its title, name or id, else how many fields it has."
  (let ((state (or (romacs-agent-rows--field record "status") (romacs-agent-rows--field record "state")))
        (what (seq-some (lambda (key) (romacs-agent-rows--field record key)) '("title" "name" "id"))))
    (if (or state what)
        (string-join (delq nil (list state (and what (romacs-first-line what 48))))
                     " · ")
      (romacs-counted (hash-table-count record) "field"))))

(defun romacs-agent-rows--text-said (output)
  "What OUTPUT, a text, came to: its one line's first clause, if that has a
word, without the tool's own name the row says already; else how many lines."
  (let* ((count (romacs-agent-rows--lines output))
         (line (if (= count 1) (romacs-first-line output) ""))
         (clause (car (split-string (substring line 0 (min (length line) 200)) " *[(;]"))))
    (if (string-match-p "[[:alnum:]]" clause) (romacs-truncate (string-trim clause) 48)
      (romacs-counted count "line"))))

(defun romacs-agent-rows-outcome (output)
  "What OUTPUT, a call's answer, came to as a row says it after the call,
after a dim dot: a JSON object's error, in the error face; else its
status or state and its title, name or id, else how many fields it has;
a list's length; a text's one line, else how many lines; nothing for no
output."
  (if (not (romacs-agent-rows-readable-p output))
      (romacs-agent-rows--dim (concat " · " (romacs-agent-rows-size output)))
    (let* ((value (and (stringp output) (string-match-p "\\`[ \t\n]*[[{]" output)
                       (romacs-agent-rows--json-value output)))
           (error (romacs-agent-rows--field value "error"))
           (said (cond (error nil)
                       ((hash-table-p value) (romacs-agent-rows--record-said value))
                       ((vectorp value) (romacs-counted (length value) "item"))
                       ((or (not (stringp output)) (not (string-match-p "[^ \t\n\r]" output))) nil)
                       (t (romacs-agent-rows--text-said output)))))
      (cond (error (concat (romacs-agent-rows--dim " · ") (propertize (romacs-first-line error) 'face 'romacs-agent-error)))
            ((or (null said) (string-empty-p said)) "")
            (t (romacs-agent-rows--dim (concat " · " said)))))))

(provide 'romacs-agent-rows-output)
;;; romacs-agent-rows-output.el ends here
