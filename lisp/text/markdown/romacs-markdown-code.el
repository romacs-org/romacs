;;; romacs-markdown-code.el --- A Markdown code block as code -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A fenced code block's code, worked on as its language's code, as Org
;; works on a src block.  romacs-markdown.el finds the block
;; (`romacs-markdown-code-at') and the mode its language names.
;;
;; - `romacs-markdown-code-open' shows a block's code in a new buffer of
;;   its language's mode: a copy (an agent's reply), or an edit that
;;   C-c ' or C-c C-c writes back into the block and C-c C-k drops
;;   (`romacs-markdown-edit-code').
;; - `romacs-markdown-execute-code' runs a block through Org Babel's
;;   `org-babel-execute:LANG' functions and writes a `results' fence right
;;   after it.
;; - `romacs-markdown-indent' indents a line of a block's code as its
;;   language does, and is `indent-for-tab-command' elsewhere.

;;; Code:

(require 'romacs-markdown)

(declare-function org-babel-merge-params "ob-core" (&rest plists))
(declare-function org-babel-process-params "ob-core" (params))
(declare-function org-babel-check-evaluate "ob-core" (info))
(declare-function org-babel-confirm-evaluate "ob-core" (info))

(defvar sh-set-shell-hook)
(defvar org-babel-default-header-args)

;;; Per-line prefixes and fences

(defun romacs-markdown-code--trailing-columns (string)
  "Columns of the blanks ending STRING, the start of a line.
A tab stops at every fourth column, as Markdown counts it."
  (let ((column 0) (text-end 0))
    (dolist (char (append string nil))
      (setq column (if (eq char ?\t) (* 4 (1+ (/ column 4))) (1+ column)))
      (unless (memq char '(?\s ?\t)) (setq text-end column)))
    (- column text-end)))

(defun romacs-markdown-code--own-prefix (string pad)
  "STRING, the text before a code line's content, without the PAD columns
of its last tab that are the code's."
  (if (zerop pad) string
    (concat (string-trim-right string "[ \t]+")
            (make-string (- (romacs-markdown-code--trailing-columns string) pad) ?\s))))

(defun romacs-markdown-code--line-info (code)
  "Record CODE's source spelling for each noncanonical line.
Each (TEXT PREFIX . PAD) holds its parsed TEXT, its literal PREFIX and
the number of leading code spaces supplied by the last tab of PREFIX."
  (save-restriction
    (widen)
    (let ((canonical (plist-get code :prefix)))
      (save-excursion
        (mapcar (pcase-lambda (`(,lstart ,lend . ,pad))
                  (goto-char lstart)
                  (let ((prefix (buffer-substring-no-properties (line-beginning-position) lstart))
                        (line (concat (make-string pad ?\s)
                                      (string-remove-suffix "\n" (buffer-substring-no-properties lstart lend)))))
                    (unless (and (zerop pad)
                                 (string= prefix (romacs-markdown-code--line-prefix line nil canonical)))
                      (cons line (cons prefix pad)))))
                (plist-get code :lines))))))

(defun romacs-markdown-code--line-origins (tracking &optional mark)
  "Read source spellings from TRACKING, or tag their line endings if MARK.
TRACKING pairs an edit-specific token with a vector of original spellings.
A tag on the newline follows the line when other lines are inserted or
deleted and is restored by undo."
  (save-excursion
    (goto-char (point-min))
    (let ((token (car tracking)) (lines (cdr tracking)) (index 0) found)
      (while (< (point) (point-max))
        (let ((end (line-end-position)))
          (forward-line 1)
          (let ((at (min end (1- (point)))))
            (if mark
                (when (aref lines index)
                  (let ((rear (get-text-property at 'rear-nonsticky)))
                    (add-text-properties at (point)
                                         (list 'romacs-markdown-code-origin (cons token index)
                                               'rear-nonsticky
                                               (if (eq rear t) t (cons 'romacs-markdown-code-origin rear))))))
              (let ((origin (get-text-property at 'romacs-markdown-code-origin)))
                (push (and (consp origin) (eq (car origin) token) (aref lines (cdr origin))) found)))))
        (setq index (1+ index)))
      (nreverse found))))

(defun romacs-markdown-code--line-prefix (line orig prefix)
  "The prefix to place before LINE (without newline) in a code block with
canonical PREFIX, preserving ORIG=(ORIG-PREFIX . WAS-BLANK) when present."
  (let* ((base (if orig (car orig) prefix))
         (was-blank (if orig (cdr orig) t))
         (deficit (- (romacs-markdown-code--trailing-columns prefix)
                     (romacs-markdown-code--trailing-columns base))))
    (cond
     ((string-empty-p line) (string-trim-right base))
     ((and (string-empty-p base) (not (string-empty-p prefix))) prefix)
     ((and (string-suffix-p ">" base) (string-match-p "\\`[ \t]" line))
      (concat base (make-string (max 1 deficit) ?\s)))
     ((and (> deficit 0)
           (or (and was-blank (string-suffix-p ">" base))
               (string-match-p "\\`[ \t]" line)))
      (concat base (make-string deficit ?\s)))
     (t base))))

(defun romacs-markdown-code--format-lines (text line-info prefix)
  "Format code TEXT for a block with existing LINE-INFO and canonical PREFIX.
Return (FORMATTED . PREFIXES), with (PREFIX . PAD) for each line."
  (if (string-empty-p text)
      (cons "" nil)
    (let* ((trailing (string-suffix-p "\n" text))
           (lines (split-string (if trailing (substring text 0 -1) text) "\n"))
           (prefixes nil)
           (parts nil))
      (dolist (line lines)
        (let* ((original (pop line-info))
               (entry (if (and original (string= line (car original)))
                          (cdr original)
                        (cons (romacs-markdown-code--line-prefix line nil prefix) 0))))
          (push entry prefixes)
          (push (concat (car entry) (substring line (cdr entry))) parts)))
      (cons (concat (mapconcat #'identity (nreverse parts) "\n") (if trailing "\n" ""))
            (nreverse prefixes)))))

(defun romacs-markdown-code--point-offset (before prefixes formatted)
  "Character offset into FORMATTED corresponding to BEFORE in the edit buffer,
given per-line PREFIXES."
  (let ((lines (split-string before "\n")))
    (if (>= (1- (length lines)) (length prefixes))
        (length formatted)
      (let ((offset 0))
        (while (cdr lines)
          (pcase-let ((`(,prefix . ,pad) (pop prefixes)))
            (setq offset (+ offset (length prefix) (- (length (pop lines)) pad) 1))))
        (pcase-let ((`(,prefix . ,pad) (car prefixes)))
          (+ offset (length prefix) (max 0 (- (length (car lines)) pad))))))))

(defun romacs-markdown-code--fence-info (start)
  "The fence character and count of the opening fence at START: (CHAR . LEN)."
  (save-excursion
    (goto-char start)
    (let ((ch (char-after start)))
      (cons ch (skip-chars-forward (char-to-string ch))))))

(defun romacs-markdown-code--needed-fence (text ch min-len)
  "Fence length >= MIN-LEN of character CH so no line in TEXT closes it."
  (let ((max-run 0)
        (re (format "^ \\{0,3\\}\\(%c\\{3,\\}\\)[ \t]*\r?$" ch))
        (pos 0))
    (while (string-match re text pos)
      (setq max-run (max max-run (- (match-end 1) (match-beginning 1)))
            pos (match-end 0)))
    (max min-len (1+ max-run))))

(defun romacs-markdown-code--lengthen-close (close ch new-len)
  "Ensure closing fence text CLOSE has at least NEW-LEN characters of CH."
  (if (and (not (string-empty-p close))
           (string-match (format "\\(%c\\{3,\\}\\)" ch) close)
           (< (- (match-end 1) (match-beginning 1)) new-len))
      (replace-match (make-string new-len ch) t t close 1)
    close))

;;; Opening and editing

(defvar-local romacs-markdown-code--source nil
  "Plist tracking the source Markdown block for this edit buffer:
`:start', `:beg', `:end' markers, `:raw' the source including fences and
prefixes, and `:text' the parsed code.  Nil for a copy.  Outlives a change
of major mode.  Optional `:line-info' tracks original line spellings.")
(put 'romacs-markdown-code--source 'permanent-local t)

(defun romacs-markdown-code--raw (code)
  "Source text of CODE, including its opening line's container prefix."
  (save-excursion
    (goto-char (plist-get code :start))
    (buffer-substring-no-properties (line-beginning-position) (plist-get code :end))))

(defun romacs-markdown-code--buffer (code)
  "A new buffer holding CODE's code, a block of the current buffer, in its
language's mode, the mode's hooks run."
  (let ((text (romacs-markdown-code-text code))
        (mode (romacs-markdown-code-mode (plist-get code :language)))
        (buffer (generate-new-buffer (format "*%s: %s code*" (buffer-name) (or (plist-get code :language) "plain")))))
    (with-current-buffer buffer
      (let ((buffer-undo-list t)) (insert text))
      (funcall mode)
      (set-buffer-modified-p nil)
      (goto-char (point-min)))
    buffer))

(defun romacs-markdown-code--offset (code pos)
  "How far into CODE's code, as `romacs-markdown-code-text' gives it, POS
of the current buffer is."
  (let ((offset 0) (done nil))
    (dolist (line (plist-get code :lines))
      (unless done
        (pcase-let ((`(,lstart ,lend . ,pad) line))
          (cond ((>= pos lend) (setq offset (+ offset pad (- lend lstart))))
                ((< pos lstart) (setq done t))
                (t (setq offset (+ offset pad (- pos lstart)) done t))))))
    offset))

(defun romacs-markdown-code--position (code offset)
  "The position of the current buffer OFFSET characters into CODE's code,
as `romacs-markdown-code--offset' counts them."
  (let ((lines (plist-get code :lines)) (found nil) (end (car (plist-get code :body))))
    (while (and lines (not found))
      (pcase-let* ((`(,lstart ,lend . ,pad) (pop lines))
                   (size (+ pad (- lend lstart))))
        (if (< offset size)
            (setq found (+ lstart (max 0 (- offset pad))))
          (setq offset (- offset size) end lend))))
    (or found end)))

(defun romacs-markdown-code-open (code &optional pos)
  "Show CODE's code, a block of the current buffer, in a new buffer of its
language's mode, point where POS is in the block, and return the buffer.
A copy: what is done there stays there."
  (let ((offset (romacs-markdown-code--offset code (or pos (point))))
        (buffer (romacs-markdown-code--buffer code)))
    (pop-to-buffer buffer)
    (goto-char (min (point-max) (1+ offset)))
    buffer))

(defvar-keymap romacs-markdown-code-edit-mode-map
  :doc "Keys of a code block's code being edited."
  "C-c '" #'romacs-markdown-code-finish
  "C-c C-c" #'romacs-markdown-code-finish
  "C-c C-k" #'romacs-markdown-code-abort)

(define-minor-mode romacs-markdown-code-edit-mode
  "A Markdown code block's code, edited in its language's mode.
\\<romacs-markdown-code-edit-mode-map>
\\[romacs-markdown-code-finish] writes it back into the block,
\\[romacs-markdown-code-abort] drops it.

\\{romacs-markdown-code-edit-mode-map}"
  :lighter " Code"
  (if (not romacs-markdown-code-edit-mode)
      (kill-local-variable 'header-line-format)
    (add-hook 'kill-buffer-hook #'romacs-markdown-code--release nil t)
    (setq-local header-line-format
                (substitute-command-keys
                 "Code block: \\[romacs-markdown-code-finish] writes it back, \\[romacs-markdown-code-abort] drops it"))))
;; Its keys stay through a change of major mode, as its source does.
(put 'romacs-markdown-code-edit-mode 'permanent-local t)

(defun romacs-markdown-code--release ()
  "Let go of this buffer's markers in its block's buffer."
  (dolist (item romacs-markdown-code--source) (when (markerp item) (set-marker item nil))))
(put 'romacs-markdown-code--release 'permanent-local-hook t)

(defun romacs-markdown-code--editing (beg)
  "The live buffer that edits the block whose code starts at BEG of the
current buffer, or nil."
  (let ((source (current-buffer)))
    (seq-find (lambda (buffer)
                (when-let* ((src (buffer-local-value 'romacs-markdown-code--source buffer))
                            (at (plist-get src :beg)))
                  (and (eq (marker-buffer at) source) (= at beg))))
              (buffer-list))))

(defun romacs-markdown-edit-code ()
  "Edit the code of the fenced block at point in a buffer of its
language's mode, as `org-edit-special' edits a src block.
\\<romacs-markdown-code-edit-mode-map>
There, \\[romacs-markdown-code-finish] writes it back and
\\[romacs-markdown-code-abort] drops it.
A block already being edited shows its buffer again; one in a
read-only buffer opens as a copy (`romacs-markdown-code-open')."
  (interactive nil romacs-markdown-mode)
  (let* ((code (or (romacs-markdown-code-at (point)) (user-error "No code block at point")))
         (start (plist-get code :start))
         (body (plist-get code :body))
         (editing (romacs-markdown-code--editing (car body))))
    (cond
     (editing (pop-to-buffer editing))
     (buffer-read-only (romacs-markdown-code-open code))
     (t
      (let ((source (save-restriction
                      (widen)
                      (list :start (copy-marker start)
                            :beg (copy-marker (car body))
                            :end (copy-marker (cdr body) t)
                            :raw (romacs-markdown-code--raw code)
                            :text (romacs-markdown-code-text code))))
            (originals (romacs-markdown-code--line-info code)))
        ;; In the edit buffer, current as it is shown.
        (romacs-markdown-code-open code)
        (save-restriction
          (widen)
          (when (and (seq-some #'identity originals)
                     (string= (buffer-substring-no-properties (point-min) (point-max))
                              (plist-get source :text)))
            (let ((tracking (cons (make-symbol "markdown-code-origin") (vconcat originals))))
              (with-silent-modifications (romacs-markdown-code--line-origins tracking t))
              (setq source (plist-put source :line-info tracking)))))
        (setq romacs-markdown-code--source source)
        (romacs-markdown-code-edit-mode))))))

(defun romacs-markdown-code--source-buffer ()
  "The live Markdown buffer this buffer's code goes back to."
  (let ((buffer (and romacs-markdown-code--source
                     (marker-buffer (plist-get romacs-markdown-code--source :beg)))))
    (unless romacs-markdown-code--source (user-error "Not a code block's code"))
    (unless (buffer-live-p buffer) (user-error "The code block's buffer is gone"))
    buffer))

(defun romacs-markdown-code--verify-source (source)
  "Re-read the code block tracked by SOURCE in the current (widened) buffer.
Signal a `user-error' if the block was deleted or modified since editing began."
  (let* ((start (marker-position (plist-get source :start)))
         (beg (marker-position (plist-get source :beg)))
         (end (marker-position (plist-get source :end)))
         (current (and start (<= (point-min) start) (<= start (point-max))
                       (romacs-markdown-code-at start)))
         (cur-body (and current (plist-get current :body))))
    (unless (and current
                 (= (plist-get current :start) start)
                 (= (car cur-body) beg)
                 (= (cdr cur-body) end)
                 (string= (romacs-markdown-code--raw current) (plist-get source :raw))
                 (string= (romacs-markdown-code-text current) (plist-get source :text)))
      (user-error "The code block is gone or changed in its buffer"))
    current))

(defun romacs-markdown-code--apply-write (current text before origins)
  "Replace CURRENT's body in the widened source buffer with TEXT, lengthening
its fences when needed.  Retain ORIGINS for unchanged lines and return
the position corresponding to BEFORE."
  (let* ((start (plist-get current :start))
         (stop (plist-get current :end))
         (beg (car (plist-get current :body)))
         (end (cdr (plist-get current :body)))
         (fmt (romacs-markdown-code--format-lines text origins (plist-get current :prefix)))
         (formatted (car fmt))
         ;; An opening fence the text ends on has no line break yet.
         (open (if (or (string-empty-p text) (= beg (point-min)) (eq (char-before beg) ?\n)) "" "\n"))
         (new (concat open formatted))
         (fence (romacs-markdown-code--fence-info start))
         (needed (romacs-markdown-code--needed-fence text (car fence) (cdr fence)))
         (extra (make-string (- needed (cdr fence)) (car fence))))
    (if (not (string-empty-p extra))
        (let ((open-part (concat extra (buffer-substring-no-properties start beg)))
              (close-part (romacs-markdown-code--lengthen-close
                           (buffer-substring-no-properties end stop) (car fence) needed)))
          (save-excursion (replace-region-contents start stop (concat open-part new close-part))))
      (unless (string= new (buffer-substring-no-properties beg end))
        (save-excursion (replace-region-contents beg end new))))
    (let ((offset (romacs-markdown-code--point-offset before (cdr fmt) formatted)))
      (min (+ beg (length extra) (length new))
           (+ beg (length extra) (length open) offset)))))

(defun romacs-markdown-code--write-back ()
  "Put this buffer's code, all of it, in place of its block's, as the
block writes it, lengthening the fences if needed, and return where point
is there.  Code left as it was opened writes nothing, whatever has become
of the block."
  (let* ((source romacs-markdown-code--source)
         (pair (save-restriction
                 (widen)
                 (cons (buffer-substring-no-properties (point-min) (point-max))
                       (buffer-substring-no-properties (point-min) (point)))))
         (text (car pair))
         (same (string= text (plist-get source :text)))
         (origins (when-let* ((tracking (and (not same) (plist-get source :line-info))))
                    (save-restriction (widen) (romacs-markdown-code--line-origins tracking)))))
    (with-current-buffer (romacs-markdown-code--source-buffer)
      (save-restriction
        (widen)
        (if same
            (let* ((start (marker-position (plist-get source :start)))
                   (current (romacs-markdown-code-at start)))
              (if current (romacs-markdown-code--position current (length (cdr pair))) start))
          (barf-if-buffer-read-only)
          ;; The closing fence starts its own line.
          (unless (or (string-empty-p text) (string-suffix-p "\n" text)) (setq text (concat text "\n")))
          (romacs-markdown-code--apply-write
           (romacs-markdown-code--verify-source source) text (cdr pair) origins))))))

(defun romacs-markdown-code--close (&optional pos)
  "Close this edit buffer and show its block's buffer, point at POS."
  (let ((source (and romacs-markdown-code--source
                     (marker-buffer (plist-get romacs-markdown-code--source :beg))))
        (buffer (current-buffer)))
    (romacs-markdown-code--release)
    (when-let* ((window (get-buffer-window buffer))) (quit-window t window))
    (when (buffer-live-p buffer) (kill-buffer buffer))
    (when (buffer-live-p source)
      (pop-to-buffer source)
      (when pos (goto-char pos)))))

(defun romacs-markdown-code-finish ()
  "Write this buffer's code back into its block and close the buffer."
  (interactive nil romacs-markdown-code-edit-mode)
  (romacs-markdown-code--source-buffer)
  (romacs-markdown-code--close (romacs-markdown-code--write-back)))

(defun romacs-markdown-code-abort ()
  "Close this buffer, its code not written back."
  (interactive nil romacs-markdown-code-edit-mode)
  (romacs-markdown-code--close))

;;; Executing through Org Babel

(defconst romacs-markdown-code--babel-aliases
  '(("sh" "sh" ob-shell) ("bash" "bash" ob-shell) ("zsh" "zsh" ob-shell)
    ("fish" "fish" ob-shell) ("dash" "dash" ob-shell) ("csh" "csh" ob-shell)
    ("ash" "ash" ob-shell) ("ksh" "ksh" ob-shell) ("mksh" "mksh" ob-shell)
    ("posh" "posh" ob-shell) ("shell" "shell" ob-shell)
    ("elisp" "emacs-lisp" ob-emacs-lisp) ("el" "emacs-lisp" ob-emacs-lisp)
    ("emacs-lisp" "emacs-lisp" ob-emacs-lisp)
    ("py" "python" ob-python) ("python3" "python" ob-python) ("python" "python" ob-python)
    ("js" "js" ob-js) ("javascript" "js" ob-js)
    ("c" "C" ob-C) ("c++" "C++" ob-C) ("cpp" "C++" ob-C) ("cc" "C++" ob-C)
    ("r" "R" ob-R))
  "Fence language names mapped to (BABEL-LANG FEATURE) for Org Babel.")

(defun romacs-markdown-code--babel-executor (name)
  "Return (BABEL-LANG . EXECUTOR-FN) for fence language NAME, or nil."
  (when (and name (not (string-empty-p name)))
    (let* ((key (downcase name))
           (entry (assoc key romacs-markdown-code--babel-aliases))
           (candidates (if entry (list (cdr entry))
                         (delq nil (list (list name (intern (concat "ob-" name)))
                                         (unless (equal key name)
                                           (list key (intern (concat "ob-" key)))))))))
      (seq-some (pcase-lambda (`(,lang ,feature))
                  (let ((fn (intern (concat "org-babel-execute:" lang))))
                    (unless (fboundp fn) (require feature nil t))
                    (when (fboundp fn) (cons lang fn))))
                candidates))))

(defun romacs-markdown-code--run-babel (lang fn body start)
  "Execute BODY at START with Org Babel executor FN for LANG.
Consult `org-babel-check-evaluate' and `org-babel-confirm-evaluate';
return result text, or nil when evaluation is disabled or declined."
  (require 'ob-core)
  (let* ((lang-defaults (intern-soft (concat "org-babel-default-header-args:" lang)))
         (params (org-babel-process-params
                  (org-babel-merge-params
                   org-babel-default-header-args
                   (and lang-defaults (boundp lang-defaults) (symbol-value lang-defaults))
                   '((:results . "verbatim")))))
         (info (list lang body params nil nil start)))
    (when (and (org-babel-check-evaluate info)
               (org-babel-confirm-evaluate info))
      (let ((result (save-excursion (funcall fn body params))))
        (cond ((null result) "")
              ((stringp result) result)
              (t (format "%s" result)))))))

(defun romacs-markdown-code--results-fence (output prefix)
  "Format OUTPUT as a `results' fenced code block with container PREFIX."
  (let* ((body (if (or (string-empty-p output) (string-suffix-p "\n" output))
                   output
                 (concat output "\n")))
         (fence (make-string (romacs-markdown-code--needed-fence body ?\` 3) ?\`))
         (body-text (car (romacs-markdown-code--format-lines body nil prefix))))
    (concat prefix fence "results\n" body-text prefix fence "\n")))

(defun romacs-markdown-code--blank-line-re (prefix)
  "Regexp matching a blank line inside container PREFIX."
  (if (string-empty-p prefix)
      "^[ \t]*$"
    (concat "^" (regexp-quote (string-trim-right prefix)) "[ \t]*$")))

(defun romacs-markdown-code--next-results (after prefix depth)
  "If the next non-blank block after AFTER is a `results' fence at DEPTH,
return (BEG . END) covering its lines; otherwise nil."
  (save-excursion
    (goto-char after)
    (let ((blank-re (romacs-markdown-code--blank-line-re prefix)))
      (while (and (< (point) (point-max)) (looking-at blank-re))
        (forward-line 1)))
    (when (< (point) (point-max))
      (let ((line-bol (point)))
        (skip-chars-forward " \t>")
        (when-let* ((next (romacs-markdown-code-at (point)))
                    ((equal (plist-get next :language) "results"))
                    ((equal (plist-get next :depth) depth))
                    ((= (save-excursion (goto-char (plist-get next :start)) (line-beginning-position))
                        line-bol)))
          (let ((stop (plist-get next :end)))
            (goto-char stop)
            (cons line-bol (if (and (> stop line-bol) (bolp))
                               stop
                             (min (1+ (line-end-position)) (point-max))))))))))

(defun romacs-markdown-code--insert-results (code output)
  "Insert or replace the `results' fence after CODE with OUTPUT."
  (save-excursion
    (let* ((prefix (plist-get code :prefix))
           (depth (plist-get code :depth))
           (fence-text (romacs-markdown-code--results-fence output prefix))
           (blank (if (string-empty-p prefix) "\n" (concat (string-trim-right prefix) "\n")))
           (eol (progn (goto-char (plist-get code :end)) (line-end-position)))
           (has-nl (< eol (point-max)))
           (after (if has-nl (1+ eol) eol))
           (existing (and has-nl (romacs-markdown-code--next-results after prefix depth))))
      (if existing
          (replace-region-contents after (cdr existing) (concat blank fence-text))
        (let ((need-after (and (< after (point-max))
                               (save-excursion
                                 (goto-char after)
                                 (not (looking-at (romacs-markdown-code--blank-line-re prefix)))))))
          (goto-char after)
          (insert (concat (unless has-nl "\n") blank fence-text (when need-after blank))))))))

(defun romacs-markdown-execute-code (&optional code)
  "Execute the fenced code block CODE (default at point) through Org Babel
and write its output into a `results' fence right after the block."
  (interactive nil romacs-markdown-mode)
  (barf-if-buffer-read-only)
  (let* ((code (or code (romacs-markdown-code-at (point)) (user-error "No code block at point")))
         (lang-name (plist-get code :language)))
    (unless (and lang-name (not (string-empty-p lang-name)))
      (user-error "Code block has no language"))
    (unless (< (cdr (plist-get code :body)) (plist-get code :end))
      (user-error "Code block is not closed"))
    (let* ((exec (or (romacs-markdown-code--babel-executor lang-name)
                     (user-error "No executor for language: %s" lang-name)))
           (body (romacs-markdown-code-text code))
           (start-marker (copy-marker (plist-get code :start))))
      (unwind-protect
          (when-let* ((output (romacs-markdown-code--run-babel
                               (car exec) (cdr exec) body (marker-position start-marker))))
            (save-restriction
              (widen)
              (let ((fresh (romacs-markdown-code-at (marker-position start-marker))))
                (unless (and fresh (= (plist-get fresh :start) (marker-position start-marker)))
                  (user-error "The code block is gone"))
                (romacs-markdown-code--insert-results fresh output))))
        (set-marker start-marker nil)))))

;;; Indenting

(defun romacs-markdown-code--line-p (code)
  "Whether the current line holds CODE's code, not one of its fences: a
line of its code, or the empty final line of an unclosed block at EOF."
  (pcase-let ((`(,beg . ,end) (plist-get code :body))
              (bol (line-beginning-position))
              (wide-bol (save-restriction (widen) (line-beginning-position)))
              (doc-end (save-restriction (widen) (point-max))))
    (and (= bol wide-bol)
         (<= beg bol)
         (or (< bol end)
             (= bol end (plist-get code :end) doc-end)))))

(defun romacs-markdown-code--line-at (code bol eol)
  "For the line BOL..EOL inside CODE, return (INDEX CONTENT-START . PAD), or
\(N BOL . 0) for the synthetic final line at EOF."
  (let ((lines (plist-get code :lines)) (idx 0) (found nil))
    (while (and lines (not found))
      (pcase-let ((`(,lstart ,_ . ,pad) (car lines)))
        (when (and (<= bol lstart) (<= lstart eol))
          (setq found `(,idx ,lstart . ,pad))))
      (setq lines (cdr lines) idx (1+ idx)))
    (or found `(,idx ,bol . 0))))

(defun romacs-markdown-code--indentation (code line)
  "The whitespace CODE's language indents its LINE (0 the first) with."
  (let ((text (romacs-markdown-code-text code))
        (mode (romacs-markdown-code-mode (plist-get code :language))))
    (with-temp-buffer
      (insert text)
      ;; No hook of the user's runs for a buffer no one sees, and what the
      ;; mode says as it starts (a guessed offset) is no news here.
      (let ((change-major-mode-hook nil) (after-change-major-mode-hook nil)
            (sh-set-shell-hook nil) (inhibit-message t))
        (delay-mode-hooks (funcall mode)))
      (goto-char (point-min))
      (forward-line line)
      (indent-according-to-mode)
      (buffer-substring-no-properties (line-beginning-position) (progn (back-to-indentation) (point))))))

(defun romacs-markdown--indent-code-line (code)
  "Indent the current line, one of CODE's, as its language does: after
the prefix the block's lines follow."
  (pcase-let* ((bol (line-beginning-position))
               (eol (line-end-position))
               (`(,line-idx ,own . ,pad) (romacs-markdown-code--line-at code bol eol))
               (prefix (plist-get code :prefix))
               (orig-prefix (romacs-markdown-code--own-prefix (buffer-substring-no-properties bol own) pad))
               (to (save-excursion (goto-char own) (skip-chars-forward " \t") (point)))
               (blank (= to eol))
               (indentation (romacs-markdown-code--indentation code line-idx))
               (line-rest (buffer-substring-no-properties to eol))
               (effective (romacs-markdown-code--line-prefix
                           (concat indentation line-rest)
                           (and (< line-idx (length (plist-get code :lines)))
                                (cons orig-prefix blank))
                           prefix))
               (new (if (string-empty-p indentation) orig-prefix (concat effective indentation)))
               (in-indentation (<= (point) to)))
    (unless (string= new (buffer-substring-no-properties bol to))
      (save-excursion (goto-char bol) (delete-region bol to) (insert new)))
    (when in-indentation (goto-char (+ bol (length new))))))

(defun romacs-markdown-indent (&optional arg)
  "Indent the current line of a code block's code as its language does,
as Org's TAB does in a src block; elsewhere, in a block of no language's
mode, or with the region active, `indent-for-tab-command' with ARG."
  (interactive "P" romacs-markdown-mode)
  (let ((code (and (not (use-region-p)) (romacs-markdown-code-at (point)))))
    (if (and code (romacs-markdown-code--line-p code)
             (not (eq (romacs-markdown-code-mode (plist-get code :language)) 'fundamental-mode)))
        (romacs-markdown--indent-code-line code)
      (indent-for-tab-command arg))))

(provide 'romacs-markdown-code)
;;; romacs-markdown-code.el ends here
