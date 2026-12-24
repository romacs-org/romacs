;;; romacs-gui-confirm-tests.el --- A confirmation's answer keys -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;; lisp/session/romacs-startup.el's `romacs-gui-confirm-quit', in batch, which
;; does not load that file on its own.

(require 'ert)
(require 'cl-lib)
(require 'romacs-popup)
(require 'romacs-mail-send)
(require 'romacs-complete)
(require 'romacs-layer)
(load (expand-file-name "../../../lisp/session/romacs-startup.el"
                        (file-name-directory (or load-file-name buffer-file-name)))
      nil t)

(ert-deftest romacs-gui-confirm-dismisses-a-menu-taking-keys ()
  ;; A menu's map over every key would take `y' and `n': it goes first,
  ;; and they answer.
  (let ((menu (generate-new-buffer " *menu*"))
        (romacs-floater--keys-buffer nil) (romacs-floater--keys-exit nil)
        (overriding-terminal-local-map nil) (pre-command-hook nil)
        (romacs-gui-pending nil) (hidden nil))
    (unwind-protect
        (with-temp-buffer
          (cl-letf (((symbol-function 'romacs-popup-hide) (lambda (buffer) (push buffer hidden))))
            (romacs-popup-take-keys menu)
            (romacs-gui-confirm-quit)
            (should (equal hidden (list menu)))
            (should-not romacs-floater--keys-buffer)
            (should-not (memq romacs-floater--keys-map overriding-terminal-local-map))
            (should (eq (lookup-key (current-local-map) "y") 'romacs-gui-answer-yes))
            (romacs-gui-answer-no)))
      (kill-buffer menu))))

(defmacro romacs-gui-confirm-tests--with-toasts (&rest body)
  "Run BODY with no toast shown and messages shown as toasts at once."
  (declare (indent 0))
  `(let ((romacs-layer--toasts nil) (romacs-layer--toast-lasting nil)
         (romacs-layer--question nil) (romacs-layer-toast-max 1) (romacs-gui-pending nil))
     ;; Batch has no window system for make-frame to dispatch to.
     (cl-letf (((symbol-function 'make-frame) #'romacs--create-frame)
               ((symbol-function 'romacs-gui-echo) #'romacs-complete--message))
       (unwind-protect (with-temp-buffer ,@body)
         (romacs-layer-toast-clear)))))

(defun romacs-gui-confirm-tests--shown ()
  "The texts of the toasts shown, newest first."
  (mapcar (lambda (toast) (substring-no-properties (nth 3 toast))) romacs-layer--toasts))

(defun romacs-gui-confirm-tests--time-up ()
  "Fire every shown toast's timer."
  (dolist (toast romacs-layer--toasts)
    (cancel-timer (nth 2 toast))
    (apply (timer--function (nth 2 toast)) (timer--args (nth 2 toast)))))

(defvar romacs-gui-quit-requested)

(ert-deftest romacs-gui-confirm-asks-before-closing-with-mail-in-flight ()
  (romacs-gui-confirm-tests--with-toasts
    (let ((romacs-gui-quit-requested nil)
          (romacs-mail--conn (romacs-mail--conn-make))
          (noninteractive nil))
      (cl-letf (((symbol-function 'romacs-mail--socket-live-p) #'always)
                ((symbol-function 'romacs-checkpoint--clear) #'ignore))
        (romacs-mail-request "send" nil #'ignore)
        (romacs-gui-quit)
        (should-not romacs-gui-quit-requested)
        (should (string-match-p "Mail" (car (romacs-gui-confirm-tests--shown))))
        (romacs-gui-answer-no)
        (should-not romacs-gui-quit-requested)
        (setq buffer-file-name "/fixture")
        (set-buffer-modified-p t)
        (cl-letf (((symbol-function 'romacs-term-any-running-p) #'always))
          (romacs-gui-quit)
          (let ((shown (romacs-gui-confirm-tests--shown)))
            (should (= 1 (length shown)))
            (should (string-match-p "Mail" (car shown)))
            (should (string-match-p "Running terminals" (car shown))))
          (romacs-gui-answer-yes)
          (should romacs-gui-quit-requested))))))

(ert-deftest romacs-gui-confirm-shows-its-question-until-answered ()
  ;; While `y' discards everything, the question asking so is on screen.
  (romacs-gui-confirm-tests--with-toasts
    (romacs-gui-confirm-quit)
    (let ((question (car (romacs-gui-confirm-tests--shown))))
      (should (string-match-p "discard unsaved changes" question))
      (romacs-gui-confirm-tests--time-up)
      (should (equal (romacs-gui-confirm-tests--shown) (list question)))
      ;; News from elsewhere shows beside it, and goes in its time.
      (romacs-complete--message "News")
      (should (equal (romacs-gui-confirm-tests--shown) (list "News" question)))
      (romacs-complete--message "More news")
      (should (equal (romacs-gui-confirm-tests--shown) (list "More news" question)))
      (romacs-gui-confirm-tests--time-up)
      (should (equal (romacs-gui-confirm-tests--shown) (list question)))
      ;; Another program's clearing takes only the news.
      (romacs-complete--message "News")
      (romacs-complete--message nil)
      (should (equal (romacs-gui-confirm-tests--shown) (list question)))
      (should romacs-gui-pending)
      (romacs-gui-answer-no)
      (should (equal (romacs-gui-confirm-tests--shown) '("Cancelled")))
      ;; Once answered its text is a message like any other.
      (romacs-complete--message question)
      (romacs-gui-confirm-tests--time-up)
      (should-not (romacs-gui-confirm-tests--shown)))))

(ert-deftest romacs-gui-confirm-asks-one-question-at-a-time ()
  (romacs-gui-confirm-tests--with-toasts
    (let ((romacs-layer-toast-max 3))
      (dotimes (_ 3)
        (romacs-gui-confirm-quit)
        (let ((shown (romacs-gui-confirm-tests--shown)))
          (should (string-match-p "discard unsaved changes" (car shown)))
          (should (= 1 (seq-count (lambda (text) (string-match-p "C-g" text)) shown)))))
      (romacs-gui-answer-no)
      (should-not (seq-some (lambda (text) (string-match-p "C-g" text)) (romacs-gui-confirm-tests--shown))))))

(ert-deftest romacs-gui-confirm-question-shows-in-a-short-pane ()
  ;; The news waits for room, never the question: neither in a pane with
  ;; room for one toast, nor in one with room for none.
  (dolist (rows '(2 1))
    (romacs-gui-confirm-tests--with-toasts
      (cl-letf* ((height (+ 12 (* 2 romacs-layer--toast-padding) (* rows (frame-char-height))))
                 ((symbol-function 'romacs-layer--toast-area) (lambda () (list 0 0 400 height 40))))
        (romacs-gui-confirm-quit)
        (let ((question (caar romacs-layer--toasts)))
          (should (frame-visible-p (romacs-layer--frame question)))
          (romacs-complete--message "News\nof two rows")
          (should (frame-visible-p (romacs-layer--frame question)))
          (should-not (frame-visible-p (romacs-layer--frame (caar romacs-layer--toasts)))))
        (romacs-gui-answer-no)))))

(provide 'romacs-gui-confirm-tests)
;;; romacs-gui-confirm-tests.el ends here
