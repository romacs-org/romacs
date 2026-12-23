;;; romacs-agent-board-news.el --- Show what changed on the agent board  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Wash the card of a thread once, in its new state's colour, when that
;; state starts to concern the user while the board shows.

;;; Code:
(require 'cl-lib)
(require 'romacs-agent-ui-marks)
(require 'romacs-animate)
(require 'romacs-list)
(require 'romacs-ui-motion)

(defcustom romacs-agent-board-flash t
  "Whether a thread's card is washed once when it needs you or ends."
  :type 'boolean
  :group 'romacs-agent)

(defvar-local romacs-agent-board--states nil
  "The state each thread of the last draw was in, by its id.")

(defun romacs-agent-board--states-of (rows)
  "The state of each thread of ROWS, by its id."
  (let ((states (make-hash-table :test #'equal)))
    (dolist (row rows states)
      (when-let* ((key (plist-get row :key))) (puthash (plist-get row :id) key states)))))

(defun romacs-agent-board--news (rows states)
  "The first of ROWS that came to need the user, fail or end since STATES."
  (cl-find-if (lambda (row)
                (let ((before (gethash (plist-get row :id) states)) (key (plist-get row :key)))
                  (and before
                       (memq (romacs-agent-ui--chip-kind key) '(you failed limited done))
                       (not (eq (romacs-agent-ui--chip-kind before) (romacs-agent-ui--chip-kind key))))))
              rows))

(defface romacs-agent-board-wash '((t :inherit romacs-ui-flash))
  "The colour a card is washed in: its state's, halfway to the background.")

(defun romacs-agent-board--wash-face (key)
  "`romacs-agent-board-wash' in the colour of state KEY, or its own face."
  (let* ((face (nth 2 (assq (romacs-agent-ui--chip-kind key) romacs-agent-ui--marks)))
         (colour (romacs-color-hex (face-foreground face nil t)))
         (bg (romacs-color-hex (face-background 'default nil t))))
    (if (not (and colour bg)) face
      (set-face-foreground 'romacs-agent-board-wash (romacs-color-mix colour bg 0.5))
      'romacs-agent-board-wash)))

(defvar-local romacs-agent-board--washed nil
  "The wash under way, (ID MARKER ANIMATION): its thread, the marker of
that card's title and its animation (`romacs-ui-flash').")

(defun romacs-agent-board--title-of (id)
  "Where the title of the thread named ID starts, or nil."
  (save-excursion
    (when-let* ((start (romacs-list-goto id)))
      (text-property-any start (pos-eol) 'romacs-agent-board-title t))))

(defun romacs-agent-board--wash (id key)
  "Wash the card of the thread named ID, right of its rail, in KEY's colour."
  (when-let* ((title (romacs-agent-board--title-of id))
              (marker (copy-marker title)))
    (setq romacs-agent-board--washed
          (list id marker
                (romacs-ui-flash marker (save-excursion (goto-char title) (pos-eol 2)) :duration-ms 700
                                 :cols (- (1+ romacs-list-drawn-width)
                                          (string-width (buffer-substring (save-excursion (goto-char title) (pos-bol)) title)))
                                 :face (romacs-agent-board--wash-face key))))))

(defun romacs-agent-board--show-news (rows)
  "Wash the card of what is new in ROWS, drawn, since this board's last draw.
A wash under way stays on its thread, wherever the draw put it."
  (pcase romacs-agent-board--washed
    (`(,id ,marker ,animation)
     (if (romacs-animate-buffer animation)
         (set-marker marker (romacs-agent-board--title-of id))
       (set-marker marker nil)
       (setq romacs-agent-board--washed nil))))
  (let ((news (and romacs-agent-board-flash romacs-agent-board--states
                   (romacs-list-windows (current-buffer))
                   (romacs-agent-board--news rows romacs-agent-board--states))))
    (setq romacs-agent-board--states (romacs-agent-board--states-of rows))
    (when news (romacs-agent-board--wash (plist-get news :id) (plist-get news :key)))))

(provide 'romacs-agent-board-news)
;;; romacs-agent-board-news.el ends here
