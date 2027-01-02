;;; romacs-list-tests.el --- Lists of rows -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'cl-lib)
(require 'romacs-list)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-test-selection))
(require 'romacs-working)

(declare-function romacs--run-window-change-functions "window-change")

;;; A list of fruit by colour: groups, a level per colour, a live column

(defvar romacs-list-tests--fruit nil "(ID COLOUR RIPE) of each fruit the test list shows.")
(defvar romacs-list-tests--drawn 0 "How many times the test list was drawn.")

(defun romacs-list-tests--rows ()
  "The test list's rows: per colour, its row then its fruit; in a colour's
level, that colour's alone."
  (let ((level romacs-list-level) (rows nil))
    (dolist (colour (delete-dups (mapcar #'cadr romacs-list-tests--fruit)))
      (when (or (null level) (equal level colour))
        (push (list :kind 'colour :id colour) rows)
        (dolist (fruit romacs-list-tests--fruit)
          (when (equal (cadr fruit) colour)
            (push (list :kind 'fruit :id (car fruit) :ripe (nth 2 fruit)) rows)))))
    (nreverse rows)))

(defun romacs-list-tests-name (row) (symbol-name (plist-get row :id)))
(defun romacs-list-tests-ripe (row) (if (plist-get row :ripe) "ripe" "raw"))
(put 'romacs-list-tests-ripe 'romacs-list-live t)

(defvar romacs-list-tests--columns '((romacs-list-tests-name . fill) (romacs-list-tests-ripe . 4)))

(defun romacs-list-tests--line (row width)
  (if (eq (plist-get row :kind) 'colour)
      (format "# %s" (plist-get row :id))
    (romacs-list-cells romacs-list-tests--columns row width "  " t)))

(defun romacs-list-tests--redraw (&optional _changed)
  (cl-incf romacs-list-tests--drawn)
  (romacs-list-render (current-buffer) (romacs-list-tests--rows) 20))

(define-derived-mode romacs-list-tests-mode romacs-list-mode "Fruit"
  "A list for the tests."
  (setq-local romacs-list-redraw-function #'romacs-list-tests--redraw
              romacs-list-line-function #'romacs-list-tests--line
              romacs-list-group-kind 'colour
              romacs-list-empty-function (lambda () "No fruit.")
              romacs-list-hint-function (lambda (width) (substring "n next  p previous  q quit" 0 (min width 26)))
              romacs-list-banner t
              romacs-list-live-function (lambda (rows) (cl-some (lambda (row) (eq (plist-get row :ripe) 'now)) rows))
              romacs-list-fresh-function
              (lambda (row) (plist-put (copy-sequence row) :ripe (nth 2 (assq (plist-get row :id) romacs-list-tests--fruit))))))

(defmacro romacs-list-tests--with (fruit &rest body)
  "BODY in a drawn test list of FRUIT."
  (declare (indent 1))
  `(let ((romacs-list-tests--fruit ,fruit) (romacs-list-tests--drawn 0))
     (with-temp-buffer
       (romacs-list-tests-mode)
       (funcall romacs-list-redraw-function)
       ,@body)))

(defun romacs-list-tests--lines ()
  (split-string (buffer-substring-no-properties (point-min) (point-max)) "\n"))

(defun romacs-list-tests--at () (plist-get (romacs-list-row) :id))

(ert-deftest romacs-list-draws-a-banner-groups-with-rules-between-and-hints ()
  (romacs-list-tests--with '((apple red nil) (cherry red t) (lime green nil))
    (let ((lines (romacs-list-tests--lines)))
      ;; Nothing live: the banner is a crisp rule, as between groups.
      (should (equal (car lines) (make-string 20 ?─)))
      (should (equal (cdr lines)
                     '("# red" "  apple         raw " "  cherry        ripe"
                       "────────────────────" "# green" "  lime          raw "
                       "n next  p previous  "))))
    (should (equal (get-text-property (point-min) 'display) '(space :width 20 :rule hairline)))
    (should (eq (get-text-property (point-min) 'face) 'romacs-list-rule))
    (should (equal (romacs-list-shown-rows) (romacs-list-tests--rows)))
    ;; Shown anew: point on the first row.
    (should (eq (romacs-list-tests--at) 'red))))

(ert-deftest romacs-list-empty-mark-goes-before-the-empty-text ()
  (romacs-list-tests--with nil
    (setq-local romacs-list-empty-mark t)
    (funcall romacs-list-redraw-function)
    ;; A blank line of room under the banner, then the mark and the text.
    (should (equal (seq-take (cdr (romacs-list-tests--lines)) 2) '("" " R⠀ No fruit.")))
    ;; A second line of empty text starts where the first's text does.
    (setq-local romacs-list-empty-function (lambda () "No fruit.\nPick some."))
    (funcall romacs-list-redraw-function)
    (should (equal (seq-take (cddr (romacs-list-tests--lines)) 2) '(" R⠀ No fruit." "    Pick some.")))
    ;; The film was accepted.
    (goto-char (point-min))
    (search-forward "R⠀")
    (should (get (get-text-property (match-beginning 0) 'romacs-film) 'romacs-film))))

(ert-deftest romacs-list-says-so-with-no-rows-and-shows-no-banner-when-told ()
  (romacs-list-tests--with nil
    (should (equal (cdr (romacs-list-tests--lines)) '("No fruit." "n next  p previous  ")))
    (should-not (romacs-list-row)))
  (let ((romacs-list-tests--fruit '((apple red nil))))
    (with-temp-buffer
      (romacs-list-tests-mode)
      (setq-local romacs-list-banner nil)
      (funcall romacs-list-redraw-function)
      (should (equal (car (romacs-list-tests--lines)) "# red")))))

(ert-deftest romacs-list-moves-by-row-past-rules-and-keeps-its-row ()
  (romacs-list-tests--with '((apple red nil) (cherry red t) (lime green nil) (kiwi green nil))
    (romacs-list-next 3)
    (should (eq (romacs-list-tests--at) 'green))
    (call-interactively (key-binding (kbd "C-p")))
    (should (eq (romacs-list-tests--at) 'cherry))
    (romacs-list-next 10)
    (should (eq (romacs-list-tests--at) 'kiwi))
    (romacs-list-previous 10)
    (should (eq (romacs-list-tests--at) 'red))
    ;; A fruit lands above: point stays on its row.
    (romacs-list-goto 'lime)
    (push '(fig red nil) romacs-list-tests--fruit)
    (revert-buffer)
    (should (eq (romacs-list-tests--at) 'lime))
    (should (romacs-list--find 'fig))
    ;; Its row gone: point keeps its line.
    (setq romacs-list-tests--fruit (assq-delete-all 'lime romacs-list-tests--fruit))
    (funcall romacs-list-redraw-function)
    (should (eq (romacs-list-tests--at) 'kiwi))))

(ert-deftest romacs-list-enters-a-level-and-comes-back-to-it ()
  (romacs-list-tests--with '((apple red nil) (lime green nil) (kiwi green nil))
    (romacs-list-enter 'green)
    (should (equal (mapcar (lambda (row) (plist-get row :id)) (romacs-list-shown-rows)) '(green lime kiwi)))
    ;; Entered: on its first row, its heading.
    (should (eq (romacs-list-tests--at) 'green))
    (romacs-list-up)
    (should-not romacs-list-level)
    (should (eq (romacs-list-tests--at) 'green))
    (should-error (romacs-list-up) :type 'user-error)
    ;; Drawn anew in a level: past its heading, on its first row.
    (setq romacs-list-level 'green)
    (let ((inhibit-read-only t)) (erase-buffer))
    (funcall romacs-list-redraw-function)
    (should (eq (romacs-list-tests--at) 'lime))))

(ert-deftest romacs-list-cells-fill-their-width-and-cut-from-the-end ()
  (let ((row '(:id banana :ripe t)))
    (should (equal (substring-no-properties (romacs-list-cells romacs-list-tests--columns row 20 "  ")) "  banana        ripe"))
    ;; Live: the live column says so; still: none does.
    (let ((line (romacs-list-cells romacs-list-tests--columns row 20 "  " t)))
      (should (equal (get-text-property 16 'romacs-list-live line) '(romacs-list-tests-ripe 4)))
      (should-not (get-text-property 2 'romacs-list-live line)))
    (should-not (text-property-not-all 0 20 'romacs-list-live nil (romacs-list-cells romacs-list-tests--columns row 20 "  ")))
    ;; Too narrow for every column: cut, and still.
    (let ((line (romacs-list-cells romacs-list-tests--columns row 10 "  " t)))
      (should (= (string-width line) 10))
      (should-not (text-property-not-all 0 (length line) 'romacs-list-live nil line))))
  (should (equal (romacs-list-cell "abc" 5) "abc  "))
  (should (= (string-width (romacs-list-cell "abcdefgh" 5)) 5)))

(ert-deftest romacs-list-asks-its-live-cells-again-while-it-shows ()
  (romacs-list-tests--with '((apple red nil) (cherry red t))
    (let ((before (buffer-string)))
      (setf (nth 2 (assq 'apple romacs-list-tests--fruit)) t)
      (setq romacs-list--ticker (run-at-time 3600 nil #'ignore))
      (cl-letf (((symbol-function 'romacs-list-windows) (lambda (_) (list (selected-window)))))
        (romacs-list--tick (current-buffer)))
      (should (string-search "apple         ripe" (buffer-string)))
      (should (= (length before) (length (buffer-string))))
      (should (= romacs-list-tests--drawn 1))
      (should romacs-list--ticker)
      ;; Not shown: the clock stops.
      (romacs-list--tick (current-buffer))
      (should-not romacs-list--ticker))))

(ert-deftest romacs-list-banner-has-a-working-mark-only-while-live ()
  (romacs-list-tests--with '((apple red nil))
    (let ((rule (car (romacs-list-tests--lines))))
      (should-not (get-text-property 1 'romacs-film))
      (setq romacs-list-tests--fruit '((apple red now)))
      (funcall romacs-list-redraw-function)
      (should (get-text-property 1 'romacs-film))
      ;; As wide as the rule alone.
      (should (= (string-width (car (romacs-list-tests--lines))) (string-width rule)))
      ;; Too narrow for both, the rule alone.
      (should (equal (mapcar (lambda (width) (string-width (string-trim-right (romacs-list--banner 'running width) "\n"))) '(1 4 5))
                     '(1 4 5)))
      (setq romacs-list-tests--fruit '((apple red nil)))
      (funcall romacs-list-redraw-function)
      (should-not (get-text-property 1 'romacs-film)))))

(ert-deftest romacs-list-window-hooks-draw-only-lists ()
  (save-window-excursion
    (romacs-list-tests--with '((apple red nil))
      (let ((list (current-buffer)))
        (set-window-buffer (selected-window) list)
        (romacs-list--shown-in (selected-window))
        (should (= romacs-list-tests--drawn 2))
        ;; As wide as it was drawn: not again.
        (cl-letf (((symbol-function 'romacs-list-columns) (lambda (_) 20)))
          (romacs-list--resized (selected-window)))
        (should (= romacs-list-tests--drawn 2))
        (cl-letf (((symbol-function 'romacs-list-columns) (lambda (_) 30)))
          (romacs-list--resized (selected-window)))
        (should (= romacs-list-tests--drawn 3))
        (with-temp-buffer
          (insert "the user's text")
          (set-window-buffer (selected-window) (current-buffer))
          (romacs-list--shown-in (selected-window))
          (romacs-list--resized (selected-window))
          (should (equal (buffer-string) "the user's text"))
          (should (= romacs-list-tests--drawn 3)))))))

(ert-deftest romacs-list-enters-on-its-heading-with-no-banner ()
  (let ((romacs-list-tests--fruit '((apple red nil) (lime green nil))))
    (with-temp-buffer
      (romacs-list-tests-mode)
      (setq-local romacs-list-banner nil)
      (funcall romacs-list-redraw-function)
      (romacs-list-enter 'green)
      (should (eq (romacs-list-tests--at) 'green)))))

(ert-deftest romacs-list-stops-its-clock-when-it-leaves-its-mode ()
  (romacs-list-tests--with '((apple red now))
    (let ((timer (run-at-time 3600 1 #'ignore)))
      (setq romacs-list--ticker timer)
      (fundamental-mode)
      (should-not (memq timer timer-list)))))

(ert-deftest romacs-list-shown-first-puts-each-window-on-its-first-row ()
  (save-window-excursion
    (let ((romacs-list-tests--fruit '((apple red nil))) (romacs-list-tests--drawn 0))
      (with-temp-buffer
        (romacs-list-tests-mode)
        (set-window-buffer (selected-window) (current-buffer))
        (funcall romacs-list-redraw-function)
        (should (eq (plist-get (save-excursion (goto-char (window-point)) (romacs-list-row)) :id) 'red))))))

(ert-deftest romacs-list-a-window-switching-lists-draws-the-one-it-shows-once ()
  (save-window-excursion
    (let ((romacs-list-tests--fruit '((apple red nil))) (draws nil))
      (let ((one (generate-new-buffer "one")) (two (generate-new-buffer "two")))
        (unwind-protect
            (progn
              (dolist (buffer (list one two))
                (with-current-buffer buffer
                  (romacs-list-tests-mode)
                  (setq-local romacs-list-redraw-function
                              (lambda (&optional _)
                                (push (current-buffer) draws)
                                (setq romacs-list-drawn-width (romacs-list-columns (current-buffer)))))))
              (set-window-buffer (selected-window) one)
              (romacs--run-window-change-functions)
              (setq draws nil)
              ;; The buffer it showed runs its hook too: only TWO draws.
              (set-window-buffer (selected-window) two)
              (romacs--run-window-change-functions)
              (should (equal draws (list two))))
          (kill-buffer one)
          (kill-buffer two))))))

(ert-deftest romacs-list-highlights-unless-its-mode-hook-says-not ()
  (with-temp-buffer
    (romacs-list-tests-mode)
    (should hl-line-mode))
  (let ((romacs-list-tests-mode-hook (list (lambda () (hl-line-mode -1)))))
    (with-temp-buffer
      (romacs-list-tests-mode)
      (should-not hl-line-mode))))

(ert-deftest romacs-list-selects-the-row-at-point ()
  "The highlight is on the row by the end of its command, with a box named
after the row, a selection: in each window that shows it, off a row none."
  (save-window-excursion
    (delete-other-windows)
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (romacs-list-tests-mode)
      (romacs-list-render (current-buffer) '((:kind item :id one) (:kind item :id two)) 24)
      (let ((shown (lambda ()
                     (romacs-list-highlight)
                     (list (overlay-get hl-line-overlay 'face)
                           (plist-get (cdr (overlay-get hl-line-overlay 'romacs-block)) :id)
                           (plist-get (cdr (overlay-get hl-line-overlay 'romacs-block)) :motion)))))
        (romacs-list-goto 'one)
        (should (equal (funcall shown) '(romacs-list-row one selection)))
        (romacs-list-next 1)
        (should (equal (funcall shown) '(romacs-list-row two selection)))
        (let ((mark (make-overlay (pos-bol) (pos-eol))))
          (overlay-put mark 'romacs-list-marked t)
          (should (equal (funcall shown) '(romacs-list-row-marked-active two selection))))
        (goto-char (point-max))
        (should (equal (funcall shown) '(nil nil nil)))
        (romacs-list-goto 'two))
      (let ((list (selected-window)))
        (select-window (split-window))
        (switch-to-buffer "*scratch*")
        (with-current-buffer (window-buffer list)
          (romacs-list-highlight)
          ;; A drawer's list takes its first key out of the selected window.
          (should (equal (overlay-get (cdr (assq list romacs-list--inactive-ovs)) 'romacs-block)
                         '(romacs-block :id two :face romacs-list-row-inactive :radius 0 :motion selection)))
          (romacs-list-inset 6)
          (romacs-list-highlight)
          (should (equal (plist-get (cdr (overlay-get (cdr (assq list romacs-list--inactive-ovs)) 'romacs-block)) :radius) 4)))))))

(ert-deftest romacs-list-highlight-runs-its-hook-in-the-list ()
  "A list that marks its row itself is told after each draw."
  (with-temp-buffer
    (romacs-list-tests-mode)
    (let* ((buffer (current-buffer)) (seen nil))
      (add-hook 'romacs-list-highlight-hook (lambda () (push (current-buffer) seen)) nil t)
      (romacs-list-highlight)
      (should (equal seen (list buffer))))))

(ert-deftest romacs-list-tests-hl-line-loaded-under-a-local-face-keeps-its-default ()
  "hl-line loaded first from a list, whose face is buffer-local, still gives
`hl-line-face' its default: other buffers' highlight never reads it void."
  (let ((file (locate-library "hl-line.el"))
        (saved (default-value 'hl-line-face)))
    (makunbound 'hl-line-face)
    (unwind-protect
        (with-temp-buffer
          (setq-local hl-line-face 'romacs-list-row)
          (load file nil t)
          (should (eq hl-line-face 'romacs-list-row))
          (should (eq (default-value 'hl-line-face) 'hl-line)))
      (set-default 'hl-line-face saved))))

(defun romacs-list-tests--boxes ()
  "The rows at point shown in this buffer: ((WINDOW TEXT FACE) ...), in order."
  (cl-loop for overlay in (sort (overlays-in (point-min) (1+ (point-max))) :key #'overlay-start)
           for block = (cdr (overlay-get overlay 'romacs-block))
           when (eq (plist-get block :motion) 'selection)
           collect (list (overlay-get overlay 'window)
                         (buffer-substring-no-properties (overlay-start overlay) (overlay-end overlay))
                         (plist-get block :face))))

(ert-deftest romacs-list-select-setup-shows-a-row-of-any-view ()
  "In a plain buffer: on the row at point of each window showing it, off it
nothing, after a command, another window's selection, a scroll or a draw."
  (save-window-excursion
    (delete-other-windows)
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (insert "words\n" (propertize "one\n" 'row 1) (propertize "two\n" 'row 2) "more\n")
      (let ((one (selected-window)) (two (split-window)))
        (romacs-list-select-setup
         (lambda (focused _window)
           (when-let* ((row (get-text-property (point) 'row)))
             (list (pos-bol) (1+ (pos-eol)) (list 'romacs-block :id row :face (if focused 'highlight 'shadow))))))
        (set-window-point two (point-min))
        (goto-char 1)
        (run-hooks 'post-command-hook)
        (should-not (romacs-list-tests--boxes))
        (goto-char 8)
        (run-hooks 'post-command-hook)
        (should (equal (romacs-list-tests--boxes) `((,one "one\n" highlight))))
        ;; Another window's point moves with no command there.
        (set-window-point two 12)
        (run-window-scroll-functions two)
        (should (equal (romacs-list-tests--boxes) `((,one "one\n" highlight) (,two "two\n" shadow))))
        (select-window two)
        (run-hook-with-args 'window-selection-change-functions two)
        (should (equal (romacs-list-tests--boxes) `((,one "one\n" shadow) (,two "two\n" highlight))))
        ;; Point leaves the rows: that window's goes, the other's stays.
        (goto-char (point-max))
        (run-hooks 'post-command-hook)
        (should (equal (romacs-list-tests--boxes) `((,one "one\n" shadow))))
        ;; Drawn anew from a timer, the selected window elsewhere.
        (switch-to-buffer "*scratch*")
        (with-current-buffer (window-buffer one)
          (erase-buffer)
          (insert "words\n" (propertize "three\n" 'row 3))
          (set-window-point one 8)
          (romacs-list-highlight)
          (should (equal (romacs-list-tests--boxes) `((,one "three\n" shadow))))
          (fundamental-mode)
          (should-not (romacs-list-tests--boxes)))))))

(ert-deftest romacs-list-a-window-that-goes-leaves-no-row-behind ()
  "A buffer has as many rows at point as windows show it.  The last one may be
closed from elsewhere, which none of the buffer's own hooks is told, and a
buffer drawn anew while nothing shows it has none."
  (save-window-excursion
    (delete-other-windows)
    (with-temp-buffer
      (insert (propertize "one\n" 'row 1) (propertize "two\n" 'row 2))
      (goto-char (point-min))
      (romacs-list-select-setup
       (lambda (_focused _window) (when-let* ((row (get-text-property (point) 'row))) (list (pos-bol) (1+ (pos-eol)) (list 'romacs-block :id row)))))
      (let ((view (current-buffer)) (other (selected-window)))
        (cl-flet ((boxes () (with-current-buffer view (length (romacs-list-tests--boxes)))))
          (switch-to-buffer "*scratch*")
          (dolist (focused '(t nil))
            (let ((window (split-window)))
              (set-window-buffer window view)
              (when focused (select-window window))
              (romacs--run-window-change-functions)
              (should (= (boxes) 1))
              (select-window other)
              (when focused (romacs--run-window-change-functions) (should (= (boxes) 1)))
              (delete-window window)
              (romacs--run-window-change-functions)
              (should (= (boxes) 0))
              (with-current-buffer view (romacs-list-highlight))
              (should (= (boxes) 0)))))))))

(ert-deftest romacs-list-multiline-rows-move-select-and-preserve-col-zero ()
  (with-temp-buffer
    (switch-to-buffer (current-buffer))
    (romacs-list-mode)
    (setq-local romacs-list-multiline t
                romacs-list-selection-box (lambda (row _window) (list 'romacs-block :id (plist-get row :id)))
                romacs-list-banner t
                romacs-list-line-function (lambda (row _w)
                                            (format "%s\n  sub-%s" (plist-get row :id) (plist-get row :id))))
    (unwind-protect
        (progn
          (romacs-list-render (current-buffer) '((:kind item :id first) (:kind item :id second)) 24)
          (should (equal (mapcar (lambda (r) (plist-get r :id)) (romacs-list-shown-rows)) '(first second)))
          (should (eq (plist-get (romacs-list-row) :id) 'first))
          (should (overlayp romacs-list--selection-ov))
          (romacs-list-next 1)
          (should (eq (plist-get (romacs-list-row) :id) 'second))
          (romacs-list-highlight)
          (should (equal (overlay-get romacs-list--selection-ov 'romacs-block) '(romacs-block :id second :motion selection)))
          (should (string-search "sub-second"
                                 (buffer-substring-no-properties (overlay-start romacs-list--selection-ov)
                                                                 (overlay-end romacs-list--selection-ov))))
          (romacs-list-previous 1)
          (should (eq (plist-get (romacs-list-row) :id) 'first))
          ;; An unfocused window's box goes with the last row, and leaves no
          ;; face over the ones that come after.
          (save-window-excursion
            (delete-other-windows)
            (switch-to-buffer (current-buffer))
            (let* ((list (current-buffer)) (window (selected-window))
                   (look (lambda (rows)
                           (with-current-buffer list
                             (romacs-list-render list rows 24)
                             (romacs-list--unfocus (romacs-list--other-windows))
                             (cl-loop for overlay in (overlays-in (point-min) (point-max))
                                      when (eq (overlay-get overlay 'window) window)
                                      collect (list (overlay-get overlay 'romacs-block) (overlay-get overlay 'face)))))))
              (select-window (split-window))
              (switch-to-buffer "*scratch*")
              (should (equal (mapcar look '(((:kind item :id one)) nil ((:kind item :id two))))
                             '((((romacs-block :id one :motion selection) nil)) nil (((romacs-block :id two :motion selection) nil)))))
              ;; A command run in the window alone, as a drawer's is, moves the
              ;; one box there: the unfocused one does not stay behind.
              (with-current-buffer list (romacs-list-render list '((:kind item :id one) (:kind item :id two)) 24))
              (with-selected-window window
                (goto-char (romacs-list--find 'two))
                ;; After a command, in a list made multi-line by its mode.
                (romacs-list--sync-selection)
                (should (equal (cl-loop for overlay in (overlays-in (point-min) (point-max))
                                        when (and (eq (overlay-get overlay 'window) window) (overlay-get overlay 'romacs-block))
                                        collect it)
                               '((romacs-block :id two :motion selection)))))))))))

(ert-deftest romacs-list-reuses-unchanged-multiline-rows-across-inserts-and-removals ()
  (with-temp-buffer
    (romacs-list-mode)
    (let ((drawn nil)
          (before '((:id a) (:id b) (:id c) (:id d)))
          (after '((:id d :changed t) (:id b) (:id e) (:id c))))
      (setq-local romacs-list-multiline t
                  romacs-list-line-function
                  (lambda (row width)
                    (push (plist-get row :id) drawn)
                    (format "%s\n%d" (plist-get row :id) width)))
      (romacs-list-render (current-buffer) before 20)
      (romacs-list-goto 'b)
      (let ((inside (copy-marker (1+ (point)))))
        (setq drawn nil)
        (romacs-list-render (current-buffer) after 20 t)
        (should (equal (nreverse drawn) '(d e)))
        (should (equal (romacs-list-shown-rows) after))
        (should (eq (romacs-list-tests--at) 'b))
        (should (equal (char-before inside) ?b))
        (should (equal (romacs-list-tests--lines) '("d" "20" "b" "20" "e" "20" "c" "20" "")))
        (let ((tick (buffer-chars-modified-tick)))
          (romacs-list-render (current-buffer) after 20 t)
          (should (= tick (buffer-chars-modified-tick))))
        (setq drawn nil)
        (romacs-list-render (current-buffer) after 21 t)
        (should (equal (nreverse drawn) '(d b e c)))))))

(ert-deftest romacs-list-reuse-replaces-empty-state-and-restores-it ()
  (with-temp-buffer
    (romacs-list-mode)
    (setq-local romacs-list-empty-function (lambda () "Empty"))
    (romacs-list-render (current-buffer) nil 20)
    (romacs-list-render (current-buffer) '((:id one)) 20 t)
    (should (eq (romacs-list-tests--at) 'one))
    (romacs-list-render (current-buffer) nil 20 t)
    (should (equal (buffer-string) "Empty\n"))
    (should-not (romacs-list-shown-rows))))

(ert-deftest romacs-list-reuse-notices-nested-text-properties ()
  (with-temp-buffer
    (romacs-list-mode)
    (setq-local romacs-list-line-function (lambda (row _) (car (plist-get row :cells))))
    (dolist (face '(bold italic))
      (let ((row (list :id 'a :cells (list (propertize "item" 'face face)))))
        (romacs-list-render (current-buffer) (list row) 20 t)
        (should (eq (get-text-property (point-min) 'face) face))
        (should (equal-including-properties (romacs-list-row) row))))))

(ert-deftest romacs-list-reuse-moves-a-leading-row-down ()
  (with-temp-buffer
    (romacs-list-mode)
    (let ((rows (mapcar (lambda (id) (list :id id)) '(a b c d e))) drawn)
      (setq-local romacs-list-line-function
                  (lambda (row _)
                    (push (plist-get row :id) drawn)
                    (symbol-name (car drawn))))
      (romacs-list-render (current-buffer) rows 20)
      (setq drawn nil)
      (romacs-list-render (current-buffer) (append (cdr rows) (list (car rows))) 20 t)
      (should (equal (buffer-string) "b\nc\nd\ne\na\n"))
      (should (eq (romacs-list-tests--at) 'a))
      (should (equal drawn '(a))))))

(ert-deftest romacs-list-keep-places-leaves-a-window-that-left-the-list ()
  "A draw can wait, and a window show another buffer meanwhile: it stays."
  (let ((list (generate-new-buffer "list")) (other (generate-new-buffer "other")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (with-current-buffer other (insert "some other text\n"))
          (switch-to-buffer list)
          (insert "one\ntwo\nthree\n")
          (let ((left (split-window)) (stayed (split-window)))
            (set-window-point left 5)
            (set-window-point stayed 5)
            (romacs-list-keep-places (lambda (_window) (point)) (lambda (_window place) (goto-char (1+ place)))
                                     (lambda ()
                                       (set-window-buffer left other)
                                       (set-window-point left 12)))
            (should (= (window-point left) 12))
            (should (= (window-point stayed) 6))))
      (kill-buffer list)
      (kill-buffer other))))

;;; A selection through a redraw

(defmacro romacs-list-tests--with-texts (rows &rest body)
  "BODY in a shown list of ROWS, each (ID . TEXT), a blank line between two.
`draw' draws others, from another buffer as a timer does."
  (declare (indent 1))
  `(save-window-excursion
     (delete-other-windows)
     (with-temp-buffer
       (switch-to-buffer (current-buffer))
       (romacs-list-mode)
       (setq-local romacs-list-multiline t
                   romacs-list-line-function
                   (lambda (row _) (concat (if (plist-get row :first) "" "\n") (plist-get row :text))))
       (let* ((list (current-buffer))
              (draw (lambda (rows &optional reuse)
                      (with-temp-buffer
                        (romacs-list-render list (seq-map-indexed
                                                  (pcase-lambda (`(,id . ,text) at) (list :id id :text text :first (= at 0)))
                                                  rows)
                                            40 reuse)))))
         (funcall draw ,rows)
         ,@body))))

(ert-deftest romacs-list-redraw-ends-the-selection ()
  "Whoever redraws may move point after: M-w then has nothing to copy, and
other programs nothing to paste.  All else is as with nothing selected."
  (let ((rows '((a . "one") (b . "keep this title"))) (offered nil))
    (cl-letf (((symbol-function 'display-selections-p) #'always)
              ((symbol-function 'romacs-primary-offer-last) (lambda () (setq offered t))))
      (dolist (reuse '(nil t))
        (dolist (text '("this" "one\n\nkeep"))
          (dolist (pending '(nil t))
            (romacs-list-tests--with-texts rows
              (romacs-test-select text)
              (let* ((at (point)) (ended 0) (other (split-window))
                     (places (lambda () (list (point) (window-start) (window-point other) (window-start other))))
                     drawn)
                (set-window-point other (point-max))
                (add-hook 'deactivate-mark-hook (lambda () (cl-incf ended)) nil t)
                (setq deactivate-mark pending)
                (funcall draw rows reuse)
                (should (eq deactivate-mark (or pending (not reuse))))
                (setq drawn (funcall places))
                (should (= ended 1))
                (should-not (region-active-p))
                (should-not (romacs-test-copied))
                (goto-char at)
                (set-window-point other (point-max))
                (funcall draw rows reuse)
                (should (equal (funcall places) drawn))
                (should (= ended 1))))))))
    (should-not offered)))

(ert-deftest romacs-list-redraw-clears-an-inactive-mark ()
  "M-w copies up to a mark that C-g or an M-w left behind too, whoever draws:
a list's own update keeps none either.  Else a draw leaves the mark's state."
  (dolist (update (list #'funcall #'romacs-list-keep-selection))
    (dolist (marked '(t nil))
      (dolist (pending '(nil t))
        (romacs-list-tests--with-texts '((a . "one") (b . "keep this title"))
          (let ((ended 0))
            (when marked (romacs-test-select "this") (deactivate-mark))
            (add-hook 'deactivate-mark-hook (lambda () (cl-incf ended)) nil t)
            (setq deactivate-mark pending)
            (funcall update (lambda () (funcall draw '((a . "one") (b . "keep this title")) t)))
            (should (eq deactivate-mark pending))
            (should (= ended 0))
            (should-not (romacs-test-copied))))))))

(ert-deftest romacs-list-update-ends-a-rectangle ()
  "M-w copies its columns, not the text between its ends that a row keeps."
  (romacs-list-tests--with-texts '((a . "one") (b . "keep this\ntitle"))
    (romacs-test-select "this\ntitle")
    (rectangle-mark-mode 1)
    (romacs-list-keep-selection (lambda () (funcall draw '((a . "one and more") (b . "keep this\ntitle")))))
    (should-not rectangle-mark-mode)
    (should-not (romacs-test-copied))))

(ert-deftest romacs-list-redraw-that-fails-ends-the-selection ()
  "A draw that signals or is quit, in a row or in what follows its point,
leaves other text where the selection was, and who called it hears of it."
  (dolist (signal '(error quit))
    (dolist (where '(row highlight))
      (dolist (keep '(nil t))
        (ert-info ((format "%s in %s, kept %s" signal where keep))
          (romacs-list-tests--with-texts '((a . "one") (b . "keep this title"))
            (romacs-test-select "this")
            (let* ((line romacs-list-line-function) (highlight (symbol-function 'romacs-list-highlight))
                   (fail (lambda () (signal signal nil)))
                   (redraw (lambda () (funcall draw '((a . "UNRELATED") (b . "keep this title"))))))
              (when (eq where 'row)
                (setq-local romacs-list-line-function
                            (lambda (row width) (if (eq (plist-get row :id) 'b) (funcall fail) (funcall line row width)))))
              (cl-letf (((symbol-function 'romacs-list-highlight) (if (eq where 'highlight) fail highlight)))
                (should (eq signal (condition-case heard (if keep (romacs-list-keep-selection redraw) (funcall redraw))
                                     ((error quit) (car heard)))))))
            (should (string-search "UNRELATED" (buffer-string)))
            (should-not (region-active-p))
            (should-not (romacs-test-copied))))))))

(ert-deftest romacs-list-update-keeps-the-selected-text ()
  "A list's own update leaves selected what is selected in a row, whatever
it does around that, and point at the end it was on."
  (dolist (reuse '(nil t))
    (dolist (backward '(nil t))
      (pcase-dolist (`(,what . ,after) '((above-grown (a . "one\nand more") (b . "keep this title 1s") (c . "last"))
                                         (to-the-top (b . "keep this title 1s") (a . "one") (c . "last"))
                                         (clock-moved (a . "one") (b . "keep this title 12s") (c . "last"))))
        (ert-info ((format "%s, reuse %s, backward %s" what reuse backward))
          (romacs-list-tests--with-texts '((a . "one") (b . "keep this title 1s") (c . "last"))
            (romacs-test-select "this" backward)
            (romacs-list-keep-selection (lambda () (funcall draw after reuse)))
            (should (region-active-p))
            (should (eq (< (point) (mark)) backward))
            (should (equal (romacs-test-copied) "this"))))))))

(ert-deftest romacs-list-update-ends-a-selection-it-cannot-keep ()
  "One whose text or row is gone, over two rows, left by point, or made anew
while the update waited: M-w copies nothing, not what stands there now."
  (pcase-dolist (`(,what ,text ,before ,after . ,rows)
                 `((changed "this" ignore ignore (a . "one") (b . "keep that title") (c . "last"))
                   (gone "this" ignore ignore (a . "one") (c . "last"))
                   (twin "this" ignore ignore (a . "one") (c . "keep this title"))
                   (two-rows "one\n\nkeep" ignore ignore (a . "one") (b . "keep this title") (c . "last"))
                   (left "this" ignore romacs-list-next (a . "one") (b . "keep this title") (c . "last"))
                   (grown "this" forward-word ignore (a . "one") (b . "keep this title") (c . "last"))))
    (ert-info ((symbol-name what))
      (romacs-list-tests--with-texts '((a . "one") (b . "keep this title") (c . "last"))
        (romacs-test-select text)
        (let (at)
          (romacs-list-keep-selection (lambda () (funcall before) (funcall draw rows) (funcall after) (setq at (point))))
          (should (= (point) at)))
        (should-not (region-active-p))
        (should-not (romacs-test-copied))))))

(ert-deftest romacs-list-update-ends-a-selection-in-another-window ()
  "The list window has its own point when another buffer is selected."
  (let ((rows '((a . "one") (b . "keep this title"))) (other (current-buffer)))
    (romacs-list-tests--with-texts rows
      (let ((window (split-window)))
        (set-window-buffer window other)
        (romacs-test-select "this")
        (with-selected-window window
          (with-current-buffer list
            (romacs-list-keep-selection (lambda () (funcall draw rows)))))
        (should-not (romacs-test-copied))))))

(ert-deftest romacs-list-update-keeps-a-selection-just-begun-in-its-row ()
  "An empty one has no text to tell its place by: the row must reach it."
  (pcase-dolist (`(,text . ,kept) '(("keep this title" . t) ("keep this titl") ("keep")))
    (romacs-list-tests--with-texts '((a . "one") (b . "keep this title") (c . "last"))
      (romacs-test-select "title")
      (push-mark nil t t)
      (romacs-list-keep-selection (lambda () (funcall draw (list '(a . "one and more") (cons 'b text) '(c . "last")))))
      (should (eq (region-active-p) kept))
      (should (eq (romacs-list-tests--at) 'b))
      (when kept (should (looking-back "title" (pos-bol)))))))

;;; romacs-list-tests.el ends here
