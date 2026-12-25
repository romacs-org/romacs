;;; romacs-truncate.el --- Truncate text within its width  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `truncate-string-to-width' with an ellipsis wider than END-COLUMN
;; returns all of its string and the ellipsis.  A caller whose width can
;; be that narrow uses `romacs-truncate', which leaves the ellipsis out.

;;; Code:

(require 'mule-util)

;;; Cutting to a width

(defun romacs-truncate--joined-p (string index)
  "Whether STRING's character at INDEX is drawn with the one before it: a
mark, or what a joiner ties to it."
  (and (< 0 index (length string))
       (or (zerop (char-width (aref string index))) (eq (aref string (1- index)) #x200d))))

;;;###autoload
(defun romacs-truncate-head (string width)
  "The start of STRING in at most WIDTH columns, no joined character split."
  (if (<= (string-width string) width) string
    (let ((end 0) (step width))
      ;; Most characters take one column, so the first step is mostly the last.
      (while (> step 0)
        (let ((next (min (length string) (+ end step))))
          (while (romacs-truncate--joined-p string next) (setq next (1+ next)))
          (let ((left (- width (string-width string 0 next))))
            (if (< left 0) (setq step (/ step 2))
              (setq end next step (min step left))))))
      (substring string 0 end))))

(defun romacs-truncate--tail (string width)
  "The end of STRING in at most WIDTH columns, no joined character split."
  (let ((start (length string)))
    (while (and (> start 0) (<= (string-width string (1- start)) width))
      (setq start (1- start)))
    (while (romacs-truncate--joined-p string start) (setq start (1+ start)))
    (substring string start)))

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
  (let ((cut (if (<= (string-width string) width) string (romacs-truncate--elide string width))))
    (if padding (concat cut (make-string (max 0 (- width (string-width cut))) padding)) cut)))

;;;###autoload
(defun romacs-truncate-start (string width)
  "The end of STRING in at most WIDTH columns, a cut one starting with an
ellipsis when WIDTH leaves room for more than that."
  (if (<= (string-width string) width) string
    (let ((dots (romacs-truncate--dots width)))
      (concat dots (romacs-truncate--tail string (- width (string-width dots)))))))

(defconst romacs-truncate--separators "\\(?:[ \t]+[^[:alnum:] \t]+\\)*[ \t:,;·]*"
  "What an ellipsis does not follow.  A sign that ends a word, as in C++, stays.")

;;;###autoload
(defun romacs-truncate-words (string width)
  "STRING in at most WIDTH columns, cut after a word if one ends past half
of WIDTH, without the separators there.  The ellipsis has the face of
what it follows."
  (let ((dots (romacs-truncate--dots width)))
    (cond ((<= (string-width string) width) string)
          ((string-empty-p dots) (romacs-truncate-head string width))
          (t (let* ((head (romacs-truncate-head string (- width (string-width dots))))
                    ;; At a word's end when STRING goes on with a blank.
                    (space (and (not (memq (aref string (length head)) '(?\s ?\t ?\n)))
                                (string-match-p "[[:space:]]+[^[:space:]]*\\'" head)))
                    (head (if (and space (> (string-width head 0 space) (/ width 2))) (substring head 0 space) head))
                    (head (string-trim-right head romacs-truncate--separators)))
               (concat head (propertize dots 'face (get-text-property (max 0 (1- (length head))) 'face string))))))))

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
  (if (<= (string-width name) width) name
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
No more of TEXT is read than WIDTH can show, however long it is."
  (let* ((text (or text ""))
         (from (or (string-match-p romacs-truncate--said text) (length text)))
         ;; Indented code has a few blanks to a character shown.
         (to (min (length text) (+ from (* 8 (max 16 width)))))
         (line (string-join (split-string (substring text from to)) " ")))
    (if (or (> (string-width line) width) (string-match-p romacs-truncate--said text to))
        (romacs-truncate--elide line width)
      line)))

(provide 'romacs-truncate)
;;; romacs-truncate.el ends here
