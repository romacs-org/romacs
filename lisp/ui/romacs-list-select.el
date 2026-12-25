;;; romacs-list-select.el --- A list's row at point  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The row at point of a list (romacs-list.el), shown in each window
;; showing it: in the selected one by `hl-line-mode', or by an overlay over
;; the whole row in a multi-line list, and in each other one calmer.  It
;; is a box too (`romacs-ui-selection'), which leaves the row it was on
;; glowing: in each window, as a drawer that takes the keys is not the
;; selected one.

;;; Code:

(require 'cl-lib)

(declare-function hl-line-highlight "hl-line" ())
(declare-function romacs-ui-band "romacs-ui-card" (id face))
(declare-function romacs-ui-selection "romacs-ui-card" (block))
(defvar hl-line-overlay)
(defvar hl-line-face)
(defvar hl-line-overlay-buffer)

(defface romacs-list-row '((t :inherit (romacs-ui-row-active hl-line) :extend t))
  "A list's row at point: the kit's focused row band (falling back on
`hl-line'), its background alone, so each column keeps its own face."
  :group 'romacs-list)

(defface romacs-list-row-marked-active '((t :inherit (romacs-ui-row-marked-active romacs-list-row) :extend t))
  "A marked row that is also the focused window's row at point: preserves
the marked wash tint while lifting cleanly above unfocused marked rows."
  :group 'romacs-list)

(defface romacs-list-row-inactive '((t :inherit (romacs-ui-row-inactive romacs-list-row)))
  "A list's row at point in an unfocused window, each window its own
row: the kit's calmer band (`romacs-ui-row-inactive'), so a pane out of
focus does not shout; the focused row's until the theme derives it."
  :group 'romacs-list)

(defvar-local romacs-list-multiline nil
  "Non-nil when rows may span multiple lines.
Uses a whole-row selection overlay instead of single-line `hl-line-mode'.")

(defvar-local romacs-list-selection-box nil
  "A function of the row at point giving the `romacs-block' drawn behind
it in a multi-line list, or nil for `hl-line-face' across its lines.")

(defvar-local romacs-list--selection-ov nil "Whole-row selection overlay for multi-line lists.")
(defvar-local romacs-list--inactive-ovs nil
  "The row at point of each unfocused window showing the list, shown in
that window alone: ((WINDOW . OVERLAY) ...).")

(defun romacs-list--row-at (position)
  "The row whose line POSITION is on, as its properties there say, or nil.
A line of a source's row (romacs-list-rows.el) holds the row itself, and
what names it: the row is made a plist, its :cells the source's."
  (let ((row (get-text-property position 'romacs-list-row)))
    (if (and row (plist-member (text-properties-at position) 'romacs-list-id))
        (list :id (get-text-property position 'romacs-list-id) :kind 'row :cells row)
      row)))

(defun romacs-list-row ()
  "The row on point's line, or nil: anywhere on it, its newline too, as a
mark put over its first columns (`tabulated-list-put-tag') carries none."
  (let ((start (pos-bol)))
    (or (romacs-list--row-at start)
        (let* ((end (min (point-max) (1+ (pos-eol))))
               (at (next-single-property-change start 'romacs-list-row nil end)))
          (and (< at end) (romacs-list--row-at at))))))

(defun romacs-list-row-bounds (&optional position)
  "Return (START . END) covering all lines of the row at POSITION, or nil."
  (save-excursion
    (when position (goto-char position))
    (when-let* ((row (romacs-list-row)))
      (let* ((bol (pos-bol))
             (at (if (eq (romacs-list--row-at bol) row) bol
                   (next-single-property-change bol 'romacs-list-row nil (min (point-max) (1+ (pos-eol))))))
             (start (if (eq (get-text-property at 'romacs-list-row) row)
                        (or (previous-single-property-change (1+ at) 'romacs-list-row) (point-min))
                      bol))
             (end (or (next-single-property-change at 'romacs-list-row) (point-max))))
        (goto-char start)
        (setq start (pos-bol))
        (goto-char (max start (1- end)))
        (cons start (min (point-max) (1+ (pos-eol))))))))

(defun romacs-list--clear-selection ()
  "Remove the whole-row selection overlay in the current buffer."
  (when (overlayp romacs-list--selection-ov) (delete-overlay romacs-list--selection-ov))
  (setq romacs-list--selection-ov nil))

(defun romacs-list--dress (overlay face block)
  "Show OVERLAY in FACE on BLOCK.  It is written after every command, so
only what changed is: the rest of its rows need no new look."
  (cl-loop for (key value) on (list 'face face 'romacs-block block) by #'cddr
           unless (equal (overlay-get overlay key) value) do (overlay-put overlay key value)))

(defun romacs-list--selection (row face)
  "The box of ROW, selected and shown in FACE: where FACE's background is
the text's, the box shows in its place, under the row's tags.  Nil off a
row."
  (when row (romacs-ui-selection (romacs-ui-band (plist-get row :id) face))))

(defun romacs-list--show-selected (overlay face)
  "Give OVERLAY the look of the row at point: the list's
`romacs-list-selection-box', none off a row, or FACE in a list without."
  (let* ((row (save-excursion (goto-char (overlay-start overlay)) (romacs-list-row)))
         (box (and row romacs-list-selection-box (funcall romacs-list-selection-box row))))
    (if romacs-list-selection-box
        (romacs-list--dress overlay nil (and box (romacs-ui-selection box)))
      (romacs-list--dress overlay face (romacs-list--selection row face)))))

(defun romacs-list--sync-selection ()
  "Update the multi-line row selection overlay at point, the only one its
window shows: a command may run in a window selected for it alone, as a
drawer's, and no window change function then says that it is."
  (if-let* ((bounds (romacs-list-row-bounds)))
      (progn
        (if (overlayp romacs-list--selection-ov)
            (move-overlay romacs-list--selection-ov (car bounds) (cdr bounds))
          (setq romacs-list--selection-ov (make-overlay (car bounds) (cdr bounds) nil t nil)))
        (romacs-list--show-selected romacs-list--selection-ov hl-line-face)
        (overlay-put romacs-list--selection-ov 'window (selected-window))
        (overlay-put romacs-list--selection-ov 'priority -50))
    (romacs-list--clear-selection))
  (when romacs-list--inactive-ovs (romacs-list--unfocus (romacs-list--other-windows)))
  (force-mode-line-update))

(defun romacs-list--window-row (window)
  "Where the row at WINDOW's point is, (START . END): its line, or its
lines in a multi-line list."
  (save-excursion
    (goto-char (window-point window))
    (or (and romacs-list-multiline (romacs-list-row-bounds))
        (cons (pos-bol) (min (point-max) (1+ (pos-eol)))))))

(defun romacs-list--inactive-overlay (window)
  "The overlay of the row at point of WINDOW, unfocused, moved onto it."
  (let ((overlay (or (cdr (assq window romacs-list--inactive-ovs)) (make-overlay 1 1)))
        (row (romacs-list--window-row window)))
    (move-overlay overlay (car row) (cdr row) (current-buffer))
    (overlay-put overlay 'window window)
    (overlay-put overlay 'priority -50)
    (romacs-list--show-selected overlay (if (eq hl-line-face 'romacs-list-row) 'romacs-list-row-inactive hl-line-face))
    overlay))

(defun romacs-list--highlights-p ()
  "Whether the list highlights its rows at point: a list that turns
`hl-line-mode' off draws its own (as mail's do), and gets none of ours."
  (or (bound-and-true-p hl-line-mode) romacs-list-multiline))

(defun romacs-list--other-windows ()
  "The windows showing the list but the selected one."
  (delq (selected-window) (get-buffer-window-list (current-buffer) nil t)))

(defun romacs-list--unfocus (windows)
  "Show the row at point of each of WINDOWS in `romacs-list-row-inactive',
each in its own window, and of no other window; of none, when the list
does not highlight (`romacs-list--highlights-p')."
  (let* ((windows (and (romacs-list--highlights-p) windows))
         (kept (mapcar (lambda (window) (cons window (romacs-list--inactive-overlay window))) windows)))
    (dolist (pair romacs-list--inactive-ovs)
      (unless (memq (car pair) windows) (delete-overlay (cdr pair))))
    (setq romacs-list--inactive-ovs kept)))

(defun romacs-list--sync-cursor-face ()
  "Use `romacs-list-row-marked-active' on the focused cursor overlay when
point is on a row marked with a `romacs-list-marked' overlay, else the
list's `hl-line-face', and put its box with it."
  (when (overlayp (bound-and-true-p hl-line-overlay))
    (let ((face (if (and (eq hl-line-face 'romacs-list-row)
                         (seq-some (lambda (ov) (overlay-get ov 'romacs-list-marked)) (overlays-at (pos-bol))))
                    'romacs-list-row-marked-active
                  hl-line-face)))
      (romacs-list--dress hl-line-overlay face (romacs-list--selection (romacs-list-row) face)))))

(defun romacs-list--focus (&rest _)
  "Show the row at point of the selected window in `hl-line-face', in it
alone, highlighted anew when it shows the list, as no command may have
moved it there, and the row at point of each other window showing the
list in `romacs-list-row-inactive' (`romacs-list--unfocus').  A window
change function, which runs in the list's buffer."
  (dolist (overlay (list (bound-and-true-p hl-line-overlay) romacs-list--selection-ov))
    (when (overlayp overlay) (overlay-put overlay 'window (selected-window))))
  (when (eq (window-buffer (selected-window)) (current-buffer))
    (cond (romacs-list-multiline (romacs-list--sync-selection))
          ((bound-and-true-p hl-line-mode)
           (hl-line-highlight)
           (romacs-list--sync-cursor-face))))
  (romacs-list--unfocus (romacs-list--other-windows)))

(defun romacs-list--scrolled (window _start)
  "Move the row at point of WINDOW, unfocused, with its point: scrolling
another window (`scroll-other-window') moves it, and changes neither the
selection nor a window's buffer.  A `window-scroll-functions' hook,
which runs in WINDOW's buffer."
  (unless (eq window (selected-window))
    (with-current-buffer (window-buffer window)
      (romacs-list--unfocus (romacs-list--other-windows)))))

(defvar romacs-list-highlight-hook nil
  "Run by `romacs-list-highlight', after each draw: a list that marks its
row at point itself marks it again here, as a draw replaced its text.")

(defun romacs-list-highlight ()
  "Highlight the row at point now: hl-line moves it after a command, and a
draw that no command made is followed by none.  Not from a buffer the
selected window does not show, as the highlight follows that window: it
would take the highlight from it (`romacs-list--focus'), but for a
multi-line list's own, as its first window shows it.  The rows at point
of the other windows showing the list are highlighted too.  Then run
`romacs-list-highlight-hook'."
  (when (and romacs-list-multiline (not (eq (window-buffer) (current-buffer))))
    (romacs-list--sync-selection))
  (romacs-list--focus)
  (run-hooks 'romacs-list-highlight-hook))

(defun romacs-list--highlight ()
  "Highlight the row at point, in the face the mode chose.  A list made
in a buffer the selected window does not show takes no highlight from
the buffer it does show."
  (require 'romacs-ui-card)
  (if romacs-list-multiline
      (add-hook 'post-command-hook #'romacs-list--sync-selection nil t)
    (require 'hl-line)
    (if (eq (window-buffer) (current-buffer))
        (hl-line-mode 1)
      (let ((hl-line-overlay-buffer nil)) (hl-line-mode 1)))
    (add-hook 'post-command-hook #'romacs-list--sync-cursor-face 10 t)))

(provide 'romacs-list-select)
;;; romacs-list-select.el ends here
