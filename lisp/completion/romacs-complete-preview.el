;;; romacs-complete-preview.el --- The media a completion prompt chooses, beside it  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; While a file is read, the current candidate shows beside the panel
;; (`romacs-complete-panel') if it is local media and there is room.

;;; Code:

(eval-when-compile
  (require 'subr-x))
(require 'romacs-layer)
(require 'romacs-popup)
(require 'romacs-complete-state)
(require 'romacs-media-preview)
(require 'romacs-key-hint)

(defcustom romacs-complete-file-preview t
  "Show local media beside file completion when space permits.
File readers can bind this while they read a name.  The preview needs
room beside the completion panel.  Playback starts only on request."
  :group 'romacs-complete
  :type 'boolean)

(defvar-local romacs-complete--file-preview nil
  "Whether this minibuffer's reader asked for image previews.")

(defvar romacs-complete--preview-state nil
  "The selection last considered for preview, and where it would fit.")

(defconst romacs-complete--preview-buffer " *romacs-complete-preview*")

(defun romacs-complete--preview-placement (panel)
  "The image card's (ANCHOR COLUMNS LINES) beside PANEL, if it fits."
  (let* ((root (frame-parent panel))
         (cw (frame-char-width root))
         (ch (frame-char-height root))
         (position (frame-position panel))
         (left (+ (car position) (frame-pixel-width panel) 12))
         (top (cdr position))
         (padding (* 2 (alist-get 'child-frame-border-width
                                 (romacs-layer-glass-parameters romacs-layer-glass nil
                                    (plist-get (alist-get 'card romacs-popup-look) :padding)))))
         (right (- (frame-native-width root) (frame-internal-border-width root)))
         (columns (min 40 (/ (- right left padding) cw)))
         (lines (min 14 (/ (- (romacs-chrome-bottom root panel) top padding) ch))))
    (when (and (>= columns 16) (>= lines 4))
      (list (cons left top) columns lines))))

(defun romacs-complete--preview-image (file root columns lines)
  "Make a preview of local FILE within COLUMNS and LINES of ROOT."
  (ignore-error file-error
    (when-let* (((not (file-remote-p file)))
                ((not (find-file-name-handler file 'insert-file-contents)))
                (type (or (and (romacs-media-preview-file-p file) 'media)
                          (image-supported-file-p file)))
                ((file-regular-p file))
                ((file-readable-p file))
                ((or (eq type 'media) (null large-file-warning-threshold)
                     (<= (file-attribute-size (file-attributes (file-truename file)))
                         large-file-warning-threshold))))
      (let ((width (* (1- columns) (frame-char-width root)))
            (height (* lines (frame-char-height root))))
        (if (eq type 'media)
            (list 'media file width height)
          (create-image file type nil :scale 1 :max-width width
                        :max-height (if (eq type 'gif) (- height (frame-char-height root)) height)))))))

(defun romacs-complete--preview-hint ()
  "The key that plays a recording or a GIF."
  (romacs-key-hint "\\<romacs-complete-map>\\[romacs-complete-play-preview] play/pause"))

(defun romacs-complete--preview-fit (image placement root)
  "PLACEMENT on ROOT cut to the columns and height a still IMAGE takes.
A GIF has its key below it; a recording keeps the room it plays in."
  (if (not (eq (car image) 'image)) placement
    (pcase-let* ((`(,anchor ,columns ,lines) placement)
                 (`(,width . ,height) (image-size image nil root))
                 (hint (if (eq (plist-get (cdr image) :type) 'gif) (romacs-complete--preview-hint) "")))
      (list anchor
            (min columns (1+ (max (ceiling width) (string-width hint))))
            (min lines (+ height (if (string-empty-p hint) 0 1)))))))

(defun romacs-complete--preview-draw (image placement)
  "Show IMAGE at PLACEMENT, or clear and release the card when IMAGE is nil."
  (when-let* ((buffer (if image (get-buffer-create romacs-complete--preview-buffer)
                       (get-buffer romacs-complete--preview-buffer))))
    (with-current-buffer buffer
      (setq-local truncate-lines t mode-line-format nil cursor-type nil)
      (unless (if (eq (car image) 'media)
                  (apply #'romacs-media-preview-resize (cdr image))
                (romacs-media-preview-refit image))
        (romacs-media-preview-clear)
        (erase-buffer)
        (when image
          (let ((hint (romacs-complete--preview-hint)))
            (if (eq (car image) 'media)
                (romacs-media-preview-insert (nth 1 image) (nth 2 image) (nth 3 image) hint)
              (romacs-media-preview-image image)
              (when (eq (plist-get (cdr image) :type) 'gif) (insert "\n" hint))))
          (goto-char (point-min)))))
    (if image
        (pcase-let ((`(,anchor ,columns ,lines) placement))
          (romacs-popup-show 'card buffer :anchor anchor :columns columns :lines lines))
      (romacs--release-claim buffer)
      (romacs-popup-hide buffer))))

(defun romacs-complete-play-preview ()
  "Play or pause the selected local recording or GIF beside the prompt."
  (interactive)
  (unless romacs-complete--preview-state (user-error "No file preview"))
  (romacs-media-preview-toggle (get-buffer romacs-complete--preview-buffer)))

(defun romacs-complete--preview-clear ()
  "Clear the preview as its minibuffer is left or suspended."
  (when romacs-complete--preview-state
    (setq romacs-complete--preview-state nil)
    (romacs-complete--preview-draw nil nil)))

(defun romacs-complete--preview-file (category)
  "Resolve the current local candidate for CATEGORY, or nil."
  (when (and (memq category '(file project-file)) (not (file-remote-p default-directory)))
    (let* ((candidate (romacs-complete--candidate))
           (name (if (eq category 'file)
                     (ignore-errors (substitute-in-file-name candidate))
                   candidate)))
      (when (and name (not (file-remote-p name))) (expand-file-name name)))))

(defun romacs-complete--preview (panel)
  "Show the current file candidate beside PANEL, if it is local media."
  (if-let* ((romacs-complete--file-preview)
            ((frame-live-p panel))
            (root (frame-parent panel))
            (file (romacs-complete--preview-file (romacs-complete--metadata-get 'category)))
            (placement (romacs-complete--preview-placement panel)))
      (let ((state (list root file placement)))
        (unless (equal state romacs-complete--preview-state)
          (let ((image (romacs-complete--preview-image file root (nth 1 placement) (nth 2 placement))))
            (romacs-complete--preview-draw image (romacs-complete--preview-fit image placement root)))
          (setq romacs-complete--preview-state state)))
    (romacs-complete--preview-clear)))

(provide 'romacs-complete-preview)
;;; romacs-complete-preview.el ends here
