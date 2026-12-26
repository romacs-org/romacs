;;; romacs-agent-composer-tray.el --- A floating draft's attachments, above it  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The chips of a floating draft's attachments show in a passive card of
;; their own, tucked behind the composer's top edge, one row however many there are.  The
;; composer holds text alone, so its size and scrolling follow the text.
;; The chips are the draft's (romacs-agent-log-attach.el), and DEL at its
;; start edits them there.

;;; Code:

(require 'romacs-attach)
(require 'romacs-agent-log-attach)
(require 'romacs-input)

(defconst romacs-agent-composer-tray--lines 2
  "The lines the card is tall: a thumbnail's height.")

(defvar-local romacs-agent-composer-tray--buffer nil
  "The buffer of this composer's card, once it had an attachment.")

(defvar-local romacs-agent-composer-tray--cursor nil
  "The `cursor-type' to have again once the keys are the draft's, in a list, or nil.")

(defun romacs-agent-composer-tray--focus (chips)
  "Say whose the keys are: no cursor in the draft while they are the CHIPS'."
  (cond ((and chips (not romacs-agent-composer-tray--cursor))
         (setq romacs-agent-composer-tray--cursor (list cursor-type) cursor-type nil))
        ((and romacs-agent-composer-tray--cursor (not chips))
         (setq cursor-type (pop romacs-agent-composer-tray--cursor)))))

(defun romacs-agent-composer-tray--ensure ()
  "This composer's card buffer, made once."
  (if (buffer-live-p romacs-agent-composer-tray--buffer)
      romacs-agent-composer-tray--buffer
    (setq romacs-agent-composer-tray--buffer
          (with-current-buffer (generate-new-buffer " *agent attachments*")
            (buffer-disable-undo)
            (setq-local mode-line-format nil header-line-format nil cursor-type nil
                        truncate-lines t)
            (face-remap-add-relative 'default 'romacs-input-under)
            (face-remap-add-relative 'romacs-attach-badge 'romacs-input-hint)
            (current-buffer)))))

(defun romacs-agent-composer-tray--hide ()
  "Hide this composer's card."
  (when (buffer-live-p romacs-agent-composer-tray--buffer)
    (romacs-floater-hide romacs-agent-composer-tray--buffer)))

(defun romacs-agent-composer-tray-reserve ()
  "Have this composer leave its card room while it has attachments."
  (setq romacs-input-above-lines (if romacs-attach-items romacs-agent-composer-tray--lines 0)))

(defun romacs-agent-composer-tray-draw ()
  "Show this composer's attachments on top of it, or no card without any."
  (romacs-agent-composer-tray--focus (romacs-attach-editing-p))
  (romacs-agent-log-images-light
   (lambda (at) (romacs-attach-selected-p (get-text-property at romacs-agent-log-attach--id))))
  (let ((columns (and romacs-attach-items romacs-input--session
                      (romacs-input-columns romacs-input--session))))
    (if (not columns)
        (romacs-agent-composer-tray--hide)
      (let ((row (romacs-attach-tray-row
                  (- columns 3) (* romacs-agent-composer-tray--lines
                                   (frame-char-height (romacs-input-session-frame romacs-input--session)))))
            (card (romacs-agent-composer-tray--ensure)))
        (with-current-buffer card
          (erase-buffer)
          (insert row)
          (goto-char (point-min)))
        (romacs-input-show-above romacs-input--session card romacs-agent-composer-tray--lines
                                 (and (romacs-attach-editing-p) 'romacs-layer-glow))))))

(defun romacs-agent-composer-tray-top ()
  "The top pixel, in the root frame, of this composer and its card."
  (let ((frame (and (buffer-live-p romacs-agent-composer-tray--buffer)
                    (gethash romacs-agent-composer-tray--buffer romacs-layer--frames))))
    (cdr (frame-position (if (and (frame-live-p frame) (frame-visible-p frame)) frame
                           (romacs-input-session-frame romacs-input--session))))))

(defun romacs-agent-composer-tray--point ()
  "Light the chip of the link point is on."
  (when romacs-attach-items
    (romacs-attach-point-to (get-text-property (point) romacs-agent-log-attach--id))))

(defun romacs-agent-composer-tray--parens ()
  "The parentheses to match at point: none of a link's, which show as a mark."
  (unless (or (get-text-property (point) romacs-agent-log-attach--id)
              (and (> (point) (point-min)) (get-text-property (1- (point)) romacs-agent-log-attach--id)))
    (show-paren--default)))

(defun romacs-agent-composer-tray--closed (_frame buffer)
  "Hide the card of BUFFER, a composer just hidden."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer (romacs-agent-composer-tray--hide))))

(defun romacs-agent-composer-tray--destroy ()
  "Kill the card with its composer."
  (when (buffer-live-p romacs-agent-composer-tray--buffer)
    (kill-buffer romacs-agent-composer-tray--buffer)))

(defun romacs-agent-composer-tray-setup ()
  "Keep a card of this composer's attachments on top of it."
  ;; Before the completion menu, which goes on top of both.
  (add-hook 'romacs-input-after-fit-hook #'romacs-agent-composer-tray-draw -50 t)
  (setq-local show-paren-data-function #'romacs-agent-composer-tray--parens)
  (add-hook 'post-command-hook #'romacs-agent-composer-tray--point nil t)
  (add-hook 'kill-buffer-hook #'romacs-agent-composer-tray--destroy nil t)
  (add-hook 'romacs-floater-hide-functions #'romacs-agent-composer-tray--closed))

(provide 'romacs-agent-composer-tray)
;;; romacs-agent-composer-tray.el ends here
