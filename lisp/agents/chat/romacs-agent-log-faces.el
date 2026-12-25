;;; romacs-agent-log-faces.el --- A chat's reply faced as it streams  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A reply streaming into a chat (romacs-agent-log.el) gets its Markdown
;; faces as it comes, not at its end: once a batch of its text is in
;; (just before the redisplay that draws it, `pre-redisplay-functions',
;; so the text and its faces are laid out in one cycle), it is read
;; as a document from a top-level block before where it last ended, and
;; the blocks from there written again (`romacs-markdown-fontify-region'
;; with FROM): a batch costs what its last blocks hold, however long the
;; reply.  Plain words after plain text need no batch, and code in an open
;; fence is faced as such, unread, until a line may close it.  Its end refaces
;; what is left.  Should faces fail, the reply keeps its text and says so
;; under it; it is not faced again.  A table is drawn as a grid once
;; it has ended, a whole line and text after it
;; (`romacs-agent-log-tables-draw'), not at the reply's end.

;;; Code:

(require 'romacs-agent-glyphs)
(require 'romacs-agent-log-core)
(require 'romacs-agent-log-tables)
(require 'romacs-agent-log-thinking)
(require 'romacs-markdown)

(defface romacs-agent-log-prose '((t))
  "What a chat reads in.  Give it a family, or let it inherit
`variable-pitch', for proportional words in the chats opened from then on:
code, tables, tool rows and the cards keep the frame's font.")

(defconst romacs-agent-log-faces--fixed
  '(romacs-markdown-code romacs-markdown-code-block romacs-markdown-table romacs-markdown-html
    romacs-agent-log-tool romacs-agent-log-tool-failed romacs-agent-log-output romacs-agent-log-denied
    romacs-agent-log-rule romacs-ui-rule romacs-ui-card-note romacs-ui-card-key)
  "The faces whose text keeps the frame's font whatever prose reads in.")

