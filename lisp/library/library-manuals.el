;;; library-manuals.el --- Manuals source for the Romacs Library  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Worker-safe Library source over `romacs-manuals-read'.  Turns Info
;; guides, Info chapters, and system man pages into Library items of
;; type `manual' whose `:place' is a standard bookmark record, for GNU's
;; `Info-bookmark-jump' and `Man-bookmark-jump' to open.

;;; Code:

(require 'cl-lib)
(require 'romacs-manuals-read)

(declare-function Man-translate-references "man" (ref))
(declare-function info-initialize "info" ())
(defvar Info-directory-list)
(defvar Info-additional-directory-list)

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
             ;; As `man' itself notes them, for its command line.
             :place `((man-args . ,(Man-translate-references target)) (handler . Man-bookmark-jump))))
      (_ nil))))

;;;###autoload
(defun library-manuals-scan (source)
  "Scan installed Info manuals and man pages for Library SOURCE.
SOURCE is the source plist (`:directories', `:program' optional).
Runs in a worker VM and returns a list of (PATH TITLE . PLIST) rows."
  (require 'man)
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

(provide 'library-manuals)
;;; library-manuals.el ends here
