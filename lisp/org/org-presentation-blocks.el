;;; org-presentation-blocks.el --- Read and edit Org blocks  -*- lexical-binding: t; -*-

;;; Code:

(require 'org)
(require 'romacs-ui-card)

(defvar org-indent--text-line-prefixes)

(defface org-presentation-blocks-quotation
  '((t :slant italic))
  "Text of a quotation."
  :group 'org-faces)

(defface org-presentation-blocks-label
  '((t :inherit romacs-ui-accent :weight semibold))
  "Language and callout names."
  :group 'org-faces)

(defface org-presentation-blocks-surface
  '((t :inherit romacs-ui-code-surface))
  "The surface a source, example or export block stands on: none where the
theme or the user gives `org-block' a background of its own."
  :group 'org-faces)

(defun org-presentation-blocks--derive-surface (&rest _)
  "Leave the blocks' look to an `org-block' with a background."
  (romacs-faces-derive 'org-presentation-blocks-surface
                       (list :inherit (if (face-background 'org-block nil t) 'default 'romacs-ui-code-surface))))

(add-hook 'romacs-chrome-faces-functions #'org-presentation-blocks--derive-surface)
(org-presentation-blocks--derive-surface)

(defvar-local org-presentation-blocks--editing nil
  "Marker on the delimiter currently revealed for editing.")

(defun org-presentation-blocks--label (type)
  (propertize (capitalize type) 'face
              (pcase type
                ("danger" 'error)
                ((or "warning" "important" "caution") 'warning)
                ("tip" 'success)
                ((or "note" "quote") 'romacs-ui-muted)
                (_ 'org-presentation-blocks-label))))

(defun org-presentation-blocks--delimiter (beg end label)
  (unless (text-property-not-all beg end 'display nil)
    (put-text-property beg end 'org-presentation-blocks label)
    (unless (and org-presentation-blocks--editing
                 (eq (marker-buffer org-presentation-blocks--editing) (current-buffer))
                 (<= beg org-presentation-blocks--editing end))
      (put-text-property beg end 'display label))))

(defun org-presentation-blocks--info (key hash value)
  "Present KEY from HASH up to VALUE unless Org already hides it."
  (unless (get-text-property hash 'invisible)
    (org-presentation-blocks--delimiter
     hash value (if (equal key "title") "" (format "%-7s" (capitalize key))))))

(defun org-presentation-blocks--properties (beg end line-end)
  "Keep a TAB target at BEG..END for a folded file drawer."
  (when (and (save-excursion (goto-char beg) (= 1 (line-beginning-position)))
             (org-fold-folded-p line-end 'drawer))
    (org-presentation-blocks--delimiter beg end "…")))

(defun org-presentation-blocks--fontify (type beg head-end lang body close)
  (save-excursion
    (goto-char beg)
    (skip-chars-forward " \t" head-end)
    (let* ((start (point))
           (quote-p (equal type "quote"))
           (source (and (equal type "src") (org-string-nw-p lang)
                        (memq (char-after head-end) '(?\s ?\t))))
           (label (if source
                      (propertize lang 'face 'org-presentation-blocks-label)
                    (org-presentation-blocks--label type))))
      ;; The theme's delimiter faces may extend a background to the edge.
      (put-text-property beg body 'face 'romacs-ui-muted)
      (goto-char head-end)
      (when source
        (skip-chars-forward " \t" body)
        (forward-char (length lang)))
      (org-presentation-blocks--delimiter start (point) label)
      (goto-char close)
      (put-text-property close (line-beginning-position 2) 'face 'romacs-ui-muted)
      (skip-chars-forward " \t")
      ;; Keep a separator even when the next block immediately follows.
      (let ((end (+ (point) (length "#+end_") (length type))))
        (when (eq (char-after end) ?\n)
          ;; Edits on the following line can change the compact separator.
          (put-text-property end (1+ end) 'font-lock-multiline t)
          (when (eq (char-after (1+ end)) ?\n) (setq end (1+ end))))
        (org-presentation-blocks--delimiter (point) end " "))
      (when (and quote-p (< body close))
        (add-face-text-property body close 'org-presentation-blocks-quotation t)
        (put-text-property body close 'org-presentation-blocks 'quotation)))))

;;;; The box a block stands on

(defun org-presentation-blocks--prefix (pos)
  "What the text of the section holding POS is shown after, a string or nil.
`org-indent-mode' gives it by the section's level: read there, it is known
before the mode has marked the line, and in a worker, which never does."
  (if (bound-and-true-p org-indent-mode)
      (aref org-indent--text-line-prefixes (save-excursion (goto-char pos) (or (org-current-level) 0)))
    (get-text-property pos 'line-prefix)))

(defun org-presentation-blocks--column (beg end)
  "The column the text of the block BEG..END is shown from: its first
line's, or the left edge of its lines when one starts before that."
  (save-excursion
    (goto-char beg)
    (let ((indent (current-indentation)) (prefix (org-presentation-blocks--prefix beg)))
      (+ (if (stringp prefix) (string-width prefix) 0)
         (if (and (> indent 0)
                  (re-search-forward (format "^[ \t]\\{0,%d\\}[^ \t\n]" (1- indent)) end t))
             0
           indent)))))

(defun org-presentation-blocks--box-end (close)
  "Where the box of the block whose last line starts at CLOSE ends: before
that line while it is shown as a blank separator, else after its text."
  (save-excursion
    (goto-char close)
    (skip-chars-forward " \t")
    (if (get-text-property (point) 'display) close (pos-eol))))

(defun org-presentation-blocks--box (type beg lang close)
  "Stand the block of TYPE from BEG to its last line, at CLOSE, on one box.
A face of the user's own for LANG (`org-src-block-faces') is its look
instead.  Return the box's (START . END), or nil for none."
  (when (and (member type '("src" "example" "export"))
             (not (and lang (assoc-string lang (bound-and-true-p org-src-block-faces) t))))
    (let ((end (org-presentation-blocks--box-end close)))
      (romacs-ui-box-code beg end (org-presentation-blocks--column beg close) 'org-presentation-blocks-surface)
      (cons beg end))))

(defun org-presentation-blocks--join (beg end block)
  "Stand the lines BEG..END on BLOCK, the box of the lines above them."
  (romacs-ui-box-code beg end (or (plist-get (cdr block) :left) 0) (plist-get (cdr block) :face)))

(defun org-presentation-blocks--follow-prefix (pos)
  "Fit the box of the line at POS, its first or a later one, to the prefix
the line has just been given."
  (when-let* ((block (get-text-property pos 'romacs-block))
              (end (next-single-property-change pos 'romacs-block nil (point-max))))
    (if (and (> pos (point-min)) (get-text-property (1- pos) 'romacs-block))
        (org-presentation-blocks--join pos (min end (save-excursion (goto-char pos) (pos-bol 2))) block)
      (romacs-ui-box-code pos end (org-presentation-blocks--column pos end)
                          'org-presentation-blocks-surface))))

(defun org-presentation-blocks--box-closer (start shown)
  "Take the last line of a block, its text at START, into the block's box
when SHOWN, else out of it."
  (save-excursion
    (goto-char start)
    (let* ((bol (pos-bol)) (block (and (> bol (point-min)) (get-text-property (1- bol) 'romacs-block))))
      (cond ((null block))
            (shown (org-presentation-blocks--join bol (pos-eol) block))
            (t (romacs-ui-unbox-code bol (pos-eol)))))))

(defun org-presentation-blocks--clear (beg end)
  (let ((pos beg))
    (while (setq pos (text-property-not-all pos end 'org-presentation-blocks nil))
      (let ((next (next-single-property-change pos 'org-presentation-blocks nil end))
            (value (get-text-property pos 'org-presentation-blocks)))
        (if (stringp value)
            (alter-text-property pos next 'display
                                 (lambda (old) (unless (eq old value) old)))
          (font-lock--remove-face-from-text-property
           pos next 'face 'org-presentation-blocks-quotation))
        (remove-text-properties pos next '(org-presentation-blocks nil))
        (setq pos next)))))

(defun org-presentation-blocks--toggle (start hide)
  (let* ((label (get-text-property start 'org-presentation-blocks))
         (display (get-text-property start 'display)))
    (when (and (stringp label) (if hide (null display) (eq display label)))
      (let ((end (next-single-property-change start 'org-presentation-blocks nil (point-max))))
        (with-silent-modifications
          (put-text-property start end 'display (and hide label))
          (when (equal label " ") (org-presentation-blocks--box-closer start (not hide))))))))

(defun org-presentation-blocks--reveal ()
  (save-restriction
    (when (buffer-narrowed-p) (widen))
    (let* ((old org-presentation-blocks--editing)
           (ours (and old (eq (marker-buffer old) (current-buffer))))
           (here (save-excursion
                   (beginning-of-line)
                   ;; A compact closer shares a row with the following
                   ;; blank line.  Keep it reachable with previous-line.
                   (when (and (eolp) (> (point) (point-min))
                              (stringp (get-text-property (1- (point)) 'org-presentation-blocks)))
                     (forward-line -1))
                   (skip-chars-forward " \t")
                   (and (eq (char-after) ?#) (point)))))
      (unless (or (and (not old) (not here)) (and ours here (= old here)))
        (when ours
          (org-presentation-blocks--toggle old t)
          (set-marker old nil))
        (setq org-presentation-blocks--editing (and here (copy-marker here)))
        (when here (org-presentation-blocks--toggle here nil))))))

(provide 'org-presentation-blocks)
;;; org-presentation-blocks.el ends here
