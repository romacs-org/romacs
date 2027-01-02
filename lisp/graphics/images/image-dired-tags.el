;;; image-dired-tags.el --- Tag support for Image-Dired  -*- lexical-binding: t -*-

;; Copyright (C) 2005-2026 Free Software Foundation, Inc.

;; Author: Mathias Dahl <mathias.rem0veth1s.dahl@gmail.com>
;; Maintainer: Stefan Kangas <stefankangas@gmail.com>
;; Keywords: multimedia
;; Package: image-dired

;; This file is part of Romacs.

;; Romacs is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; Romacs is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with Romacs.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; See the description of the `image-dired' package.

;;; Code:

(require 'cl-lib)
(require 'dired)

(require 'image-dired-util)
(require 'romacs-key-hint)
(require 'romacs-ui-faces)

(defvar image-dired-dir)
(defvar image-dired-thumbnail-storage)
(defvar image-dired-tags-db-file)

(defmacro image-dired--with-db-file (&rest body)
  "Run BODY in a temp buffer containing `image-dired-tags-db-file'.
Return the value of last form in BODY."
  (declare (indent 0) (debug t))
  `(with-temp-buffer
     (if (file-exists-p image-dired-tags-db-file)
         (insert-file-contents image-dired-tags-db-file))
     ,@body))

(defun image-dired-sane-db-file ()
  "Check if `image-dired-tags-db-file' exists.
If not, try to create it (including any parent directories).
Signal error if there are problems creating it."
  (require 'image-dired)                ; for `image-dired-dir'
  (or (file-exists-p image-dired-tags-db-file)
      (let (dir buf)
        (unless (file-directory-p (setq dir (file-name-directory
                                             image-dired-tags-db-file)))
          (with-file-modes #o700
            (make-directory dir t)))
        (with-current-buffer (setq buf (create-file-buffer
                                        image-dired-tags-db-file))
          (with-file-modes #o600
            (write-file image-dired-tags-db-file)))
        (kill-buffer buf)
        (file-exists-p image-dired-tags-db-file))
      (error "Could not create %s" image-dired-tags-db-file)))

(defvar image-dired-tag-history nil "Variable holding the tag history.")

(defun image-dired--parse-record (text)
  "Return (COMMENT . TAGS) for the fields in TEXT."
  (let ((fields (split-string text ";" t)))
    (if (and fields (string-prefix-p "comment:" (car fields)))
        (cons (substring (car fields) 8) (cdr fields))
      (cons nil fields))))

