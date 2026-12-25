;;; romacs-hover.el --- Help for what the pointer is over  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; The host calls `romacs--pointer-look' when the pointer came to another
;; place, at most every 50 ms, and never while it rests
;; (crates/romacs-vm-gui/src/hover.rs).  A look compares the `help-echo'
;; there, as it is written, and the stretch of text that carries it with
;; the last look's.  Only when they differ is a function in it called and
;; the help told to `show-help-function'.

;;; Code:

(declare-function romacs--pointer-over "prims/animate.rs" ())
(declare-function romacs--band-string-at "keyboard" (position))
(declare-function mouse-fixup-help-message "mouse" (msg))
(defvar mode-line-default-help-echo)

(defvar romacs-hover--found nil
  "What the last look found, or nil: (HELP WHERE START END WINDOW OBJECT POS).
HELP is the `help-echo' as written, WHERE its buffer, overlay or
window's band, and START to END the stretch it is on.  WINDOW, OBJECT
and POS are what a function in it is called with.")

(defun romacs-hover--in-string (help where window string index)
  "What a look finds at INDEX of STRING in WINDOW's WHERE: its HELP."
  (list help where
        (or (previous-single-property-change (min (1+ index) (length string)) 'help-echo string) 0)
        (or (next-single-property-change index 'help-echo string) (length string))
        window string index))

(defun romacs-hover--in-band (window position)
  "What a look finds at POSITION in one of WINDOW's bands."
  (pcase-let ((area (posn-area position))
              (`(,string . ,index) (condition-case nil (romacs--band-string-at position) (error nil))))
    (when string
      (when-let* ((help (or (get-text-property index 'help-echo string)
                            (and (eq area 'mode-line)
                                 (buffer-local-value 'mode-line-default-help-echo (window-buffer window))))))
        (romacs-hover--in-string help area window string index)))))

(defun romacs-hover--in-text (window pos)
  "What a look finds at POS of the current buffer, shown in WINDOW.
The stretch ends with its line, whatever the buffer's size."
  ;; Past a line's last character the pointer is over no text.
  (unless (memq (char-after pos) '(nil ?\n))
    (pcase-let ((`(,help . ,overlay) (get-char-property-and-overlay pos 'help-echo window)))
      (cond ((null help) nil)
            (overlay (list help overlay (overlay-start overlay) (overlay-end overlay) window overlay pos))
            (t (save-excursion
                 (goto-char pos)
                 (list help (current-buffer)
                       (previous-single-char-property-change (1+ pos) 'help-echo nil (pos-bol))
                       (next-single-char-property-change pos 'help-echo nil (pos-eol))
                       window (current-buffer) pos)))))))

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
  (pcase-let ((`(,help ,where ,start ,end ,window . ,_) a) (`(,help2 ,where2 ,start2 ,end2 ,window2 . ,_) b))
    (and (eq window window2) (eq where where2) (eql start start2) (eql end end2)
         (or (eq help help2) (and (stringp help) (stringp help2) (string= help help2))))))

(defun romacs-hover--call (found)
  "The text FOUND's function or form gives, or t when input came first.
An error in it goes to *Messages* and gives no text."
  (pcase-let ((`(,help ,_ ,_ ,_ ,window ,object ,pos) found) (text nil))
    (if (while-no-input
          (setq text (condition-case error
                         (save-current-buffer
                           (if (functionp help) (funcall help window object pos) (eval help t)))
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

(defun romacs-hover--gone (&rest _)
  "Hide the help: the windows are no longer as the look found them."
  (romacs-hover--watch nil)
  (romacs-hover--show nil))

(defun romacs-hover--scrolled (window _start)
  "Hide the help if WINDOW, now scrolled, shows what it is for."
  (when (eq window (nth 4 romacs-hover--found)) (romacs-hover--gone)))

(defun romacs-hover--watch (on)
  "Follow the windows while ON, a help being shown or waiting to."
  (dolist (hook '((window-state-change-hook . romacs-hover--gone) (window-scroll-functions . romacs-hover--scrolled)))
    (if on (add-hook (car hook) (cdr hook)) (remove-hook (car hook) (cdr hook)))))

(defun romacs--pointer-look ()
  "Show the help of what the pointer is over, or hide the last one's.
Return nil when it is what the last look found."
  (save-match-data
    (let ((found (romacs-hover--at (romacs--pointer-over))))
      (unless (romacs-hover--same-p found romacs-hover--found)
        (let ((help (if (stringp (car found)) (car found) (and found (romacs-hover--call found)))))
          ;; A look that input ended found nothing: the next one asks again.
          (setq romacs-hover--found (and (not (eq help t)) found))
          (romacs-hover--watch (stringp help))
          ;; The same words on another stretch are another tip, by it.
          (romacs-hover--show nil)
          (when (stringp help) (romacs-hover--show help))
          t)))))

(provide 'romacs-hover)

;;; romacs-hover.el ends here
