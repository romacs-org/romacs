;;; macos-journey.el --- Say what the live editor shows, and act when asked -*- lexical-binding: t; -*-

;; macos-journey.py drives the editor with real keys and requests to quit.
;; It asks for the rest by making a file in HOME, and reads "state", a line
;; of what the editor then shows.

(require 'json)

(defvar macos-journey-refused 0 "How many requests to quit this session refused.")
(defvar macos-journey-time 0 "Seconds of the clip played.")

(defun macos-journey-refuse ()
  (setq macos-journey-refused (1+ macos-journey-refused))
  nil)

(defun macos-journey-do (step)
  (pcase step
    ("page"
     (require 'romacs-browser-mode)
     (romacs-browser (concat "file://" (expand-file-name "~/page.html"))))
    ("clip"
     (require 'romacs-media)
     (advice-add 'romacs-media--status :after
                 (lambda (status) (setq macos-journey-time (or (alist-get 'time status) macos-journey-time))))
     (romacs-media-play "~/clip.y4m"))
    ("refuse" (add-hook 'kill-emacs-query-functions #'macos-journey-refuse))
    ("accept" (remove-hook 'kill-emacs-query-functions #'macos-journey-refuse))))

(defun macos-journey-say ()
  (dolist (step '("page" "clip" "refuse" "accept"))
    (let ((file (expand-file-name step "~/ask/")))
      (when (file-exists-p file)
        (delete-file file)
        (condition-case failure (macos-journey-do step)
          (error (message "macOS journey failed: %S" failure))))))
  (let ((status (and (featurep 'romacs-browser-mode) (romacs-browser-status))))
    (with-temp-file "~/state.new"
      (insert (json-encode `((paints . ,(or (plist-get status :paints) 0))
                             (error . ,(plist-get status :error))
                             (time . ,macos-journey-time)
                             (clip . ,(and (get-text-property (point-min) 'display (window-buffer)) t))
                             (refused . ,macos-journey-refused))))))
  (rename-file "~/state.new" "~/state" t))

(run-at-time 0 0.25 #'macos-journey-say)
