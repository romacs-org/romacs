;;; romacs-video-cut.el --- Cut a video in a text file  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A .cut file is one Lisp list, read and never evaluated:
;;
;;   (:shots ((:file "browser.mp4" :from 12.5 :for 2)
;;            (:file "board.mp4" :for 1.5 :speed 1.2))
;;    :sounds ((:file "voice.wav")
;;             (:file "blade.wav" :at 2.5 :gain -6)))
;;
;; Shots follow each other.  Saving the file plays a small preview beside
;; it, from the shot at point.

;;; Code:

(require 'cl-lib)
(require 'romacs-video)
(require 'romacs-media)

(defconst romacs-video-cut--overlap 0.05
  "Seconds a shot runs under the next or past the end, so rounding to frames
leaves no gap.")

(defun romacs-video-cut--check (entry keys)
  "Return ENTRY, a plist with a :file and numbers under KEYS."
  (unless (and (plistp entry) (stringp (plist-get entry :file)))
    (user-error "Each shot and sound needs a :file: %S" entry))
  (cl-loop for (key value) on entry by #'cddr
           unless (or (eq key :file) (and (memq key keys) (numberp value)))
           do (user-error "Cannot use %S %S here, only numbers under %S: %S" key value keys entry))
  entry)

(defun romacs-video-cut--shots (shots)
  "SHOTS checked, each with the second it starts at as :at."
  (let ((at 0))
    (mapcar (lambda (shot)
              (romacs-video-cut--check shot '(:from :for :speed))
              (unless (and (> (or (plist-get shot :for) 0) 0) (> (or (plist-get shot :speed) 1) 0))
                (user-error "A shot needs a positive :for in seconds, and any :speed positive: %S" shot))
              (prog1 (append (list :at at) shot)
                (cl-incf at (plist-get shot :for))))
            shots)))

(defun romacs-video-cut--resolve (cut)
  "Return CUT checked, with each start time and absolute file names."
  (unless (and (plistp cut) (plist-get cut :shots))
    (user-error "A cut is a list with :shots and maybe :sounds"))
  (cl-flet ((locate (entry)
              (plist-put (copy-sequence entry) :file (romacs-video--source (plist-get entry :file)))))
    (list :shots (mapcar #'locate (romacs-video-cut--shots (plist-get cut :shots)))
          :sounds (mapcar (lambda (sound)
                            (locate (romacs-video-cut--check sound '(:from :for :at :gain))))
                          (plist-get cut :sounds)))))

(defun romacs-video-cut--length (shots)
  (let ((shot (car (last shots))))
    (+ (plist-get shot :at) (plist-get shot :for))))

(defun romacs-video-cut--place (entry item track seconds)
  "The step that puts ENTRY's ITEM on TRACK, using SECONDS of it, or all if nil.
TRACK is a plist that names it for FilmCraft."
  (list :id "timeline.place"
        :params (append track
                        (list :item item :seconds (or (plist-get entry :at) 0)
                              :sourceIn (list :seconds (or (plist-get entry :from) 0)))
                        (when seconds (list :duration (list :seconds seconds))))))

(defun romacs-video-cut--shot-steps (shot item)
  (let* ((speed (or (plist-get shot :speed) 1))
         (length (+ (plist-get shot :for) romacs-video-cut--overlap))
         (place (romacs-video-cut--place shot item '(:track "V1") (* speed length))))
    (nconc (plist-get place :params) (list :audio :false :matchSequence t))
    ;; FilmCraft selects what it places, and these steps change the selection.
    (cl-list* place '(:id "clip.fitToFrame")
              (unless (= speed 1)
                (list (list :id "clip.speedDuration" :params (list :speed (* 100 speed))))))))

(defun romacs-video-cut--sound-steps (sound item track)
  (let ((place (romacs-video-cut--place sound item track (plist-get sound :for)))
        (gain (plist-get sound :gain)))
    (nconc (plist-get place :params) (list :video :false))
    (cons place (when gain (list (list :id "clip.audioGain" :params (list :mode "set" :db gain)))))))

(defun romacs-video-cut--steps (cut items)
  "The FilmCraft steps for resolved CUT.  ITEMS maps each file to its media ID.
Each sound has a track of its own, so sounds can overlap."
  (let ((shots (plist-get cut :shots))
        (sounds (plist-get cut :sounds)))
    (cl-flet ((item (entry) (cdr (assoc (plist-get entry :file) items))))
      (append
       '((:id "file.newSequence" :params (:name "Cut")))
       (cl-loop for shot in shots
                append (romacs-video-cut--shot-steps shot (item shot)))
       (cl-loop for sound in sounds for n from 1
                append (romacs-video-cut--sound-steps
                        sound (item sound)
                        ;; A new sequence has three sound tracks.
                        (if (<= n 3) (list :track (format "A%d" n)) (list :audioTrack "new"))))))))

(defun romacs-video-cut--export (job project from to scale done)
  (let ((file (romacs-video--temporary job)))
    (romacs-video--run
     job (list "--project" project "export" file "--start" (format "%s" from)
               "--end" (format "%s" to) "--scale" (format "%s" scale))
     (lambda (_)
       (romacs-video--publish job file)
       (when (and done (eq (plist-get job :status) 'done))
         (funcall done (plist-get job :result)))))))

;;;###autoload
(defun romacs-video-cut-render (cut output &optional from scale done)
  "Render CUT to a new MP4 OUTPUT, returning a job as in `romacs-video-create'.
CUT is (:shots SHOTS :sounds SOUNDS).  A shot has a :file, its length :for,
and maybe where to start in the file, :from, and a :speed such as 1.5.
A sound has a :file and maybe :from, :for, the second it starts :at and
a :gain in dB.  Times are seconds.  Start at second FROM of the cut, at
SCALE of the full size.  Call DONE with OUTPUT once it is there."
  (let* ((cut (romacs-video-cut--resolve cut))
         (shots (plist-get cut :shots))
         (files (delete-dups (mapcar (lambda (entry) (plist-get entry :file))
                                     (append shots (plist-get cut :sounds)))))
         (job (romacs-video--job (romacs-video--output output ".mp4")))
         (media (romacs-video--temporary job ".fcproj"))
         (project (romacs-video--temporary job ".fcproj")))
    (romacs-video--run
     job (append (list "--save-as" media "import") files)
     (lambda (data)
       (let* ((reply (json-parse-string data :object-type 'plist))
              (items (cl-mapcar #'cons files (romacs-video--imported reply (length files)))))
         (romacs-video--run
          job (list "--project" media "--save-as" project "run" "-")
          (lambda (data)
            (romacs-video--check-steps data)
            (romacs-video-cut--export job project (or from 0) (romacs-video-cut--length shots)
                                      (or scale 1) done))
          (romacs-video--script (romacs-video-cut--steps cut items))))))))

;;;; Editing

(defvar-local romacs-video-cut--job nil "The preview being rendered.")
(defvar-local romacs-video-cut--player nil "The buffer playing the last preview.")

(defun romacs-video-cut--read ()
  (save-excursion
    (goto-char (point-min))
    (condition-case err (read (current-buffer))
      (error (user-error "Cannot read this cut: %s" (error-message-string err))))))

(defun romacs-video-cut--entry-at-point ()
  "The key and index of the shot or sound at point, as (:shots . 2), or nil."
  (save-excursion
    ;; Beside a shot rather than in it, as after typing one, means the shot
    ;; on this line.
    (when (< (car (syntax-ppss)) 3)
      (forward-line 0)
      (search-forward "(:file" (line-end-position) t))
    (pcase (nth 9 (syntax-ppss))
      (`(,_ ,group ,entry . ,_)
       (goto-char group)
       (cons (save-excursion (backward-sexp) (read (current-buffer)))
             (progn (down-list)
                    (cl-loop while (progn (forward-comment (buffer-size)) (< (point) entry))
                             do (forward-sexp) count t)))))))

(defun romacs-video-cut--start (cut place)
  "The second of CUT at which the shot or sound at PLACE starts."
  (pcase place
    (`(:shots . ,n) (plist-get (nth n (romacs-video-cut--shots (plist-get cut :shots))) :at))
    (`(:sounds . ,n) (or (plist-get (nth n (plist-get cut :sounds)) :at) 0))
    (_ 0)))

(defun romacs-video-cut--show (file)
  "Play FILE beside this buffer in place of the last preview."
  (let* ((old romacs-video-cut--player)
         (window (and (buffer-live-p old) (get-buffer-window old)))
         (new (romacs-media--player file nil)))
    (with-current-buffer new
      (add-hook 'kill-buffer-hook (lambda () (delete-file file)) nil t))
    (setq romacs-video-cut--player new)
    (if window (set-window-buffer window new)
      (display-buffer new '(nil (inhibit-same-window . t))))
    (when (buffer-live-p old) (kill-buffer old))))

(defun romacs-video-cut-preview ()
  "Render a small copy from the shot at point on, and play it beside this buffer."
  (interactive nil romacs-video-cut-mode)
  (let* ((cut (romacs-video-cut--read))
         (from (romacs-video-cut--start cut (romacs-video-cut--entry-at-point)))
         (buffer (current-buffer)))
    (romacs-video-cancel romacs-video-cut--job)
    (setq romacs-video-cut--job
          (romacs-video-cut-render
           cut (concat (make-temp-name (expand-file-name "romacs-cut-" temporary-file-directory)) ".mp4")
           from 0.25
           (lambda (file)
             (if (buffer-live-p buffer)
                 (with-current-buffer buffer (romacs-video-cut--show file))
               (delete-file file)))))
    (message "Rendering a preview from %.2f s…" from)))

(defun romacs-video-cut-export (output)
  "Render this cut at full size to a new MP4 OUTPUT."
  (interactive (list (read-file-name "New MP4: " nil nil nil
                                     (concat (file-name-base (buffer-name)) ".mp4")))
               romacs-video-cut-mode)
  (prog1 (romacs-video-cut-render (romacs-video-cut--read) output)
    (message "Rendering %s…" output)))

(defvar-keymap romacs-video-cut-mode-map
  :doc "Keys that render the cut in this buffer."
  "C-c C-c" #'romacs-video-cut-preview
  "C-c C-e" #'romacs-video-cut-export
  ;; A cut is data.  Evaluating it can only mean showing it.
  "<remap> <eval-last-sexp>" #'romacs-video-cut-preview)

(defun romacs-video-cut--saved ()
  "Preview the saved cut.  The file is written, so only tell what is wrong."
  (condition-case err (romacs-video-cut-preview)
    (error (message "No preview: %s" (error-message-string err)))))

;;;###autoload
(define-derived-mode romacs-video-cut-mode lisp-data-mode "Cut"
  "Cut a video.  Saving plays a small preview from the shot at point.
`romacs-video-cut-render' says what a shot and a sound can have.

\\{romacs-video-cut-mode-map}"
  (setq header-line-format
        '(:eval (romacs-key-hints '((romacs-video-cut-preview . "Preview from this shot")
                                    (romacs-video-cut-export . "Export full size")))))
  (add-hook 'after-save-hook #'romacs-video-cut--saved nil t))

;;;###autoload
(add-to-list 'auto-mode-alist '("\\.cut\\'" . romacs-video-cut-mode))

(provide 'romacs-video-cut)
;;; romacs-video-cut.el ends here
