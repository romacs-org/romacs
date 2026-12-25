;;; dump.el --- GNU faces as a truecolour display shows them  -*- lexical-binding: t -*-
;;
;; Regenerate with tests/gnu/regenerate-rum.sh, which loads this in an isolated
;; `emacs -Q --batch'.
;;
;; REGIME.  -Q --batch gives GNU a terminal frame, so `face-spec-choose'
;; would pick tty/mono branches.  Romacs shows a graphical truecolour
;; display, so for a like-for-like comparison we tell GNU's *display
;; predicates* the same thing and nothing else: the
;; window system, the colour count, the display class, `supports', exact
;; colour values and the background mode.  Spec selection, theme application
;; (enable-theme -> face-spec-recalc -> set-face-attribute ->
;; internal-set-lisp-face-attribute) and inheritance resolution
;; (`face-attribute' with INHERIT `default') are GNU's own code, unmodified.

(defvar s86-packages
  '(diff-mode org-faces compile whitespace info dired flymake ediff-init
    message shr eww cus-edit ansi-color ibuffer)
  "Packages whose faces widen the comparison corpus.")

(advice-add 'window-system :override (lambda (&optional _frame) 'pgtk))
(advice-add 'display-color-cells :override (lambda (&optional _d) 16777216))
(advice-add 'display-graphic-p :override (lambda (&optional _d) t))
;; A truecolour display returns exact values; with `window-system' answering
;; pgtk, the real `color-values' would ask the absent window system.
(advice-add 'color-values :override
            (lambda (color &optional _frame)
              (or (color-values-from-color-spec color)
                  (tty-color-standard-values (downcase color)))))
(advice-add 'display-supports-face-attributes-p :override
            (lambda (&rest _) t))

;; GNU's own `frame-set-background-mode' (run from set-face-attribute on the
;; default face) queries the real terminal.  It is inhibited; the mode is
;; recomputed below with GNU's `frame-background-mode' / `color-dark-p'
;; logic, then every face is recalculated, which is what
;; frame-set-background-mode does on a graphical frame.
(setq inhibit-frame-set-background-mode t)

(defun s86--set-mode (mode)
  (modify-frame-parameters nil `((display-type . color)
                                 (background-mode . ,mode))))

(defun s86--plist (face inherit &optional skip)
  "FACE's attributes as a plist.
SKIP `all' keeps every value; a plist omits values `equal' to its own;
nil omits `unspecified' values."
  (let (out)
    (dolist (pair face-attribute-name-alist)
      (let* ((attr (car pair))
             (v (condition-case err (face-attribute face attr nil inherit)
                  (error (list 's86-error err)))))
        (unless (cond ((eq skip 'all) nil)
                      (skip (equal v (plist-get skip attr)))
                      (t (eq v 'unspecified)))
          (setq out (cons v (cons attr out))))))
    (nreverse out)))

(defun s86--bg-mode ()
  (or frame-background-mode
      (let* ((bg (face-attribute 'default :background nil 'default))
             (rgb (and (stringp bg) (color-values bg))))
        (cond ((null rgb) 'light)
              ((color-dark-p (mapcar (lambda (c) (/ c 65535.0)) rgb)) 'dark)
              (t 'light)))))
