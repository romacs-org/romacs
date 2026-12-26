;;; library-ui-parts.el --- The episodes of an item, a list  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `library-ui-parts' lists what an item that is a folder has to play, by
;; season or folder (library-parts.el): which are done, which is the one it was
;; left in, and how far each is.  Any plays from there where it was left itself.

;;; Code:

(require 'cl-lib)
(require 'keymap-popup)
(require 'library)
(require 'library-parts)
(require 'library-ui-look)
(require 'romacs-key-hint)
(require 'romacs-list)
(require 'romacs-mode-menu)
(require 'romacs-truncate)

(defvar-local library-ui-parts--id nil "The id of the item this lists the parts of.")
(defvar-local library-ui-parts--names nil
  "Its parts, each (PART . `library-parts-named'), once they are read.")
(defvar-local library-ui-parts--told "Reading…" "What to say while there is none.")
(defvar-local library-ui-parts--header "" "How many are done, as last drawn.")
(defvar-local library-ui-parts--reading nil "The last read asked for, an object of its own.")
(defvar-local library-ui-parts--at nil "The part the item was left in when point last went there.")

(defface library-ui-parts-group '((t :inherit bold))
  "The name of a season or a folder over its parts."
  :group 'library-ui)

;;;; The rows

(defun library-ui-parts--done (names kept)
  "How many of NAMES are done, as KEPT, `library-parts-kept''s, has them."
  (seq-count (lambda (name) (car (gethash (car name) kept))) names))

(defun library-ui-parts--rows (names kept current)
  "NAMES, `library-ui-parts--names', as rows, a heading's before each group.
KEPT is `library-parts-kept''s and CURRENT the part the item was left in."
  (let ((rows nil))
    (while names
      (let* ((group (cadar names)) (run (seq-take-while (lambda (name) (equal (cadr name) group)) names)))
        (when group
          (push (list :id (list group (caar run)) :kind 'group :name group
                      :done (library-ui-parts--done run kept) :count (length run))
                rows))
        (pcase-dolist (`(,part ,_ ,number ,title) run)
          (push (list :id part :kind 'part :number number :title title :current (equal part current)
                      :kept (gethash part kept))
                rows))
        (setq names (nthcdr (length run) names))))
    (nreverse rows)))

(defun library-ui-parts--time (kept)
  "Where the part that KEPT, (DONE TIME DURATION), tells of was left, or nil."
  (pcase-let ((`(,done ,time ,duration) kept))
    (cond (done (and duration (library--clock duration)))
          ((and time (> time 0)) (library-place-text (list :place `((time . ,time) (duration . ,duration))))))))

(defun library-ui-parts--line (row width)
  "ROW as a line WIDTH columns wide."
  (pcase-let (((map :kind :name :done :count :number :title :current :kept) row))
    (if (eq kind 'group)
        (concat " " (propertize (romacs-truncate name (max 8 (- width 20))) 'face 'library-ui-parts-group)
                "  " (library-ui--muted (format "%d of %d done" done count)))
      (let* ((mark (cond ((car kept) (library-ui--icon 'library-done 'romacs-ui-success))
                         (current (library-ui--icon 'library-current 'romacs-ui-accent)) (t "")))
             (time (or (library-ui-parts--time kept) ""))
             (title (cond ((not (equal title "")) title) (t (concat "Part " number))))
             (room (max 8 (- width 11 (string-width time)))))
        (concat "   " (romacs-truncate mark 2 ?\s) " " (library-ui--muted (format "%3s  " (or number "")))
                (romacs-truncate (propertize title 'face (cond ((car kept) 'library-ui-muted) (current 'bold) (t 'default))) room ?\s)
                (library-ui--muted time))))))

;;;; The list

(defun library-ui-parts--item () "The item this lists the parts of." (library-item library-ui-parts--id))

(defun library-ui-parts--redraw (&optional anew)
  "Draw the list as the Library now knows it, its parts read ANEW if so."
  (let* ((item (library-ui-parts--item)) (kept (library-parts-kept item)) (names library-ui-parts--names)
         (rows (library-ui-parts--rows names kept (library-part-left item))))
    (setq library-ui-parts--header (if names (format "%d of %d done" (library-ui-parts--done names kept) (length names)) ""))
    (romacs-list-render (current-buffer) rows)
    (when anew (library-ui-parts--read))))

(defun library-ui-parts--go-on ()
  "Move to the part the item was left in, else the first that is not done."
  (let* ((item (library-ui-parts--item)) (kept (library-parts-kept item)) (current (library-part-left item)))
    (setq library-ui-parts--at current)
    (when-let* ((part (or (car (assoc current library-ui-parts--names))
                          (caar (seq-drop-while (lambda (name) (car (gethash (car name) kept))) library-ui-parts--names))
                          (caar library-ui-parts--names))))
      (romacs-list-goto part)
      (dolist (window (romacs-list-windows (current-buffer)))
        (set-window-point window (point))
        (with-selected-window window (recenter)))
      (romacs-list-highlight))))

(defun library-ui-parts--shown ()
  "Draw the list as it is shown again, at the part played meanwhile."
  (library-ui-parts--redraw)
  (unless (equal library-ui-parts--at (library-part-left (library-ui-parts--item))) (library-ui-parts--go-on)))

