;;; library-ui-look.el --- What the Library screen is drawn with  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The faces, icons and small texts that the views of the Library screen
;; (library-ui.el) share, and its width.

;;; Code:

(require 'hl-line)
(require 'library-query)
(require 'romacs-faces)
(require 'romacs-icons-roles)
(require 'romacs-list)
(require 'romacs-theme)
(require 'romacs-ui-card)
(require 'romacs-ui-faces)

(defvar romacs-chrome-faces-functions)
(defvar text-scale-mode-amount)
(defvar text-scale-mode-step)

(defgroup library-ui nil
  "The Romacs Library screen."
  :group 'library
  :prefix "library-ui-")

(defcustom library-icons 'icons
  "How item type icons render: `icons' (`romacs-icon' roles) or `emoji'."
  :type '(choice (const :tag "Romacs icons" icons)
                 (const :tag "Emoji" emoji))
  :group 'library-ui)

(defface library-ui-heading '((t :inherit romacs-ui-section-heading :height 1.2))
  "Face for Library section headings."
  :group 'library-ui)

(defface library-ui-muted '((t :inherit romacs-ui-muted))
  "Face for counts, years, places, and subtle labels."
  :group 'library-ui)

(defface library-ui-match '((t :inherit (bold romacs-ui-accent)))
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

(defface library-ui-row-selected '((t :inherit romacs-list-row))
  "Full-row calm highlight surface for the selected result row."
  :group 'library-ui)

(defun library-ui--refresh-faces (&rest _)
  "Derive Library chip, tag, and selected-row surfaces from the active theme."
  (when-let* ((bg (romacs-color-hex (face-background 'default nil t)))
              (fg (romacs-color-hex (face-foreground 'default nil t))))
    (let* ((light (romacs-ui-faces-light-p bg))
           (active (or (romacs-color-hex (face-background 'romacs-list-row nil t))
                       (romacs-color-band bg fg 1.25)))
           (fill (or (romacs-color-band bg fg (if light 1.28 1.18))
                     (romacs-color-mix bg fg (if light 0.16 0.12)))))
      (romacs-faces-derive 'library-ui-row-selected (list :background active))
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

(defconst library-ui--spacing 0.25 "What a row has more than its text, in rows (`line-spacing').")

(defconst library-ui--room 12 "The pixels over the text of a card, and under it.")

(defun library-ui--boxes (at &optional text)
  "The boxes at AT in TEXT or the buffer, the outermost first."
  (let ((boxes (get-text-property at 'romacs-block text)))
    (if (eq (car boxes) 'romacs-block) (list boxes) boxes)))

(defun library-ui--roomy (cards)
  "CARDS, or rows of them, each with room over and under its text.
The innermost box of a row has it, and so do those that are round it."
  (let ((at 0) (end (length cards)))
    (while (setq at (text-property-not-all at end 'romacs-block nil cards))
      (let* ((next (next-single-property-change at 'romacs-block cards end))
             (boxes (mapcar (lambda (box) (cons (car box) (plist-put (copy-sequence (cdr box)) :bleed '(0 . 0))))
                            (library-ui--boxes at cards)))
             (inner (car (last boxes))))
        (setcdr inner (plist-put (cdr inner) :pad (cons 0 library-ui--room)))
        (put-text-property at next 'romacs-block boxes cards)
        (setq at next)))
    cards))

;;;; Texts

(defun library-ui-zoom ()
  "The steps this buffer's text is larger than the frame's (`text-scale-set')."
  (if (bound-and-true-p text-scale-mode) text-scale-mode-amount 0))

(defun library-ui-scale ()
  "How large the screen's text is, 1 being the frame's own."
  (let ((zoom (library-ui-zoom))) (if (= zoom 0) 1 (expt text-scale-mode-step zoom))))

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

(defun library-ui--count (n)
  "Format integer N with thousands commas."
  (replace-regexp-in-string "\\B\\(?:[0-9]\\{3\\}\\)+\\'" ",\\&" (number-to-string n)))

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

(defun library-ui--stop (text id help)
  "TEXT as what ID names, to act on: with RET, or by a click as HELP says."
  (propertize text 'library-ui-stop id 'mouse-face 'highlight 'pointer 'hand 'help-echo help))

(provide 'library-ui-look)
;;; library-ui-look.el ends here
