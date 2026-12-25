;;; romacs-agent-composer-tray.el --- A floating draft's attachments, above it  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The chips of a floating draft's attachments show in a passive card of
;; their own on top of the composer, one row however many there are.  The
;; composer holds text alone, so its size and scrolling follow the text.
;; The chips are the draft's (romacs-agent-log-attach.el), and DEL at its
;; start edits them there.

;;; Code:

(require 'romacs-attach)
(require 'romacs-input)

(defconst romacs-agent-composer-tray--lines 2
  "The lines the card is tall: a thumbnail's height.")

(defvar-local romacs-agent-composer-tray--buffer nil
  "The buffer of this composer's card, once it had an attachment.")

(defun romacs-agent-composer-tray--ensure ()
  "This composer's card buffer, made once."
  (if (buffer-live-p romacs-agent-composer-tray--buffer)
      romacs-agent-composer-tray--buffer
    (setq romacs-agent-composer-tray--buffer
          (with-current-buffer (generate-new-buffer " *agent attachments*")
            (buffer-disable-undo)
            ;; The composer's margins: chips and text start at one column.
            (setq-local mode-line-format nil header-line-format nil cursor-type nil
                        truncate-lines t left-margin-width 1 right-margin-width 1)
            (face-remap-add-relative 'default 'romacs-input-surface)
            ;; Legible on the card's own surface.
            (face-remap-add-relative 'romacs-attach-badge 'romacs-input-hint)
            (current-buffer)))))

(defun romacs-agent-composer-tray--hide ()
  "Hide this composer's card."
  (when (buffer-live-p romacs-agent-composer-tray--buffer)
    (romacs-floater-hide romacs-agent-composer-tray--buffer)))

(defun romacs-agent-composer-tray-reserve ()
  "Have this composer leave its card room while it has attachments."
  (when romacs-input--session
    (setf (romacs-input-session-above-lines romacs-input--session)
          (if romacs-attach-items romacs-agent-composer-tray--lines 0))))

(defun romacs-agent-composer-tray-draw ()
  "Show this composer's attachments on top of it, or no card without any."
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
        (romacs-input-show-above romacs-input--session card romacs-agent-composer-tray--lines)))))

(defun romacs-agent-composer-tray-top ()
  "The top pixel, in the root frame, of this composer and its card."
  (let ((frame (and (buffer-live-p romacs-agent-composer-tray--buffer)
                    (gethash romacs-agent-composer-tray--buffer romacs-layer--frames))))
    (cdr (frame-position (if (and (frame-live-p frame) (frame-visible-p frame)) frame
                           (romacs-input-session-frame romacs-input--session))))))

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
  (add-hook 'kill-buffer-hook #'romacs-agent-composer-tray--destroy nil t)
  (add-hook 'romacs-floater-hide-functions #'romacs-agent-composer-tray--closed))

(provide 'romacs-agent-composer-tray)
;;; romacs-agent-composer-tray.el ends here