(defun romacs-agent-log-faces-set-prose ()
  "Give the current chat `romacs-agent-log-prose''s family, if it has one.
It goes under all text as the default's: a reply streams without a face."
  (unless (eq (face-attribute 'romacs-agent-log-prose :family nil t) 'unspecified)
    (let ((family (face-attribute 'default :family)))
      (setq romacs-agent-log--chrome-face (list :family family))
      (face-remap-add-relative 'default 'romacs-agent-log-prose)
      (dolist (face romacs-agent-log-faces--fixed)
        (face-remap-add-relative face :family family)))))

(defvar-local romacs-agent-log-faces--current nil
  "Where the streaming reply's faces may next change, a marker: the start
of a top-level block, before which its faces are final; nil for its
start.")

(defvar-local romacs-agent-log-faces--end nil
  "A marker at where the reply's text ended when it was last faced, or
nil.")

(defvar-local romacs-agent-log-faces--whole nil
  "Whether the streaming reply defines a link reference, so it is read
whole each time: a reference anywhere in it may name that definition.")

(defvar-local romacs-agent-log-faces--fence nil
  "The open fence, in no list or quote, that the reply ended in when last
faced, (MARKER . LANGUAGE): where its code starts and its language's
name; or nil.")

(defconst romacs-agent-log-faces--fence-mark "^ \\{0,3\\}\\(?:```\\|~~~\\)"
  "What a line that opens or closes a fence outside lists and quotes
starts with.")

(defconst romacs-agent-log-faces--label
  "^[ \t]*\\(?:\\(?:>\\|[-*+]\\|[0-9]+[.)]\\)[ \t]*\\)*\\(\\[\\(?:[^]\\\\]\\|\\\\.\\)+\\]\\):"
  "A line that may open a link definition: `[label]:' after spaces and
quote or list markers, its label across lines if need be.")

(defun romacs-agent-log-faces--defines-p (beg end)
  "Whether BEG..END, just faced, defines a link reference: a line opening
with `[label]:' that the parse faced as a definition (its URL face), so
none in code or inline; with no URL face, one outside code."
  (let ((url (alist-get 'url romacs-markdown-faces)) (found nil))
    (save-excursion
      (goto-char beg)
      (while (and (not found) (re-search-forward romacs-agent-log-faces--label end t))
        (let ((faces (ensure-list (get-text-property (match-beginning 1) 'face))))
          (setq found (if url (memq url faces)
                        (not (or (memq 'romacs-markdown-code-block faces) (memq 'romacs-markdown-code faces))))))))
    found))

(defvar-local romacs-agent-log-faces--failed nil
  "Why the streaming reply's faces failed, or nil.")

(defvar-local romacs-agent-log-faces--due nil
  "Non-nil while text streamed into the reply waits for its faces, given
just before the next redisplay of a window showing it.")

(defun romacs-agent-log-faces--line-end (end)
  "END, a reply's, or after the newline there, which is faced with it."
  (if (eq (char-after end) ?\n) (1+ end) end))

(defun romacs-agent-log-faces--read (start end)
  "Face START..END, read as a document from the top-level block its faces
may change from, the blocks from the one before where it last ended
written again."
  (let* ((read-from (or romacs-agent-log-faces--current start))
         (face-end (romacs-agent-log-faces--line-end end))
         (from (if romacs-agent-log-faces--whole
                   ;; Read whole: a definition reaches back as well.
                   (progn (romacs-markdown-fontify-region start face-end nil (or romacs-agent-log-faces--end t)) start)
                 (romacs-markdown-fontify-region read-from face-end romacs-agent-log-faces--end t))))
    ;; A definition just read: whole from now on, and now.
    (when (and (not romacs-agent-log-faces--whole)
               (romacs-agent-log-faces--defines-p read-from face-end))
      (setq romacs-agent-log-faces--whole t
            ;; Its grids back to their Markdown, read with the rest.
            end (romacs-agent-log-tables-restore start end))
      (romacs-markdown-fontify-region start (romacs-agent-log-faces--line-end end) nil t)
      (setq from start))
    (setq romacs-agent-log-faces--current (set-marker (or romacs-agent-log-faces--current (make-marker)) from)
          romacs-agent-log-faces--end (set-marker (or romacs-agent-log-faces--end (make-marker)) end))))

(defun romacs-agent-log-faces--front-matter-open-p (blocks)
  "Whether the reply just faced, BLOCKS read from it, opens with front
matter not closed yet: a line that closes it makes all before it YAML."
  (pcase (car blocks)
    (`(rule ,start . ,_)
     (and (= start romacs-agent-log-faces--current)
          (save-excursion (goto-char start) (looking-at-p "---[ \t\r]*\n[ \t\r]*[^ \t\r\n]"))))))

(defun romacs-agent-log-faces--open-fence ()
  "The fence the reply, just faced, ends in (`romacs-agent-log-faces--fence')."
  (let* ((end (romacs-agent-log-faces--line-end (marker-position romacs-agent-log-faces--end)))
         (blocks (romacs-markdown-blocks romacs-agent-log-faces--current end)))
    (pcase (car (last blocks))
      (`(code ,start ,_ . ,plist)
       (let ((body (plist-get plist :body)))
         (and (eql (plist-get plist :depth) 0) (= (cdr body) end)
              (not (romacs-agent-log-faces--front-matter-open-p blocks))
              ;; Without its face, code already coloured is not known.
              (alist-get 'code-block romacs-markdown-faces)
              (save-excursion (goto-char start) (forward-line 0) (looking-at-p romacs-agent-log-faces--fence-mark))
              (cons (copy-marker (car body)) (plist-get plist :language))))))))

(defun romacs-agent-log-faces--reface (start end)
  "Face START..END, the streaming reply, from where its faces may change:
in an open fence only the code that came, else read as Markdown
\(`romacs-agent-log-faces--read'); keep why, should it fail."
  (unless romacs-agent-log-faces--failed
    ;; Its last line may have grown into a fence's.
    (let* ((marks (save-excursion (goto-char (or romacs-agent-log-faces--end start)) (forward-line 0)
                                  (re-search-forward romacs-agent-log-faces--fence-mark end t)))
           (fence (and (not marks) romacs-agent-log-faces--fence)))
      (condition-case err
          (romacs-agent-log--writing
            (if (not fence) (romacs-agent-log-faces--read start end)
              (romacs-markdown-fontify-open-fence (cdr fence) (marker-position (car fence))
                                                  (romacs-agent-log-faces--line-end end) romacs-agent-log-faces--end)
              (set-marker romacs-agent-log-faces--end end)))
        (error (setq romacs-agent-log-faces--failed (error-message-string err))
               (message "The chat's reply is shown without its faces: %s" romacs-agent-log-faces--failed)))
      (unless (or fence romacs-agent-log-faces--failed)
        (romacs-agent-log-faces--draw-tables)
        (setq romacs-agent-log-faces--fence (and marks (romacs-agent-log-faces--open-fence)))))))

(defun romacs-agent-log-faces--draw-tables ()
  "Draw the tables that have ended in the reply just faced.
Such a table is whole: never read as Markdown again.  Not in a reply
read whole, faced again from its start as Markdown: its tables are drawn
at its end."
  (unless romacs-agent-log-faces--whole
    (when-let* ((drawn (with-demoted-errors "The chat's table is shown as written: %S"
                         (romacs-agent-log-tables-draw romacs-agent-log-faces--current romacs-agent-log-faces--end t))))
      (set-marker romacs-agent-log-faces--current drawn))))

(defun romacs-agent-log-faces--batch (buffer)
  "Face what streamed into BUFFER's reply since its last batch."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (romacs-agent-log-faces--settle)
      (when-let* ((stream (romacs-agent-log--reply-stream)))
        (romacs-agent-log-faces--reface (romacs-agent-log-stream-start stream) (romacs-agent-log-stream-at stream))))))

(defun romacs-agent-log-faces--plain-p ()
  "Whether what streamed since the reply was last faced is words that can
change no face: plain characters (no Markdown opens, closes or escapes
with them, nor a dot that starts a host name), starting at a word's
boundary, after text with no face, on a line a paragraph already held
when last faced (a letter first), outside a reply
read whole for its link definitions, with code known by its face.  It
is faced as it is, and the reply's faces end there.  Most of a stream
is that."
  (when-let* ((stream (romacs-agent-log--reply-stream)))
    (let ((at (romacs-agent-log-stream-at stream))
          (end romacs-agent-log-faces--end))
      (and end (< end at) (not romacs-agent-log-faces--whole)
           (null (get-text-property (1- end) 'face))
           (let ((new (buffer-substring-no-properties end at)))
             (and (not (string-match-p "[^[:alnum:] ,.;'?!\"-]" new))
                  (not (string-match-p "\\.[[:alnum:]]" new))
                  (or (eq (char-before end) ?\s) (eq (aref new 0) ?\s))))
           ;; Its line a paragraph's already: its letter faced before.  What
           ;; wraps of an indented one starts under its text.
           (save-excursion (goto-char end) (forward-line 0)
                           (and (looking-at "[[:alpha:]]") (<= (match-end 0) end)))
           ;; Code is known by its face: none, no telling.
           (alist-get 'code-block romacs-markdown-faces)
           (progn (set-marker end at) t)))))

(defun romacs-agent-log-faces-soon ()
  "Face the streaming reply's text once the batch it came in is in: just
before the next redisplay of a window showing it, in the cycle that
draws the text, never in one of its own; plain words need none
\(`romacs-agent-log-faces--plain-p')."
  (unless (or romacs-agent-log-faces--due (romacs-agent-log-faces--plain-p))
    (setq romacs-agent-log-faces--due t)
    (add-hook 'pre-redisplay-functions #'romacs-agent-log-faces--before-redisplay nil t)))

(defun romacs-agent-log-faces--before-redisplay (_window)
  "Face what streamed since the last batch, as a window showing it is
about to be drawn."
  (when romacs-agent-log-faces--due
    (romacs-agent-log-faces--batch (current-buffer))))

(defun romacs-agent-log-faces--settle ()
  "No batch waits for its faces any more."
  (setq romacs-agent-log-faces--due nil)
  (remove-hook 'pre-redisplay-functions #'romacs-agent-log-faces--before-redisplay t))

(defun romacs-agent-log-faces-end (start at)
  "The reply START..AT ends: its faces for what is left, or, should they
have failed, a line under it that says why."
  (romacs-agent-log-faces--settle)
  ;; Faced as far as it went already: nothing is left.
  (unless (and romacs-agent-log-faces--end (= romacs-agent-log-faces--end at))
    (romacs-agent-log-faces--reface start at))
  (when romacs-agent-log-faces--failed
    (romacs-agent-log--writing
      (save-excursion
        (goto-char at)
        (insert (romacs-agent-log--sealed
                 (propertize (concat "\n" (romacs-agent-glyph 'warning) " shown without its faces: " romacs-agent-log-faces--failed)
                             'face 'romacs-agent-log-denied))))))
  (romacs-agent-log-faces-drop))

(defun romacs-agent-log-faces-drop ()
  "Forget the streaming reply's faces: what waits, its markers and state."
  (romacs-agent-log-faces--settle)
  (when romacs-agent-log-faces--current (set-marker romacs-agent-log-faces--current nil))
  (when romacs-agent-log-faces--end (set-marker romacs-agent-log-faces--end nil))
  (setq romacs-agent-log-faces--current nil romacs-agent-log-faces--end nil
        romacs-agent-log-faces--fence nil
        romacs-agent-log-faces--failed nil romacs-agent-log-faces--whole nil))

(defun romacs-agent-log--heading-line (text mark)
  "Join short bold headings in TEXT separated by paragraph MARK."
  (let* ((parts (split-string text (regexp-quote (concat "\n\n" mark))))
         (titles (cl-loop for part in parts
                          unless (string-match (rx string-start "**" (group (+ (not (any "*\n")))) "**" string-end)
                                               part)
                          return nil
                          collect (match-string 1 part))))
    (when titles
      (let ((line (string-join titles " → ")))
        (when (<= (+ (string-width mark) (string-width line)) (romacs-agent-log--page-width))
          line)))))

(defun romacs-agent-log--compact-headings (start at)
  "Fit a short run of reasoning headings from START to AT on one line."
  (when-let* ((mark (concat (romacs-agent-glyph 'thinking) " "))
              (body (+ start (length mark)))
              ((and (< body at) (eq (char-after body) ?*)
                    (< (- at start) (* 3 (romacs-agent-log--page-width)))))
              (line (romacs-agent-log--heading-line (buffer-substring-no-properties body at) mark)))
    (set-text-properties 0 (length line) (text-properties-at (1- body)) line)
    (romacs-agent-log--writing
      (save-excursion
        (goto-char body)
        (delete-region body at)
        (insert line)))
    (romacs-agent-log--fold-thought (marker-position start) (marker-position at) (romacs-agent-log-fit-known-width))))

(defun romacs-agent-log--bare-headings (start at)
  "Take the asterisks off reasoning headings, bold lines of START..AT."
  (let ((heading (format "^\\(?:%s\\|[ \t]*\\)\\(\\*\\*\\)[^*\n]+\\(\\*\\*\\)$"
                         (regexp-quote (concat (romacs-agent-glyph 'thinking) " ")))))
    (romacs-agent-log--writing
      (save-excursion
        (goto-char start)
        (while (re-search-forward heading at t)
          (delete-region (match-beginning 2) (match-end 2))
          (delete-region (match-beginning 1) (match-end 1)))))))

(defun romacs-agent-log--close-stream (&optional discard)
  "Close the current stream and release its markers.
Finish rendering a reply's Markdown unless DISCARD is non-nil."
  (when-let* ((stream romacs-agent-log--stream))
    (setq romacs-agent-log--stream nil)
    (when-let* ((start (romacs-agent-log-stream-start stream))
                (at (romacs-agent-log-stream-at stream)))
      (if discard (romacs-agent-log-faces-drop)
        (when (eq (romacs-agent-log-stream-kind stream) 'thinking)
          (romacs-agent-log--compact-headings start at)
          (romacs-agent-log--bare-headings start at))
        (when (eq (romacs-agent-log-stream-kind stream) 'text)
          (romacs-agent-log-faces-end start at)
          (romacs-agent-log-tables-draw start at)))
      (set-marker start nil)
      (set-marker at nil))))

;;; A command's output

(defcustom romacs-agent-log-faces-output-patterns
  '(("\\(?:^\\|[ (\"'`]\\)\\([~.]?[[:alnum:]_./-]*[[:alnum:]_-]\\.[[:alnum:]]+:[0-9]+\\(?::[0-9]+\\)?\\)" 1 link)
    ;; A diagnostic, `tool: what: why', or a line that says it failed:
    ;; all of the line, never one word of it.
    ("^.*\\(?:\\_<\\(?:error\\|ERROR\\|failed\\|FAILED\\|FAIL\\|panicked\\|fatal\\)\\_>\\|No such file\\|[Cc]annot \\|can't \\|[Pp]ermission denied\\|not found\\).*" 0 error)
    ("\\_<\\(?:warning\\|WARNING\\|warn\\)\\_>" 0 warning)
    ("\\_<\\(?:ok\\|OK\\|PASS\\|passed\\|done\\)\\_>" 0 success)
    ("\\_<[0-9a-f]\\{7,40\\}\\_>" 0 font-lock-constant-face))
  "What a command's output shown under its call is faced by: each
\(REGEXP GROUP FACE), the GROUP of each match of REGEXP in FACE, in front
of the output's own.  A file:line reference, an error line, a warning, a
success word and a commit hash, by default."
  :type '(repeat (list regexp integer face))
  :group 'romacs-agent)

(defun romacs-agent-log-faces-output (text)
  "TEXT, a command's output as shown, with the faces of
`romacs-agent-log-faces-output-patterns' in front of its own."
  (let ((text (copy-sequence text)))
    (pcase-dolist (`(,regexp ,group ,face) romacs-agent-log-faces-output-patterns)
      (let ((at 0))
        (while (and (< at (length text)) (string-match regexp text at))
          (when (match-beginning group)
            (add-face-text-property (match-beginning group) (match-end group) face nil text))
          (setq at (max (1+ at) (match-end 0))))))
    text))

(provide 'romacs-agent-log-faces)
;;; romacs-agent-log-faces.el ends here
