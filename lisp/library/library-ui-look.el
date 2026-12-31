;;; library-ui-look.el --- What the Library screen is drawn with  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The faces, icons and small texts that the views of the Library screen
;; (library-ui.el) share, and its width.

;;; Code:

(require 'hl-line)
(require 'library)
(require 'library-parts)
(require 'library-query)
(require 'romacs-faces)
(require 'romacs-icons-roles)
(require 'romacs-list)
(require 'romacs-quantity)
(require 'romacs-theme)
(require 'romacs-truncate)
(require 'romacs-ui-card)
(require 'romacs-ui-faces)

(defvar romacs-chrome-faces-functions)

(defgroup library-ui nil
  "The Romacs Library screen."
  :group 'library
  :prefix "library-ui-")

(defcustom library-icons 'icons
  "How item type icons render: `icons' (`romacs-icon' roles) or `emoji'."
  :type '(choice (const :tag "Romacs icons" icons)
                 (const :tag "Emoji" emoji))
  :group 'library-ui)

(define-obsolete-face-alias 'library-ui-heading 'romacs-ui-heading "0.4.0")

(defface library-ui-muted '((t :inherit romacs-ui-muted))
  "Face for counts, years, places, and subtle labels."
  :group 'library-ui)

(defface library-ui-match '((t :inherit romacs-complete-match))
  "Face for query word matches inside result titles."
  :group 'library-ui)

(defface library-ui-ignored '((t :inherit library-ui-muted :strike-through t))
  "Face for ignored unknown tokens in the search line: dimmed, struck out."
  :group 'library-ui)

(defface library-ui-tag-surface '((t :inherit romacs-ui-surface))
  "Chip surface face, derived one step stronger on light themes."
  :group 'library-ui)

(defface library-ui-tag '((t :inherit romacs-ui-muted))
  "The text of a tag in a result's row, quieter than its title."
  :group 'library-ui)

(defun library-ui--refresh-faces (&rest _)
  "Derive Library chip and tag surfaces from the active theme."
  (when-let* ((bg (romacs-color-hex (face-background 'default nil t)))
              (fg (romacs-color-hex (face-foreground 'default nil t))))
    (let* ((light (romacs-ui-faces-light-p bg))
           (fill (or (romacs-color-band bg fg (if light 1.28 1.18))
                     (romacs-color-mix bg fg (if light 0.16 0.12)))))
      (romacs-faces-derive 'library-ui-tag-surface
                           (list :background fill :foreground (romacs-color-mix fill fg 0.24)))
      (romacs-faces-derive 'library-ui-tag
                           (list :foreground (romacs-color-legible (romacs-color-mix fill fg 0.7)
                                                                  fill))))))

(add-hook 'romacs-chrome-faces-functions #'library-ui--refresh-faces t)
(library-ui--refresh-faces)

;;;; Icons

(defconst library-ui--emojis
  '((book . "📖") (library-book . "📖") (paper . "📄") (library-paper . "📄")
    (film . "🎬") (library-film . "🎬") (series . "📺") (library-series . "📺")
    (course . "🎓") (library-course . "🎓") (audiobook . "🎧") (library-audiobook . "🎧")
    (music . "🎵") (library-music . "🎵") (manual . "📘") (library-manual . "📘")
    (web . "🌐") (library-web . "🌐") (video . "▶") (library-video . "▶")
    (library . "📚") (tag . "🏷") (scratch . "📝") (study . "🗂"))
  "Emoji counterparts for Library item types and filter categories.")

(defun library-ui--icon (spec &optional face)
  "Render SPEC (string, item type, or `romacs-icon' role) in FACE."
  (let* ((sym (unless (stringp spec) spec))
         (res (plist-get (alist-get sym library-types) :icon)))
    (cond ((null spec) "")
          ((stringp spec) spec)
          ((stringp res) res)
          ((eq library-icons 'emoji)
           (or (alist-get (or res sym) library-ui--emojis) (alist-get sym library-ui--emojis)
               (romacs-icon (or res sym) face) ""))
          ;; A type the user made has a file's.
          (t (or (and res (romacs-icon res face)) (romacs-icon sym face) (romacs-icon 'document face) "")))))

;;;; Room

(defconst library-ui-measure 118
  "The most columns of Home and of the results (`romacs-measure').
Five links across have room for 21 letters each then, as the longest name of a
manual has.")

(defconst library-ui--spacing 0.35 "What a row has more than its text, in rows (`line-spacing').")

;;;; Texts

(defun library-ui-scale ()
  "How wide the screen's characters are, 1 being the frame's own.
As its font has them, in whole pixels, and not as it was asked for."
  (if (= (romacs-ui-zoom) 0) 1 (/ (default-font-width) (float (frame-char-width)))))

(defun library-ui-inner (width)
  "The columns of text that a box of a screen WIDTH columns wide has: the search
line, or the card of the preview.  Batch, where a column is a pixel, has no room
round them."
  (if (display-graphic-p)
      (- width (ceiling (* 4 (romacs-ui-space 'l)) (* (library-ui-scale) (frame-char-width))))
    width))

(defun library-ui-drawn-width (columns)
  "COLUMNS of the screen's text as the frame's, which a bar and a rule take."
  (floor (* columns (library-ui-scale))))

(defun library-ui-width ()
  "The columns the screen has: its narrowest window's, of its own size of text."
  (let* ((windows (romacs-list-windows (current-buffer)))
         (columns (if windows (apply #'min (mapcar #'window-body-width windows)) (frame-width))))
    (max 16 (floor columns (library-ui-scale)))))

(defun library-ui-uneven-p ()
  "Whether the screen's windows are not all as wide."
  (cdr (seq-uniq (mapcar #'window-body-width (romacs-list-windows (current-buffer))))))

(defun library-ui-height ()
  "The rows the screen has: its tallest window's, 24 at least."
  (seq-max (cons 24 (mapcar (lambda (window) (/ (window-body-height window t) (default-line-height)))
                            (romacs-list-windows (current-buffer))))))

(defun library-ui--muted (text)
  "TEXT, muted."
  (propertize text 'face 'library-ui-muted))

(defconst library-ui--short-tag 16 "The columns a short tag has at most.")

(defun library-ui--short-first (tags)
  "TAGS with the short ones first, each group as it was."
  (let ((short (lambda (tag) (<= (string-width tag) library-ui--short-tag))))
    (append (seq-filter short tags) (seq-remove short tags))))

(defun library-ui--ago (ts)
  "Short relative age for Unix timestamp TS, or nil."
  (when (numberp ts)
    (let ((dt (max 0 (- (float-time) ts))))
      (cond ((< dt 120) "just now")
            ((< dt 3600) (format "%dm ago" (floor dt 60)))
            ((< dt 86400) (format "%dh ago" (floor dt 3600)))
            ((< dt 172800) "yesterday")
            ((< dt 604800) (format-time-string "%A" (seconds-to-time ts)))
            (t (format "%dd ago" (floor dt 86400)))))))

(defun library-ui--fitting (pieces room)
  "The first of PIECES that fit in ROOM columns, as \"S1 E4 · 14:30\".
None is there in part, but for the first."
  (cl-flet ((first (n) (string-join (take n pieces) " · ")))
    (let ((n (length pieces)))
      (while (and (> n 1) (> (string-width (first n)) room)) (cl-decf n))
      (romacs-truncate (first n) room))))

(defun library-ui--place-text (item)
  "Where ITEM was left, to read, or nil: of a series \"S1 E4 · 12:30\".
A part of many that is finished has a check mark and no time."
  (let ((part (library-part-text item)))
    (if (and part (library-part-finished-p item)) (concat part " " (library-ui--icon 'library-done 'library-ui-muted))
      (library-place-text item))))

(defun library-ui--progress (item)
  "How far ITEM is, as `library-progress', or nil where its part is finished:
that would be how far the episode was that is no longer to be gone on with."
  (unless (library-part-finished-p item) (library-progress item)))

(provide 'library-ui-look)
;;; library-ui-look.el ends here
