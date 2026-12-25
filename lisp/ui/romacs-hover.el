;;; romacs-hover.el --- Help for what the pointer is over  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; The host calls `romacs--pointer-look' with the place the pointer came to,
;; at most every 50 ms, and never while it rests
;; (crates/romacs-vm-gui/src/hover.rs).  A look compares the `help-echo'
;; there, as it is written, and the stretch of text that carries it with
;; the last look's.  Only when they differ is a function in it called and
;; the help told to `show-help-function'.
;;
;; What the last look found stands until the next finds something else, or a
;; command runs or its window changes (`romacs-hover-forget'): then its help
;; goes, a look still waiting in a help function shows nothing, and the
;; pointer's next motion looks anew.

;;; Code:

(declare-function romacs--band-string-at "keyboard" (position))
(declare-function mouse-fixup-help-message "mouse" (msg))
(defvar mode-line-default-help-echo)

(defvar show-help-function nil
  "The function that shows the help of what the pointer is over, or nil.
It is called with the text, a string, or with nil to hide the last one.")

(defvar romacs--pointer-place nil
  "The place the host has `romacs--pointer-look' look at, (FRAME X . Y).")

(defvar romacs-hover--found nil
  "What the last look found, or nil: (HELP WHERE START END BUTTON WINDOW OBJECT POS).
HELP is the `help-echo' as written, WHERE its buffer, overlay or
window's band, START to END the stretch it is on and BUTTON its text
button, if any.  WINDOW, OBJECT and POS are what a function in it is
called with; POS is nil for the mode line's default, which takes WINDOW
alone.  The look stands while this is what it found.")

(defun romacs-hover--in-string (help where window string index)
  "What a look finds at INDEX of STRING in WINDOW's WHERE: its HELP."
  (list help where
        (or (previous-single-property-change (min (1+ index) (length string)) 'help-echo string) 0)
        (or (next-single-property-change index 'help-echo string) (length string))
        (get-text-property index 'button string) window string index))

(defun romacs-hover--in-band (window position)
  "What a look finds at POSITION in one of WINDOW's bands."
  (pcase-let ((area (posn-area position))
              (`(,string . ,index) (condition-case nil (romacs--band-string-at position) (error nil))))
    (when string
      (if-let* ((help (get-text-property index 'help-echo string)))
          (romacs-hover--in-string help area window string index)
        (when-let* (((eq area 'mode-line))
                    (help (buffer-local-value 'mode-line-default-help-echo (window-buffer window))))
          (list help area nil nil nil window nil nil))))))

(defun romacs-hover--in-text (window pos)
  "What a look finds at POS of the current buffer, shown in WINDOW.
The stretch ends with its line, whatever the buffer's size."
  ;; Past a line's last character the pointer is over no text.
  (unless (memq (char-after pos) '(nil ?\n))
    (pcase-let ((`(,help . ,overlay) (get-char-property-and-overlay pos 'help-echo window)))
      (cond ((null help) nil)
            (overlay (list help overlay (overlay-start overlay) (overlay-end overlay) nil window overlay pos))
            ;; The text's own boundaries: an overlay on it has its own help or none.
            (t (save-excursion
                 (goto-char pos)
                 (list help (current-buffer)
                       (previous-single-property-change (1+ pos) 'help-echo nil (pos-bol))
                       (next-single-property-change pos 'help-echo nil (pos-eol))
                       (get-text-property pos 'button) window (current-buffer) pos)))))))

(defun romacs-hover--at (over)
  "What a look finds at OVER, a (FRAME X . Y), or nil."
  (when-let* ((over)
              (position (posn-at-x-y (cadr over) (cddr over) (car over)))
              (window (posn-window position))
              ((windowp window)))
    (with-current-buffer (window-buffer window)
      (pcase-let ((`(,string . ,index) (posn-string position)) (area (posn-area position)))
        (cond ((memq area '(mode-line header-line tab-line)) (romacs-hover--in-band window position))
              ((and string (get-text-property index 'help-echo string))
               (romacs-hover--in-string (get-text-property index 'help-echo string) (posn-point position) window string index))
              (area nil)
              ((integerp (posn-point position)) (romacs-hover--in-text window (posn-point position))))))))

(defun romacs-hover--same-p (a b)
  "Whether looks A and B found the same help on the same stretch."
  (pcase-let ((`(,help ,where ,start ,end ,button ,window . ,_) a)
              (`(,help2 ,where2 ,start2 ,end2 ,button2 ,window2 . ,_) b))
    (and (eq window window2) (eq where where2) (eql start start2) (eql end end2) (eq button button2)
         (or (eq help help2) (and (stringp help) (stringp help2) (string= help help2))))))

(defun romacs-hover--call (found)
  "The text FOUND's function or form gives, or t when input came first.
It may not ask anything: the keys typed are not its answers.  An error in
it goes to *Messages* and gives no text."
  (pcase-let ((`(,help ,_ ,_ ,_ ,_ ,window ,object ,pos) found) (inhibit-interaction t) (text nil))
    (if (while-no-input
          (setq text (condition-case error
                         (save-current-buffer
                           (cond ((not (functionp help)) (eval help t))
                                 (pos (funcall help window object pos))
                                 (t (funcall help window))))
                       (error (let ((inhibit-message t)) (message "Error in help-echo: %S" error))
                              nil)))
          nil)
        t
      (and (stringp text) text))))

(defun romacs-hover--show (help)
  "Tell HELP, a string or nil, to `show-help-function'."
  (when (functionp show-help-function)
    (let ((help (mouse-fixup-help-message help)))
      (funcall show-help-function
               (if (and help (not (string-empty-p help)) (not (get-text-property 0 'help-echo-inhibit-substitution help)))
                   (substitute-command-keys help)
                 help)))))

(defun romacs-hover--watch (on)
  "Follow commands and the windows while ON, something being found."
  (dolist (hook '((pre-command-hook . romacs-hover-forget) (window-state-change-hook . romacs-hover-forget)
                  (window-scroll-functions . romacs-hover--scrolled)))
    (if on (add-hook (car hook) (cdr hook)) (remove-hook (car hook) (cdr hook)))))

(defun romacs-hover-forget (&rest _)
  "Forget what the last look found, and hide its help, shown or waiting to be.
A look still in its help function then shows nothing.  The pointer's next
motion looks anew."
  (setq romacs-hover--found nil)
  (romacs-hover--watch nil)
  (romacs-hover--show nil))

(defun romacs-hover--scrolled (window _start)
  "Forget what the last look found in WINDOW, now scrolled."
  (when (eq window (nth 5 romacs-hover--found)) (romacs-hover-forget)))

(defun romacs-hover--help (found over)
  "The help to show for FOUND at OVER: nil for none, t when the look is void.
Input, a command or a change of the text or its window voids it while its
function runs."
  (let ((help (car found)))
    (cond ((stringp help) help)
          ((eq (setq help (romacs-hover--call found)) t) t)
          ((and (eq found romacs-hover--found) (romacs-hover--same-p found (romacs-hover--at over))) help)
          (t t))))

(defun romacs-hover--look (over)
  "`romacs--pointer-look' at OVER, whose errors it catches."
  (let ((found (romacs-hover--at over)))
    (unless (romacs-hover--same-p found romacs-hover--found)
      (romacs-hover-forget)
      (when found
        (setq romacs-hover--found found)
        (romacs-hover--watch t)
        (let ((help (romacs-hover--help found over)))
          (cond ((stringp help) (romacs-hover--show help))
                ((and help (eq found romacs-hover--found)) (romacs-hover-forget)))))
      t)))

(defun romacs--pointer-look (over)
  "Show the help of what is at OVER, (FRAME X . Y) or nil, or hide the last one's.
Return nil when it is what the last look found."
  (condition-case error
      (save-match-data (romacs-hover--look over))
    (error (ignore-errors (romacs-hover-forget))
           (let ((inhibit-message t)) (message "Error in pointer help: %S" error))
           t)))

(provide 'romacs-hover)

;;; romacs-hover.el ends here
