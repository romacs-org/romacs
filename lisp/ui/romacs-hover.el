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
;; One look stands (`romacs-hover--look') until the next finds something
;; else, or a command runs or its window changes (`romacs-hover-forget'): then
;; its help goes, a look still waiting in a help function shows nothing, and
;; the pointer's next motion looks anew.  Whatever shows or hides a help may
;; not ask anything (`romacs-hover-guard'): the keys typed are not its
;; answers.  What fails is told once, and tried again when the text or the
;; handler changes.

;;; Code:

(eval-when-compile (require 'cl-lib))
(declare-function romacs--band-string-at "keyboard" (position))
(declare-function mouse-fixup-help-message "mouse" (msg))
(defvar mode-line-default-help-echo)

(defvar show-help-function nil
  "The function that shows the help of what the pointer is over, or nil.
It is called with the text, a string, or with nil to hide the last one.")

(defvar romacs--pointer-place nil
  "The place the host has `romacs--pointer-look' look at, (FRAME X . Y).")

(defvar tooltip-functions)

(cl-defstruct (romacs-hover--look (:constructor romacs-hover--look (&key help where start end button window object pos tick failure
                                                                        &aux (handler (romacs-hover--handler)))))
  "What a look found.
HELP is the `help-echo' as written, WHERE its buffer, overlay or window's
band, START to END the stretch it is on and BUTTON its text button, if any.
WINDOW, OBJECT and POS are what a function in it is called with; POS is nil
for the mode line's default, which takes WINDOW alone.  TICK is the text's
`buffer-chars-modified-tick' and HANDLER what shows help, both as they were.
FAILURE is the error it ended in, if it did."
  help where start end button window object pos tick handler failure)

(defvar romacs-hover--look nil
  "The look that stands, a `romacs-hover--look', or nil.")

(defun romacs-hover--handler ()
  "What shows help now."
  (cons (indirect-function show-help-function) (bound-and-true-p tooltip-functions)))

(defun romacs-hover--in-string (help where window string index)
  "What a look finds at INDEX of STRING in WINDOW's WHERE: its HELP."
  (romacs-hover--look
   :help help :where where
   :start (or (previous-single-property-change (min (1+ index) (length string)) 'help-echo string) 0)
   :end (or (next-single-property-change index 'help-echo string) (length string))
   :button (get-text-property index 'button string) :window window :object string :pos index))

(defun romacs-hover--in-band (window position)
  "What a look finds at POSITION in one of WINDOW's bands."
  (pcase-let ((area (posn-area position))
              (`(,string . ,index) (condition-case nil (romacs--band-string-at position) (error nil))))
    (when string
      (if-let* ((help (get-text-property index 'help-echo string)))
          (romacs-hover--in-string help area window string index)
        (when-let* (((eq area 'mode-line))
                    (help (buffer-local-value 'mode-line-default-help-echo (window-buffer window))))
          (romacs-hover--look :help help :where area :window window))))))

(defun romacs-hover--in-text (window pos)
  "What a look finds at POS of the current buffer, shown in WINDOW.
The stretch ends with its line, whatever the buffer's size."
  ;; Past a line's last character the pointer is over no text.
  (unless (memq (char-after pos) '(nil ?\n))
    (pcase-let ((`(,help . ,overlay) (get-char-property-and-overlay pos 'help-echo window)))
      (cond ((null help) nil)
            (overlay (romacs-hover--look :help help :where overlay :start (overlay-start overlay) :end (overlay-end overlay)
                                         :window window :object overlay :pos pos :tick (buffer-chars-modified-tick)))
            ;; The text's own boundaries: an overlay on it has its own help or none.
            (t (save-excursion
                 (goto-char pos)
                 (romacs-hover--look
                  :help help :where (current-buffer)
                  :start (previous-single-property-change (1+ pos) 'help-echo nil (pos-bol))
                  :end (next-single-property-change pos 'help-echo nil (pos-eol))
                  :button (get-text-property pos 'button) :window window :object (current-buffer) :pos pos
                  :tick (buffer-chars-modified-tick))))))))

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
  "Whether looks A and B, or nil, found the same help on the same stretch."
  (or (eq a b)
      (and a b
           (eq (romacs-hover--look-window a) (romacs-hover--look-window b))
           (eq (romacs-hover--look-where a) (romacs-hover--look-where b))
           (eql (romacs-hover--look-start a) (romacs-hover--look-start b))
           (eql (romacs-hover--look-end a) (romacs-hover--look-end b))
           (eq (romacs-hover--look-button a) (romacs-hover--look-button b))
           (let ((help (romacs-hover--look-help a)) (other (romacs-hover--look-help b)))
             (or (eq help other) (and (stringp help) (stringp other) (string= help other)))))))

(defun romacs-hover--stands-p (look)
  "Whether LOOK found what the one that stands did.
One that failed stands while its text and its handler are as they were, and
a look that failed at once while it fails the same way."
  (let ((last romacs-hover--look))
    (and (romacs-hover--same-p look last)
         (or (null last) (null (romacs-hover--look-failure last))
             (and (eql (romacs-hover--look-tick look) (romacs-hover--look-tick last))
                  (equal (romacs-hover--look-handler look) (romacs-hover--look-handler last))
                  (or (null (romacs-hover--look-failure look))
                      (equal (romacs-hover--look-failure look) (romacs-hover--look-failure last))))))))

(defun romacs-hover--report (error)
  "Tell ERROR in *Messages* alone: nobody asked for help."
  (let ((inhibit-message t)) (message "Error in pointer help: %S" error)))

(defun romacs-hover--call (look)
  "The text the function or form in LOOK gives, or t when input came first.
An error in it goes to *Messages* and gives no text."
  (let ((help (romacs-hover--look-help look)) (window (romacs-hover--look-window look)) (pos (romacs-hover--look-pos look)) (text nil))
    (if (while-no-input
          (setq text (condition-case error
                         (save-current-buffer
                           (cond ((not (functionp help)) (eval help t))
                                 (pos (funcall help window (romacs-hover--look-object look) pos))
                                 (t (funcall help window))))
                       (error (let ((inhibit-message t)) (message "Error in help-echo: %S" error))
                              nil)))
          nil)
        t
      (and (stringp text) text))))

(defun romacs-hover--show (help)
  "Tell HELP, a string or nil, to `show-help-function'."
  (when (functionp show-help-function)
    (let ((help (mouse-fixup-help-message help)) (inhibit-interaction t))
      (funcall show-help-function
               (if (and help (not (string-empty-p help)) (not (get-text-property 0 'help-echo-inhibit-substitution help)))
                   (substitute-command-keys help)
                 help)))))

(defun romacs-hover--watch (on)
  "Follow commands and the windows while ON, a look standing."
  (dolist (hook '((pre-command-hook . romacs-hover-forget) (window-state-change-hook . romacs-hover-forget)
                  (window-scroll-functions . romacs-hover--scrolled)))
    (if on (add-hook (car hook) (cdr hook)) (remove-hook (car hook) (cdr hook)))))

(defun romacs-hover--drop (&optional failure)
  "End the look that stands and hide its help, letting no error out.
FAILURE, or an error in hiding it, is how it ended: it then stays, for the
same not to be tried again."
  (let ((look romacs-hover--look))
    (setq romacs-hover--look nil)
    (romacs-hover--watch nil)
    (when-let* ((error (condition-case error (progn (romacs-hover--show nil) failure)
                         (error (or failure (progn (romacs-hover--report error) error)))
                         (quit failure))))
      (setf (romacs-hover--look-failure look) error)
      (unless romacs-hover--look (setq romacs-hover--look look)))))

(defun romacs-hover-forget (&rest _)
  "Forget the look that stands, and hide its help, shown or waiting to be.
A look still in its help function then shows nothing.  The pointer's next
motion looks anew, but for a look that failed."
  (when (and romacs-hover--look (not (romacs-hover--look-failure romacs-hover--look)))
    (romacs-hover--drop)))

(defun romacs-hover-guard (function &rest args)
  "Call FUNCTION with ARGS for the look that stands; it may not ask anything.
An error in it goes on and is that look's failure; however else it is left,
that look is forgotten.  Another look that stands by then is let be."
  (let ((look romacs-hover--look) (inhibit-interaction t) (failure nil) (ended nil))
    (unwind-protect
        (condition-case error (prog1 (apply function args) (setq ended t))
          (error (setq failure error)
                 (signal (car error) (cdr error))))
      (when (and look (not ended) (eq look romacs-hover--look))
        (romacs-hover--drop failure)))))

(defun romacs-hover--scrolled (window _start)
  "Forget what the last look found in WINDOW, now scrolled."
  (when (and romacs-hover--look (eq window (romacs-hover--look-window romacs-hover--look)))
    (romacs-hover-forget)))

(defun romacs-hover--help (look over)
  "The help to show for LOOK at OVER: nil for none, t when it is void.
Input, a command or a change of the text or its window voids it while its
function runs."
  (let ((help (romacs-hover--look-help look)))
    (cond ((stringp help) help)
          ((eq (setq help (romacs-hover--call look)) t) t)
          ((and (eq look romacs-hover--look)
                (let ((now (romacs-hover--at over)))
                  (and (romacs-hover--same-p look now)
                       (eql (romacs-hover--look-tick look) (romacs-hover--look-tick now)))))
           help)
          (t t))))

(defun romacs-hover--tell (look over)
  "Show the help of LOOK, at OVER, unless something overtakes it."
  (let ((help (romacs-hover--help look over)))
    (cond ((stringp help) (romacs-hover--show help))
          ((and help (eq look romacs-hover--look)) (romacs-hover-forget)))))

(defun romacs--pointer-look (over)
  "Show the help of what is at OVER, (FRAME X . Y) or nil, or hide the last one's.
Return nil when it is what the last look found."
  (save-match-data
    (let ((look (condition-case error (romacs-hover--at over)
                  (error (romacs-hover--look :failure error)))))
      (unless (romacs-hover--stands-p look)
        (romacs-hover-forget)
        (setq romacs-hover--look look)
        (cond ((null look))
              ((romacs-hover--look-failure look) (romacs-hover--report (romacs-hover--look-failure look)))
              (t (romacs-hover--watch t)
                 (condition-case error (romacs-hover-guard #'romacs-hover--tell look over)
                   (error (romacs-hover--report error)))))
        t))))

(provide 'romacs-hover)

;;; romacs-hover.el ends here
