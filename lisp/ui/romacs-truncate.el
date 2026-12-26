;;; romacs-truncate.el --- Truncate text within its width  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `truncate-string-to-width' in just the ellipsis's columns returns the
;; ellipsis alone.  `romacs-truncate' shows the start of the text there.

;;; Code:

(require 'mule-util)
(require 'subr-x)

;;; Cutting to a width

;; What is drawn as one character can be several: a mark on its letter, a
;; flag's two halves, people joined into one emoji.  `romacs--string-cut'
;; counts and cuts by those.

;;;###autoload
(defun romacs-truncate-head (string width)
  "The start of STRING in at most WIDTH columns, no joined character split.
A STRING that fits is returned itself."
  (if-let* ((end (romacs--string-cut string width))) (substring string 0 end) string))

(defun romacs-truncate--tail (string width)
  "The end of STRING in at most WIDTH columns, no joined character split.
A STRING that fits is returned itself."
  (if-let* ((start (romacs--string-cut string width t))) (substring string start) string))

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
  (let ((cut (if (romacs--string-cut string width) (romacs-truncate--elide string width) string)))
    (if padding (concat cut (make-string (max 0 (- width (string-width cut))) padding)) cut)))

;;;###autoload
(defun romacs-truncate-start (string width)
  "The end of STRING in at most WIDTH columns, a cut one starting with an
ellipsis when WIDTH leaves room for more than that."
  (if (not (romacs--string-cut string width)) string
    (let ((dots (romacs-truncate--dots width)))
      (concat dots (romacs-truncate--tail string (- width (string-width dots)))))))

;;;###autoload
(defun romacs-truncate-mark (string end dots)
  "STRING up to END, then DOTS in the face of the character they follow."
  (let ((face (get-text-property (max 0 (1- end)) 'face string)))
    (concat (substring string 0 end) (if face (propertize dots 'face face) dots))))

(defconst romacs-truncate--separators "\\(?:[ \t]+[^[:alnum:] \t]+\\)*[ \t:,;·]*"
  "What an ellipsis does not follow.  A sign that ends a word, as in C++, stays.")

(defconst romacs-truncate--last-word "[[:blank:]\n\f\r\u200b]+[^[:blank:]\n\f\r\u200b]*\\'"
  "The blanks before a text's last word, and it.  `[:space:]' is what the
current buffer's syntax table says, a newline ends a comment in a program.")

(defun romacs-truncate--word-end (head next half)
  "Where the last whole word of HEAD ends, NEXT the character after HEAD.
HEAD's end, inside a word, if none ends past HALF its columns."
  (let ((space (and (not (memq next '(?\s ?\t ?\n)))
                    (string-match-p romacs-truncate--last-word head))))
    (if (and space (> (string-width (substring head 0 space)) half)) space (length head))))

;;;###autoload
(defun romacs-truncate-words (string width)
  "STRING in at most WIDTH columns, cut after a word if one ends past half
of them, without the separators there.  The ellipsis has the face of what
it follows."
  (let* ((dots (romacs-truncate--dots width))
         (end (and (romacs--string-cut string width) (romacs--string-cut string (- width (string-width dots))))))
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
         (part (+ width 32)) to line)
    ;; Blanks can leave the line short of WIDTH: then read twice as far.
    (while (progn
             (setq to (min (length text) (+ from part))
                   line (string-join (split-string (substring text from to)) " ")
                   part (* 2 part))
             (and (string-match-p romacs-truncate--said text to)
                  ;; The part can end inside a character.  Those before a cut are whole.
                  (let ((whole (romacs--string-cut line (+ width 8))))
                    (setq line (substring line 0 whole))
                    (not (and whole (romacs--string-cut line width)))))))
    (romacs-truncate line width)))

(provide 'romacs-truncate)
;;; romacs-truncate.el ends here
