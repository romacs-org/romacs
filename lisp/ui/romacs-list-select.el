;;; romacs-list-select.el --- The row at point, a box  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The row at point of any view of rows, shown in each window showing it as
;; a box (`romacs-ui-selection') that leaves the row it was on glowing.  A
;; view sets it up once, in its buffer (`romacs-list-select-setup'), and
;; draws nothing of it itself.
;;
;; A list (romacs-list.el) does so too.  Its row at point is calmer in each
;; window but the selected one, where `hl-line-mode' shows it, unless its
;; rows are of many lines.

;;; Code:

(require 'cl-lib)
(require 'romacs-faces)

(declare-function hl-line-highlight "hl-line" ())
(declare-function romacs-window-old-buffers "window-change" (frame))
(declare-function romacs-ui-band "romacs-ui-card" (id face &optional round))
(declare-function romacs-ui-selection "romacs-ui-card" (block))
(defvar hl-line-overlay)
(defvar hl-line-face)
(defvar global-hl-line-buffers)
(defvar hl-line-overlay-buffer)

;;;; Any view's

(defvar-local romacs-list--at-point nil
  "The function `romacs-list-select-setup' was given in this buffer.")
(defvar-local romacs-list--selection-ov nil
  "The overlay of the row at point of the selected window, or nil off a row.")
(defvar-local romacs-list--inactive-ovs nil
  "The rows at point of the other windows showing the buffer, those that
have one, each shown in its window alone: ((WINDOW . OVERLAY) ...).")

;; As the selection moves, and as the buffer is shown in or taken from the
;; selected window.  `romacs-list--closed' sees to a window that is deleted.
(defconst romacs-list--selection-hooks
  '((post-command-hook . romacs-list--sync-selection)
    (window-selection-change-functions . romacs-list--focus)
    (window-buffer-change-functions . romacs-list--focus)
    (window-scroll-functions . romacs-list--scrolled)
    (change-major-mode-hook . romacs-list--clear-selection))
  "What shows the row at point of a buffer: (HOOK . FUNCTION), local to it.")

(defun romacs-list-select-setup (function)
  "Show the row at point of this buffer as a box, in each window showing it.
FUNCTION says which: it is called with point where a window's is, with
non-nil for the selected window's, and with the window.  It returns
\(START END BLOCK), the row's bounds and its `romacs-block', whose `:id' is
the row's own, and may add a face for what it covers.  It returns nil where
there is no row.  It runs after each command, so there it should be quick:
nothing else is done.
A view that draws itself anew without a command then calls
`romacs-list-highlight'.  Leaving the major mode ends it, and so does a
FUNCTION of nil.  Returns the one there was, for who has this for a while."
  (require 'romacs-ui-card)
  (require 'hl-line)              ; The row's colours are derived from its face.
  (pcase-dolist (`(,hook . ,shows) romacs-list--selection-hooks)
    (if function (add-hook hook shows nil t) (remove-hook hook shows t)))
  (unless function (romacs-list--clear-selection))
  (prog1 romacs-list--at-point (setq romacs-list--at-point function)))

(defun romacs-list--clear-selection ()
  "Take the row at point of each window off."
  (when romacs-list--selection-ov (delete-overlay romacs-list--selection-ov))
  (mapc (lambda (pair) (delete-overlay (cdr pair))) romacs-list--inactive-ovs)
  (setq romacs-list--selection-ov nil romacs-list--inactive-ovs nil))

(defun romacs-list--put (overlay &rest properties)
  "Give OVERLAY PROPERTIES.  It is written after every command, so only what
changed is: the rest of its rows need no new look."
  (cl-loop for (key value) on properties by #'cddr
           unless (equal (overlay-get overlay key) value) do (overlay-put overlay key value)))

