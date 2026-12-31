;;; library-ui-pick.el --- Choose a citation from the Library  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A private Library screen in a drawer.  The search owns input as usual,
;; but motion and RET act on the list, even before its idle update runs.

;;; Code:

(require 'library-ui)
(require 'romacs-popup)

(defvar-local library-ui-pick--window nil "The Library window this minibuffer reads for.")
(defvar-local library-ui-pick--choice nil "In the drawer, (ID . WHOLE) when accepted.")

(defvar-local library-ui-pick--above nil "Space for the field over scrolled rows.")
(defvar-local library-ui-pick--below nil "Space instead of a partial last row.")

(defun library-ui-pick--layout (body field height)
  "Whole rows in BODY below FIELD, lines to reserve and excess pixels.
HEIGHT is the pitch of a row.  Leave at least one row for the selection."
  (let ((lines (ceiling field height)))
    (list (max 1 (/ (- body field) height)) lines (- (* lines height) field))))

(defun library-ui-pick--space (overlay at lines)
  "Keep LINES blank at AT using OVERLAY, nil without a gap."
  (cond ((and at (< at (point-max)))
         (if overlay (move-overlay overlay at at) (setq overlay (make-overlay at at)))
         (overlay-put overlay 'before-string (make-string lines ?\n))
         overlay)
        (overlay (delete-overlay overlay) nil)))

(defun library-ui-pick--scroll (&rest _)
  "Fit whole rows below the input, keeping the selection in sight."
  (when-let* (((display-graphic-p)) (window (get-buffer-window (current-buffer) t))
              (head (car library-ui--headed)))
    (with-selected-window window
      (pcase-let* ((height (window-default-line-height))
                   ;; The unspaced field has inner and outer padding.
                   (field (+ (* 4 (romacs-ui-space 'l)) (let ((line-spacing nil)) (default-line-height))))
                   (`(,rows ,lines ,excess) (library-ui-pick--layout (window-body-height nil t) field height))
                   (first (+ (point-min) head))
                   (margin (and (> rows 1) (eq this-command 'library-ui-pick-previous)))
                   (top (and (romacs-list-row)
                             (min (pos-bol (if margin 0 1))
                                  (max (window-start) (pos-bol (- 2 rows))))))
                   (scrolled (and top (> top first) top))
                   (after (and top (save-excursion (goto-char (or scrolled first)) (forward-line rows) (point)))))
        (setq library-ui-pick--above (library-ui-pick--space library-ui-pick--above scrolled lines)
              library-ui-pick--below (library-ui-pick--space library-ui-pick--below after 1))
        (set-window-start window (or scrolled (point-min)) t)
        (set-window-vscroll window (if scrolled excess 0) t)))))

(defvar-local library-ui-pick--cycle nil "Start of the word and remaining replacements, original last.")

(defun library-ui-pick-complete ()
  "Complete this search word in place.  Repeat to cycle back to the original."
  (interactive nil minibuffer-mode)
  (unless (eq last-command this-command) (setq library-ui-pick--cycle nil))
  (unless library-ui-pick--cycle
    (pcase (library-ui-search-words t)
      (`(,start ,end ,(and words (pred consp)))
       (let ((beg (+ (minibuffer-prompt-end) start)) (to (+ (minibuffer-prompt-end) end)))
         (setq library-ui-pick--cycle
               (cons beg (append (mapcar #'car words) (list (buffer-substring-no-properties beg to)))))
         (goto-char to)))))
  (if (not library-ui-pick--cycle) (message "Nothing to complete")
    (delete-region (car library-ui-pick--cycle) (point))
    (insert (pop (cdr library-ui-pick--cycle)))
    (unless (cdr library-ui-pick--cycle) (setq library-ui-pick--cycle nil))))

(defun library-ui-pick--active-p (window)
  "Whether WINDOW still shows a picker."
  (and (window-live-p window) (buffer-local-value 'library-ui-picking (window-buffer window))))

(defun library-ui-pick--choose (place)
  "Choose the result, with PLACE if requested.  Return nil to keep reading."
  (let* ((item (and (library-ui--screen-source library-ui--now) (library-ui-results-item)))
         (id (plist-get item :id)))
    (cond ((romacs-list-pending-p) (message "Still searching…") nil)
          ((not id) (message "No item selected") nil)
          ((not (library-item id))
           (library-ui--redraw)
           (message "“%s” is no longer in the Library" (plist-get item :title)) nil)
          (t (setq library-ui-pick--choice (cons id (not (and place (library-place-text item)))))))))

(defun library-ui-pick--act (step &optional place)
  "Move STEP rows or, for nil STEP, choose the row, at PLACE if requested."
  (when library-ui-picking
    (when-let* ((active (active-minibuffer-window))
                ((eq (selected-window) (buffer-local-value 'library-ui-pick--window (window-buffer active)))))
      (select-window active)))
  (let ((window library-ui-pick--window))
    (unless (and (minibufferp) (library-ui-pick--active-p window))
      (user-error "No active Library picker"))
    (let ((text (minibuffer-contents-no-properties)) (at (- (point) (minibuffer-prompt-end))))
      (when (with-selected-window window
              (unless (equal text (library-ui--screen-text library-ui--now))
                (library-ui--typed text at))
              (if step (progn (romacs-list-next step) (romacs-list-highlight) (force-mode-line-update) nil)
                (library-ui-pick--choose place)))
        (exit-minibuffer)))))

(defun library-ui-pick-next ()
  "Select the next result."
  (interactive nil minibuffer-mode)
  (library-ui-pick--act 1))

(defun library-ui-pick-previous ()
  "Select the previous result."
  (interactive nil minibuffer-mode)
  (library-ui-pick--act -1))

(defun library-ui-pick-accept ()
  "Link to the selected item."
  (interactive nil minibuffer-mode)
  (library-ui-pick--act nil))

(put 'library-ui-pick-accept :advertised-binding (kbd "RET"))

(defun library-ui-pick-cancel ()
  "Cancel the picker."
  (interactive nil minibuffer-mode)
  (abort-minibuffers))

(defun library-ui-pick-place ()
  "Link to the saved place, or the whole item if there is none."
  (interactive nil minibuffer-mode)
  (library-ui-pick--act nil t))

(defun library-ui-pick-wheel (event)
  "Move the selection by the rows of wheel EVENT."
  (interactive "e" library-ui-mode)
  (when-let* ((active (active-minibuffer-window))
              ((eq (posn-window (event-start event))
                   (buffer-local-value 'library-ui-pick--window (window-buffer active)))))
    (select-window active)
    (library-ui-pick--act (romacs-floater-wheel-lines event))))

(defun library-ui-pick-click (event)
  "Select on press, then choose on release over the same result in EVENT."
  (interactive "e" library-ui-mode)
  (let* ((start (event-start event)) (window (posn-window start)) (pos (posn-point start)))
    (when-let* ((active (active-minibuffer-window)) ((integerp pos))
                ((eq (buffer-local-value 'library-ui-pick--window (window-buffer active)) window))
                (text (with-current-buffer (window-buffer active) (minibuffer-contents-no-properties))))
      (select-window active)
      (when (with-selected-window window
              (let ((id (save-excursion (goto-char pos) (plist-get (library-ui-results-item) :id)))
                    (shown (list (library-ui--screen-source library-ui--now))))
                (when (and id (equal text (library-ui--screen-text library-ui--now)))
                  (if (eq (car event) 'down-mouse-1)
                      (progn (goto-char pos) (romacs-list-highlight) (romacs-gesture-hold event id shown) nil)
                    (romacs-gesture-choose-p event id (plist-get (library-ui-results-item) :id) shown)))))
        (library-ui-pick--act nil)))))

(defvar-keymap library-ui-pick--map
  "C-n" #'library-ui-pick-next "<down>" #'library-ui-pick-next
  "C-p" #'library-ui-pick-previous "<up>" #'library-ui-pick-previous
  "RET" #'library-ui-pick-accept "M-RET" #'library-ui-pick-place
  "C-j" #'library-ui-pick-accept "M-j" #'library-ui-pick-accept
  "TAB" #'library-ui-pick-complete "<escape>" #'library-ui-pick-cancel)

(defun library-ui-pick--keys ()
  "Insertion and navigation keys of the active search."
  (let* ((window library-ui-pick--window)
         (item (and (library-ui-pick--active-p window)
                    (with-current-buffer (window-buffer window)
                      (unless (romacs-list-pending-p window) (library-ui--item-in window)))))
         (place (and item (library-place-text item)))
         (actions (append (and item '((library-ui-pick-accept . "insert")))
                          '((library-ui-pick-cancel . "cancel"))))
         (move (and item '(((library-ui-pick-next library-ui-pick-previous) . "move"))))
         (complete (and (or (and (eq last-command 'library-ui-pick-complete) library-ui-pick--cycle)
                            (nth 3 library-ui-search--asked))
                        '((library-ui-pick-complete . "complete"))))
         (saved (and place `((library-ui-pick-place . ,(concat "insert at " place)))))
         (room (and saved (- (with-current-buffer (window-buffer window) (library-ui-width)) 2))))
    ;; Give the place precedence without changing the order of the hints.
    (when room
      (when (> (string-width (romacs-key-hints (append actions move complete saved))) room)
        (setq move nil)
        (when (> (string-width (romacs-key-hints (append actions complete saved))) room)
          (setq complete nil))))
    (append actions move complete saved)))

(defun library-ui-pick--read (initial)
  "Read from INITIAL in this screen's window.  Return (ID . WHOLE) or quit."
  (let ((enable-recursive-minibuffers t) (window (selected-window)) (screen (current-buffer)))
    (minibuffer-with-setup-hook
        (:append
         (lambda ()
           (setq-local library-ui-pick--window window
                       completion-category-overrides '((library-query (styles))))
           (use-local-map (make-composed-keymap library-ui-pick--map (current-local-map)))))
      (library-ui-search-read
       (or initial "") (lambda (text at)
            (when (buffer-live-p screen) (with-current-buffer screen (library-ui--typed text at))))
       (lambda () "Search the Library") #'library-ui-pick--keys))
    (or library-ui-pick--choice (signal 'quit nil))))

(defun library-ui-pick--none ()
  "Name the failed search."
  (let ((text (string-trim (library-ui--screen-text library-ui--now))))
    (concat "   " (library-ui--muted
                   (if (string-empty-p text) "The Library is empty."
                     (romacs-truncate (format "No matches for “%s”" text) (max 10 (- (library-ui-width) 8))))))))

(defun library-ui-pick--show (initial)
  "Show results for INITIAL and read a choice in the selected window."
  (setq-local library-ui-picking t romacs-list-empty-function #'library-ui-pick--none
              desktop-save-buffer nil mode-line-format nil)
  (use-local-map (define-keymap "<down-mouse-1>" #'library-ui-pick-click "<mouse-1>" #'library-ui-pick-click
                                "RET" #'library-ui-pick-accept "M-RET" #'library-ui-pick-place))
  (dolist (times '("" "double-" "triple-"))
    (dolist (direction '("wheel-up" "wheel-down"))
      (local-set-key (vector (intern (concat times direction))) #'library-ui-pick-wheel)))
  (setq-local minor-mode-overriding-map-alist
              (cons (cons 'pixel-scroll-precision-mode (current-local-map)) minor-mode-overriding-map-alist))
  (add-hook 'romacs-list-highlight-hook #'library-ui-pick--scroll 90 t)
  (add-hook 'window-size-change-functions #'library-ui-pick--scroll 90 t)
  (library-ui--look-first)
  (library-ui--show t initial)
  (library-ui-pick--read initial))

(defun library-ui-pick (&optional initial)
  "Search from INITIAL and return (LINK . TITLE) from a temporary screen, or quit."
  (let ((screen (generate-new-buffer " *Pick from Library*")))
    (unwind-protect
        (progn
          (with-current-buffer screen (library-ui-mode))
          (pcase-let ((`(,id . ,whole)
                       (if (display-graphic-p)
                           (with-selected-window
                               (romacs-popup-drawer-display-buffer
                                screen '((side . right) (window-width . 84) (passive . t)))
                             (library-ui-pick--show initial))
                         (save-window-excursion (switch-to-buffer screen) (library-ui-pick--show initial)))))
            (library-citation id whole)))
      (when (buffer-live-p screen)
        (when (display-graphic-p) (romacs-popup-hide screen))
        (kill-buffer screen)))))

(provide 'library-ui-pick)
;;; library-ui-pick.el ends here
