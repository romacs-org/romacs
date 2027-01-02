;;; romacs-input-stays-tests.el --- No floating input moves the window it is over  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A floating input is there to write to a session without disturbing what the
;; reader looks at (romacs-input.el).  Every module that makes one is an entry
;; of `romacs-input-stays-tests--owners' and goes through the same steps.  A
;; module without an entry fails the last test.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent-test-state)
(require 'romacs-agent)
(require 'romacs-agent-log)
(require 'romacs-input)
(require 'romacs-landing)

(defun romacs-input-stays-tests--chat ()
  "Show an agent's chat.  Return how to open its composer and how to send."
  (let ((chat (generate-new-buffer " *stays chat*")))
    (switch-to-buffer chat)
    (romacs-agent-log-mode)
    (let ((inhibit-read-only t)) (dotimes (i 200) (insert (format "said %d\n" i))))
    (setq romacs-agent-log--session (romacs-agent--make :id "stays" :harness 'claude :state 'idle)
          romacs-agent-log--floating t
          romacs-agent-log--end (copy-marker (point) t) romacs-agent-log--input (copy-marker (point) t))
    (romacs-agent-log--separator t)
    (list :open (lambda () (romacs-agent-composer-open chat (selected-window)))
          :send (lambda ()
                  (dolist (status '(refused accepted))
                    (cl-letf (((symbol-function 'romacs-agent-log-source-submit)
                               (lambda (_source _session intent answered)
                                 (funcall answered (list :draft-id (plist-get intent :draft-id) :status status :message "no")))))
                      (romacs-agent-composer-send)))))))

(defun romacs-input-stays-tests--landing ()
  "Show the welcome page.  Return how to open a draft; sending one leaves the page."
  (switch-to-buffer (get-buffer-create "*Romacs*"))
  (romacs-landing)
  (list :open (lambda () (romacs-landing--draft (car romacs-landing--prompts)))))

(defconst romacs-input-stays-tests--owners
  '(("lisp/agents/chat/romacs-agent-composer.el" . romacs-input-stays-tests--chat)
    ("lisp/ui/romacs-landing.el" . romacs-input-stays-tests--landing))
  "Each file that makes a floating input, and a function that shows its owner.
It returns a plist: :open opens the input over the selected window, :send,
if any, sends what is in the current input.")

(defmacro romacs-input-stays-tests--with-frame (&rest body)
  "Run BODY in a tall window, floating inputs shown in real child frames."
  (declare (indent 0) (debug t))
  `(let* ((romacs-layer-glass nil) (shown nil) (buffers (buffer-list)) (frame (selected-frame))
          (width (frame-width)) (height (frame-height)))
     (cl-letf (((symbol-function 'romacs-input-active-p) (lambda (&optional _) t))
               ((symbol-function 'romacs-layer-show)
                (lambda (buffer &rest look)
                  (let ((over (or (alist-get buffer shown)
                                  (setf (alist-get buffer shown)
                                        (romacs--create-frame `((parent-frame . ,frame) (width . 60) (height . 2)))))))
                    (set-frame-size over 60 (ceiling (plist-get look :lines)))
                    (set-window-buffer (frame-root-window over) buffer)
                    (make-frame-visible over)
                    over))))
       (unwind-protect
           (save-window-excursion
             (set-frame-size frame 80 70)
             (delete-other-windows)
             ,@body)
         (select-frame frame)
         (pcase-dolist (`(,_ . ,over) shown) (when (frame-live-p over) (delete-frame over)))
         (dolist (buffer (buffer-list)) (unless (memq buffer buffers) (kill-buffer buffer)))
         (set-frame-size frame width height)))))

(defun romacs-input-stays-tests--place (window)
  "Where WINDOW's reader is: its buffer, point, start and scroll."
  (list (window-buffer window) (window-point window) (window-start window) (window-vscroll window t)))

(defun romacs-input-stays-tests--check (owner)
  "Use the input OWNER shows as a person does; its window stays where it is."
  (let* ((acts (funcall owner)) (window (selected-window)) (page (current-buffer)) before input)
    (goto-char (point-min))
    (forward-line 5)
    (set-window-start window (pos-bol))
    (forward-line 3)
    (set-window-point window (point))
    (setq before (romacs-input-stays-tests--place window))
    ;; An owner that shows nothing could not be moved.
    (should (< (point-min) (window-start window) (window-point window) (point-max)))
    (cl-flet ((stays (step) (should (equal (cons step (romacs-input-stays-tests--place window)) (cons step before))))
              (opens ()
                (with-current-buffer page (with-selected-window window (funcall (plist-get acts :open))))
                (setq input (seq-find #'romacs-input-buffer-session (buffer-list)))
                (should (romacs-input-visible-p (romacs-input-buffer-session input)))
                (select-window (get-buffer-window input t))))
      (opens) (stays 'opened)
      (execute-kbd-macro "x") (stays 'typed)
      (should (string-search "x" (buffer-string)))
      (insert "\none\ntwo\nthree\nfour\nfive\nsix") (execute-kbd-macro "y") (stays 'grown)
      (erase-buffer) (stays 'emptied)
      (romacs-input-hide (romacs-input-buffer-session input) t) (stays 'hidden)
      (opens) (execute-kbd-macro "z") (stays 'reopened)
      (when-let* ((send (plist-get acts :send)))
        (funcall send) (stays 'sent)
        (should (= (buffer-size input) 0))))))

;; Defect: each key in an agent's composer took its chat to the end, away from
;; what was being read and answered.
(ert-deftest romacs-input-leaves-its-owner-s-window-alone ()
  (pcase-dolist (`(,file . ,owner) romacs-input-stays-tests--owners)
    (ert-info (file :prefix "Input of ")
      (romacs-input-stays-tests--with-frame (romacs-input-stays-tests--check owner)))))

(ert-deftest romacs-input-long-draft-fills-the-window ()
  "Keep the last row occupied on paste, shrink and grow, and C-End."
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (setq-local scroll-margin 2)
      (let ((session (romacs-input-create :buffer (current-buffer)))
            (frame (selected-frame)) (height (frame-height)) (noninteractive nil))
        (unwind-protect
            (cl-flet ((filled ()
                        (redisplay t)
                        (should (eobp))
                        (should (= (count-screen-lines (window-start) (point-max))
                                   (window-body-height)))))
              (insert (make-string (* 4 height) ?\n) "end")
              (filled)
              ;; Batch redisplays the root window.  Fit the input there.
              (cl-letf (((symbol-function 'romacs-layer-show)
                         (lambda (_ &rest args)
                           (set-frame-height frame (plist-get args :lines))
                           frame)))
                (dolist (lines (list (/ height 2) height))
                  (romacs-input--apply-fit session (selected-window) frame
                                           (list :lines lines :width 60 :header 0) nil)
                  (filled)))
              (goto-char (point-min))
              (redisplay t)
              ;; Batch has no painted window end.  Walk its visible rows.
              (let ((end (save-excursion (vertical-motion (window-body-height)) (point))))
                (cl-letf (((symbol-function 'window-end) (lambda (&rest _) end)))
                  (call-interactively #'end-of-buffer)))
              (filled))
          (setf (romacs-input-session-frame session) nil)
          (romacs-input-destroy session)
          (set-frame-height frame height))))))

(ert-deftest romacs-input-every-owner-is-tested-to-stay ()
  "A module that makes a floating input has an entry in the test above."
  (let* ((root (locate-dominating-file (ert-test-file-name (ert-get-test 'romacs-input-every-owner-is-tested-to-stay)) "ARCHITECTURE.md"))
         (makers (cl-loop for file in (directory-files-recursively (expand-file-name "lisp" root) "\\`[^.].*\\.el\\'")
                          for name = (file-relative-name file root)
                          unless (equal name "lisp/ui/romacs-input.el")
                          when (with-temp-buffer (insert-file-contents file)
                                                 (search-forward "(romacs-input-create" nil t))
                          collect name)))
    (should (equal (sort makers #'string<) (sort (mapcar #'car romacs-input-stays-tests--owners) #'string<)))))

(provide 'romacs-input-stays-tests)
;;; romacs-input-stays-tests.el ends here
