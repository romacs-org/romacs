;;; gnosis-review-media.el --- On-demand playback during recall -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'gnosis)
(require 'romacs-key-hint)
(declare-function romacs-media-inline "romacs-media-inline" (&optional stop))
(declare-function romacs-media-inline-local-links "romacs-media-inline" ())
(declare-function romacs-media-inline-cycle "romacs-media-inline" (links &optional centered))
(defvar gnosis-review--display-buffer)
(defvar romacs-input-mode-hook)
(defvar gnosis-agent-eval-mode-hook)

(defun gnosis-review-media--question (text)
  "Fontify raw local questions containing media links, leaving rendered TEXT alone."
  (if (and (string-search "[[media:" text)
           (not (text-property-not-all 0 (length text) 'htmlize-link nil text)))
      (let ((gnosis-latex-preview nil)) (gnosis--org-fontify text))
    text))

(defun gnosis-review-media--image-path (text)
  "Return the legacy file link from TEXT unless it is an MP4."
  (when (string-match "\\[file:\\(.*?\\)\\]" text)
    (let ((path (match-string 1 text)))
      (unless (string-suffix-p ".mp4" path t) path))))

(defun gnosis-review-media--available-p ()
  "Return playable spans in the current review, without opening files."
  (when (and (derived-mode-p 'gnosis-mode)
             (text-property-not-all (point-min) (point-max) 'htmlize-link nil))
    (require 'romacs-media-inline)
    (romacs-media-inline-local-links)))

(defvar-local gnosis-review-media--hint nil)

(defun gnosis-review-media--feedback-hint ()
  "Keep feedback actions visible when playback dismisses the menu."
  (let ((line (romacs-key-hints '((gnosis-review-feedback-next . "Next")
                                  (gnosis-review-play-media . "play/stop")
                                  (gnosis-review-feedback-menu . "menu"))
                                'romacs-ui-muted (1- (window-width)))))
    (unless gnosis-review-media--hint
      (setq gnosis-review-media--hint (make-overlay (point-max) (point-max))))
    (overlay-put gnosis-review-media--hint 'after-string
                 (concat "\n" (if gnosis-center-content (gnosis-center-string line) line)))))

(defun gnosis-review-play-media ()
  "Play local media from the visible review, newest link first.
Repeat to play earlier links, then stop.  Use C-c C-p in an answer
prompt and p during self grading or feedback."
  (interactive)
  (with-current-buffer (or gnosis-review--display-buffer (current-buffer))
    (let ((links (or (gnosis-review-media--available-p)
                     (user-error "No visible media in this review"))))
      (romacs-media-inline-cycle links gnosis-center-content)
      (when (bound-and-true-p gnosis-review-feedback-mode)
        (gnosis-review-media--feedback-hint)))))

(defun gnosis-review-media--stop ()
  (when gnosis-review-media--hint
    (delete-overlay gnosis-review-media--hint)
    (setq gnosis-review-media--hint nil))
  (when (featurep 'romacs-media-inline) (romacs-media-inline t)))

(defvar-keymap gnosis-review-media--map
  "C-c C-p" #'gnosis-review-play-media)

(defun gnosis-review-media--read-string (prompt answer)
  "Read a typed ANSWER with a playback hint in PROMPT for visible media."
  (if (not (gnosis-review-media--available-p))
      (gnosis--read-string-with-input-method prompt answer)
    (unwind-protect
        (gnosis--read-string-with-input-method
         (concat (string-remove-suffix ": " prompt)
                 (substitute-command-keys
                  "\\<gnosis-review-media--map> · \\[gnosis-review-play-media] play: "))
         answer)
      (gnosis-review-media--stop))))

(defun gnosis-review-media--setup ()
  "Extend just this answer reader's local map."
  (when (and (buffer-live-p gnosis-review--display-buffer)
             ;; Multiline response mode starts before the question is rendered.
             (or (derived-mode-p 'gnosis-agent-eval-mode)
                 (with-current-buffer gnosis-review--display-buffer
                   (gnosis-review-media--available-p))))
    (use-local-map (make-composed-keymap gnosis-review-media--map (current-local-map)))))

(defun gnosis-review-media--ask (reader argument)
  "Enable playback while READER handles ARGUMENT, a thema ID or local session."
  (let ((buffer (current-buffer))
        (gnosis-agent-eval-mode-hook (cons #'gnosis-review-media--setup
                                          (bound-and-true-p gnosis-agent-eval-mode-hook)))
        (minibuffer-setup-hook (cons #'gnosis-review-media--setup minibuffer-setup-hook))
        (romacs-input-mode-hook (cons #'gnosis-review-media--setup
                                      (bound-and-true-p romacs-input-mode-hook))))
    (unwind-protect (funcall reader argument)
      (when (buffer-live-p buffer)
        (with-current-buffer buffer (gnosis-review-media--stop))))))

(defun gnosis-review-media--choice (prompt choices)
  "Read one of CHOICES, offering playback in PROMPT only for media."
  (gnosis--with-bottom-prompt
    (if (not (gnosis-review-media--available-p))
        (read-char-choice prompt choices)
      (let ((keys (append choices '(?p)))
            (label (concat (string-remove-suffix ": " prompt) " · p play: "))
            key failure)
        (while (= ?p (setq key (read-char-choice (concat failure label) keys)))
          (setq failure
                (condition-case err
                    (progn (gnosis-review-play-media) nil)
                  (user-error (concat (error-message-string err) ".  ")))))
        (gnosis-review-media--stop)
        key))))

(provide 'gnosis-review-media)
;;; gnosis-review-media.el ends here