(defun romacs-list--show (overlay window focused)
  "Show the row at point in WINDOW alone, FOCUSED or not, by OVERLAY or a new
one, and return that.  Off a row, where it is still to come, and without a
WINDOW, OVERLAY goes, and nothing is returned."
  (if-let* ((window) ((not (romacs-list-pending-p window))) (row (funcall romacs-list--at-point focused window)))
      (pcase-let ((`(,start ,end ,block ,face) row))
        (cond ((null overlay) (setq overlay (make-overlay start end nil t nil)))
              ((not (and (eql start (overlay-start overlay)) (eql end (overlay-end overlay))))
               (move-overlay overlay start end)))
        (setq block (and block (romacs-ui-selection block)))
        (romacs-list--put overlay 'window window 'priority -50 'face face 'romacs-block block)
        overlay)
    (when overlay (delete-overlay overlay))))

(defun romacs-list--sync-selection ()
  "Show the row at point, the only one its window shows, or none when the
selected window does not show this buffer.  A command may run in a window
selected for it alone, as a drawer's, and no window change function then
says that it is."
  (let ((overlay (romacs-list--show romacs-list--selection-ov (and (eq (window-buffer) (current-buffer)) (selected-window)) t)))
    (unless (eq overlay romacs-list--selection-ov) (setq romacs-list--selection-ov overlay)))
  (when romacs-list--inactive-ovs (romacs-list--unfocus (romacs-list--other-windows))))

(defun romacs-list--other-windows ()
  "The windows showing the buffer but the selected one."
  (delq (selected-window) (get-buffer-window-list (current-buffer) nil t)))

(defun romacs-list--unfocus (windows)
  "Show the row at point of each of WINDOWS, unfocused, and of no other."
  (let (shown)
    (dolist (window windows)
      (when-let* ((overlay (save-excursion
                             (goto-char (window-point window))
                             (romacs-list--show (cdr (assq window romacs-list--inactive-ovs)) window nil))))
        (push (cons window overlay) shown)))
    (dolist (pair romacs-list--inactive-ovs)
      (unless (memq (car pair) windows) (delete-overlay (cdr pair))))
    (setq romacs-list--inactive-ovs shown)))

(defun romacs-list--focus (&rest _)
  "Show the row at point of the selected window, when that shows the buffer,
as no command may have moved it there, and those of its other windows.  A
window change function, which runs in the buffer."
  (romacs-list--sync-selection)
  (romacs-list--unfocus (romacs-list--other-windows)))

(defun romacs-list--closed (frame)
  "Leave no row at point of a window of FRAME that was deleted, or that was
with it: the hooks local to a buffer say nothing of its last one."
  (dolist (buffer (seq-uniq (romacs-window-old-buffers frame)))
    (when (and (buffer-live-p buffer)
               (or (buffer-local-value 'romacs-list--selection-ov buffer) (buffer-local-value 'romacs-list--inactive-ovs buffer)))
      (with-current-buffer buffer (romacs-list--focus)))))

(add-hook 'window-buffer-change-functions #'romacs-list--closed)
(add-hook 'after-delete-frame-functions #'romacs-list--closed)

(defun romacs-list--scrolled (window _start)
  "Move the row at point of WINDOW, unfocused, with its point: scrolling
another window (`scroll-other-window') moves it, and changes neither the
selection nor a window's buffer.  A `window-scroll-functions' hook,
which runs in WINDOW's buffer."
  (unless (eq window (selected-window))
    (with-current-buffer (window-buffer window)
      (romacs-list--unfocus (romacs-list--other-windows)))))

;;;###autoload
(defun romacs-list-select-lines (name &optional bounds keep-on-row)
  "Show the line at point of this buffer as a list shows its row.
NAME is called at the start of a line.  It returns what names the row there,
or nil where the line is none, such as a heading.  For a row spanning
several lines, BOUNDS returns its (START . END) at the same position.
With KEEP-ON-ROW, move point off a heading or footer to an adjacent row
in the focused window.  Use this only for an uninterrupted list of rows.
An explicit local choice of Hl-Line mode, on or off, takes precedence."
  (romacs-list--select-lines name bounds nil keep-on-row))

(defun romacs-list--copy-results (text)
  "Keep line-number padding out of copied TEXT, preserving other displays."
  (let ((pos 0) (end (length text)))
    (while (setq pos (text-property-not-all pos end 'display nil text))
      (let ((next (next-single-property-change pos 'display text end)))
        (when (member (get-text-property pos 'display text) '(": " "- " "= "))
          (remove-list-of-text-properties pos next '(display) text))
        (setq pos next))))
  text)

;;;###autoload
(defun romacs-list-select-results (property)
  "Box lines carrying PROPERTY without covering their match backgrounds.
Leave the extra space after each line number behind when copying."
  (let ((theme (caar (get 'match 'theme-face))))
    (when (or (not theme) (assq theme (get 'romacs-complete-match 'theme-face)))
      (romacs-faces-remap-matches '(match xref-match) t)))
  (add-function :filter-return (local 'filter-buffer-substring-function) #'romacs-list--copy-results)
  (romacs-list--select-lines (lambda () (text-property-not-all (point) (pos-eol) property nil)) nil t))

(defun romacs-list--line-id (name keep-on-row)
  "Ask NAME for this line's ID, stepping onto a nearby row if KEEP-ON-ROW."
  (or (save-excursion (goto-char (pos-bol)) (funcall name))
      (when (and keep-on-row (not (region-active-p)) (not (bound-and-true-p isearch-mode)))
        (cl-loop for step in '(1 -1)
                 for at = (save-excursion (when (zerop (forward-line step)) (point)))
                 for id = (and at (save-excursion (goto-char at) (funcall name)))
                 when id return (progn (goto-char at) id)))))

(defun romacs-list--select-lines (name bounds box-only &optional keep-on-row)
  (romacs-list-select-setup
   (lambda (focused _window)
     (when-let* (((not (local-variable-p 'hl-line-mode)))
                 ((not (and (bound-and-true-p global-hl-line-mode)
                            (buffer-match-p global-hl-line-buffers (current-buffer)))))
                 (id (romacs-list--line-id name (and focused keep-on-row)))
                 (span (if bounds (save-excursion (goto-char (pos-bol)) (funcall bounds))
                         (cons (pos-bol) (min (point-max) (1+ (pos-eol))))))
                 (face (if focused 'romacs-list-row 'romacs-list-row-inactive)))
       (list (car span) (cdr span) (romacs-ui-band id face) (unless box-only face))))))

;;;; Moving by lines

(defun romacs-list-stop (arg)
  "End a move by ARG rows that has no more rows to go to, up if negative.
Stop silently, but fail in a keyboard macro: one repeated until it fails
would never end."
  (when (and executing-kbd-macro (/= arg 0))
    (signal (if (< arg 0) 'beginning-of-buffer 'end-of-buffer) nil)))

(defun romacs-list-next-line (&optional arg try-vscroll)
  "Move down ARG lines as `next-line' does, but stop on the last row.
The empty line after a list's text is none, and shows no row at point.
With the region active go there all the same, to take the last row in."
  (interactive "^p\np" tabulated-list-mode proced-mode)
  (setq arg (or arg 1) this-command 'next-line) ; A run of these keeps its column.
  (let ((moved (line-move arg t nil try-vscroll)))
    (when (and (> arg 0) (eobp) (bolp) (not (region-active-p)))
      (let ((last-command 'next-line)) (line-move -1 t))
      (setq moved nil))
    (unless moved (romacs-list-stop arg))))

(defun romacs-list-previous-line (&optional arg try-vscroll)
  "Move up ARG lines as `previous-line' does, but stop on the last row."
  (interactive "^p\np" tabulated-list-mode proced-mode)
  (romacs-list-next-line (- (or arg 1)) try-vscroll))

;; A loop over the rows ends on that line, so only a command calls this.
(defun romacs-list-ensure-row ()
  "Go back to the last row from the empty line after it, as after a mark.
A keyboard macro stays there, for its next mark to find no row and fail."
  (when (and (eobp) (bolp) (not executing-kbd-macro)) (forward-line -1)))

;;;; A list's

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
  "A function of the row at point and the window it is shown in, giving the
`romacs-block' drawn behind it in a multi-line list, nil for none there; or
nil for `hl-line-face' across its lines.")

(defvar-local romacs-list--inset nil
  "The pixels a list's text stands in from the window's side, or nil.
With them the box of its row at point has round corners, as a picker's:
these would cut into text right beside them.  Set by `romacs-list-inset'.")

(defun romacs-list-inset (pixels)
  "Have this list's text stand PIXELS in from its window's side."
  (setq romacs-list--inset pixels
        line-prefix (propertize " " 'display `(space :width (,pixels)))))

(defun romacs-list--row-at (position)
  "The row whose line POSITION is on, as its properties there say, or nil.
A line of a source's row (romacs-list-rows.el) holds the row itself, and
what names it: the row is made a plist, its :cells the source's."
  (let ((row (get-text-property position 'romacs-list-row)))
    (if (and row (plist-member (text-properties-at position) 'romacs-list-id))
        (list :id (get-text-property position 'romacs-list-id) :kind 'row :cells row)
      row)))

(defvar-local romacs-list-pending nil
  "What waits for rows asked for (romacs-list-rows.el): t, the whole list,
or some of its windows, each (WINDOW . PLACE) until it leaves PLACE.  What
shows there is no row at point to any command.")

(defun romacs-list-pending-p (&optional window)
  "Whether the row of WINDOW, by default the selected one, is still to come."
  (if-let* ((window (or window (selected-window))) (at (cdr-safe (assq window (ensure-list romacs-list-pending)))))
      (and (eq (window-buffer window) (current-buffer)) (= at (window-point window)))
    (eq romacs-list-pending t)))

(defun romacs-list--row-place ()
  "Where on point's line its row says what it is, or nil if it has none.
A mark put over its first columns (`tabulated-list-put-tag') does not."
  (let ((start (pos-bol)))
    (if (get-text-property start 'romacs-list-row) start
      (let* ((end (min (point-max) (1+ (pos-eol)))) (at (next-single-property-change start 'romacs-list-row nil end)))
        (and (< at end) at)))))

(defun romacs-list-row ()
  "The row on point's line, or nil: anywhere on it, its newline too.
There is none while the list's rows are still to come."
  (unless (romacs-list-pending-p)
    (when-let* ((at (romacs-list--row-place))) (romacs-list--row-at at))))

(defun romacs-list--bounds (at)
  "(START . END) of all lines of the row that AT, `romacs-list--row-place', is in."
  (save-excursion
    (let ((start (or (previous-single-property-change (1+ at) 'romacs-list-row) (point-min)))
          (end (or (next-single-property-change at 'romacs-list-row) (point-max))))
      (goto-char start)
      (setq start (pos-bol))
      (goto-char (max start (1- end)))
      (cons start (min (point-max) (1+ (pos-eol)))))))

(defun romacs-list-row-bounds (&optional position)
  "Return (START . END) covering all lines of the row at POSITION, or nil."
  (save-excursion
    (when position (goto-char position))
    (when-let* (((not (romacs-list-pending-p))) (at (romacs-list--row-place))) (romacs-list--bounds at))))

(defun romacs-list--band (row face)
  "The box of ROW shown in FACE: where FACE's background is the text's, the
box shows in its place, under the row's tags.  Nil off a row."
  (when row (romacs-ui-band (plist-get row :id) face romacs-list--inset)))

(defun romacs-list--selected-row (focused window)
  "The list's row at point in WINDOW, as `romacs-list-select-setup' asks for it.
FOCUSED, one of a single line is `hl-line-mode's to show, and a list that
turns that off draws its own (as mail's do) and gets none of ours."
  (when-let* (((or romacs-list-multiline (and (not focused) (bound-and-true-p hl-line-mode))))
              ;; Point is another window's here, which may have its row though the selected one waits.
              (at (romacs-list--row-place))
              (bounds (if romacs-list-multiline (romacs-list--bounds at) (cons (pos-bol) (min (point-max) (1+ (pos-eol)))))))
    (let ((row (romacs-list--row-at at))
          (face (if (or focused (not (eq hl-line-face 'romacs-list-row))) hl-line-face 'romacs-list-row-inactive)))
      (if romacs-list-selection-box (list (car bounds) (cdr bounds) (funcall romacs-list-selection-box row window))
        (list (car bounds) (cdr bounds) (romacs-list--band row face) face)))))

(defun romacs-list-sync-cursor-face ()
  "Use `romacs-list-row-marked-active' on the focused cursor overlay when
point is on a row marked with a `romacs-list-marked' overlay, else the
list's `hl-line-face', and put its box with it.  A line of no row, such as
what an empty list says, has neither."
  (when (overlayp (bound-and-true-p hl-line-overlay))
    (let ((face (cond ((or (romacs-list-pending-p) (not (romacs-list--row-place))) nil)
                      ((and (eq hl-line-face 'romacs-list-row)
                            (seq-some (lambda (ov) (overlay-get ov 'romacs-list-marked)) (overlays-at (pos-bol))))
                       'romacs-list-row-marked-active)
                      (t hl-line-face))))
      (romacs-list--put hl-line-overlay 'face face
                        'romacs-block (when-let* ((band (romacs-list--band (romacs-list-row) face))) (romacs-ui-selection band))))))

(defun romacs-list--focus-line (&rest _)
  "Show the row at point of the selected window in `hl-line-face', in it
alone, highlighted anew when it shows the list.  A window change function."
  (when (overlayp (bound-and-true-p hl-line-overlay)) (overlay-put hl-line-overlay 'window (selected-window)))
  (when (and (bound-and-true-p hl-line-mode) (not romacs-list-multiline) (eq (window-buffer (selected-window)) (current-buffer)))
    (hl-line-highlight)
    (romacs-list-sync-cursor-face)))

(defvar romacs-list-highlight-hook nil
  "Run by `romacs-list-highlight', after each draw: a list that marks its
row at point itself marks it again here, as a draw replaced its text.")

(defun romacs-list-highlight ()
  "Show the row at point now, in each window: after a draw that no command
made, none does.  `hl-line-mode's highlight follows the selected window,
and is not taken from there by a list it does not show.  Then run
`romacs-list-highlight-hook'."
  (when (derived-mode-p 'romacs-list-mode) (romacs-list--focus-line))
  (when romacs-list--at-point (romacs-list--focus))
  (run-hooks 'romacs-list-highlight-hook))

(defun romacs-list--highlight ()
  "Highlight the row at point, in the face the mode chose.  A list made
in a buffer the selected window does not show takes no highlight from
the buffer it does show."
  (romacs-list-select-setup #'romacs-list--selected-row)
  (if romacs-list-multiline
      ;; Its foot may say what the row at point takes (the agent board's).
      (add-hook 'post-command-hook #'force-mode-line-update nil t)
    (require 'hl-line)
    (if (eq (window-buffer) (current-buffer))
        (hl-line-mode 1)
      (let ((hl-line-overlay-buffer nil)) (hl-line-mode 1)))
    (add-hook 'post-command-hook #'romacs-list-sync-cursor-face 10 t)
    (add-hook 'window-selection-change-functions #'romacs-list--focus-line nil t)
    (add-hook 'window-buffer-change-functions #'romacs-list--focus-line nil t)))

(provide 'romacs-list-select)
;;; romacs-list-select.el ends here