(defun image-dired--change-record (record edits)
  "Apply EDITS, newest first, to RECORD.  Return nil for an empty row."
  (let ((comment (car record)) (tags (cdr record)))
    (pcase-dolist (`(,kind ,value) (nreverse edits))
      (pcase kind
        ('comment (setq comment (unless (string-empty-p value) value)))
        ('remove (setq tags (remove value tags)))
        ('add (unless (member value tags)
                (setq tags (append tags (list value)))))))
    (when (and (not comment) tags (string-prefix-p "comment:" (car tags)))
      (user-error "Remove tag %S first or it would become the comment" (car tags)))
    (and (or comment tags) (cons comment tags))))

(defun image-dired--insert-record (file record)
  "Insert FILE's RECORD at point."
  (unless (bolp) (insert "\n"))
  (insert file)
  (when (car record) (insert ";comment:" (car record)))
  (dolist (tag (cdr record)) (insert ";" tag))
  (insert "\n"))

(defun image-dired--pending-edits (changes)
  "Validate CHANGES before opening the database and group edits by filename."
  (let ((pending (make-hash-table :test #'equal)))
    (pcase-dolist (`(,file ,kind ,value) changes)
      (when (string-match-p "[;\n]" file)
        (user-error "Image-Dired cannot store filenames containing semicolons or newlines: %S" file))
      (when (and (eq kind 'comment) (string-match-p "[;\n]" value))
        (user-error "Image-Dired comments cannot contain semicolons or newlines"))
      (if (eq kind 'add)
          (dolist (tag (split-string value ";" t))
            (when (or (string-prefix-p "comment:" tag) (string-search "\n" tag))
              (user-error "Image-Dired tags cannot start with `comment:' or contain newlines: %S" tag))
            (push (list 'add tag) (gethash file pending)))
        (push (list kind value) (gethash file pending))))
    pending))

(defun image-dired--save-metadata ()
  "Save the current database buffer once, creating a private file if needed."
  (setq buffer-file-name image-dired-tags-db-file)
  (if (file-exists-p buffer-file-name)
      (save-buffer)
    (let ((dir (file-name-directory (expand-file-name buffer-file-name))))
      (unless (file-directory-p dir)
        (with-file-modes #o700 (make-directory dir t))))
    (with-file-modes #o600 (save-buffer))))

(defun image-dired--metadata (&optional changes)
  "Read the database once into a table of FILE to (COMMENT . TAGS).
Apply CHANGES, a list of (FILE KIND VALUE), saving changed rows together.
An absent database stays absent until there is a record to save."
  (let ((pending (image-dired--pending-edits changes))
        (index (make-hash-table :test #'equal)))
    (require 'image-dired)
    (image-dired--with-db-file
      (setq-local case-fold-search nil)
      (set-buffer-modified-p nil)
      (while (re-search-forward "^\\([^;\n]+\\);\\(.*\\)$" nil t)
        (let* ((file (match-string 1))
               (old (image-dired--parse-record (match-string 2)))
               (edits (gethash file pending))
               (record (if edits (image-dired--change-record old edits) old)))
          (when edits (remhash file pending))
          ;; Reads and edits both use the first row for a filename.
          (unless (gethash file index) (puthash file record index))
          (unless (equal old record)
            (delete-region (pos-bol) (pos-bol 2))
            (when record (image-dired--insert-record file record)))))
      (goto-char (point-max))
      (dolist (change changes)
        (let* ((file (car change)) (edits (gethash file pending)))
          (when edits
            (remhash file pending)
            (when-let* ((record (image-dired--change-record nil edits)))
              (puthash file record index)
              (image-dired--insert-record file record)))))
      (when (buffer-modified-p) (image-dired--save-metadata))
      index)))

(defun image-dired-write-tags (file-tags)
  "Add tags from FILE-TAGS, an alist of (FILE . TAG) pairs.
Separate multiple tags with semicolons."
  (image-dired--metadata
   (mapcar (lambda (entry) (list (car entry) 'add (cdr entry))) file-tags)))

(defun image-dired-remove-tag (files tag)
  "For each file in FILES, remove TAG from the image database.
FILES can be a name of a single file (a string) or a list of file names."
  (unless (or (stringp files) (listp files))
    (error "Files must be a string or a list of strings!"))
  (image-dired--metadata
   (mapcar (lambda (file) (list file 'remove tag)) (ensure-list files))))

(defun image-dired-list-tags (file)
  "Read all tags for image FILE from the image database."
  (cdr (gethash file (image-dired--metadata))))

;;;###autoload
(defun image-dired-tag-files (arg)
  "Tag file(s) which are marked in a Dired buffer.
With prefix ARG, tag the file at point."
  (interactive "P" dired-mode)
  (let ((tag (completing-read
              "Tags to add (separate tags with a semicolon): "
              image-dired-tag-history nil nil nil 'image-dired-tag-history))
        files)
    (if arg
        (setq files (list (dired-get-filename)))
      (setq files (dired-get-marked-files)))
    (image-dired-write-tags
     (mapcar
      (lambda (x)
        (cons x tag))
      files))))

;;;###autoload
(defun image-dired-delete-tag (arg)
  "Remove tag for selected file(s).
With prefix argument ARG, remove tag from file at point."
  (interactive "P" dired-mode)
  (let ((tag (completing-read "Tag to remove: " image-dired-tag-history
                              nil nil nil 'image-dired-tag-history))
        files)
    (if arg
        (setq files (list (dired-get-filename)))
      (setq files (dired-get-marked-files)))
    (image-dired-remove-tag files tag)))
(put 'image-dired-delete-tag 'romacs-danger t) ; Its database is saved at once.

(defun image-dired-write-comments (file-comments)
  "Write FILE-COMMENTS, an alist of (FILE . COMMENT) pairs, to the database."
  (image-dired--metadata
   (mapcar (lambda (entry) (list (car entry) 'comment (cdr entry))) file-comments)))

(defun image-dired-update-property (prop value)
  "Set text property PROP of text at point to have the given VALUE."
  (let ((inhibit-read-only t))
    (put-text-property
     (point) (1+ (point))
     prop
     value)))

;;;###autoload
(defun image-dired-dired-comment-files ()
  "Add comment to current or marked files in Dired."
  (interactive nil dired-mode)
  (let ((comment (image-dired-read-comment)))
    (image-dired-write-comments
     (mapcar
      (lambda (curr-file)
        (cons curr-file comment))
      (dired-get-marked-files)))))

(defun image-dired-read-comment (&optional file)
  "Read comment for an image.
Optionally use old comment from FILE as initial value."
  (let ((comment
         (read-string
          "Comment: "
          (if file (image-dired-get-comment file)))))
    comment))

(defun image-dired-get-comment (file)
  "Get comment for file FILE."
  (car (gethash file (image-dired--metadata))))


;;; Editing comments and tags
;; A buffer of a comment line and a tags line for each image.  All but what
;; follows a label is read-only; a label's last character holds, as
;; `image-dired-field', (FILE KIND OLD): KIND `comment' or `tags', and what
;; the database has of it, as the line showed it.

(defun image-dired-edit--insert-field (file kind label text)
  "Insert the line of FILE's KIND, `comment' or `tags': LABEL, then TEXT."
  (insert (propertize label 'face 'romacs-ui-kv-label 'read-only t)
          (propertize " " 'read-only t 'rear-nonsticky t 'image-dired-field (list file kind text))
          text (propertize "\n" 'read-only t)))

(defun image-dired-edit--insert-file (file record)
  "Insert FILE's thumbnail if available, its name, and the comment and tags from RECORD."
  (let ((start (point)) (thumbnail (image-dired-thumb-name file)))
    (when (and (display-images-p) (file-exists-p thumbnail))
      (insert-image (create-image thumbnail))
      (insert "\n"))
    (insert (propertize (file-name-nondirectory file) 'face 'romacs-ui-section-heading 'help-echo file) "\n")
    (add-text-properties start (point) '(read-only t front-sticky (read-only))))
  (image-dired-edit--insert-field file 'comment "  Comment" (or (car record) ""))
  (image-dired-edit--insert-field file 'tags "  Tags   " (string-join (cdr record) ","))
  (insert (propertize "\n" 'read-only t)))

(defun image-dired-edit--fields ()
  "Where the text of each field starts, in order."
  (let ((pos (point-min)) (starts nil))
    (while (setq pos (next-single-property-change pos 'image-dired-field))
      (when (get-text-property pos 'image-dired-field) (push (1+ pos) starts)))
    (nreverse starts)))

(defun image-dired-edit--changes ()
  "The fields edited in the whole buffer, each (FILE KIND OLD NEW)."
  (save-restriction
    (widen)
    (cl-loop for start in (image-dired-edit--fields)
             for field = (get-text-property (1- start) 'image-dired-field)
             for new = (buffer-substring-no-properties start (text-property-any start (point-max) 'read-only t))
             unless (equal new (nth 2 field)) collect (append field (list new)))))

(defun image-dired-edit--tags (text)
  "The tags in TEXT, separated by commas."
  (split-string text "[,;\n]" t "[ \t]+"))

(defun image-dired-edit-save ()
  "Save the comments and tags edited, and close the buffer."
  (interactive nil image-dired-edit-mode)
  (let ((changes (image-dired-edit--changes)) edits)
    (pcase-dolist (`(,file ,kind ,old ,new) changes)
      (if (eq kind 'comment)
          (push (list file 'comment (string-trim (replace-regexp-in-string "[;\n]+" " " new))) edits)
        (let ((old (image-dired-edit--tags old)) (new (image-dired-edit--tags new)))
          (dolist (tag (seq-difference old new)) (push (list file 'remove tag) edits))
          (dolist (tag (seq-difference new old)) (push (list file 'add tag) edits)))))
    (when edits (image-dired--metadata (nreverse edits)))
    (quit-window t)
    (message "Saved the comments and tags of %d image(s)" (length (seq-uniq (mapcar #'car changes))))))

(defun image-dired-edit-cancel ()
  "Close the buffer and save nothing."
  (interactive nil image-dired-edit-mode)
  (quit-window t)
  (message "Nothing saved"))

(defun image-dired-edit-next ()
  "Go to the next field, after the last to the first."
  (interactive nil image-dired-edit-mode)
  (let ((fields (image-dired-edit--fields)))
    (goto-char (or (seq-find (lambda (start) (> start (point))) fields) (car fields)))))

(defun image-dired-edit-previous ()
  "Go to the previous field, before the first to the last."
  (interactive nil image-dired-edit-mode)
  (let ((fields (reverse (image-dired-edit--fields))))
    (goto-char (or (seq-find (lambda (start) (< start (pos-bol))) fields) (car fields)))))

(defvar-keymap image-dired-edit-mode-map
  :doc "Keys of the buffer that edits images' comments and tags."
  "TAB" #'image-dired-edit-next
  "RET" #'image-dired-edit-next
  "<backtab>" #'image-dired-edit-previous
  "C-c C-c" #'image-dired-edit-save
  "C-c C-k" #'image-dired-edit-cancel)

(define-derived-mode image-dired-edit-mode text-mode "Image Data"
  "Edit the comments and tags of images.  A comma separates tags.
\\{image-dired-edit-mode-map}"
  :interactive nil
  (romacs-set-page-default nil)
  (setq-local header-line-format
              '((:eval (romacs-key-hints-after
                        " " '((image-dired-edit-save . "save") (image-dired-edit-cancel . "cancel")
                              (image-dired-edit-next . "next field"))
                        'shadow)))))

;;;###autoload
(defun image-dired-dired-edit-comment-and-tags ()
  "Edit the comments and tags of the current or marked image files.
Each file has a line for its comment and one for its tags, separated by
commas, to edit as text."
  (interactive nil dired-mode)
  (let ((files (dired-get-marked-files)))
    (pop-to-buffer-same-window "*Image-Dired Edit Meta Data*")
    (image-dired-edit-mode)
    (let ((inhibit-read-only t) (index (image-dired--metadata)))
      (erase-buffer)
      (dolist (file files)
        (image-dired-edit--insert-file file (gethash file index))))
    (setq buffer-undo-list nil)
    (set-buffer-modified-p nil)
    (goto-char (car (image-dired-edit--fields)))))

(provide 'image-dired-tags)

;;; image-dired-tags.el ends here
