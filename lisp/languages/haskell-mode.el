;;; haskell-mode.el --- Haskell, literate Haskell and GHCi  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Visit .hs or .lhs to edit Haskell.  Literate buffers accept Bird tracks
;; and LaTeX code blocks.  GHCi is optional and starts only on request.

;;; Code:

(require 'comint)
(require 'syntax-propertize)

(defgroup haskell nil
  "Editing Haskell."
  :group 'languages)

(defcustom haskell-indent-spaces 2
  "Spaces per Haskell layout step."
  :type 'natnum
  :safe #'natnump)

(defvar haskell-mode-syntax-table
  (let ((table (make-syntax-table)))
    (modify-syntax-entry ?\\ "." table)
    (modify-syntax-entry ?- ". 123" table)
    (modify-syntax-entry ?{ "(}1n" table)
    (modify-syntax-entry ?} "){4n" table)
    (modify-syntax-entry ?\n ">" table)
    (modify-syntax-entry ?' "_" table)
    (modify-syntax-entry ?_ "_" table)
    (dolist (op (string-to-list "!#$%&*+./:<=>?@^|~"))
      (modify-syntax-entry op "." table))
    table)
  "Syntax table for Haskell identifiers, operators and nested comments.")

(defconst haskell--syntax
  (syntax-propertize-rules
   ("\\(\\\\\\)[\"\\\\]" (1 "\\"))
   ;; A run of dashes belonging to a larger operator cannot start a
   ;; comment.  Keep the bits that pair a dash with a brace.
   ("[!#$%&*+./:<=>?@\\^|~]\\(--+\\)\\|\\(--+\\)[!#$%&*+./:<=>?@\\^|~]"
    (1 ". 23") (2 ". 23"))
   ("\\_<\\('\\)\\(?:[^'\\\n]\\|\\\\[^\n]\\)\\('\\)" (1 "\"") (2 "\""))))

(defconst haskell--code-marker "^\\\\\\(begin\\|end\\){code}[ \t]*$")

(defun haskell--in-code-block-p ()
  (save-excursion
    (and (re-search-backward haskell--code-marker nil t)
         (equal (match-string-no-properties 1) "begin"))))

(defconst haskell--prose
  (syntax-propertize-rules
   ("^\\([^>\n]\\)" (1 "<"))
   ;; In >-- restore the comment syntax masked by the operator rule.
   ("^\\(>\\)[ \t]*\\(--+\\)\\(?:[^!#$%&*+./:<=>?@\\^|~-]\\|$\\)"
    (1 " ") (2 ". 123"))
   ;; Let forward-comment skip the track before any kind of comment.
   ("^>" (0 " "))))

(defun haskell--literate-syntax (start end)
  "Treat prose as line comments, including its quotes and braces."
  (funcall haskell--syntax start end)
  (goto-char start)
  (let ((code (haskell--in-code-block-p)))
    (while (re-search-forward haskell--code-marker end t)
      (let ((next (point)) (marker (match-beginning 0))
            (begin (equal (match-string 1) "begin")))
        (unless code (funcall haskell--prose start next))
        (setq code begin start (if begin next marker))
        (goto-char next)))
    (unless code (funcall haskell--prose start end))))

(defconst haskell--keywords
  (regexp-opt '("case" "class" "data" "default" "deriving" "do" "else"
                "family" "forall" "foreign" "hiding" "if" "import" "in"
                "infix" "infixl" "infixr" "instance" "let" "module" "newtype"
                "of" "pattern" "qualified" "then" "type" "where") 'symbols))

(defconst haskell--definition
  (let ((non-operator "[^!#$%&*+./:<=>?@\\^|~{\n-]"))
    (concat "^>?[ \t]*\\([[:lower:]_][[:alnum:]_']*\\)\\_>"
            "\\(?:[ \t]*::\\|\\(?:[^={\n]*" non-operator "\\)?="
            "\\(?:" non-operator "\\|$\\)\\)"))
  "A type signature or binding with a standalone equals sign.")

(defconst haskell--font-lock
  `((,haskell--keywords . font-lock-keyword-face)
    ("^>?[ \t]*import\\_>[^\n]*\\_<\\(as\\)\\_>" 1 font-lock-keyword-face)
    ("\\_<[[:upper:]][[:alnum:]_']*" . font-lock-type-face)
    (,haskell--definition 1 font-lock-function-name-face)))

(defconst haskell--opener
  "\\(?:\\_<\\(?:do\\|where\\|of\\|let\\|then\\|else\\)\\|=\\|->\\|[({[]\\)\\'")

(defun haskell--line-syntax ()
  "Return the syntax property assigned to the start of this line."
  (let ((bol (line-beginning-position)))
    (syntax-propertize (min (point-max) (1+ bol)))
    (get-text-property bol 'syntax-table)))

(defun haskell--prose-p ()
  "Whether the literate syntax pass marked this line as prose."
  (equal (haskell--line-syntax) (string-to-syntax "<")))

(defun haskell--bird-p ()
  (and (derived-mode-p 'literate-haskell-mode)
       (eq (char-after (line-beginning-position)) ?>)
       (equal (haskell--line-syntax) (string-to-syntax " "))))

(defun haskell--code-start ()
  "Return the first code position on this line, or nil in prose."
  (save-excursion
    (beginning-of-line)
    (unless (and (derived-mode-p 'literate-haskell-mode)
                 (if (eolp) (not (haskell--in-code-block-p)) (haskell--prose-p)))
      (when (haskell--bird-p) (forward-char))
      (skip-chars-forward " \t")
      (point))))

(defun haskell--suggest-column ()
  "Suggest indentation from the previous code line, skipping comments."
  (save-excursion
    (beginning-of-line)
    (forward-comment (- (point)))
    (if (bobp) 0
      (let ((end (point)) (case-fold-search nil))
        (beginning-of-line)
        (when (haskell--bird-p) (forward-char))
        (skip-chars-forward " \t" end)
        (+ (current-column)
           (if (string-match-p haskell--opener
                               (buffer-substring-no-properties (point) end))
               haskell-indent-spaces 0))))))

(defun haskell-indent-line ()
  "Suggest indentation on empty code lines.  Keep existing layout."
  (interactive nil haskell-mode)
  (when-let* ((start (haskell--code-start)))
    (if (< start (line-end-position))
        (goto-char (max start (point)))
      (unless (nth 8 (syntax-ppss))
        (goto-char start)
        (delete-horizontal-space)
        (indent-to (haskell--suggest-column))))))

(defun haskell-plain-newline (&optional arg)
  "Insert ARG newlines without indentation."
  (interactive "*P" haskell-mode)
  (let ((electric-indent-mode nil))
    (newline arg t)))

(defun haskell-newline-and-indent (&optional arg)
  "Insert ARG newlines, preserving existing indentation before the first token.
Continue Bird tracks and indent a split expression by one layout step."
  (interactive "*P" haskell-mode)
  (let ((start (haskell--code-start))
        (bol (line-beginning-position)))
    (cond
     ((or (not start) (<= (prefix-numeric-value arg) 0))
      (haskell-plain-newline arg))
     ;; Insert before the indentation while it still belongs to this line.
     ((or (and (bolp) (haskell--bird-p))
          (and (<= (point) start) (< start (line-end-position))))
      (goto-char bol)
      (haskell-plain-newline arg)
      (forward-char (- start bol)))
     (t
      (let ((bird (haskell--bird-p))
            (column (save-excursion (goto-char start) (current-column))))
        (delete-horizontal-space)
        (let ((split (not (eolp))))
          (haskell-plain-newline arg)
          (when bird (insert ">"))
          (if split
              (indent-to (+ column haskell-indent-spaces))
            (haskell-indent-line))))))))

(defun haskell-newline (&optional arg)
  "Insert ARG newlines, using Haskell layout when electric indentation is on."
  (interactive "*P" haskell-mode)
  (if electric-indent-mode
      (haskell-newline-and-indent arg)
    (haskell-plain-newline arg)))

(defun haskell-electric-newline (&optional arg)
  "Insert ARG newlines, reversing the electric indentation choice."
  (interactive "*P" haskell-mode)
  (if electric-indent-mode
      (haskell-plain-newline arg)
    (haskell-newline-and-indent arg)))

(put 'haskell-newline 'delete-selection t)
(put 'haskell-newline-and-indent 'delete-selection t)
(put 'haskell-electric-newline 'delete-selection t)

(defun haskell-newline-or-comment ()
  "Continue a comment with the standard command or split Haskell code."
  (interactive "*" haskell-mode)
  (if (and (nth 4 (syntax-ppss)) (haskell--code-start))
      (default-indent-new-line nil t)
    (haskell-newline-and-indent)))

(defun haskell--bird-prefix (start)
  "Return the continuation prefix for a Bird comment starting at START."
  (save-excursion
    (beginning-of-line)
    (cond ((looking-at ">[ \t]*--+[ \t]*") (match-string-no-properties 0))
          ((and start (eq (char-after start) ?-)) "> -- ")
          (t "> "))))

(defun haskell--literate-break (&optional soft)
  "Keep Bird prefixes when continuing comments or auto-filling with SOFT breaks."
  (cond
   ((haskell--bird-p)
    (let ((adaptive-fill-mode nil)
          (fill-prefix (haskell--bird-prefix (nth 8 (syntax-ppss)))))
      (comment-indent-new-line soft)))
   ((haskell--prose-p)
    (let ((comment-start nil)) (default-indent-new-line soft)))
   (t (comment-indent-new-line soft))))

(defun haskell--fill-paragraph (justify)
  "Fill prose or a comment at point without reflowing surrounding code."
  (if (and (derived-mode-p 'literate-haskell-mode) (haskell--prose-p))
      (let* ((boundary (concat "\\|^>\\|" haskell--code-marker))
             (paragraph-start (concat paragraph-start boundary))
             (paragraph-separate (concat paragraph-separate boundary)))
        ;; Filling a separator would advance into the following code.
        (unless (save-excursion (beginning-of-line) (looking-at paragraph-separate))
          (fill-paragraph justify)))
    (comment-normalize-vars)
    (let* ((state (syntax-ppss))
           (start (or (and (nth 4 state) (nth 8 state))
                      (save-excursion
                        (beginning-of-line)
                        (comment-search-forward (line-end-position) t)))))
      (if (and start (eq (char-after start) ?{))
          ;; The generic line-comment filler repeats the opener on every line.
          (let ((adaptive-fill-mode nil)
                (fill-prefix (when (haskell--bird-p) "> ")))
            (save-restriction
              (narrow-to-region start (save-excursion
                                        (goto-char start)
                                        (forward-comment 1)
                                        (point)))
              (fill-paragraph justify)))
        (when start
          (let ((fill-prefix (if (haskell--bird-p)
                                 (haskell--bird-prefix start)
                               fill-prefix)))
            (fill-comment-paragraph justify))))))
  t)

(defun haskell--code-ranges (beg end)
  "Collect contiguous code ranges between BEG and END in reverse edit order."
  (save-excursion
    (goto-char end)
    (setq end (line-end-position))
    (goto-char beg)
    (beginning-of-line)
    (let ((case-fold-search nil)
          (latex (and (haskell--in-code-block-p) (point)))
          (next (concat "^>\\|" haskell--code-marker))
          ranges)
      (while (re-search-forward (if latex haskell--code-marker next) end t)
        (cond
         (latex
          (push (list latex (match-beginning 0) nil) ranges)
          (setq latex nil))
         ((eq (char-before) ?>)
          (let ((start (match-beginning 0)))
            (goto-char (if (re-search-forward "^[^>]" end t)
                           (match-beginning 0) end))
            (push (list start (point) t) ranges)))
         ((equal (match-string 1) "begin")
          (setq latex (line-beginning-position 2)))))
      (when latex (push (list latex end nil) ranges))
      ranges)))

(defun haskell--comment-tracks (beg end arg)
  "Comment the Bird tracks between BEG and END after their prefixes."
  (let ((prefix (comment-padright comment-start (comment-add arg))))
    (combine-change-calls beg end
      (replace-regexp-in-region "\\(\\(?:\\`\\|^>\\)[ \t]*\\)\\([^ \t\n]\\)"
                                (concat "\\1" prefix "\\2") beg end))))

(defun haskell--edit-comments (beg end arg uncomment)
  "Comment or UNCOMMENT contiguous code ranges between BEG and END with ARG."
  (save-excursion
    (goto-char end)
    (pcase-dolist (`(,from ,to ,bird) (haskell--code-ranges beg end))
      ;; The first selected track may start after its marker.
      (let ((start (max beg (if (and bird (not uncomment)) (1+ from) from)))
            (limit (min end to)))
        (save-excursion
          (goto-char start)
          (when (and (< start limit) (re-search-forward "[^ \t\n]" limit t))
            (cond (uncomment (uncomment-region-default start limit arg))
                  (bird (haskell--comment-tracks start limit arg))
                  (t (comment-region-default start limit arg)))))))
    ;; An immediate uncomment uses forward-comment before redisplay.
    (syntax-propertize (point))))

(defun haskell--comment-region (beg end &optional arg)
  (if (or (consp arg) (< (prefix-numeric-value arg) 0))
      (uncomment-region beg end (and (numberp arg) (- arg)))
    (haskell--edit-comments beg end arg nil)))

(defun haskell--uncomment-region (beg end &optional arg)
  (haskell--edit-comments beg end arg t))

(defun haskell--ghci ()
  "Start or reuse the GHCi Comint buffer."
  (make-comint "GHCi" (or (executable-find "ghci")
                          (user-error "Install GHC and put ghci on PATH"))
               nil "-ignore-dot-ghci"))

(put 'haskell--ghci 'romacs-lint-cost '(process . "starts GHCi on first use"))

(defun haskell-ghci ()
  "Switch to the shared GHCi session, starting it if needed."
  (interactive nil haskell-mode)
  (pop-to-buffer (haskell--ghci)))

(defun haskell-ghci-eval (expression)
  "Send EXPRESSION to GHCi and display its output."
  (interactive "sGHCi expression: " haskell-mode)
  (let* ((buffer (haskell--ghci))
         (process (get-buffer-process buffer)))
    (comint-send-string process (concat expression "\n"))
    (display-buffer buffer)
    process))

(defun haskell-ghci-load ()
  "Load the current saved file into GHCi."
  (interactive nil haskell-mode)
  (unless (and buffer-file-name (not (buffer-modified-p))
               (file-exists-p buffer-file-name))
    (user-error "Save the Haskell file first"))
  (let ((dir (file-name-directory buffer-file-name))
        (print-escape-newlines t))
    ;; GHCi takes the rest of :cd literally, but :load parses quoted names.
    (when (string-match-p "[\r\n]" dir)
      (user-error "GHCi cannot change to a directory containing a newline"))
    (haskell-ghci-eval (concat ":cd " dir "\n:load " (prin1-to-string buffer-file-name)))))

(defvar-keymap haskell-mode-map
  :doc "Keys of `haskell-mode'."
  "<remap> <newline>" #'haskell-newline
  "<remap> <newline-and-indent>" #'haskell-newline-and-indent
  "<remap> <default-indent-new-line>" #'haskell-newline-or-comment
  "<remap> <electric-indent-just-newline>" #'haskell-plain-newline
  "<remap> <electric-newline-and-maybe-indent>" #'haskell-electric-newline
  "C-c C-z" #'haskell-ghci
  "C-c C-l" #'haskell-ghci-load
  "C-c C-e" #'haskell-ghci-eval)

;;;###autoload
(define-derived-mode haskell-mode prog-mode "Haskell"
  "Edit Haskell.  TAB suggests indentation only on empty code lines.
Use \\[haskell-ghci-load] to load the saved file, \\[haskell-ghci-eval]
to evaluate an expression and \\[haskell-ghci] to switch to GHCi."
  (setq-local comment-start "-- ")
  (setq-local comment-end "")
  (setq-local comment-start-skip "\\(?:--+\\|{-+\\)[ \t]*")
  (setq-local syntax-propertize-function haskell--syntax)
  (setq-local font-lock-defaults '(haskell--font-lock))
  (setq-local fill-paragraph-function #'haskell--fill-paragraph)
  (setq-local indent-tabs-mode nil)
  (setq-local electric-indent-inhibit t)
  (setq-local electric-pair-open-newline-between-pairs nil)
  (setq-local indent-region-function #'ignore)
  (setq-local indent-line-function #'haskell-indent-line))

;;;###autoload
(define-derived-mode literate-haskell-mode haskell-mode "Literate Haskell"
  "Edit Haskell on lines starting with > or inside LaTeX code blocks."
  (setq-local comment-line-break-function #'haskell--literate-break)
  (setq-local uncomment-region-function #'haskell--uncomment-region)
  (setq-local comment-region-function #'haskell--comment-region)
  (setq-local syntax-propertize-function #'haskell--literate-syntax))

;;;###autoload (add-to-list 'auto-mode-alist '("\\.hs\\'" . haskell-mode) t)
;;;###autoload (add-to-list 'auto-mode-alist '("\\.lhs\\'" . literate-haskell-mode) t)

(provide 'haskell-mode)
;;; haskell-mode.el ends here
