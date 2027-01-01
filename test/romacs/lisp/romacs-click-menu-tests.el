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

(defun romacs-click-menu-tests--lines (text)
  "TEXT's lines as painted, with the right margin and stretches as spaces."
  (mapcar (lambda (line)
            (setq line (concat line " "))
            (if-let* ((at (text-property-not-all 0 (length line) 'display nil line))
                      (end (car-safe (plist-get (cdr-safe (get-text-property at 'display line)) :align-to))))
                (concat (substring line 0 at) (make-string (- end (string-pixel-width (substring line 0 at))) ?\s) (substring line (1+ at)))
              line))
          (split-string text "\n" t)))

(ert-deftest romacs-click-menu-shows-what-the-keymap-says ()
  (let ((map (make-sparse-keymap "Title")) (romacs-click-menu-glyphs '((on . "x") (submenu . ">"))) (state t))
    (dolist (entry `((end menu-item "--")
                     (sub "More" keymap (deep "Deep" . ignore))
                     (rule-2 menu-item "--") (rule-1 menu-item "--")
                     (off menu-item "Off" ignore :button (:toggle . nil) :keys "Z")
                     ;; A rule nobody is to see parts nothing.
                     (hidden-rule menu-item "--" nil :visible nil)
                     (on menu-item "On" ignore :button (:toggle . state) :enable nil)
                     (note menu-item "Note" nil)
                     (gone menu-item "Gone" ignore :visible nil)
                     (start menu-item "--")))
      (define-key map (vector (car entry)) (cdr entry)))
    (dlet ((state state))
      (let* ((rows (romacs-click-menu--rows map))
             (lines (romacs-click-menu-tests--lines (car (romacs-click-menu--text rows 40)))))
        (should (equal (mapcar #'substring-no-properties lines)
                       (list " Title      " "   Note     " " x On       " "   Off    Z "
                             (substring-no-properties (concat " " (romacs-ui-rule :width 10) " "))
                             "   More   > ")))
        ;; A no-command note uses the hint face; an unavailable command stays dimmer.
        (should (eq (get-text-property 3 'face (nth 1 lines)) 'romacs-popup-also))
        (should-not (get-text-property 0 'romacs-click-menu-row (nth 1 lines)))
        (should (eq (get-text-property 3 'face (nth 2 lines)) 'romacs-click-menu-disabled))
        (should (eq (get-text-property 1 'face (car (romacs-click-menu--text (romacs-click-menu--rows '("" ("" "Plain note"))) 40)))
                    'romacs-popup-also))
        ;; No row is wider than the room, and none loses its keys.
        (dolist (line (romacs-click-menu-tests--lines (car (romacs-click-menu--text rows 9))))
          (should (<= (string-width line) 9)))
        ;; A title has no room for a state, so none is kept for it.
        (should (= (cdr (romacs-click-menu--text (cons (romacs-click-menu--row :kind 'title :label "A longer title") rows) 40)) 16))
        (should (equal (mapcar #'romacs-click-menu-row-path
                               (romacs-click-menu--keymap-rows (romacs-click-menu-row-content (car (last rows))) '(sub)))
                       '((sub deep))))))))

;; A font can paint an emoji wider than its two columns, and a face or a
;; display property any text: the menu cut the label's end off, and the keys
;; stood askew.
(ert-deftest romacs-click-menu-is-as-wide-as-its-rows-are-painted ()
  (dolist (label (list "🎉🚀🐛 release" (propertize "release" 'tall t)))
    (cl-letf* ((rows (romacs-click-menu--rows `(keymap (a menu-item ,label ignore :keys "Z") (b menu-item "Plain" ignore :keys "Y"))))
               ((symbol-function 'string-pixel-width)
                (lambda (text &rest _)
                  (+ (string-width text)
                     (cl-loop for at below (length text)
                              count (or (> (aref text at) #xffff) (get-text-property at 'tall text)))))))
      (pcase-let* ((`(,text . ,width) (romacs-click-menu--text rows 40)) (lines (romacs-click-menu-tests--lines text)))
        (should (string-search label (car lines)))
        (should (equal (mapcar #'string-pixel-width lines) (list width width))))
      ;; Without the room the label is cut, not its keys.
      (let ((lines (romacs-click-menu-tests--lines (car (romacs-click-menu--text rows 14)))))
        (should (equal (mapcar #'string-pixel-width lines) '(14 14)))
        (should (string-match-p "\\` [🎉r].*… +Z \\'" (car lines)))
        (should (eq (get-text-property (string-search "…" (car lines)) 'face (car lines)) 'romacs-complete-name))))))

(ert-deftest romacs-click-menu-cuts-keys-wider-than-the-menu ()
  (let* ((row (romacs-click-menu--row :kind 'item :label "Open" :keys "C-x C-longer-than-it" :enabled t))
         (text (car (romacs-click-menu--text (list row) 12))))
    (should (string-suffix-p "C-x C-long…\n" text))
    (should (equal (get-text-property (text-property-not-all 0 (length text) 'display nil text) 'display text) '(space :align-to (0))))))

;; One column was dropped a measurement, from as many as the room has: 150 of
;; them for a short label with a wide display space.
(ert-deftest romacs-click-menu-cuts-a-label-to-the-longest-that-fits ()
  (let* ((calls 0) (painted (symbol-function 'string-pixel-width)))
    (cl-letf (((symbol-function 'string-pixel-width) (lambda (&rest args) (cl-incf calls) (apply painted args))))
      (should (equal (romacs-click-menu--cut (concat "Short label" (propertize " " 'display '(space :width (200)))) 150 1)
                     "Short labe…"))
      (should (= (string-width (romacs-click-menu--cut (make-string 200 ?🎉) 61 1)) 61))
      (should (< calls 8)))))

(ert-deftest romacs-click-menu-shows-no-click-as-a-key ()
  "The fringe's name comes before its click."
  (cl-letf (((symbol-function 'romacs-click-menu-tests--act) (lambda () (interactive))))
    (with-temp-buffer
      (use-local-map (define-keymap "<left-fringe> <mouse-1>" 'romacs-click-menu-tests--act))
      (should-not (romacs-click-menu--keys 'romacs-click-menu-tests--act nil))
      (keymap-local-set "C-c C-x" 'romacs-click-menu-tests--act)
      (should (equal (romacs-click-menu--keys 'romacs-click-menu-tests--act nil) "C-c C-x")))))

(ert-deftest romacs-click-menu-shows-the-keys-of-a-remapped-command ()
  (with-temp-buffer
    (org-mode)
    (should (equal (romacs-click-menu--keys 'org-kill-line nil) "C-k"))))

(ert-deftest romacs-click-menu-selection-reaches-the-right-margin-on-every-row ()
  "The selection extends through the newline, even on the last row."
  (dolist (count '(1 2))
    (with-temp-buffer
      (romacs-click-menu-mode)
      (let ((inhibit-read-only t)
            (rows (make-list count (romacs-click-menu--row :kind 'item :label "Open"))))
        (insert (car (romacs-click-menu--text rows 30))))
      (goto-char (point-min))
      (romacs-click-menu--follow)
      (dotimes (_ count)
        (should (eq (char-before (overlay-end romacs-click-menu--selection)) ?\n))
        (romacs-click-menu-next)))))

(ert-deftest romacs-click-menu-marks-the-edges-that-cut-it ()
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (let* ((romacs-click-menu-glyphs '((above . "A") (below . "B"))) (height (window-body-height)) (rows (+ height 5)))
        (insert (mapconcat (lambda (n) (format " %d " n)) (number-sequence 1 rows) "\n"))
        (cl-flet ((marks (from)
                    (romacs-click-menu--edges (selected-window) (progn (goto-char (point-min)) (pos-bol from)))
                    (sort (mapcar (lambda (mark) (list (line-number-at-pos (overlay-start mark)) (string-trim (overlay-get mark 'display))))
                                  (overlays-in (point-min) (point-max)))
                          :key #'car)))
          (should (equal (marks 1) `((,height "B"))))
          (should (equal (marks 3) `((3 "A") (,(+ height 2) "B"))))
          (should (equal (marks 6) '((6 "A"))))
          ;; A last row taller than the menu: the one above it is not shown.
          (cl-letf (((symbol-function 'window-text-pixel-size) (lambda (&rest _) (cons 1 (1+ height)))))
            (should (equal (marks rows) `((,rows "A"))))))))))

(ert-deftest romacs-click-menu-keeps-a-column-for-its-marks-only-when-cut ()
  (cl-flet ((shown (count)
              (with-temp-buffer
                (romacs-click-menu-mode)
                (setq romacs-click-menu--place '(0 . 0))
                (let (columns (label (make-string 18 ?a)))
                  (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) '(20 . 5)))
                            ((symbol-function 'romacs-layer-text-size)
                             (lambda (_buffer width lines)
                               ;; The selected row's face is a line taller.
                               (cons width (min lines (+ (count-lines (point-min) (point-max))
                                                         (length (overlays-in (point-min) (point-max))))))))
                            ((symbol-function 'romacs-popup-show) (lambda (&rest args) (setq columns (plist-get (cddr args) :columns)) nil)))
                    (romacs-click-menu--show (mapcar (lambda (_) (romacs-click-menu--row :kind 'item :label label)) (number-sequence 1 count))))
                  (list columns (and (string-search label (buffer-string)) t))))))
    (should (equal (shown 4) '(20 t)))
    (should (equal (shown 5) '(20 nil)))))

(ert-deftest romacs-click-menu-stays-whole-in-the-frame ()
  (cl-letf (((symbol-function 'frame-pixel-width) (lambda (&rest _) 1000))
            ((symbol-function 'romacs-chrome-top) (lambda (&rest _) 20))
            ((symbol-function 'romacs-chrome-bottom) (lambda (&rest _) 700))
            (romacs-layer-margin 10))
    (should (equal (romacs-click-menu--at '(50 . 100) 200 300) '(50 . 100)))
    (should (equal (romacs-click-menu--at '(950 . 600) 200 300) '(790 . 300)))
    (should (equal (romacs-click-menu--at '(50 . 300) 200 500) '(50 . 200)))
    (should (equal (romacs-click-menu--at '(50 . 300) 200 900) '(50 . 20)))))

(ert-deftest romacs-click-menu-dismiss-respects-origin ()
  "Query and dismissal match only a click menu belonging to the given buffer."
  (let ((origin (generate-new-buffer " *origin*"))
        (other (generate-new-buffer " *other*"))
        (floater (generate-new-buffer " *floater*"))
        (menu (generate-new-buffer " *menu*"))
        dismissed)
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-popup-dismiss) (lambda (&optional b) (push b dismissed))))
          (let ((romacs-floater--keys-buffer floater))
            (should-not (romacs-click-menu-active-p))
            (should-not (romacs-click-menu-dismiss origin))
            (should-not dismissed))
          (with-current-buffer menu
            (romacs-click-menu-mode)
            (setq romacs-click-menu--origin (cons (selected-window) other)))
          (let ((romacs-floater--keys-buffer menu))
            (should (romacs-click-menu-active-p))
            (should-not (romacs-click-menu-active-p origin))
            (should-not (romacs-click-menu-dismiss origin))
            (should-not dismissed)
            (should (romacs-click-menu-active-p other))
            (should (romacs-click-menu-dismiss other))
            (should (equal dismissed (list menu)))))
      (kill-buffer origin) (kill-buffer other) (kill-buffer floater) (kill-buffer menu))))

(provide 'romacs-click-menu-tests)
;;; romacs-click-menu-tests.el ends here
