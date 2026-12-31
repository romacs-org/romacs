;;; romacs-media-inline.el --- Play a media link in place  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; The source buffer owns a display overlay.  A private buffer owns the
;; media client so playback does not take over the source's major mode.

;;; Code:

(require 'romacs-media)
(require 'romacs-media-client)
(require 'thingatpt)
(require 'dnd)

(defvar romacs-markdown-link-at-point-function)
(declare-function org-link-make-string "ol" (link &optional description))
(declare-function org-element-context "org-element" (&optional element))
(declare-function org-element-type "org-element-ast" (node &optional anonymous))
(declare-function org-element-property "org-element-ast" (property node &optional dflt force-undefer))

(defvar-local romacs-media-inline--overlay nil)

(defface romacs-media-inline-loading
  '((t :inherit romacs-ui-muted :underline nil))
  "Loading text for a local movie."
  :group 'romacs-media)

(defconst romacs-media-inline--cue
  (propertize "Loading clip…" 'face 'romacs-media-inline-loading))

(defun romacs-media-inline--local-p (file)
  (not (or (string-match-p "\\`[[:alpha:]][[:alnum:]+.-]*:\\|[\r\n]" file)
           (file-remote-p file)
           (and (not (file-name-absolute-p file)) (file-remote-p default-directory)))))

(defun romacs-media-inline--local-file (file)
  (unless (romacs-media-inline--local-p file) (user-error "Choose a local media file"))
  (romacs-media-inline--source file))

;;;###autoload
(defun romacs-media-insert-link (file &optional description)
  "Insert a local MP4 FILE as an Org media link with optional DESCRIPTION.
In a Gnosis draft, insert it in the question or Parathema.
Leave DESCRIPTION blank to show the file path."
  (interactive (list (read-file-name "Local MP4: " nil nil t)
                     (read-string "Description (optional): ")) org-mode)
  (unless (derived-mode-p 'org-mode) (user-error "Open an Org note or Gnosis draft"))
  (unless (string-suffix-p ".mp4" file t) (user-error "Choose an MP4 file"))
  (let ((path (romacs-media-inline--local-file file)))
    (insert (org-link-make-string (concat "media:" path) description))))

(defun romacs-media-inline--org ()
  (let ((link (org-element-context)))
    (when (eq (org-element-type link) 'link)
      (let ((type (org-element-property :type link))
            (path (org-element-property :path link)))
        (unless (member type '("file" "media" "http" "https"))
          (user-error "Not a media link"))
        (list (org-element-property :begin link)
              (- (org-element-property :end link) (org-element-property :post-blank link))
              (if (member type '("http" "https")) (concat type ":" path) path))))))

(defun romacs-media-inline--link ()
  (or (when-let* ((url (get-text-property (point) 'shr-url))
                  (bounds (bounds-of-thing-at-point-for-char-property 'shr-url)))
        (list (car bounds) (cdr bounds) url))
      (when (derived-mode-p 'org-mode) (romacs-media-inline--org))
      (when-let* ((reader (bound-and-true-p romacs-markdown-link-at-point-function))
                  (link (funcall reader (point))))
        (list (car link) (cadr link) (nth 3 link)))
      (when-let* ((bounds (bounds-of-thing-at-point 'filename)))
        (list (car bounds) (cdr bounds) (buffer-substring-no-properties (car bounds) (cdr bounds))))
      (user-error "No media link here")))

(defun romacs-media-inline--source (target)
  (if (string-match-p "\\`https?://" target) target
    (when (string-prefix-p "file://" target)
      (setq target (dnd-get-local-file-name
                    (or (and (string-prefix-p "file:///" target) target)
                        (dnd-get-local-file-uri target)
                        (user-error "Not a local file URL")))))
    (let ((file (expand-file-name target)))
      (unless (and (member (downcase (or (file-name-extension file) "")) romacs-media-extensions)
                   (not (file-remote-p file)) (file-regular-p file) (file-readable-p file))
        (user-error "Not a readable local media file"))
      file)))

(defun romacs-media-inline--release (overlay)
  (when-let* ((buffer (overlay-get overlay 'romacs-media-source))
              ((buffer-live-p buffer)))
    (with-current-buffer buffer
      (when (eq overlay romacs-media-inline--overlay)
        (romacs-media-bar-close)
        (setq romacs-media-inline--overlay nil)
        (remove-hook 'window-size-change-functions #'romacs-media-inline--resize t)
        (remove-hook 'window-buffer-change-functions #'romacs-media-inline--resize t)
        (remove-hook 'before-change-functions #'romacs-media-inline--check t)
        (remove-hook 'kill-buffer-hook #'romacs-media-inline--stop t)
        (remove-hook 'change-major-mode-hook #'romacs-media-inline--stop t)
        (delete-overlay overlay)))))

(defun romacs-media-inline--stop ()
  (when-let* ((overlay romacs-media-inline--overlay)
              (owner (overlay-get overlay 'romacs-media-owner)))
    (romacs-media-inline--release overlay)
    (when (buffer-live-p owner) (kill-buffer owner))))

(defun romacs-media-inline--check (_beg _end)
  ;; SHR removes overlays before editing a pending poster.
  (when (and romacs-media-inline--overlay (not (overlay-buffer romacs-media-inline--overlay)))
    (romacs-media-inline--stop)))

(defun romacs-media-inline--edited (overlay &rest _)
  (when (eq overlay romacs-media-inline--overlay)
    (romacs-media-inline--stop)))

(defun romacs-media-inline--surface (window surface width height)
  "Fit SURFACE of WIDTH by HEIGHT into half of WINDOW."
  (let* ((w (max 1 (min 640 (window-body-width window t))))
         (h (max 1 (/ (window-body-height window t) 2)))
         (ratio (if (> height 0) (/ (float width) height) (/ 16.0 9))))
    `(surface :id ,surface :fit contain :width ,(max 1 (min w (round (* h ratio))))
              :height ,(max 1 (min h (round (/ w ratio)))))))

(defun romacs-media-inline--resize (window)
  "Refit paused or playing video when its source WINDOW changes."
  (when-let* ((overlay romacs-media-inline--overlay)
              (buffer (overlay-buffer overlay))
              ((eq window (get-buffer-window buffer t)))
              (video (overlay-get overlay 'romacs-media-video)))
    (romacs-media-inline--display overlay window video)))

(defun romacs-media-inline--space (window surface width lone-cue)
  "Reserve WIDTH and the height of SURFACE in WINDOW until playback starts."
  (let* ((line (frame-char-height (window-frame window)))
         (height (plist-get (cdr surface) :height))
         ;; The caret extends to the row bottom.  Leave a third of a line
         ;; for the cue's descent.  Adjacent text already provides it.
         (ascent (if lone-cue (max 50 (- 100 (ceiling (* 100 line) (* 3 height)))) 100)))
    ;; Stretch height counts rows and truncates to pixels.
    `(space :width (,width) :ascent ,ascent :height ,(/ (+ 0.5 height) line))))

(defun romacs-media-inline--display (overlay window video &optional label)
  (let* ((caption (overlay-get overlay 'romacs-media-caption))
         (loading (overlay-get overlay 'romacs-media-loading-width))
         ;; Reserve a widescreen box until the decoder reports the aspect ratio.
         (surface (and (or video caption loading)
                       (apply #'romacs-media-inline--surface window (or video '(nil 16 9)))))
         (width (plist-get (cdr surface) :width))
         (cue (and loading (< 0 loading width) romacs-media-inline--cue))
         (display (cond (video surface)
                        (surface
                         (romacs-media-inline--space
                          window surface (if cue (- width loading) width)
                          (and cue (overlay-get overlay 'romacs-media-own-line))))
                        (t label))))
    (when (and loading (not (eq cue (overlay-get overlay 'before-string))))
      (overlay-put overlay 'before-string cue))
    (when caption
      (let ((padding (/ (- (window-body-width window t) width) 2)))
        (unless (equal padding (overlay-get overlay 'romacs-media-padding))
          (overlay-put overlay 'romacs-media-padding padding)
          (overlay-put overlay 'before-string
                       (concat caption (propertize "\n\n" 'face '(:inherit default :underline nil))
                               (propertize " " 'display `(space :align-to (,padding))))))))
    (unless (equal display (overlay-get overlay 'display))
      (overlay-put overlay 'display display))))

(defun romacs-media-inline--show (overlay surface status)
  (when-let* ((buffer (overlay-buffer overlay)))
    (let* ((width (or (alist-get 'width status) 0))
           (height (or (alist-get 'height status) 0))
           (video (and surface (> width 0) (list surface width height))))
      (with-current-buffer buffer
        (if video (romacs-media-bar-status status overlay) (romacs-media-bar-close)))
      (when (and (overlay-get overlay 'romacs-media-loading-width)
                 (or video
                     (and (> (or (alist-get 'time status) 0) 0)
                          (not (member (alist-get 'audio status) '(nil "no" "auto"))))))
        (overlay-put overlay 'romacs-media-loading-width nil)
        (overlay-put overlay 'before-string nil)
        (overlay-put overlay 'face nil))
      (unless (equal video (overlay-get overlay 'romacs-media-video))
        (overlay-put overlay 'follow-link (and video #'ignore))
        (overlay-put overlay 'keymap (and video romacs-media-bar-map))
        (overlay-put overlay 'romacs-media-video video))
      (romacs-media-inline--display
       overlay (or (get-buffer-window buffer t) (selected-window)) video
       (if (alist-get 'pause status) "[Paused]" "[Playing]")))))

(defun romacs-media-inline--start (beg end source &optional centered)
  (romacs-media-inline--stop)
  (let ((overlay (make-overlay beg end nil t))
        (owner (generate-new-buffer " *inline media*"))
        surface)
    (setq romacs-media-inline--overlay overlay)
    (overlay-put overlay 'romacs-media-owner owner)
    (overlay-put overlay 'romacs-media-source (current-buffer))
    (add-hook 'window-size-change-functions #'romacs-media-inline--resize nil t)
    (add-hook 'window-buffer-change-functions #'romacs-media-inline--resize nil t)
    (add-hook 'before-change-functions #'romacs-media-inline--check nil t)
    (overlay-put overlay 'modification-hooks '(romacs-media-inline--edited))
    (when (and (not centered) (derived-mode-p 'org-mode) (file-name-absolute-p source)
               (string-suffix-p ".mp4" source t))
      (overlay-put overlay 'romacs-media-own-line
                   (and (memq (char-before beg) '(nil ?\n))
                        (memq (char-after end) '(nil ?\n))))
      (overlay-put overlay 'romacs-media-loading-width
                   (string-pixel-width romacs-media-inline--cue (current-buffer)))
      (overlay-put overlay 'face '(:underline nil)))
    (when (and centered (string-suffix-p ".mp4" source t))
      (overlay-put overlay 'romacs-media-caption (buffer-substring beg end))
      (overlay-put overlay 'after-string "\n")
      (overlay-put overlay 'face '(:underline nil)))
    (romacs-media-inline--display overlay (or (get-buffer-window (current-buffer) t) (selected-window))
                                  nil "[Loading media]")
    (add-hook 'kill-buffer-hook #'romacs-media-inline--stop nil t)
    (add-hook 'change-major-mode-hook #'romacs-media-inline--stop nil t)
    (with-current-buffer owner
      (add-hook 'kill-buffer-hook (lambda () (romacs-media-inline--release overlay)) nil t)
      (romacs-media-client-open
       source (lambda (id) (setq surface id))
       (lambda (status) (romacs-media-inline--show overlay surface status))
       (lambda (reason)
         ;; Its kill hook releases the overlay, still in the text or not.
         (when (buffer-live-p owner)
           (kill-buffer owner)
           (message "Playback failed: %s" reason)))))))

(defun romacs-media-inline-local-links ()
  "Collect visible local Org media spans (BEGIN END PATH), last shown first.
Only read the displayed text.  A described link may retain just its label."
  (let ((pos (point-min)) links)
    (while (setq pos (text-property-not-all pos (point-max) 'htmlize-link nil))
      (let ((end (next-single-property-change pos 'htmlize-link nil (point-max)))
            (uri (plist-get (get-text-property pos 'htmlize-link) :uri)))
        (when (and (stringp uri) (string-prefix-p "media:" uri))
          (while (and (< pos end) (invisible-p pos))
            (setq pos (next-char-property-change pos end)))
          (when (and (< pos end) (romacs-media-inline--local-p (substring uri 6)))
            (push (list pos (next-single-char-property-change pos 'invisible nil end)
                        (substring uri 6)) links)))
        (setq pos end)))
    links))

(defun romacs-media-inline-cycle (links &optional centered)
  "Play the next readable local entry in LINKS, stopping after the last.
If CENTERED is non-nil, show MP4 video on its own centered line.
Each entry is (BEGIN END FILE) in the current buffer, in playback order."
  (unless (display-graphic-p) (user-error "Playback needs a graphical display"))
  (let* ((position (and romacs-media-inline--overlay (overlay-start romacs-media-inline--overlay)))
         (current (and position (assq position links)))
         (remaining (if current (cdr (memq current links)) links))
         (next (seq-some
                (lambda (entry)
                  (condition-case nil
                      (list (car entry) (cadr entry)
                            (romacs-media-inline--local-file (nth 2 entry)) centered)
                    ((user-error file-error) nil)))
                remaining)))
    (cond (next (apply #'romacs-media-inline--start next))
          (current (romacs-media-inline--stop))
          (t (user-error "No readable local media files in these links")))))

;;;###autoload
(defun romacs-media-inline (&optional stop)
  "Play a local file or HTTP(S) link at point in place.
Recognize Markdown chat links, Org links, SHR links and local media
paths.  Repeat on the same link to pause or resume.  With prefix
argument STOP, stop this buffer's playback from anywhere."
  (interactive "P")
  (cond
   (stop (romacs-media-inline--stop))
   ((not (display-graphic-p)) (user-error "Playback needs a graphical display"))
   ((and romacs-media-inline--overlay
         (memq romacs-media-inline--overlay (overlays-at (point))))
    (with-current-buffer (overlay-get romacs-media-inline--overlay 'romacs-media-owner)
      (romacs-media-toggle-pause)))
   (t
    (pcase-let ((`(,beg ,end ,target) (romacs-media-inline--link)))
      (romacs-media-inline--start beg end (romacs-media-inline--source target))))))

(provide 'romacs-media-inline)
;;; romacs-media-inline.el ends here
