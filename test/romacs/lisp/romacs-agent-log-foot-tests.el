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

;; What a scroll does, all of it.  Neither a region nor a search loses its
;; point, up is never back, and a window nobody scrolled is left alone.
(ert-deftest romacs-agent-log-foot-after-a-scroll ()
  (dolist (row '(;; following moved shows used -> answer
                 (t nil nil nil follow) (t nil t nil follow) (t down nil nil follow) (t down t t follow)
                 (t t nil nil nil) (t t t nil nil) (t up t nil follow) (t up nil nil leave) (t up nil t leave)
                 (nil nil nil nil nil) (nil nil t nil nil)
                 (nil up nil nil leave) (nil down nil nil leave) (nil t nil nil nil)
                 (nil down t nil return) (nil down t t nil)
                 (nil up t nil nil) (nil t t nil nil)))
    (should (equal (cons row (apply #'romacs-agent-log-foot--after-scroll (butlast row)))
                   (cons row (car (last row)))))))

;; The way a window went is told from where it was: not from there once that
;; text is erased, nor from where it was in another buffer.
(ert-deftest romacs-agent-log-foot-erased-text-tells-no-way ()
  (let ((config (current-window-configuration)) (this-command 'mwheel-scroll))
    (unwind-protect
        (with-temp-buffer
          (switch-to-buffer (current-buffer))
          (let ((window (selected-window)))
            (cl-flet ((draw () (dotimes (_ 90) (insert "said\n")))
                      (way (start) (set-window-start window start) (romacs-agent-log-foot--moved window)))
              (draw)
              (romacs-agent-log-foot-start window 101 t)
              (should (equal (mapcar #'way '(96 106 101)) '(up down nil)))
              (erase-buffer)
              (draw)
              (should (eq (way 96) t))
              (romacs-agent-log-foot-start window 101 t)
              (should (eq (way 96) 'up))
              (with-temp-buffer
                (insert "elsewhere")
                (set-window-buffer window (current-buffer))
                (should (eq (romacs-agent-log-foot--moved window) t))))))
      (set-window-configuration config))))

;; Narrowed to an earlier turn, a chat shows no end of its own: a composer
;; that grows and a key in it leave the window.
(ert-deftest romacs-agent-log-foot-a-narrowed-chat-has-no-end ()
  (let ((config (current-window-configuration))
        (chat (generate-new-buffer " *foot-narrowed*")))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent-composer--window-for) (lambda (_) (selected-window))))
          (delete-other-windows)
          (switch-to-buffer chat)
          (romacs-agent-log-mode)
          (let ((inhibit-read-only t)) (dotimes (_ 200) (insert "said\n")))
          (setq romacs-agent-log--session (romacs-agent--make :id "narrowed" :harness 'claude :state 'idle)
                romacs-agent-log--floating t
                romacs-agent-log--end (copy-marker (point)) romacs-agent-log--input (copy-marker (point)))
          (romacs-agent-log--separator t)
          (narrow-to-region 1 21)
          (goto-char 6)
          (set-window-start nil 1)
          (cl-flet ((stays () (should (equal (list (window-start) (point)) '(1 6)))))
            (romacs-agent-log-foot-cover (selected-window) 40)
            (stays)
            (should (= (overlay-end romacs-agent-log-foot--overlay) (1+ (buffer-size))))
            (romacs-agent-composer--to-end chat)
            (stays)
            (widen)
            (romacs-agent-composer--to-end chat)
            (should (= (point) (point-max)))))
      (set-window-configuration config)
      (kill-buffer chat))))

(provide 'romacs-agent-log-foot-tests)
;;; romacs-agent-log-foot-tests.el ends here