(defun library-ui-parts--read ()
  "Read what parts there are, and show them once they are known."
  (let ((buffer (current-buffer)) (reading (setq library-ui-parts--reading (list library-ui-parts--id))))
    (library-parts-read
     library-ui-parts--id
     (lambda (parts why)
       ;; The buffer may be gone, be another thing now or have asked again.
       (when (and (buffer-live-p buffer) (eq reading (buffer-local-value 'library-ui-parts--reading buffer)))
         (with-current-buffer buffer
           (let ((first (null library-ui-parts--names)))
             (setq library-ui-parts--told (or why "Nothing here to play"))
             (if why (message "Library: %s" why)
               (setq library-ui-parts--names (library-parts-all-named parts)))
             (library-ui-parts--redraw)
             (when first (library-ui-parts--go-on)))))))))

(defun library-ui-parts--part ()
  "The part at point, or an error."
  (let ((row (romacs-list-row)))
    (if (eq (plist-get row :kind) 'part) (plist-get row :id) (user-error "No part here"))))

(defun library-ui-parts-play (part)
  "Play PART, the one at point, from where it was left, and those after it."
  (interactive (list (library-ui-parts--part)) library-ui-parts-mode)
  ;; What plays now is left where it is, not where it was last saved.
  (library-save-all)
  (pcase-let ((`(,done ,time . ,_) (gethash part (library-parts-kept (library-ui-parts--item)))))
    (library-open library-ui-parts--id
                  (format "filename=%s&time=%s" (url-hexify-string (concat "./" part)) (if done 0 (or time 0))))))

(defun library-ui-parts-play-clicked (event)
  "Play the part EVENT, a click, is on."
  (interactive "e" library-ui-parts-mode)
  (mouse-set-point event)
  (library-ui-parts-play (library-ui-parts--part)))

(defun library-ui-parts-done (part)
  "Note that PART, the one at point, is done, or if it is that it is not."
  (interactive (list (library-ui-parts--part)) library-ui-parts-mode)
  (library-part-done library-ui-parts--id (list part) (car (gethash part (library-parts-kept (library-ui-parts--item)))))
  (library-ui-parts--redraw))

(defun library-ui-parts-done-to-here (part &optional undo)
  "Note that all parts up to PART, the one at point, are done or, to UNDO, are not."
  (interactive (list (library-ui-parts--part) current-prefix-arg) library-ui-parts-mode)
  (let ((parts (mapcar #'car library-ui-parts--names)))
    (library-part-done library-ui-parts--id (take (1+ (seq-position parts part)) parts) undo))
  (library-ui-parts--redraw))

(defvar-keymap library-ui-parts-mode-map
  :doc "Keys of the list of an item's parts."
  :parent romacs-list-mode-map
  "RET" #'library-ui-parts-play
  "<mouse-2>" #'library-ui-parts-play-clicked
  "<follow-link>" 'mouse-face
  "d" #'library-ui-parts-done
  "D" #'library-ui-parts-done-to-here
  "?" #'romacs-mode-menu)

(keymap-popup-annotate library-ui-parts-mode-map
  :description "Episodes and parts"
  :exit-key "C-g"
  :group "Parts"
  library-ui-parts-play "Play from here"
  library-ui-parts-done "Done or not"
  library-ui-parts-done-to-here "Done up to here"
  revert-buffer "Look again"
  quit-window "Back")

(romacs-mode-menu-register 'library-ui-parts-mode 'library-ui-parts-mode-map)

(defun library-ui-parts--header-line ()
  "The header line: how many are done, and the keys to know."
  (concat " " (library-ui--muted library-ui-parts--header) "  "
          (romacs-key-hints-after " " '((library-ui-parts-play . "play") (library-ui-parts-done . "done")
                                        (library-ui-parts-done-to-here . "done to here") (quit-window . "back"))
                                  'library-ui-muted)))

(define-derived-mode library-ui-parts-mode romacs-list-mode "Parts"
  "The episodes, lessons or chapters of an item of the Library.
\\{library-ui-parts-mode-map}"
  :interactive nil
  (setq-local line-spacing library-ui--spacing)
  (setq-local romacs-list-line-function #'library-ui-parts--line
              romacs-list-group-kind 'group
              romacs-list-stop-function (lambda (row) (eq (plist-get row :kind) 'part))
              romacs-list-empty-function (lambda () library-ui-parts--told)
              romacs-list-redraw-function #'library-ui-parts--redraw
              romacs-list-shown-function #'library-ui-parts--shown
              header-line-format '((:eval (library-ui-parts--header-line)))))

(defun library-ui-parts (id)
  "List the episodes, lessons or chapters of the item ID, a folder."
  (let ((item (library-item id)))
    (unless (directory-name-p (plist-get item :path)) (user-error "%s has no parts" (plist-get item :title)))
    (pop-to-buffer-same-window
     (or (seq-find (lambda (buffer) (equal (buffer-local-value 'library-ui-parts--id buffer) id)) (buffer-list))
         (generate-new-buffer (format "*Library: %s*" (plist-get item :title)))))
    (unless (derived-mode-p 'library-ui-parts-mode)
      (library-ui-parts-mode)
      (setq library-ui-parts--id id))
    (library-ui-parts--redraw)
    (library-ui-parts--read)))

(provide 'library-ui-parts)
;;; library-ui-parts.el ends here
