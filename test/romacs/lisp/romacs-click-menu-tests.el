;;; romacs-click-menu-tests.el --- Tests for the menus clicks open  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-click-menu)

(ert-deftest romacs-click-menu-a-click-on-a-keymap-ends-its-keys ()
  "A command's click bound to a keymap asks for a menu; read again with
the choice behind it, it is that item's prefix."
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (insert "text")
      (romacs--pointer-name nil 1 "down-mouse-3")
      (use-local-map (define-keymap "<down-mouse-3>" (define-keymap "<sub>" (define-keymap "<item>" #'forward-char))))
      (let ((click (list 'down-mouse-3 (list (selected-window) 2 '(16 . 5) 100))))
        (let ((unread-command-events (list click)))
          (should (equal (romacs--read-key-sequence nil t nil) (vector click)))
          (should (eq romacs--key-sequence-command 'romacs-click-menu)))
        (let ((unread-command-events (mapcar (lambda (event) (cons 'no-record event)) (list click 'sub 'item))))
          (should (equal (romacs--read-key-sequence nil t nil) (vector click 'sub 'item)))
          (should (eq romacs--key-sequence-command 'forward-char)))
        ;; An area's name before its click is no menu yet.
        (let* ((map (define-keymap "<mode-line> <down-mouse-3>" #'forward-char))
               (click (list 'down-mouse-3 (list (selected-window) 'mode-line '(16 . 5) 100)))
               (unread-command-events (list click)))
          (use-local-map map)
          (should (equal (romacs--read-key-sequence nil t nil) (vector 'mode-line click)))
          (should (eq romacs--key-sequence-command 'forward-char)))
        ;; `read-key-sequence' asks for keys, not for a command.
        (use-local-map (define-keymap "<down-mouse-3>" (define-keymap "<sub>" (define-keymap "<item>" #'forward-char))))
        (let ((unread-command-events (list click 'sub 'item)))
          (should (equal (read-key-sequence-vector nil) (vector click 'sub 'item))))))))

(ert-deftest romacs-click-menu-shows-what-the-keymap-says ()
  (let ((map (make-sparse-keymap "Title")) (romacs-click-menu-glyphs '((on . "x") (submenu . ">"))) (state t))
    (dolist (entry `((end menu-item "--")
                     (sub "More" keymap (deep "Deep" . ignore))
                     (rule-2 menu-item "--") (rule-1 menu-item "--")
                     (off menu-item "Off" ignore :button (:toggle . nil) :keys "Z")
                     ;; A rule nobody is to see parts nothing.
                     (hidden-rule menu-item "--" nil :visible nil)
                     (on menu-item "On" ignore :button (:toggle . state) :enable nil)
                     (gone menu-item "Gone" ignore :visible nil)
                     (start menu-item "--")))
      (define-key map (vector (car entry)) (cdr entry)))
    (dlet ((state state))
      (let ((rows (romacs-click-menu--rows map)))
        (should (equal (split-string (substring-no-properties (car (romacs-click-menu--text rows 40))) "\n")
                       (list " Title" " x On       " "   Off    Z "
                             (substring-no-properties (concat " " (romacs-ui-rule :width 10)))
                             "   More   > ")))
        ;; No row is wider than the room, and none loses its keys.
        (dolist (line (split-string (car (romacs-click-menu--text rows 9)) "\n"))
          (should (<= (string-width line) 9)))
        (should (equal (mapcar #'romacs-click-menu-row-path
                               (romacs-click-menu--keymap-rows (romacs-click-menu-row-content (car (last rows))) '(sub)))
                       '((sub deep))))))))

(ert-deftest romacs-click-menu-stays-whole-in-the-frame ()
  (cl-letf (((symbol-function 'frame-pixel-width) (lambda (&rest _) 1000))
            ((symbol-function 'romacs-chrome-top) (lambda (&rest _) 20))
            ((symbol-function 'romacs-chrome-bottom) (lambda (&rest _) 700))
            (romacs-layer-margin 10))
    (should (equal (romacs-click-menu--at '(50 . 100) 200 300) '(50 . 100)))
    (should (equal (romacs-click-menu--at '(950 . 600) 200 300) '(790 . 300)))
    (should (equal (romacs-click-menu--at '(50 . 300) 200 500) '(50 . 200)))
    (should (equal (romacs-click-menu--at '(50 . 300) 200 900) '(50 . 20)))))

(provide 'romacs-click-menu-tests)
;;; romacs-click-menu-tests.el ends here
