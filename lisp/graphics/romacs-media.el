;;; romacs-media.el --- Play audio and video in a buffer  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Local file visits start playback when a window first shows the buffer.

;;; Code:

(require 'romacs-menu-registry)
(require 'romacs-key-hint)
(require 'romacs-surface)
(defvar romacs-pane-header)
(defvar bookmark-make-record-function)
(defvar romacs-mode-menu-key)
(declare-function romacs-media-client-open "romacs-media-client" (source on-ready on-status on-error))
(declare-function romacs-media-client-close "romacs-media-client" ())
(declare-function romacs-media-client-command "romacs-media-client" (&rest strings))

(require 'romacs-media-bar)

(defface romacs-media-state
  '((t :inherit mode-line-emphasis))
  "Playback state in a media buffer."
  :group 'romacs-media)

(defvar-local romacs-media--source nil)
(defvar-local romacs-media--surface nil)
(defvar-local romacs-media--playback nil)
(defvar-local romacs-media--playlist nil)
(defvar-local romacs-media--index 0)
(defvar-local romacs-media--first 0 "The index in the playlist of the first item the player was given.")
(defvar-local romacs-media--time 0 "Seconds into what plays, as the player told last.")
(defvar-local romacs-media--duration nil "The seconds what plays has, or nil while the player told nothing of it.")
(defvar-local romacs-media--wanted nil
  "Where in what plays the player is to go, (SECONDS . ASKED), or nil.
ASKED is when it was asked to, or nil while it is still to be.")

(defvar romacs-media-report-functions nil
  "Functions told, in the player's buffer, whenever it says where it is: that
TIME, of DURATION, and HOW: `first' of what it began to play, `paused' or nil.
A bookmark made here is of that.  They are told nil thrice once it fails, before
a bookmark can no longer be made.")

(defun romacs-media--track (id)
  (unless (equal id "no") id))

(defun romacs-media--summary (status)
  (concat " " (propertize (if (alist-get 'pause status) "Paused" "Playing")
                          'face 'romacs-media-state)
          "  " (romacs-media--clock (alist-get 'time status))
          " / " (romacs-media--clock (alist-get 'duration status))
          (when-let* ((volume (alist-get 'volume status))) (format "   %.0f%%" volume))
          (when-let* ((speed (alist-get 'speed status))) (format "   %.2fx" speed))
          (when-let* ((audio (romacs-media--track (alist-get 'audio status)))) (concat "   Audio " audio))
          (when-let* ((sub (romacs-media--track (alist-get 'subtitle status)))) (concat "   Sub " sub))))

(defun romacs-media--show (text)
  (let ((inhibit-read-only t))
    (with-silent-modifications
      (erase-buffer)
      (insert text)
      (goto-char (point-min)))))

(defun romacs-media--fit (window)
  (when romacs-media--surface
    (let ((spec `(surface :id ,romacs-media--surface :fit contain
                          :width ,(max 1 (window-body-width window t))
                          :height ,(max 1 (window-body-height window t)))))
      (unless (equal spec (get-text-property (point-min) 'display))
        (romacs-media--show (propertize " " 'display spec))))))

(defun romacs-media--resize (window)
  (when (window-live-p window)
    (with-current-buffer (window-buffer window)
      (when (get-text-property (point-min) 'display)
        (romacs-media--fit window)))))

(defun romacs-media--ready (id)
  (setq romacs-media--surface id))

(defun romacs-media--status (status)
  (when-let* ((index (and (alist-get 'index status) (+ romacs-media--first (alist-get 'index status))))
              ((and romacs-media--playlist (/= index romacs-media--index)
                    (<= 0 index) (< index (length romacs-media--playlist)))))
    (romacs-media--track-at index)
    (romacs-media-bar-close)
    (romacs-media--show "Opening…"))
  ;; What played before that plays no more.
  (when (alist-get 'track-error status) (run-hook-with-args 'romacs-media-report-functions nil nil nil))
  (romacs-media--timed (alist-get 'time status) (alist-get 'duration status) (alist-get 'pause status))
  (let ((summary (romacs-media--summary status)))
    (unless (equal summary romacs-media--playback)
      (setq romacs-media--playback summary)
      (force-mode-line-update)))
  (cond
   ((and romacs-media--surface (> (or (alist-get 'width status) 0) 0))
    (romacs-media-bar-status status)
    (unless (get-text-property (point-min) 'display)
      (romacs-media--fit (or (get-buffer-window (current-buffer) t) (selected-window)))))
   (t
    (let* ((failure (alist-get 'track-error status))
           (audio (and (not failure) (romacs-media--track (alist-get 'audio status))))
           (text (cond
                  (failure (format "Cannot play track: %s" failure))
                  (audio (file-name-nondirectory romacs-media--source))
                  ((get-text-property (point-min) 'display) "Opening…"))))
      (if audio (romacs-media-bar-status status) (romacs-media-bar-close))
      (when (and text (not (equal text (buffer-string))))
        (romacs-media--show text))))))

(defun romacs-media--timed (time duration &optional paused)
  "Note that the player says it is at TIME of DURATION, or PAUSED there.
That is no place in what plays while it is still on its way to another."
  (when (and time duration)
    (pcase (romacs-media--seek-step romacs-media--wanted time duration
                                    (and (cdr romacs-media--wanted) (float-time)))
      ('seek (romacs-media--seek (car romacs-media--wanted)))
      ('publish
       (setq romacs-media--wanted nil)
       (let ((how (cond ((romacs-media--begins-p time) 'first) (paused 'paused))))
         (setq romacs-media--time time romacs-media--duration duration)
         (run-hook-with-args 'romacs-media-report-functions time duration how))))))

(defun romacs-media--ended-p ()
  "Whether what plays has all but ended, as the player told last."
  (and romacs-media--duration (> romacs-media--time (* 0.98 romacs-media--duration))))

(defun romacs-media--begins-p (time)
  "Whether what the player tells first of what plays is that it is at TIME.
From its end back in its first tenth, that plays again."
  (or (null romacs-media--duration) (and (romacs-media--ended-p) (< time (* 0.1 romacs-media--duration)))))

(defun romacs-media--seek-step (wanted time duration now)
  "What to do when the player says it is at TIME of DURATION.
WANTED is as `romacs-media--wanted', where it is to go.
`seek' asks it to go there, `wait' lets it get there, and `publish' takes TIME
for its place: it is there, or at the end if that is beyond.
If it isn't after five seconds, it stays where it is: not all can be sent.
NOW is needed only once it was asked."
  (pcase wanted
    ('nil 'publish)
    (`(,_) 'seek)
    (`(,seconds . ,asked)
     (if (or (< (abs (- time (min seconds duration))) 5) (> (- now asked) 5)) 'publish 'wait))))

(defun romacs-media--seek (seconds)
  "Ask the player to go to SECONDS, and wait for it to say that it is there."
  (setq romacs-media--wanted (cons seconds (float-time)))
  (romacs-media-client-command "seek" (number-to-string seconds) "absolute"))

(defun romacs-media--go (seconds how)
  "Have the player go to SECONDS, or as many on if HOW is \"relative\", not \"absolute\".
While it is on its way to another place, or still to be, that is from there."
  (pcase romacs-media--wanted
    ('nil (romacs-media-client-command "seek" (number-to-string seconds) how))
    (`(,there . ,asked)
     (let ((to (if (equal how "relative") (max 0 (+ there seconds)) seconds)))
       (if asked (romacs-media--seek to) (setq romacs-media--wanted (list to)))))))

(defun romacs-media--failed (reason)
  (run-hook-with-args 'romacs-media-report-functions nil nil nil)
  (romacs-media-bar-close)
  (setq romacs-media--surface nil romacs-media--playback nil)
  ;; It has no place to save over the last good one.
  (setq-local bookmark-make-record-function (lambda () (user-error "%s" (substring-no-properties reason))))
  (force-mode-line-update)
  (romacs-media--show (propertize reason 'face 'error)))

(defun romacs-media--open (&rest _)
  (romacs-media-bar-close)
  (romacs-media-client-close)
  (setq romacs-media--surface nil romacs-media--playback nil romacs-media--duration nil)
  (setq-local bookmark-make-record-function #'romacs-media-bookmark-record)
  (when buffer-file-name
    (setq romacs-media--source buffer-file-name)
    (set-visited-file-modtime))
  (romacs-media--show "Opening…")
  (if-let* ((window (get-buffer-window (current-buffer) t)))
      (romacs-media--start window)
    (add-hook 'window-buffer-change-functions #'romacs-media--start nil t)))

(defun romacs-media--start (_window)
  (remove-hook 'window-buffer-change-functions #'romacs-media--start t)
  (condition-case err
      (if (not (display-graphic-p))
          (romacs-media--failed "Playback needs a graphical display")
        (romacs-media-client-open (if romacs-media--playlist (substring romacs-media--playlist romacs-media--first) romacs-media--source)
                                  #'romacs-media--ready
                                  #'romacs-media--status #'romacs-media--failed))
    (error (romacs-media--failed (error-message-string err)))))

(defun romacs-media--track-at (index)
  (setq romacs-media--index index romacs-media--time 0 romacs-media--duration nil romacs-media--wanted nil
        romacs-media--source (aref romacs-media--playlist index))
  (rename-buffer (format "*Media %d/%d · %s*" (1+ index) (length romacs-media--playlist)
                         (file-name-nondirectory romacs-media--source)) t))

(defun romacs-media-next ()
  "Play the next item in this playlist."
  (interactive nil romacs-media-mode)
  (unless (< (1+ romacs-media--index) (length romacs-media--playlist))
    (user-error "No next playlist item"))
  (romacs-media-client-command "playlist-next"))

(defun romacs-media-previous ()
  "Play the previous item in this playlist."
  (interactive nil romacs-media-mode)
  (when (zerop romacs-media--index) (user-error "No previous playlist item"))
  (if (> romacs-media--index romacs-media--first) (romacs-media-client-command "playlist-prev")
    ;; The player was given none before this one.
    (romacs-media--play-from (1- romacs-media--index))))

(defun romacs-media--play-from (index)
  "Play the playlist anew from its item INDEX."
  (setq romacs-media--first index)
  (romacs-media--track-at index)
  (romacs-media--open))

(defun romacs-media-toggle-pause ()
  "Pause or resume playback."
  (interactive nil romacs-media-mode)
  (romacs-media-client-command "cycle" "pause"))

(defun romacs-media-seek-forward (&optional count)
  "Seek forward COUNT five-second steps, default one."
  (interactive "p" romacs-media-mode)
  (romacs-media-bar-reveal)
  (romacs-media--go (* 5 (or count 1)) "relative"))

(defun romacs-media-seek-backward (&optional count)
  "Seek backward COUNT five-second steps, default one."
  (interactive "p" romacs-media-mode)
  (romacs-media-seek-forward (- (or count 1))))

(defun romacs-media-goto-time (seconds)
  "Jump to SECONDS from the start of playback."
  (interactive (list (read-number "Go to time (seconds): ")) romacs-media-mode)
  (when (< seconds 0) (user-error "Time must be nonnegative"))
  (romacs-media-bar-reveal)
  (romacs-media--go seconds "absolute"))

(defun romacs-media-volume-up (&optional count)
  "Raise playback volume by COUNT five-point steps, default one."
  (interactive "p" romacs-media-mode)
  (romacs-media-bar-reveal)
  (romacs-media-client-command "add" "volume" (number-to-string (* 5 (or count 1)))))

(defun romacs-media-volume-down (&optional count)
  "Lower playback volume by COUNT five-point steps, default one."
  (interactive "p" romacs-media-mode)
  (romacs-media-volume-up (- (or count 1))))

(defun romacs-media-faster (&optional count)
  "Increase speed by COUNT ten-percent steps, default one."
  (interactive "p" romacs-media-mode)
  (romacs-media-bar-reveal)
  (romacs-media-client-command "multiply" "speed" (number-to-string (expt 1.1 (or count 1)))))

(defun romacs-media-slower (&optional count)
  "Undo COUNT increases in speed, default one."
  (interactive "p" romacs-media-mode)
  (romacs-media-faster (- (or count 1))))

(defun romacs-media-cycle-subtitles ()
  "Cycle subtitle tracks."
  (interactive nil romacs-media-mode)
  (romacs-media-client-command "cycle" "sub"))

(defun romacs-media-cycle-audio ()
  "Cycle audio tracks."
  (interactive nil romacs-media-mode)
  (romacs-media-client-command "cycle" "audio"))

(defun romacs-media-toggle-bar ()
  "Show or hide the current timeline until the next playback interaction."
  (interactive nil romacs-media-mode)
  (if-let* ((bar romacs-media-bar--current))
      (if (romacs-media-bar--placement bar)
          (progn
            (when (eq romacs-media-bar-visibility 'always)
              (setq-local romacs-media-bar-visibility 'auto))
            (setf (romacs-media-bar--until bar) 0)
            (romacs-media-bar--hide bar))
        (when (eq romacs-media-bar-visibility 'hidden)
          (setq-local romacs-media-bar-visibility 'auto))
        (romacs-media-bar-reveal))
    (message "%s" romacs-media--playback)))

(defun romacs-media-cycle-bar ()
  "Cycle the current timeline through always, hidden and automatic."
  (interactive nil romacs-media-mode)
  (setq-local romacs-media-bar-visibility
              (pcase romacs-media-bar-visibility ('auto 'always) ('always 'hidden) (_ 'auto)))
  (romacs-media-bar-reveal)
  (message "Timeline %s" romacs-media-bar-visibility))

(defun romacs-media-quit ()
  "Stop playback and kill the media buffer."
  (interactive nil romacs-media-mode)
  (let ((player (current-buffer)))
    (romacs-surface-view--unwind)
    (if (eq player (window-buffer)) (quit-window t) (kill-buffer player))))

(defvar-keymap romacs-media-mode-map
  :doc "Playback controls for `romacs-media-mode'."
  :parent romacs-surface-view-mode-map
  "<down-mouse-1>" #'romacs-media-bar-press
  "<mouse-1>" #'romacs-media-bar-seek
  "<drag-mouse-1>" #'romacs-media-bar-seek
  "i" #'romacs-media-toggle-bar
  "I" #'romacs-media-cycle-bar
  "n" #'romacs-media-next
  "p" #'romacs-media-previous
  "SPC" #'romacs-media-toggle-pause
  "<right>" #'romacs-media-seek-forward
  "<left>" #'romacs-media-seek-backward
  "<up>" #'romacs-media-volume-up
  "<down>" #'romacs-media-volume-down
  "M-g g" #'romacs-media-goto-time
  "C-f" #'romacs-media-seek-forward
  "C-b" #'romacs-media-seek-backward
  "C-p" #'romacs-media-volume-up
  "C-n" #'romacs-media-volume-down
  "[" #'romacs-media-slower
  "]" #'romacs-media-faster
  "s" #'romacs-media-cycle-subtitles
  "a" #'romacs-media-cycle-audio
  "g" #'revert-buffer
  "q" #'romacs-media-quit)

(romacs-mode-menu-annotate-default romacs-media-mode-map
  :description (lambda () (concat "Media " romacs-media--playback))
  :exit-key "C-g"
  :group "Playback"
  romacs-media-toggle-pause "Pause or resume"
  romacs-media-seek-backward "Back 5 seconds"
  romacs-media-seek-forward "Forward 5 seconds"
  romacs-media-goto-time "Go to time"
  :group "Volume and speed"
  romacs-media-volume-up "Louder"
  romacs-media-volume-down "Quieter"
  romacs-media-slower "Slower"
  romacs-media-faster "Faster"
  :group "Tracks"
  romacs-media-cycle-audio "Cycle audio"
  romacs-media-cycle-subtitles "Cycle subtitles"
  :group "Player"
  romacs-media-next "Next item"
  romacs-media-previous "Previous item"
  romacs-media-toggle-bar "Toggle timeline"
  romacs-media-cycle-bar "Timeline visibility"
  romacs-surface-view-toggle-fullscreen "Toggle fullscreen"
  revert-buffer "Reload"
  romacs-media-quit "Quit")

(defun romacs-media--release-guard ()
  ;; A normal revisit after a literal one reads bytes into the same buffer.
  (unless (eq major-mode 'romacs-media-mode)
    (remove-hook 'find-file-hook #'romacs-media--release-guard t)
    (remove-hook 'write-file-functions #'romacs-media--refuse-save t)))

(put 'romacs-media--release-guard 'permanent-local-hook t)

(defun romacs-media--refuse-save ()
  (if find-file-literally
      (progn (romacs-media--release-guard) nil)
    (user-error "Cannot save playback controls over a media file")))

(defun romacs-media--leave ()
  (when (eq revert-buffer-function #'romacs-media--open)
    (kill-local-variable 'revert-buffer-function)))

(defun romacs-media--guard ()
  (setq buffer-read-only t)
  (auto-save-mode -1)
  (setq-local revert-buffer-function #'romacs-media--open)
  (add-hook 'find-file-hook #'romacs-media--release-guard nil t)
  (add-hook 'write-file-functions #'romacs-media--refuse-save nil t)
  (add-hook 'write-contents-functions #'romacs-media--refuse-save nil t))

(defun romacs-media--menu-hint ()
  (let* ((keys (bound-and-true-p romacs-mode-menu-key))
         (key (seq-find (lambda (k)
                          (and (key-valid-p k)
                               (eq (key-binding (key-parse k)) 'romacs-mode-menu)))
                        (if (stringp keys) (list keys) keys))))
    (if key (propertize key 'face 'help-key-binding)
      (romacs-key-hint "\\[romacs-mode-menu]"))))

(define-derived-mode romacs-media-mode romacs-surface-view-mode "Media"
  "Play audio and video.

\\{romacs-media-mode-map}"
  :interactive nil
  (buffer-disable-undo)
  (romacs-media--guard)
  (setq-local romacs-pane-header 'replace
              bookmark-make-record-function #'romacs-media-bookmark-record
              header-line-format
              '(:eval (romacs-key-hints-after
                       (concat (romacs-media--menu-hint) " Menu  ")
                       '((romacs-media-toggle-pause . "Play/pause")
                         (romacs-surface-view-toggle-fullscreen . "Fullscreen")
                         (romacs-media-toggle-bar . "Timeline")
                         (romacs-media-quit . "Quit"))))
              mode-line-format '("" romacs-media--playback "   " mode-line-buffer-identification))
  (add-hook 'change-major-mode-hook #'romacs-media--leave nil t)
  (add-hook 'after-set-visited-file-name-hook #'romacs-media--guard nil t)
  (add-hook 'window-size-change-functions #'romacs-media--resize nil t)
  (add-hook 'window-buffer-change-functions #'romacs-media--resize nil t))

(put 'romacs-media-mode 'mode-class 'special)

;; Startup defines this whole: every file visited asks it, and only a media
;; file is to load the rest.
;;;###autoload
(progn
  (defun romacs-media-visit (file)
    "Return a new player buffer for local media FILE, or nil to visit normally."
    (when (and (member (downcase (or (file-name-extension file) "")) romacs-media-extensions)
               (not (file-remote-p file)) (file-regular-p file) (file-readable-p file))
      (romacs-media--player (expand-file-name file) t))))

;;;###autoload
(defun romacs-media--player (source visit &optional playlist first)
  "A new player of SOURCE, its buffer; with VISIT one that visits the file.
PLAYLIST, a list of files, plays from the one at FIRST, or 0."
  (require 'romacs-media-client)
  (with-current-buffer (if visit (create-file-buffer source) (generate-new-buffer "*Media*"))
    (when visit
      (setq buffer-file-name source
            buffer-file-truename (abbreviate-file-name (file-truename source))
            default-directory (file-name-directory source)))
    (romacs-media-mode)
    (if playlist
        (progn
          (setq romacs-media--playlist (vconcat playlist) romacs-media--first (or first 0))
          (romacs-media--track-at romacs-media--first))
      (setq romacs-media--source source))
    (romacs-media--open)
    (when visit (run-hooks 'find-file-hook))
    (current-buffer)))

;;;; Bookmarks

;;;###autoload
(defun romacs-media-bookmark-record ()
  "A bookmark of what plays and how far it is.
What has all but ended begins again.  Until the player said where it is there
is no `duration', and the time is where it is to begin.  In a playlist `part' is the index of
what plays and `parts-count' how many there are."
  (let ((ended (romacs-media--ended-p)))
    `(,(file-name-nondirectory romacs-media--source)
      (,(if (string-match-p "\\`https?://" romacs-media--source) 'location 'filename) . ,romacs-media--source)
      (time . ,(cond (ended 0) (romacs-media--duration romacs-media--time) (t (or (car romacs-media--wanted) 0))))
      ,@(and romacs-media--duration `((duration . ,romacs-media--duration)))
      ,@(and romacs-media--playlist `((part . ,romacs-media--index) (parts-count . ,(length romacs-media--playlist))))
      ;; Made anew, as all of a bookmark is: more is added to its end.
      ,(cons 'handler #'romacs-media-bookmark-jump))))

;;;###autoload
(defun romacs-media-bookmark-jump (bookmark)
  "Play what BOOKMARK names from its time.
Its `parts', files, are what it is one of: all of them are the playlist."
  (let-alist (cdr bookmark)
    (let* ((source (or .filename .location)) (time (or .time 0)) (part (seq-position .parts source))
           (old (current-buffer)) (here (romacs-media--showing source .parts)))
      (set-buffer (or here (romacs-media--player source (not (or .parts .location)) .parts part)))
      (cond ((null here))
            ;; One without a picture failed, or is still to open.
            ((and part (not (and romacs-media--surface (= part romacs-media--index)))) (romacs-media--play-from part))
            ;; One that is being visited opens by itself.
            ((not (or romacs-media--surface (eq here old))) (romacs-media--open)))
      (if (and here romacs-media--surface romacs-media--duration) (romacs-media--seek time)
        (setq romacs-media--wanted (and (or here (> time 0)) (list time)))))))

(defun romacs-media--showing (source parts)
  "The media buffer of SOURCE, or of the playlist PARTS if any, or nil."
  (seq-find (lambda (buffer)
              (with-current-buffer buffer
                (and (derived-mode-p 'romacs-media-mode)
                     (if parts (equal romacs-media--playlist (vconcat parts))
                       (and (not romacs-media--playlist) (equal source (or buffer-file-name romacs-media--source)))))))
            (cons (current-buffer) (buffer-list))))

(defun romacs-media-play-files (files)
  "Play readable local media in FILES in order, returning the player buffer.
Return nil if there are no playable files."
  (let ((tracks (seq-filter (lambda (file)
                              (and (romacs-media-preview-file-p file)
                                   (file-regular-p file) (file-readable-p file)))
                            (mapcar #'expand-file-name files))))
    (when tracks
      (pop-to-buffer (romacs-media--player (car tracks) nil tracks)))))

;;;###autoload
(defun romacs-media-play (source)
  "Play SOURCE, a local file or HTTP(S) URL, in a media buffer.
With a prefix argument, prompt for a URL instead of a file."
  (interactive (list (if current-prefix-arg (read-string "Media URL: ")
                       (read-file-name "Play media: " nil nil t))))
  (unless (string-match-p "\\`https?://" source)
    (setq source (expand-file-name source))
    (unless (and (not (file-remote-p source)) (file-regular-p source) (file-readable-p source))
      (user-error "Choose a readable local file or HTTP(S) URL")))
  (pop-to-buffer (romacs-media--player source nil)))

;;;###autoload
(add-hook 'find-file-viewer-functions #'romacs-media-visit)

(provide 'romacs-media)
;;; romacs-media.el ends here
