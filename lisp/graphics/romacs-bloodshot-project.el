;;; romacs-bloodshot-project.el --- Assemble and export Bloodshot projects  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Bloodshot owns the timeline, source bounds and relative media paths.
;; Each edit creates a new revision.  Pass the job to `romacs-video-cancel'
;; to stop work before publication.

;;; Code:

(require 'romacs-bloodshot)
(require 'pp)
(require 'seq)
(declare-function dired-get-marked-files "dired")

(defun romacs-bloodshot-project--init (probe files)
  (let* ((source (seq-first (plist-get probe :sources)))
         (size (plist-get source :display_size))
         (rate (plist-get source :rate)))
    (unless (and (eq (plist-get source :video) t)
                 (not (eq (plist-get source :still) t))
                 (length= size 2) (stringp rate))
      (user-error "Choose a video with a known size and rate as the first clip"))
    (append '("init") files
            (list "--size" (format "%dx%d" (aref size 0) (aref size 1))
                  "--rate" rate))))

(defun romacs-bloodshot-project--ops (ops)
  (unless (and (consp ops) (proper-list-p ops)
               (seq-every-p (lambda (op) (and (plistp op) (stringp (plist-get op :op)))) ops))
    (user-error "Supply a list of edit plists, each with a string :op"))
  (with-temp-buffer
    (json-insert (vconcat ops) :false-object :false)
    (buffer-string)))

(defun romacs-bloodshot-project--check-range (reply from to)
  (let ((range (plist-get reply :range)))
    (unless (and (length= range 2) (equal (aref range 0) from)
                 (or (null to) (equal (aref range 1) to))
                 (> (aref range 1) from)
                 (equal (plist-get reply :frames) (- (aref range 1) from)))
      (error "Unexpected Bloodshot frame range %S for [%s, %s)" range from (or to "end")))))

(defun romacs-bloodshot-project--write (job args &optional input from to)
  ;; For JSON, stage beside the destination so Bloodshot rebases media
  ;; to the directory where the new project will actually be read.
  (let ((file (romacs-bloodshot--stage job)))
    (romacs-video--run
     job (append '("project") args (list "-o" file))
     (lambda (data)
       (let ((reply (romacs-bloodshot--json data)))
         (when from
           (romacs-bloodshot-project--check-range reply from to)
           (when (plist-member job :rate)
             (setf (plist-get job :rate) (plist-get reply :rate))))
         (romacs-video--publish job file)))
     input)))

;;;###autoload
(defun romacs-bloodshot-create (project clips &optional done)
  "Assemble ordered local CLIPS in a new Bloodshot JSON PROJECT.
In Dired use marked files in listing order, otherwise choose one clip.
The first clip sets the display size and frame rate.
Return a job with :status running, then done with :result the saved
path or failed with :error.  DONE, if given, receives the job on
success or failure.  Cancel with `romacs-video-cancel'."
  (interactive
   (list (read-file-name "New Bloodshot project: " nil nil nil "cut.json")
         (if (derived-mode-p 'dired-mode) (dired-get-marked-files)
           (list (read-file-name "Video clip: " nil nil t)))))
  (unless (and (consp clips) (proper-list-p clips))
    (user-error "Supply a nonempty list of video clips"))
  (let* ((files (mapcar #'romacs-video--source clips))
         (job (romacs-video--job (romacs-video--output project ".json")
                                 (romacs-bloodshot--program) done)))
    (romacs-video--run
     job (list "project" "probe" (car files))
     (lambda (data)
       (romacs-bloodshot-project--write
        job (romacs-bloodshot-project--init (romacs-bloodshot--json data) files))))))

(put 'romacs-bloodshot-create 'romacs-lint-cost '(process . "starts Bloodshot asynchronously"))

(defun romacs-bloodshot-project--read ()
  (read-file-name "Bloodshot project: " nil nil t))

(defun romacs-bloodshot-project--show (job)
  (when (eq (plist-get job :status) 'done)
    (pp-display-expression (plist-get job :result) "*Bloodshot project*")))

;;;###autoload
(defun romacs-bloodshot-inspect (project &optional done)
  "Inspect PROJECT and display the timeline and sources interactively.
Return a job as in `romacs-bloodshot-create', calling DONE with it.
The :result plist includes :frames, :rate, :size, :project and :sources."
  (interactive (list (romacs-bloodshot-project--read) #'romacs-bloodshot-project--show))
  (let ((source (romacs-video--source project))
        (job (romacs-video--job nil (romacs-bloodshot--program) done)))
    (romacs-video--run job (list "project" "inspect" source)
                       (lambda (data)
                         (romacs-video--finish job (romacs-bloodshot--json data))))))

(put 'romacs-bloodshot-inspect 'romacs-lint-cost '(process . "starts Bloodshot asynchronously"))

;;;###autoload
(defun romacs-bloodshot-edit (project output ops &optional done)
  "Apply OPS to PROJECT, saving a new Bloodshot JSON file at OUTPUT.
Enter a list of plists, for example to keep frames 12 through 35:
  ((:op \"trim\" :id \"clip1\" :start 12 :end 36 :ripple t))
Use :false for JSON false and vectors for nested arrays.  Find clip
IDs under :project :clips in `romacs-bloodshot-inspect' results.
Return a job and call DONE as in `romacs-bloodshot-create'."
  (interactive
   (list (romacs-bloodshot-project--read)
         (read-file-name "New Bloodshot project: " nil nil nil "edit.json")
         (read-from-minibuffer "Edit operations (list of plists): " nil nil t)))
  (let ((source (romacs-video--source project))
        (input (romacs-bloodshot-project--ops ops))
        (job (romacs-video--job (romacs-video--output output ".json")
                                (romacs-bloodshot--program) done)))
    (romacs-bloodshot-project--write job (list "apply" source "--ops" "-") input)))

(put 'romacs-bloodshot-edit 'romacs-lint-cost '(process . "starts Bloodshot asynchronously"))

;;;###autoload
(defun romacs-bloodshot-still (project frame output &optional done)
  "Export zero-based FRAME of PROJECT to a new PNG at OUTPUT.
The job includes the project frame rate string in :rate.
Return a job and call DONE as in `romacs-bloodshot-create'."
  (interactive (list (romacs-bloodshot-project--read)
                     (read-number "Frame: " 0)
                     (read-file-name "New PNG: " nil nil nil "frame.png")))
  (unless (natnump frame) (user-error "Choose a nonnegative integer frame"))
  (let ((source (romacs-video--source project))
        (job (append (romacs-video--job (romacs-video--output output ".png")
                                        (romacs-bloodshot--program) done)
                     (list :rate nil))))
    (romacs-bloodshot-project--write
     job (list "still" source "--at" (format "f%d" frame)) nil frame (1+ frame))))

(put 'romacs-bloodshot-still 'romacs-lint-cost '(process . "starts Bloodshot asynchronously"))

;;;###autoload
(defun romacs-bloodshot-render (project output &optional from to done)
  "Render PROJECT to a new MP4 at OUTPUT.
Use zero-based integer frames from FROM inclusive (default 0) to TO
exclusive (default project end).  With a prefix argument prompt for
both bounds.  Otherwise render the whole project interactively.
Return a job and call DONE as in `romacs-bloodshot-create'."
  (interactive
   (list (romacs-bloodshot-project--read)
         (read-file-name "New MP4: " nil nil nil "render.mp4")
         (when current-prefix-arg (read-number "First frame: " 0))
         (when current-prefix-arg (read-number "End frame (exclusive): "))))
  (let ((start (or from 0)))
    (unless (and (natnump start) (or (null to) (and (integerp to) (> to start))))
      (user-error "Choose integer frames with 0 <= FROM < TO"))
    (let ((source (romacs-video--source project))
          (job (romacs-video--job (romacs-video--output output ".mp4")
                                  (romacs-bloodshot--program) done)))
      (romacs-bloodshot-project--write
       job (append (list "render" source "--from" (format "f%d" start))
                   (when to (list "--to" (format "f%d" to))))
       nil start to))))

(put 'romacs-bloodshot-render 'romacs-lint-cost '(process . "starts Bloodshot asynchronously"))

(provide 'romacs-bloodshot-project)
;;; romacs-bloodshot-project.el ends here
