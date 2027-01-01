;;; vc-commit-message.el --- Commit messages and trailers for change views  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-ui)
(require 'romacs-quantity)

(defgroup vc-commit nil
  "Commit message formatting and inspection."
  :group 'vc
  :prefix "vc-commit-")

;;;; Faces

(defface vc-commit-subject '((t :inherit bold))
  "A commit's subject line.")

(defface vc-commit-author '((t :inherit font-lock-variable-name-face))
  "A commit author's name.")

(defface vc-commit-email '((t :inherit romacs-ui-muted))
  "A commit author's email address.")

(defface vc-commit-date '((t :inherit romacs-ui-muted))
  "A commit's date and relative age.")

(defface vc-commit-body '((t :inherit default))
  "A commit message's body text.")

(defface vc-commit-trailer-key '((t :inherit font-lock-keyword-face))
  "A trailer key such as Reported-by or Signed-off-by.")

(defface vc-commit-trailer-value '((t :inherit font-lock-string-face))
  "A trailer's value, such as a reporter or issue reference.")

(defface vc-commit-stat '((t :inherit romacs-ui-muted))
  "Diffstat summary lines in a commit inspector.")

(defface vc-commit-match '((t :inherit match))
  "Search match highlight inside a commit message.")

(defun vc-commit-format-subject (subject)
  "Dim the scope prefix of SUBJECT.  Leave the action prominent."
  (if (string-match "\\`\\(?:Merge\\|[^ ,:\t]+\\(?:, *[^ ,:\t]+\\)*:\\) " subject)
      (let ((end (match-end 0)))
        (concat (propertize (substring subject 0 end) 'face 'romacs-ui-row-muted)
                (substring subject end)))
    subject))

;;;; Pure trailer and body parsing

(defconst vc-commit--trailer-re
  "\\`\\([A-Za-z][A-Za-z0-9-]+\\):[ \t]+\\(.+\\)\\'"
  "Regexp matching an RFC-822 style commit trailer line.")

(defconst vc-commit--footer-re
  "\\`\\(Closes\\|Fixes\\|Resolves\\|Refs\\|Bug\\|See\\)[ \t]+\\([^ \t].*\\)\\'"
  "Regexp matching an issue-closing footer line without a colon.")

(defun vc-commit--parse-trailer-line (line)
  "Return (KEY . VALUE) if LINE is a commit trailer or issue footer, else nil."
  (let ((trimmed (string-trim line)))
    (cond
     ((string-match vc-commit--trailer-re trimmed)
      (cons (match-string 1 trimmed) (match-string 2 trimmed)))
     ((string-match vc-commit--footer-re trimmed)
      (cons (match-string 1 trimmed) (match-string 2 trimmed))))))

(defun vc-commit--trailer-paragraph-p (lines)
  "Return non-nil if LINES form a trailer paragraph."
  (and lines (cl-every #'vc-commit--parse-trailer-line lines)))

(defun vc-commit-parse-body (body)
  "Parse commit BODY into (:prose STRING :trailers ((KEY . VALUE) ...)).
Only trailing trailer paragraphs at the end of BODY are separated into
`:trailers'; earlier prose paragraphs stay verbatim in `:prose'."
  (let* ((trimmed (string-trim (or body "") "\n+"))
         (paragraphs (if (string-empty-p trimmed) nil
                       (split-string trimmed "\n[ \t]*\n" t)))
         (trailers nil)
         (rev (reverse paragraphs)))
    (while (and rev
                (let ((lines (split-string (car rev) "\n" t)))
                  (when (vc-commit--trailer-paragraph-p lines)
                    (setq trailers (append (mapcar #'vc-commit--parse-trailer-line lines)
                                           trailers))
                    t)))
      (pop rev))
    (list :prose (string-join (nreverse rev) "\n\n")
          :trailers trailers)))

;;;; Pure formatting

(defun vc-commit--highlight (text regexp)
  "Return copy of TEXT with REGEXP matches highlighted in `vc-commit-match'."
  (if (or (null regexp) (string-empty-p regexp) (string-empty-p text))
      text
    (let ((out (copy-sequence text))
          (case-fold-search t)
          (start 0))
      (condition-case nil
          (while (and (< start (length out))
                      (string-match regexp out start))
            (let ((from (match-beginning 0))
                  (to (match-end 0)))
              (when (< from to)
                (add-face-text-property from to 'vc-commit-match nil out))
              (setq start (max (1+ from) to))))
        (invalid-regexp nil))
      out)))

(defun vc-commit--format-date (time now)
  "Format epoch TIME relative to NOW as `YYYY-MM-DD HH:MM (age)'."
  (if (not (numberp time))
      ""
    (format "%s (%s)"
            (format-time-string "%Y-%m-%d %H:%M" (seconds-to-time time))
            (romacs-age time now))))

(defun vc-commit--format-trailers (trailers &optional highlight indent)
  "Format TRAILERS ((KEY . VALUE) ...) with aligned keys and optional INDENT."
  (when trailers
    (let ((pad (or indent ""))
          (width (apply #'max 0 (mapcar (lambda (tr) (string-width (car tr))) trailers))))
      (mapconcat
       (pcase-lambda (`(,key . ,val))
         (let ((k (propertize (concat key ":") 'face 'vc-commit-trailer-key))
               (gap (make-string (max 1 (1+ (- width (string-width key)))) ?\s))
               (v (propertize val 'face 'vc-commit-trailer-value)))
           (concat pad (vc-commit--highlight (concat k gap v) highlight))))
       trailers "\n"))))

(defun vc-commit-format-meta (info now)
  "Format INFO's author, email and date as a single compact metadata line."
  (let* ((author (or (plist-get info :author) ""))
         (email (plist-get info :email))
         (date (vc-commit--format-date (plist-get info :time) now)))
    (concat (propertize author 'face 'vc-commit-author)
            (if (and email (not (string-empty-p email)))
                (concat " " (propertize (format "<%s>" email) 'face 'vc-commit-email))
              "")
            (if (not (string-empty-p date))
                (concat "  " (propertize date 'face 'vc-commit-date))
              ""))))

(defun vc-commit--aligned-p (line)
  "Look for aligned columns in LINE, ignoring two spaces between sentences."
  (and (string-search "  " line)
       (let ((case-fold-search nil))
         (string-search "  " (replace-regexp-in-string "\\([.!?:]\\)  \\([[:upper:]`(]\\)" "\\1 \\2" line t)))))

(defun vc-commit--literal-line-p (line)
  "Whether LINE has structure that reflow could damage."
  (or (string-match-p "\\b\\(?:https?\\|ftp\\)://\\|[\t|]" line)
      (vc-commit--aligned-p line)
      (string-match-p "\\`\\(?:[ >#({;$•]\\|[-+*] \\|[=~-]\\{3\\}\\|[[:word:]-]+: \\)" line)
      (string-match-p "\\`\\(?:[[:alpha:]])\\|[0-9]+[.)]?\\|[[:word:]]+ -[^ ]+\\) " line)))

(defun vc-commit-unfill (text)
  "Join only hard-wrapped prose in TEXT.  Keep structured paragraphs intact."
  (let (fence)
    (mapconcat
     (lambda (paragraph)
       (let ((literal fence) (lines (split-string paragraph "\n")))
         (while lines
           (let ((line (pop lines)))
             (cond ((and fence (string-prefix-p fence line)) (setq fence nil))
                   (fence)
                   ((string-match "\\`\\(```+\\|~~~+\\)" line)
                    (setq fence (match-string 1 line) literal t))
                   ((or (and lines (< (string-width line) 55)) (vc-commit--literal-line-p line))
                    (setq literal t)))))
         (if literal paragraph (string-replace "\n" " " paragraph))))
     (split-string text "\n\n") "\n\n")))

(defun vc-commit-format-body (body &optional highlight indent unfill)
  "Format BODY with HIGHLIGHT and INDENT.  UNFILL lets the window wrap prose."
  (let* ((parsed (vc-commit-parse-body body))
         (text (plist-get parsed :prose))
         (prose (if unfill (vc-commit-unfill text) text))
         (trailers (plist-get parsed :trailers))
         (pad (or indent ""))
         (parts nil))
    (unless (string-empty-p prose)
      (let* ((indented (if (string-empty-p pad) prose
                         (mapconcat (lambda (l) (if (string-empty-p l) "" (concat pad l)))
                                    (split-string prose "\n") "\n")))
             (faced (propertize indented 'face 'vc-commit-body)))
        (push (vc-commit--highlight faced highlight) parts)))
    (when trailers
      (push (vc-commit--format-trailers trailers highlight pad) parts))
    (string-join (nreverse parts) "\n\n")))

(defun vc-commit-format-change-header (info now &optional highlight collapsed)
  "Format INFO as a commit block for `vc-change-mode' headers.
When COLLAPSED is non-nil, show only the compact author/date metadata line."
  (let* ((meta (vc-commit-format-meta info now))
         (body (unless collapsed
                 (vc-commit-format-body (plist-get info :body) highlight "  "))))
    (concat meta "\n"
            (if (and body (not (string-empty-p body)))
                (concat "\n" body "\n")
              "")
            (romacs-ui-rule) "\n")))

(provide 'vc-commit-message)
;;; vc-commit-message.el ends here
