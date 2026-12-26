;;; vc-file-row.el --- A changed file as one row  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; How Romacs says that a file changed: its status, its path, the lines
;; added and removed and a bar of them.  The change views head a file's
;; section with it and an agent's chat ends a turn with it.  An entry is a
;; plist as `change-files' gives it: :file, :status, :added, :deleted, :old
;; when it moved, :binary.  Nothing here knows a buffer or a repository.

;;; Code:

(require 'romacs-icons)
(require 'romacs-ui-faces)

(defcustom vc-change-status-glyphs
  '((added "A" vc-change-added) (modified "M" vc-change-modified)
    (deleted "D" vc-change-removed) (renamed "R" vc-change-moved)
    (copied "C" vc-change-moved) (typechange "T" vc-change-modified)
    (unmerged "U" error) (untracked "?" shadow))
  "Each file status's glyph in a change view: (STATUS GLYPH FACE)."
  :type '(repeat (list symbol string face)) :group 'vc-change)

(defcustom vc-change-bar-glyph "■"
  "The glyph diffstat bars are drawn with."
  :type 'string :group 'vc-change)

(defface vc-change-added '((t :inherit success :weight normal))
  "Added: a status glyph, a count, a bar's part." :group 'vc-change)

(defface vc-change-removed '((t :inherit error :weight normal))
  "Removed: a status glyph, a count, a bar's part." :group 'vc-change)

(defface vc-change-modified '((t :inherit warning :weight normal))
  "A modified file's status glyph." :group 'vc-change)

(defface vc-change-moved '((t :inherit font-lock-keyword-face))
  "A renamed or copied file's status glyph." :group 'vc-change)

(defun vc-file-row-bar (added deleted width)
  "A bar of WIDTH glyphs, as much added as ADDED is of ADDED and DELETED."
  (let* ((total (+ added deleted))
         (plus (if (zerop total) 0 (round (* width (/ added (float total)))))))
    (concat (propertize (apply #'concat (make-list plus vc-change-bar-glyph)) 'face 'vc-change-added)
            (propertize (apply #'concat (make-list (- width plus) vc-change-bar-glyph)) 'face 'vc-change-removed))))

(defun vc-file-row-counts (added deleted)
  "ADDED and DELETED as `+N −M' in diff faces."
  (concat (propertize (format "+%d" added) 'face 'vc-change-added) " "
          (propertize (format "−%d" deleted) 'face 'vc-change-removed)))

(defun vc-file-row-path (entry)
  "ENTRY's path as its line shows it, its old one first when it moved."
  (if-let* ((old (plist-get entry :old)))
      (concat (propertize old 'face 'shadow) (propertize " → " 'face 'shadow) (plist-get entry :file))
    (plist-get entry :file)))

(defun vc-file-row--stats (entry largest)
  "ENTRY's counts and a bar scaled against at least 10 lines or LARGEST."
  (let ((added (plist-get entry :added)) (deleted (plist-get entry :deleted)))
    (cond ((plist-get entry :binary) (propertize "binary" 'face 'shadow))
          (added (let* ((total (+ added deleted))
                        (scale (max 10 largest))
                        (len (if (zerop total) 0
                               (max 1 (round (* 10 (/ total (float scale))))))))
                   (concat (vc-file-row-counts added deleted) " "
                           (vc-file-row-bar added deleted len)))))))

(defun vc-file-row (entry width largest)
  "ENTRY's row: its icon, status, and path padded to WIDTH, then its counts
and bar, scaled against LARGEST."
  (let* ((status (assq (plist-get entry :status) vc-change-status-glyphs))
         (file (plist-get entry :file)) (path (vc-file-row-path entry))
         (icon (and (romacs-icons-p 'vc)
                    (if (string-suffix-p "/" file) (romacs-icons-for-directory file) (romacs-icons-for-file file)))))
    (concat (and icon (concat icon " "))
            (propertize (or (nth 1 status) " ") 'face (nth 2 status)) " "
            path (make-string (max 1 (- width (string-width path))) ?\s)
            (vc-file-row--stats entry largest))))

(defun vc-file-row-width (files)
  "The column FILES' counts align to: past the longest path, within reason."
  (min 72 (+ 2 (apply #'max 0 (mapcar (lambda (f) (string-width (vc-file-row-path f))) files)))))

(defun vc-file-row-largest (files)
  "The most lines any of FILES changed."
  (apply #'max 1 (mapcar (lambda (f) (+ (or (plist-get f :added) 0) (or (plist-get f :deleted) 0))) files)))

(provide 'vc-file-row)
;;; vc-file-row.el ends here
