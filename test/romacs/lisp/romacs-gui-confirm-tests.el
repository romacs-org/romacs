;;; romacs-gui-confirm-tests.el --- A confirmation's answer keys -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;; lisp/session/romacs-startup.el's `romacs-gui-confirm', in batch, which
;; does not load that file on its own.

(require 'ert)
(require 'cl-lib)
(require 'romacs-popup)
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
            (romacs-gui-confirm 'quit)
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
         (romacs-layer-toast-max 1) (romacs-gui-pending nil))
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

(ert-deftest romacs-gui-confirm-shows-its-question-until-answered ()
  ;; While `y' discards everything, the question asking so is on screen.
  (romacs-gui-confirm-tests--with-toasts
    (romacs-gui-confirm 'quit)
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
      (should (equal (romacs-gui-confirm-tests--shown) (list question))))
    ;; The answer's command clears the echo area.
    (romacs-complete--message nil)
    (should-not (romacs-gui-confirm-tests--shown))
    (romacs-gui-answer-no)
    (should (equal (romacs-gui-confirm-tests--shown) '("Cancelled")))
    (romacs-gui-confirm-tests--time-up)
    (should-not (romacs-gui-confirm-tests--shown))))

(ert-deftest romacs-gui-confirm-asks-one-question-at-a-time ()
  (romacs-gui-confirm-tests--with-toasts
    (romacs-gui-confirm 'save)
    (romacs-gui-confirm 'quit)
    (let ((shown (romacs-gui-confirm-tests--shown)))
      (should (string-match-p "discard unsaved changes" (car shown)))
      (should-not (seq-some (lambda (text) (string-match-p "overwrite" text)) shown)))
    (romacs-gui-answer-no)))

(provide 'romacs-gui-confirm-tests)
;;; romacs-gui-confirm-tests.el ends here
