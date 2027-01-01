;;; romacs-media-preview.el --- Playback in temporary viewers -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Browsing never starts a player.  Each popup owns its playback until
;; the selection changes or the popup closes.

;;; Code:

(declare-function romacs-media-client-open "romacs-media-client" (source on-ready on-status on-error))
(declare-function romacs-media-client-close "romacs-media-client" ())
(declare-function romacs-media-client-command "romacs-media-client" (&rest strings))

(defgroup romacs-media nil
  "Audio and video playback."
  :group 'multimedia)

;;;###autoload
(defcustom romacs-media-extensions
  '("mp4" "m4v" "mkv" "webm" "mov" "avi" "mpg" "mpeg" "ogv"
    "mp3" "m4a" "m4b" "flac" "wav" "ogg" "oga" "opus" "aac")
  "Lowercase extensions of local files to view in `romacs-media-mode'.
Set to nil to play files only with `romacs-media-play'.
Set it directly in the init file, not once the library loads: every
visited file is checked against it before that."
  :type '(repeat string)
  :group 'romacs-media)

(defun romacs-media-preview--coding (_name size)
  "Read coding declarations as data.  Never let the file select a converter."
  (let* ((auto-coding-alist nil)
         (auto-coding-regexp-alist nil)
         (auto-coding-functions '(sgml-xml-auto-coding-function sgml-html-meta-auto-coding-function))
         (coding (car (ignore-errors (find-auto-coding "" size)))))
    (if (and coding (coding-system-p coding)
             (or (eq (coding-system-type coding) 'charset) (memq coding '(euc-jp euc-kr gb2312 big5)))
             (not (coding-system-get coding :post-read-conversion)))
        coding
      'undecided)))

(defun romacs-media-preview-insert-text (file bytes)
  "Insert at most BYTES of local FILE without format or conversion hooks.
In an empty buffer return the number of bytes read before decoding."
  (let* ((count 0)
         (coding-system-for-read nil)
         (set-auto-coding-function (lambda (name size)
                                     (setq count size)
                                     (romacs-media-preview--coding name size)))
         (file-coding-system-alist nil)
         (file-name-handler-alist nil)
         (format-alist nil)
         (after-insert-file-functions nil))
    (insert-file-contents file nil 0 bytes)
    (when (eq (char-after) ?\ufeff) (delete-char 1))
    (goto-char (point-max))
    count))

(defun romacs-media-preview-file-p (file)
  "Whether FILE has a configured local audio or video extension."
  (and (stringp file)
       (member (downcase (or (file-name-extension file) "")) romacs-media-extensions)
       (not (file-remote-p file))))

(defvar-local romacs-media-preview--content nil
  "The displayed GIF image or a media placeholder overlay.")
(defvar-local romacs-media-preview--playing nil)

(defun romacs-media-preview-playable-p (&optional buffer)
  "Whether BUFFER or the current buffer offers playback."
  (and (buffer-local-value 'romacs-media-preview--content (or buffer (current-buffer))) t))

(defun romacs-media-preview-clear ()
  "Stop and forget the current buffer's media preview."
  (when-let* ((content romacs-media-preview--content))
    (setq romacs-media-preview--content nil romacs-media-preview--playing nil)
    (remove-hook 'kill-buffer-hook #'romacs-media-preview-clear t)
    (remove-hook 'change-major-mode-hook #'romacs-media-preview-clear t)
    (if (overlayp content)
        (progn
          (delete-overlay content)
          (when (featurep 'romacs-media-client) (romacs-media-client-close)))
      (when-let* ((timer (image-animate-timer content))) (cancel-timer timer)))))

(defun romacs-media-preview--own (content)
  (setq romacs-media-preview--content content)
  (add-hook 'kill-buffer-hook #'romacs-media-preview-clear nil t)
  (add-hook 'change-major-mode-hook #'romacs-media-preview-clear nil t))

(defun romacs-media-preview-image (image &optional slice)
  "Insert IMAGE as a still, allowing playback of GIFs on request.
SLICE is the part of it to show, as `insert-image' takes it."
  (let ((start (point)))
    (insert-image image " " nil slice)
    (when (eq (plist-get (cdr image) :type) 'gif)
      (let ((shown (get-text-property start 'display)))
        (romacs-media-preview--own (if slice (cadr shown) shown))))))

(defun romacs-media-preview-insert (file width height hint)
  "Insert a player for FILE fitting WIDTH by HEIGHT pixels with HINT."
  (let ((start (point)))
    (insert hint)
    (let ((overlay (make-overlay start (point))))
      (overlay-put overlay 'romacs-media-file file)
      (overlay-put overlay 'romacs-media-size (cons width height))
      (romacs-media-preview--own overlay))))

(defun romacs-media-preview-refit (image)
  "Keep the GIF currently displayed when IMAGE only changes its bounds."
  (let ((current romacs-media-preview--content))
    (when (and (eq (car-safe current) 'image) (eq (car-safe image) 'image)
               (eq (plist-get (cdr image) :type) 'gif)
               (equal (plist-get (cdr current) :file) (plist-get (cdr image) :file)))
      (dolist (key '(:max-width :max-height))
        (plist-put (cdr current) key (plist-get (cdr image) key)))
      (force-window-update (current-buffer))
      t)))

(defun romacs-media-preview--surface (overlay)
  (let ((size (overlay-get overlay 'romacs-media-size)))
    `(surface :id ,(overlay-get overlay 'romacs-media-id)
              :fit contain :width ,(car size) :height ,(cdr size))))

(defun romacs-media-preview-resize (file width height)
  "Resize the current player for FILE in place, returning non-nil if kept."
  (let ((overlay romacs-media-preview--content))
    (when (and (overlayp overlay) (equal file (overlay-get overlay 'romacs-media-file)))
      (overlay-put overlay 'romacs-media-size (cons width height))
      (when (eq (car-safe (overlay-get overlay 'display)) 'surface)
        (overlay-put overlay 'display (romacs-media-preview--surface overlay)))
      t)))

(defun romacs-media-preview--start (overlay)
  (require 'romacs-surface)
  (require 'romacs-media-client)
  (setq romacs-media-preview--playing 'starting)
  (romacs-media-client-open
   (overlay-get overlay 'romacs-media-file)
   (lambda (id)
     (setq romacs-media-preview--playing t)
     (overlay-put overlay 'romacs-media-id id))
   (lambda (status)
     (overlay-put overlay 'display
                  (cond ((alist-get 'width status) (romacs-media-preview--surface overlay))
                        ((alist-get 'pause status) "[Paused]")
                        (t "[Playing]"))))
   (lambda (reason)
     (setq romacs-media-preview--playing nil)
     (overlay-put overlay 'display nil)
     (message "Preview failed: %s" reason))))

(defun romacs-media-preview-toggle (buffer)
  "Play or pause the media shown in live preview BUFFER."
  (unless (buffer-live-p buffer) (user-error "No media preview"))
  (with-current-buffer buffer
    (let ((content romacs-media-preview--content))
      (cond
       ((null content) (user-error "No playable preview"))
       ((not (overlayp content))
        (if-let* ((timer (image-animate-timer content)))
            (cancel-timer timer)
          (unless (image-animate content (plist-get (cdr content) :index) t)
            (user-error "This image has no animation"))))
       ((eq romacs-media-preview--playing 'starting) (message "Starting playback"))
       (romacs-media-preview--playing (romacs-media-client-command "cycle" "pause"))
       (t (romacs-media-preview--start content))))))

(provide 'romacs-media-preview)
;;; romacs-media-preview.el ends here
