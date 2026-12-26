;;; romacs-agent-log-foot-tests.el --- A chat's end and the composer over it -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'romacs-agent-log-cards-tests)
(require 'cl-lib)
(require 'romacs-mcp)

(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent)
  (require 'romacs-agent-log))

;; Defect: the page ended in two rows, and a draft of six lines covered the
;; last of what the agent said.  How the row shows: measure/tests/spacing.rs.
(ert-deftest romacs-agent-log-foot-row-is-as-high-as-the-composer ()
  (let* ((romacs-layer-glass nil) (over nil)
         (frame (romacs--create-frame `((parent-frame . ,(selected-frame)) (width . 60) (height . 90))))
         (chat (generate-new-buffer " *foot*")))
    (cl-letf (((symbol-function 'romacs-input-active-p) (lambda (&optional _) t))
              ((symbol-function 'romacs-layer-show)
               (lambda (buffer &rest look)
                 (unless over (setq over (romacs--create-frame `((parent-frame . ,frame) (width . 60) (height . 2)))))
                 (set-frame-size over 60 (ceiling (plist-get look :lines)))
                 (set-window-buffer (frame-root-window over) buffer)
                 (make-frame-visible over)
                 over)))
      (unwind-protect
          (with-selected-frame frame
            (switch-to-buffer chat)
            (romacs-agent-log-mode)
            (setq romacs-agent-log--session (romacs-agent--make :id "foot" :harness 'claude :state 'idle)
                  romacs-agent-log--floating t
                  romacs-agent-log--end (point-min-marker) romacs-agent-log--input (point-min-marker))
            (set-marker-insertion-type romacs-agent-log--end t)
            (romacs-agent-log--separator t)
            (cl-flet ((row () (with-current-buffer chat
                                (cl-loop for o in (overlays-at (1- (point-max)))
                                         when (eq (overlay-get o 'window) (frame-root-window frame))
                                         return (plist-get (cdr (overlay-get o 'display)) :height)))))
              (should-not (row))
              (romacs-agent-composer-open chat (selected-window))
              (dolist (draft '("" "one\ntwo\nthree\nfour\nfive\nsix" "one"))
                (with-current-buffer (romacs-agent-composer-buffer chat)
                  (erase-buffer)
                  (insert draft))
                (should (= (row) (+ 0.5 (frame-pixel-height over) (romacs-input-session-bottom-inset (romacs-agent-composer--session-of chat)))))
                ;; Written anew, the page keeps it.
                (with-current-buffer chat (romacs-agent-log--separator t))
                (should (> (row) (frame-pixel-height over))))
              (with-current-buffer (romacs-agent-composer-buffer chat) (erase-buffer))
              (romacs-agent-composer-hide chat)
              (should-not (row))))
        (delete-frame frame)
        (kill-buffer chat)))))

(ert-deftest romacs-agent-log-foot-one-blank-row-stands-over-the-rule ()
  ;; Whatever the transcript ends in, a blank line of its own or none.
  (romacs-agent-log-cards-tests--with
    (romacs-agent-log--separator t)
    (cl-flet ((blank-rows ()
                (let ((shown (cl-loop for at from (point-min) below romacs-agent-log--divider
                                      unless (get-text-property at 'invisible) concat (string (char-after at)))))
                  (1- (- (length shown) (length (string-trim-right shown "\n+")))))))
      (pcase-dolist (`(,what . ,event)
                     `((sent :type input :text "Go on") (streamed :type delta :text "I look.") (more :type delta :text "\n\nAnd there.\n")
                       (ended :type message-end)
                       (called :type tool :state started :id "t" :name "Bash" :input ,#s(hash-table test equal data ("command" "ls")))
                       (thought :type thinking :text "Now.") (asked :type approval :request-id "r" :tool "Bash" :input ,#s(hash-table test equal data ("command" "make")))
                       (allowed :type answered :request-id "r" :behavior "allow") (done :type done :duration 9 :time 0)))
        (apply #'draw event)
        (should (equal (cons what (blank-rows)) (cons what 1)))))))

(provide 'romacs-agent-log-foot-tests)
;; A reader who scrolled up and types is back at the end; a draft a program
;; puts there while they read is not theirs.
(ert-deftest romacs-agent-log-foot-typing-goes-back-to-the-end ()
  (let ((config (current-window-configuration))
        (chat (generate-new-buffer " *foot-typed*")))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent-composer-active-p) (lambda () t))
                  ((symbol-function 'romacs-agent-composer-fit) #'ignore))
          (delete-other-windows)
          (switch-to-buffer chat)
          (romacs-agent-log-mode)
          (let ((inhibit-read-only t)) (dotimes (_ 200) (insert "said\n")))
          (setq romacs-agent-log--session (romacs-agent--make :id "typed" :harness 'claude :state 'idle)
                romacs-agent-log--floating t
                romacs-agent-log--end (copy-marker (point)) romacs-agent-log--input (copy-marker (point)))
          (romacs-agent-log--separator t)
          (let ((window (selected-window)) (composer (romacs-agent-composer-buffer chat)))
            (goto-char 1)
            (with-current-buffer composer (insert "put"))
            (should (= (window-point window) 1))
            (select-window (split-window))
            (switch-to-buffer composer)
            (insert "x")
            (should (= (window-point window) (with-current-buffer chat (point-max))))))
      (set-window-configuration config)
      (kill-buffer chat))))

;;; romacs-agent-log-foot-tests.el ends here
