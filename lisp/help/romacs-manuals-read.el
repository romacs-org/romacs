;;; romacs-manuals-read.el --- The manuals installed on the system  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What Info and man have on this machine, as rows for romacs-manuals.el.
;; There may be tens of thousands, so a worker VM reads them:
;; `romacs-manuals-read' takes and returns plain data.
;;
;; A row is [(KIND TARGET NAME) NAME WHERE TEXT LABEL ICON]: KIND `info' or
;; `man' and TARGET what that reader opens, WHERE the man section or the
;; guide a chapter is in, TEXT what it is about, LABEL the NAME and WHERE as
;; shown and ICON a heading's alone.  What names a row has its NAME too: a
;; chapter is about more than one thing.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defconst romacs-manuals-read--info
  "^\\* +\\([^\n]+?\\): *(\\([^)\n]+\\))\\([^\n]*?\\)\\.\\(?:[ \t]+\\|$\\)\\(.*\\(?:\n[ \t]+[^ \t\n].*\\)*\\)"
  "An entry of an Info directory: its name, file, node and text.")

(defconst romacs-manuals-read--man
  "^\\([^\n(]+\\)(\\([^)\n]+\\))\\(,[^\n]*?\\)?[ \t]+-+[ \t]+\\(.*?\\)\\.?$"
  "A line of `man -k': a page's names, their section, more of them, each
with its own, and what they are about.")

(defun romacs-manuals-read--text (text)
  "TEXT on one line, without its final period."
  (string-remove-suffix "." (string-trim (replace-regexp-in-string "[ \t\n]+" " " text))))

(defface romacs-manuals-where '((t :inherit romacs-ui-muted))
  "A man page's section or the guide a chapter is in, after its name.")

(defun romacs-manuals-read-row (kind target name where text)
  "The row of the manual NAME, which KIND's reader opens as TARGET."
  (vector (list kind target name) name where (and text (propertize text 'face 'romacs-manuals-where))
          (if where (concat name (propertize (concat "(" where ")") 'face 'romacs-manuals-where)) name)
          nil))

(defun romacs-manuals-read--sorted (rows)
  "ROWS as a vector, by name in any case, each once."
  (let ((seen (make-hash-table :test #'equal)))
    (vconcat (sort (seq-remove (lambda (row)
                                 (prog1 (gethash (aref row 0) seen) (puthash (aref row 0) t seen)))
                               rows)
                   :key (lambda (row) (downcase (aref row 1)))))))

(defun romacs-manuals-read--info-group (node heading)
  "The group of an Info entry for NODE under HEADING.
Guides to another editor and its packages are not offered first."
  (cond ((not (member node '("" "Top"))) 'chapters)
        ((string-match-p "\\bEmacs\\b" heading) 'more-guides)
        (t 'guides)))

(defun romacs-manuals-read--directory ()
  "The entries of the Info directory in the buffer, each (GROUP . ROW)."
  (goto-char (point-min))
  (let ((heading "") (entries nil))
    (while (re-search-forward (concat romacs-manuals-read--info "\\|^\\([[:alpha:]].*\\)$") nil t)
      (if (match-beginning 5) (setq heading (match-string 5))
        (let* ((file (match-string 2)) (node (string-trim (match-string 3)))
               (group (romacs-manuals-read--info-group node heading)) (name (match-string 1)))
          (push (cons group (romacs-manuals-read-row
                             'info (format "(%s)%s" file (if (equal node "") "Top" node)) name (and (eq group 'chapters) file)
                             (let ((text (save-match-data (romacs-manuals-read--text (match-string 4)))))
                               ;; Many a chapter says no more than what it is called.
                               (if (equal text "") (and (eq group 'chapters) node) text))))
                entries))))
    (nreverse entries)))

(defun romacs-manuals-read--man-group (section)
  "The group of a man page in SECTION."
  (pcase (aref section 0) (?1 'commands) (?8 'administration) (?5 'formats) (?7 'concepts) (_ 'programming)))

(defun romacs-manuals-read--names (names section more)
  "The pages a line names, each (NAME . SECTION).
NAMES are in SECTION, and MORE, or nil, are each with its own."
  (nconc (mapcar (lambda (name) (cons name section)) (split-string names "," t "[ \t]+"))
         (cl-loop for start = 0 then (match-end 0)
                  while (and more (string-match "\\([^ \t,(]+\\) *(\\([^)]+\\))" more start))
                  collect (cons (match-string 1 more) (match-string 2 more)))))

(defun romacs-manuals-read--pages ()
  "The man pages the buffer's `man -k' lists, each (GROUP . ROW)."
  (goto-char (point-min))
  (cl-loop while (re-search-forward romacs-manuals-read--man nil t)
           nconc (let ((text (unless (equal (match-string 4) "(unknown subject)") (match-string 4))))
                   (cl-loop for (name . section) in (save-match-data
                                                      (romacs-manuals-read--names (match-string 1) (match-string 2) (match-string 3)))
                            collect (cons (romacs-manuals-read--man-group section)
                                          (romacs-manuals-read-row 'man (concat name "(" section ")") name section text))))))

(defun romacs-manuals-read (directories program &optional stamp)
  "The manuals in the Info DIRECTORIES and those the man PROGRAM lists.
Returns (STAMP . GROUPS), each group with any manual (GROUP . ROWS), ROWS
a vector; or nil when they are as they were at STAMP."
  (with-temp-buffer
    (dolist (file (mapcar (lambda (dir) (expand-file-name "dir" dir)) directories))
      (when (file-readable-p file)
        (goto-char (point-max))
        (insert-file-contents file)))
    (let ((entries nil) (pages (copy-marker (point-max))))
      (goto-char pages)
      ;; A system may have no man, and one's cuts lines to the terminal.
      (let ((process-environment (cons "COLUMNS=1000" process-environment)))
        (ignore-errors (call-process program nil '(t nil) nil "-k" ".")))
      (let ((now (buffer-hash)))
        (unless (equal now stamp)
          (save-restriction (narrow-to-region (point-min) pages) (setq entries (romacs-manuals-read--directory)))
          (narrow-to-region pages (point-max))
          (setq entries (nconc entries (romacs-manuals-read--pages)))
          (cons now (mapcar (lambda (group) (cons (car group) (romacs-manuals-read--sorted (mapcar #'cdr (cdr group)))))
                            (seq-group-by #'car entries))))))))

(provide 'romacs-manuals-read)
;;; romacs-manuals-read.el ends here
