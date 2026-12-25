;;; romacs-agent-complete-ui.el --- Completion above a floating draft  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Show a passive menu above the draft.  Only the composer takes input.

;;; Code:

(require 'romacs-popup)
(require 'romacs-input)
(require 'romacs-agent-composer-slash)
(require 'romacs-agent-composer-tray)
(require 'seq)
(require 'subr-x)

(require 'romacs-agent-complete)
(require 'romacs-truncate)
(declare-function romacs-agent-composer-refresh-foot "romacs-agent-composer" (chat))

(defvar-local romacs-agent-complete-ui--rows nil
  "Current candidates, enabling the completion keys while shown.")
(defvar-local romacs-agent-complete-ui--index 0)
(defvar-local romacs-agent-complete-ui--buffer nil)
(defvar-local romacs-agent-complete-ui--stamp nil)
(defvar-local romacs-agent-complete-ui--dismissed nil)
(defvar-local romacs-agent-complete-ui--first 0
  "The first row the card shows.")

(defun romacs-agent-complete-ui--cell (text width)
  "TEXT on one line of exactly WIDTH columns."
  (romacs-truncate (replace-regexp-in-string "[\n\r\t]+" " " (substring-no-properties (or text ""))) width ?\s))

(defun romacs-agent-complete-ui--lines (rows index columns count &optional first)
  "Format COUNT visible ROWS from FIRST, or around INDEX, in COLUMNS cells."
  (let* ((start (or first (romacs-agent-complete-ui--around (length rows) index count)))
         (visible (seq-take (nthcdr start rows) count))
         (width (min (/ columns 2) (apply #'max (mapcar (lambda (r) (string-width (car r))) visible))))
         (i start))
    (mapcar
     (lambda (row)
       (let* ((selected (= i index))
              (label (romacs-agent-complete-ui--cell (car row) width))
              (detail (romacs-agent-complete-ui--cell (cadr row) (- columns width 3)))
              (line (concat " "
                            (propertize label 'face (if selected 'romacs-popup-key 'romacs-popup-title))
                            "  " (propertize detail 'face (if selected 'romacs-popup-description 'romacs-popup-also)))))
         (put-text-property 0 (length line) 'romacs-agent-complete-row i line)
         (setq i (1+ i))
         (when selected (add-face-text-property 0 (length line) 'romacs-complete-current t line))
         line))
     visible)))

(defun romacs-agent-complete-ui--around (total index count)
  "The first of COUNT rows of TOTAL that have INDEX in their middle."
  (max 0 (min (- index (/ count 2)) (- total count))))

(defun romacs-agent-complete-ui--menu ()
  (unless (buffer-live-p romacs-agent-complete-ui--buffer)
    (setq romacs-agent-complete-ui--buffer (generate-new-buffer " *agent completions*"))
    (with-current-buffer romacs-agent-complete-ui--buffer
      (buffer-disable-undo)
      (use-local-map romacs-agent-complete-ui-mouse-map)
      (setq-local mode-line-format nil header-line-format nil cursor-type nil truncate-lines t)))
  romacs-agent-complete-ui--buffer)

(defun romacs-agent-complete-ui--geometry (columns room total cw ch glyph row)
  "Fit TOTAL candidates to COLUMNS frame cells and ROOM pixels above input.
Frame dimensions CW and CH may predate a font change.  Format with the
measured GLYPH width and ROW height, then request whole frame cells."
  (let* ((body (- (floor (* columns cw) (max 1 glyph)) 1))
         (count (min 6 total (/ (* ch (/ room ch)) (max 1 row)))))
    (when (and (> count 0) (> body 12))
      (list body count (ceiling (* count row) ch)))))

(defconst romacs-agent-complete-ui--overhang 2
  "Pixels the menu is wider than the input on each side: a mark in the page
below may start that much before its column.")

(defun romacs-agent-complete-ui--draw (&optional top)
  "Show a passive card above the input, without taking its focus.
Its first row is the TOPth, or as fits the selected one."
  (let* ((left (- (car (frame-position (selected-frame))) romacs-agent-complete-ui--overhang))
         (root (romacs-chrome-root-frame))
         (height (frame-char-height root))
         (border (plist-get (alist-get 'card romacs-popup-look) :padding))
         (bottom (- (romacs-agent-composer-tray-top) (* 2 border) romacs-input-above-gap))
         (columns (/ (- (+ (frame-pixel-width) (* 2 romacs-agent-complete-ui--overhang)) (* 2 border))
                     (float (frame-char-width root))))
         (size (romacs-agent-complete-ui--geometry
                columns (- bottom (romacs-chrome-top root))
                (length romacs-agent-complete-ui--rows)
                (frame-char-width root) height (string-pixel-width "0")
                ;; The draft's rows are spaced, the menu's are not.
                (- (line-pixel-height) (romacs--line-height nil 'spacing)))))
    (when size
      (pcase-let* ((`(,body ,count ,cells) size)
                   (menu (romacs-agent-complete-ui--menu))
                   ;; No row moves while one is pressed.
                   (first (cond (top)
                                ((romacs-gesture-shows-p (list romacs-agent-complete-ui--rows))
                                 romacs-agent-complete-ui--first)
                                ((romacs-agent-complete-ui--around (length romacs-agent-complete-ui--rows)
                                                                   romacs-agent-complete-ui--index count))))
                   (lines (romacs-agent-complete-ui--lines romacs-agent-complete-ui--rows
                                                            romacs-agent-complete-ui--index body count first)))
        (setq romacs-agent-complete-ui--first first)
        (with-current-buffer menu
          (erase-buffer)
          ;; A row, and the bar of the current one, goes on to the card's edge.
          (dolist (line lines)
            (insert line (propertize "\n" 'face `(:inherit ,(get-text-property 0 'face line) :extend t)
                                     'romacs-agent-complete-row (get-text-property 0 'romacs-agent-complete-row line))))
          (goto-char (point-min)))
        (romacs-popup-show 'card menu :columns columns :lines cells :face 'romacs-input-under :rim 'romacs-input-rim
                           :anchor (cons left (- bottom (* height cells))))))))

(defun romacs-agent-complete-ui--foot ()
  (when (and (boundp 'romacs-agent-composer--chat) (buffer-live-p romacs-agent-composer--chat))
    (romacs-agent-composer-refresh-foot romacs-agent-composer--chat)))

(defun romacs-agent-complete-ui--hide ()
  (when romacs-agent-complete-ui--rows
    (setq romacs-agent-complete-ui--rows nil)
    (when (buffer-live-p romacs-agent-complete-ui--buffer)
      (romacs-popup-hide romacs-agent-complete-ui--buffer))
    (romacs-agent-complete-ui--foot)))

(defun romacs-agent-complete-ui-dismiss ()
  "Dismiss candidates until the draft or point changes."
  (interactive nil romacs-agent-composer-mode)
  (setq romacs-agent-complete-ui--dismissed t)
  (romacs-agent-complete-ui--hide))

(defun romacs-agent-complete-ui--state ()
  (cons (buffer-chars-modified-tick) (point)))

(defun romacs-agent-complete-ui-choose ()
  "Accept the highlighted candidate without submitting the draft."
  (interactive nil romacs-agent-composer-mode)
  (let ((row (nth romacs-agent-complete-ui--index romacs-agent-complete-ui--rows)))
    (unless (eq (nth 2 row) #'ignore) (romacs-agent-complete-ui--hide))
    (when (and row (equal romacs-agent-complete-ui--stamp (romacs-agent-complete-ui--state)))
      (romacs-agent-complete-accept row))))

(defun romacs-agent-complete-ui-next (&optional step)
  "Move by STEP rows in the completion menu, wrapping at its ends."
  (interactive "p" romacs-agent-composer-mode)
  (when romacs-agent-complete-ui--rows
    (setq romacs-agent-complete-ui--index
          (mod (+ romacs-agent-complete-ui--index (or step 1)) (length romacs-agent-complete-ui--rows)))
    (unless (romacs-agent-complete-ui--draw) (romacs-agent-complete-ui--hide))))

(defun romacs-agent-complete-ui-previous ()
  "Select the preceding completion."
  (interactive nil romacs-agent-composer-mode)
  (romacs-agent-complete-ui-next -1))

(defun romacs-agent-complete-ui--mouse-row (event)
  "The index of the current candidate EVENT is on, or nil."
  (let* ((position (event-start event)) (window (posn-window position)) (at (posn-point position)))
    (when-let* (((windowp window)) ((integerp at))
                (menu romacs-agent-complete-ui--buffer) ((eq (window-buffer window) menu)))
      (get-text-property at 'romacs-agent-complete-row menu))))

(defun romacs-agent-complete-ui-press (event)
  "Select the candidate EVENT presses."
  (interactive "e" romacs-agent-composer-mode)
  (when-let* ((row (romacs-agent-complete-ui--mouse-row event)))
    (setq romacs-agent-complete-ui--index row)
    (romacs-gesture-hold event row (list romacs-agent-complete-ui--rows))
    (romacs-agent-complete-ui--draw)))

(defun romacs-agent-complete-ui-release (event)
  "Accept the candidate EVENT releases the button on, if it pressed it."
  (interactive "e" romacs-agent-composer-mode)
  (when (romacs-gesture-choose-p event (romacs-agent-complete-ui--mouse-row event) romacs-agent-complete-ui--index
                                 (list romacs-agent-complete-ui--rows))
    (romacs-agent-complete-ui-choose)))

(defun romacs-agent-complete-ui-wheel (event)
  "Scroll the card as the wheel EVENT says.
The selection stays on its candidate while that is shown."
  (interactive "e" romacs-agent-composer-mode)
  (when-let* ((rows romacs-agent-complete-ui--rows) (menu romacs-agent-complete-ui--buffer) ((buffer-live-p menu))
              (count (with-current-buffer menu (count-lines (point-min) (point-max))))
              (top (max 0 (min (- (length rows) count)
                               (+ romacs-agent-complete-ui--first (romacs-floater-wheel-lines event))))))
    (setq romacs-agent-complete-ui--index (max top (min romacs-agent-complete-ui--index (+ top count -1))))
    (romacs-agent-complete-ui--draw top)))

(defvar-keymap romacs-agent-complete-ui-mouse-map
  :doc "The mouse on the card's rows: press and release one to accept it."
  "<wheel-up>" #'romacs-agent-complete-ui-wheel "<wheel-down>" #'romacs-agent-complete-ui-wheel
  "<down-mouse-1>" #'romacs-agent-complete-ui-press
  "<mouse-1>" #'romacs-agent-complete-ui-release)

(defvar-keymap romacs-agent-complete-ui-map
  :doc "Active while a composer completion menu is showing."
  "C-n" #'romacs-agent-complete-ui-next "<down>" #'romacs-agent-complete-ui-next
  "C-p" #'romacs-agent-complete-ui-previous "<up>" #'romacs-agent-complete-ui-previous
  "TAB" #'romacs-agent-complete-ui-choose "<tab>" #'romacs-agent-complete-ui-choose
  "RET" #'romacs-agent-complete-ui-choose
  "C-g" #'romacs-agent-complete-ui-dismiss "<escape>" #'romacs-agent-complete-ui-dismiss)

(defun romacs-agent-complete-ui--show (rows &optional reset)
  (let ((old (nth romacs-agent-complete-ui--index romacs-agent-complete-ui--rows)))
    (setq romacs-agent-complete-ui--rows rows
          romacs-agent-complete-ui--index (or (and old (not reset) (seq-position rows old #'equal)) 0))
    (if (romacs-agent-complete-ui--draw)
        (unless old (romacs-agent-complete-ui--foot))
      (romacs-agent-complete-ui--hide))))

(defun romacs-agent-complete-ui--submitted-p (row)
  "Whether ROW already names a complete submitted command at point."
  (let* ((name (car row)) (start (- (point) (length name))))
    (and (>= start (point-min)) (string-prefix-p "/" name)
         (romacs-agent-composer-slash-spec (substring name 1))
         (equal name (buffer-substring-no-properties start (point))))))

(defun romacs-agent-complete-ui-update ()
  "Refresh completion after typing or when candidates arrive asynchronously."
  (let* ((state (romacs-agent-complete-ui--state))
         (changed (not (equal state romacs-agent-complete-ui--stamp))))
    (when changed
      (setq romacs-agent-complete-ui--dismissed nil
            romacs-agent-complete-ui--stamp state))
    (if-let* ((rows (and (not romacs-agent-complete-ui--dismissed)
                         (eq (window-buffer) (current-buffer))
                         (display-graphic-p)
                         (not (use-region-p))
                         (romacs-agent-complete-candidates)))
              ((not (romacs-agent-complete-ui--submitted-p (car rows)))))
        (romacs-agent-complete-ui--show rows changed)
      (romacs-agent-complete-ui--hide))))

(defun romacs-agent-complete-ui--after-command ()
  (unless (equal romacs-agent-complete-ui--stamp (romacs-agent-complete-ui--state))
    (romacs-agent-complete-ui-update)))

(defun romacs-agent-complete-ui--closed (_frame buffer)
  (when (buffer-live-p buffer)
    (with-current-buffer buffer (romacs-agent-complete-ui--hide))))

(defun romacs-agent-complete-ui--refit ()
  "Keep an open card attached to its input, fitted anew.  Another frame may
be the selected one meanwhile, the card's own as it first shows."
  (when romacs-agent-complete-ui--rows
    (let ((window (get-buffer-window nil t)))
      (unless (and window (with-selected-window window (romacs-agent-complete-ui--draw)))
        (romacs-agent-complete-ui--hide)))))

(defun romacs-agent-complete-ui--focus (_window)
  (unless (eq (window-buffer) (current-buffer))
    (romacs-agent-complete-ui--hide)))

(defun romacs-agent-complete-ui--destroy ()
  (when (buffer-live-p romacs-agent-complete-ui--buffer)
    (kill-buffer romacs-agent-complete-ui--buffer)))

(defun romacs-agent-complete-ui-setup ()
  "Enable completion in this composer while keeping its ordinary keys."
  (add-hook 'completion-at-point-functions #'romacs-agent-complete-at-point nil t)
  (setq-local romacs-agent-complete-refresh-function #'romacs-agent-complete-ui-update)
  (setq-local minor-mode-overriding-map-alist
              (cons (cons 'romacs-agent-complete-ui--rows romacs-agent-complete-ui-map)
                    minor-mode-overriding-map-alist))
  (add-hook 'romacs-input-after-fit-hook #'romacs-agent-complete-ui--refit nil t)
  (add-hook 'post-command-hook #'romacs-agent-complete-ui--after-command nil t)
  (add-hook 'window-selection-change-functions #'romacs-agent-complete-ui--focus nil t)
  (add-hook 'kill-buffer-hook #'romacs-agent-complete-ui--destroy nil t)
  (add-hook 'romacs-floater-hide-functions #'romacs-agent-complete-ui--closed))

(provide 'romacs-agent-complete-ui)
;;; romacs-agent-complete-ui.el ends here
