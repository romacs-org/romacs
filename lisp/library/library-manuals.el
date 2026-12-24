;;; library-manuals.el --- Manuals source for the Romacs Library  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Worker-safe Library source over `romacs-manuals-read'.  Turns Info
;; guides, Info chapters, and system man pages into Library items of
;; type `manual' whose `:place' is a standard bookmark record.  Opening
;; an Info manual uses GNU's `Info-bookmark-jump'; opening a man page
;; uses `library-manuals-man-jump'.

;;; Code:

(require 'cl-lib)
(require 'romacs-manuals-read)

(declare-function Info-bookmark-jump "info" (bookmark))
(declare-function info-initialize "info" ())
(declare-function romacs-manual "romacs-manual" (&optional section))
(declare-function romacs-tutorial "romacs-tutorial" ())
(defvar Info-directory-list)
(defvar Info-additional-directory-list)
(defvar Man-notify-method)

;;;###autoload
(defun library-manuals-man-jump (bookmark)
  "Open the man page recorded in BOOKMARK."
  (let ((page (alist-get 'man-page bookmark))
        (Man-notify-method 'friendly))
    (unless (and (stringp page) (not (string-empty-p page)))
      (user-error "Manual bookmark has no man page"))
    (man page)))

(defun library-manuals--info-place (target)
  "Parse Info TARGET like \"(file)Node\" into an Info bookmark record."
  (if (string-match "\\`(\\([^)]+\\))\\(.*\\)\\'" target)
      (let ((file (match-string 1 target))
            (node (match-string 2 target)))
        `((filename . ,file)
          (info-node . ,(if (string-empty-p node) "Top" node))
          (handler . Info-bookmark-jump)))
    `((filename . ,target) (info-node . "Top") (handler . Info-bookmark-jump))))

(defun library-manuals--row-to-item (group row)
  "Convert a `romacs-manuals-read' ROW in GROUP into a Library scan row."
  (pcase-let* ((`(,kind ,target ,name) (aref row 0))
               (where (aref row 2))
               (about (aref row 3))
               (about-plain (and (stringp about) (substring-no-properties about)))
               (title (if (and about-plain (not (string-empty-p about-plain)))
                          (format "%s — %s" name about-plain)
                        name))
               (tags (delq nil (list (symbol-name group)
                                     (symbol-name kind)
                                     (and (stringp where) (not (string-empty-p where)) where)))))
    (pcase kind
      ('info
       (list (concat "info:" target) title
             :type 'manual :tags tags
             :place (library-manuals--info-place target)))
      ('man
       (list (concat "man:" target) title
             :type 'manual :tags tags
             :place `((man-page . ,target) (handler . library-manuals-man-jump))))
      (_ nil))))

;;;###autoload
(defun library-manuals-scan (source)
  "Scan installed Info manuals and man pages for Library SOURCE.
SOURCE is the source plist (`:directories', `:program' optional).
Runs in a worker VM and returns a list of (PATH TITLE . PLIST) rows."
  (let* ((dirs (or (plist-get source :directories)
                   (progn
                     (require 'info)
                     (info-initialize)
                     (append Info-directory-list Info-additional-directory-list))))
         (program (or (plist-get source :program)
                      (bound-and-true-p manual-program)
                      "man"))
         (read (romacs-manuals-read dirs program)))
    (unless read
      (error "Could not read system manuals"))
    (cl-loop for (group . rows) in (cdr read)
             nconc (cl-loop for row across rows
                            for item = (library-manuals--row-to-item group row)
                            when item collect item))))

;;;###autoload
(defun library-manuals-romacs ()
  "Return Romacs's own manual entries as `((TITLE . SECTION) ...)'.
SECTION is nil for the tutorial or the heading title in `manual.org'.
Reads `manual.org' directly rather than a hard-coded list."
  (let ((file (expand-file-name "manual.org" data-directory))
        (sections nil))
    (when (file-readable-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (while (re-search-forward "^\\* \\(.+\\)$" nil t)
          (push (cons (match-string 1) (match-string 1)) sections))))
    (cons (cons "Tutorial" nil) (nreverse sections))))

;;;###autoload
(defun library-manuals-open-romacs (section)
  "Open Romacs's own manual SECTION, or the tutorial when SECTION is nil."
  (if section
      (romacs-manual section)
    (romacs-tutorial)))

(defconst library-manuals-source
  '("Manuals" :type manual :scan library-manuals-scan)
  "Default `library-sources' entry for installed Info and man manuals.")

(provide 'library-manuals)
;;; library-manuals.el ends here
