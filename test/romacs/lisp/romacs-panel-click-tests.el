;;; romacs-panel-click-tests.el --- A click on a panel's row, through the reader  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-click-menu)
(require 'romacs-floater)
(require 'romacs-agent-composer)
(require 'romacs-agent-complete-ui)
(require 'romacs-complete)

;;;; Between a press and its release, as the key reader reads them

(defun romacs-panel-click-tests--at (name window text)
  "The mouse event NAME on TEXT in WINDOW."
  (romacs--pointer-name nil 1 (symbol-name name))
  (list name (list window (with-current-buffer (window-buffer window)
                            (save-excursion (goto-char (point-min)) (search-forward text) (match-beginning 0)))
                   '(5 . 5) 100)))

(defvar-keymap romacs-panel-click-tests--copy-or-move
  :name "Drop"
  "<copy>" '(menu-item "Copy here" ignore)
  "<move>" '(menu-item "Move here" ignore))

(defun romacs-panel-click-tests--choose (events &optional menu)
  "What is chosen in MENU, or Copy here and Move here, by EVENTS
\(`romacs-panel-click-tests--answer')."
  (let ((place (list 'mouse-3 (list (selected-window) 1 '(0 . 0) 0))))
    (romacs-panel-click-tests--answer
     events (lambda () (x-popup-menu place (or menu romacs-panel-click-tests--copy-or-move))))))

(defun romacs-panel-click-tests--answer (events ask)
  "The value of ASK, a function that pops up a menu, with EVENTS: called
with the menu's window for what is read there, before a C-g.  Without a
display a window of this frame shows the menu."
  (let ((window (split-window)) (unread-command-events nil))
    (unwind-protect
        (cl-letf (((symbol-function 'display-graphic-p) #'always)
                  ((symbol-function 'romacs-popup-room) (lambda (_) '(40 . 20)))
                  ((symbol-function 'romacs-layer-text-size)
                   (lambda (buffer &rest _) (cons 40 (with-current-buffer buffer (count-lines (point-min) (point-max))))))
                  ((symbol-function 'romacs-popup-hide) (lambda (&rest _) (ignore-errors (delete-window window))))
                  ((symbol-function 'romacs-popup-show)
                   (lambda (_ buffer &rest _)
                     (unless (eq (window-buffer window) buffer)
                       (set-window-buffer window buffer)
                       (setq unread-command-events (append (funcall events window) '(?\C-g))))
                     (set-window-point window (with-current-buffer buffer (point)))
                     (selected-frame))))
          (funcall ask))
      (when (window-live-p window) (delete-window window)))))

(ert-deftest romacs-panel-click-a-key-ends-it ()
  "Press Copy here, go down to Move here, release over Copy here: nothing
is chosen, neither what is under the pointer nor what is selected."
  (cl-flet ((down (window) (romacs-panel-click-tests--at 'down-mouse-1 window "Copy here"))
            (up (window) (romacs-panel-click-tests--at 'mouse-1 window "Copy here")))
    (should (equal (romacs-panel-click-tests--choose (lambda (w) (list (down w) (up w)))) '(copy)))
    (should-not (romacs-panel-click-tests--choose (lambda (w) (list (down w) 'down (up w)))))
    ;; Back on it too: the click ended at the first key.
    (should-not (romacs-panel-click-tests--choose (lambda (w) (list (down w) 'down 'up (up w)))))
    ;; Nor after another button, which nothing here takes.
    (should-not (romacs-panel-click-tests--choose
                 (lambda (w) (list (down w) (romacs-panel-click-tests--at 'down-mouse-3 w "Move here") (up w)))))))

;;;; What the host's pointer makes of it

(defmacro romacs-panel-click-tests--on (interaction map &rest body)
  "BODY with `panel', a floating frame of INTERACTION showing three rows in
`rows', a buffer whose local map is MAP, the reader's state fresh, and
\(pointer BASE X Y [AMOUNT REPLACED PREFIX]), the event of the host's there."
  (declare (indent 2))
  `(let* ((rows (generate-new-buffer " *rows*")) (panel (make-symbol "panel")) (root (selected-window))
          (window (split-window)) (romacs--pointer-last nil) (romacs--pointer-pressed nil) (romacs--gesture nil)
          (parameters (alist-get ,interaction romacs-floater-interactions)))
     (with-current-buffer rows (insert "one\ntwo\nthree") (use-local-map ,map))
     (set-window-buffer window rows)
     (unwind-protect
         (cl-letf* ((live (symbol-function 'frame-live-p))
                    ((symbol-function 'frame-live-p) (lambda (frame) (or (eq frame panel) (funcall live frame))))
                    ((symbol-function 'frame-parameter) (lambda (_ name) (alist-get name parameters)))
                    ;; A row is ten pixels high.
                    ((symbol-function 'posn-at-x-y)
                     (lambda (x y &rest _)
                       (if (< y 0) (list root nil (cons x y) 0)
                         (list window (1+ (* 4 (/ y 10))) (cons x y) 0 nil (1+ (* 4 (/ y 10))))))))
           (cl-flet ((pointer (base x y &optional amount replaced prefix)
                       (romacs--pointer-event (list 'romacs-pointer prefix base x y (or amount 0) 0 panel replaced))))
             (ignore root #'pointer)
             ,@body))
       (delete-window window)
       (kill-buffer rows))))

(ert-deftest romacs-panel-click-out-and-back-is-a-drag ()
  "Held down, off the row and back on it, the button chooses nothing."
  (romacs-panel-click-tests--on 'transient nil
    (pointer 'down-mouse-1 5 5)
    (should (eq (car (pointer 'mouse-1 5 5 0)) 'mouse-1))
    (pointer 'down-mouse-1 5 5)
    (should (eq (car (pointer 'mouse-1 5 5 12)) 'drag-mouse-1))))

(ert-deftest romacs-panel-click-an-event-nobody-takes-ends-it ()
  (romacs-panel-click-tests--on 'passive (define-keymap "<down-mouse-1>" #'ignore "<mouse-1>" #'ignore)
    (cl-flet ((chosen (between)
                (romacs-gesture-hold (pointer 'down-mouse-1 5 5) 1 '(rows))
                (funcall between)
                (romacs-gesture-choose-p (pointer 'mouse-1 5 5) 1 1 '(rows))))
      (should (chosen #'ignore))
      (should-not (chosen (lambda () (should-not (pointer 'down-mouse-3 5 25)))))
      (should-not (chosen (lambda () (should-not (pointer 'wheel-down 5 5 1)))))
      ;; A C-g while Lisp was busy is no event: it starts the command loop anew.
      (should-not (chosen (lambda ()
                            (let ((post-command-hook nil) (last-command nil) (this-command nil))
                              (romacs--command-loop-prologue nil)))))
      ;; Hidden, and perhaps shown again since.
      (should-not (chosen (lambda ()
                            (cl-letf (((symbol-function 'frame-visible-p) #'always) ((symbol-function 'make-frame-invisible) #'ignore)
                                      ((symbol-function 'frame-root-window) (lambda (&rest _) window)))
                              (romacs-floater-hide-frame panel :keep-focus t)))))
      ;; Its rows, or the selected one, are others by now.
      (romacs-gesture-hold (pointer 'down-mouse-1 5 5) 1 '(rows))
      (should-not (romacs-gesture-choose-p (pointer 'mouse-1 5 5) 1 1 '(others)))
      (romacs-gesture-hold (pointer 'down-mouse-1 5 5) 1 '(rows))
      (should-not (romacs-gesture-choose-p (pointer 'mouse-1 5 5) 1 2 '(rows))))))

(ert-deftest romacs-panel-click-a-finger-scrolls-by-lines ()
  "A panel counts a wheel's rows: a finger's pixels, less than a line of
them, are none there, as they are to a window's own wheel."
  (romacs-panel-click-tests--on 'passive (define-keymap "<wheel-down>" #'mwheel-scroll)
    (cl-flet ((finger (lines on)
                (let ((romacs--reading-command-keys t))
                  (cdr (cdr (romacs--pointer-event (list 'romacs-pointer nil 'wheel-down 5 5 lines 0 on nil -15)))))))
      (should (equal (finger 0 nil) '(1 0 (0 . -15))))
      (should-not (finger 0 panel))
      (should (equal (finger 2 panel) '(1 2))))))

(ert-deftest romacs-panel-click-on-rows-that-are-gone-is-none ()
  "A press read after the panel's rows were replaced, nor its release."
  (romacs-panel-click-tests--on 'transient nil
    (should-not (pointer 'down-mouse-1 5 5 0 t))
    (should-not (pointer 'mouse-1 5 5))
    (should (pointer 'down-mouse-1 5 5)))
  ;; Text one types in changes under one's own hands.
  (romacs-panel-click-tests--on 'focusable romacs-floater-text-mouse-map
    (should (pointer 'down-mouse-1 5 5 0 t))))

(ert-deftest romacs-panel-click-a-focused-panel-keeps-to-its-own ()
  "In a panel one types in the mouse places the cursor, selects, pastes and
scrolls.  A menu of the windows is not for it."
  (romacs-panel-click-tests--on 'focusable (define-keymap :parent romacs-floater-text-mouse-map "<mouse-9>" #'ignore)
    (should (eq (car (pointer 'down-mouse-1 5 5)) 'down-mouse-1))
    (let ((track-mouse t)) (should (eq (car (pointer 'mouse-movement 9 5)) 'mouse-movement)))
    (should (eq (car (pointer 'mouse-1 25 5)) 'drag-mouse-1))
    (should (pointer 'down-mouse-1 25 5))
    (pointer 'mouse-1 25 5)
    (pointer 'down-mouse-1 25 5)
    (pointer 'mouse-1 25 5)
    (should (pointer 'wheel-down 5 5 1))
    (pointer 'down-mouse-2 5 5)
    (should (pointer 'mouse-2 5 5))
    (should-not (pointer 'down-mouse-3 5 5))
    (should-not (pointer 'mouse-3 5 5))
    (should-not (pointer 'down-mouse-1 5 5 0 nil 'C-))
    (should-not (pointer 'mouse-1 5 5 0 nil 'C-))
    (pointer 'down-mouse-9 5 5)
    (should (pointer 'mouse-9 5 5))))

(ert-deftest romacs-panel-click-text-one-types-in-has-the-mouse ()
  "In its own map: a panel hears nothing of the global one."
  (dolist (map (list romacs-agent-composer-mode-map romacs-input-mode-map minibuffer-local-map romacs-complete-map))
    (should (eq (lookup-key map [down-mouse-1]) #'mouse-drag-region))
    (should (eq (lookup-key map [mouse-1]) #'mouse-set-point))
    (should (eq (lookup-key map [mouse-2]) #'mouse-yank-primary))))

(ert-deftest romacs-panel-click-a-double-click-is-read-by-the-panel-s-name ()
  "The reader looks a second or third press up under its own name first, in
the global map too: the panel's map has only the one."
  (romacs-panel-click-tests--on 'focusable (define-keymap :parent romacs-floater-text-mouse-map "<down-mouse-9>" #'ignore "<double-mouse-9>" #'ignore "<mouse-9>" #'ignore)
    (dolist (count '(1 2 3))
      (let ((down (pointer 'down-mouse-1 5 5)) (up (pointer 'mouse-1 (if (= count 3) 25 5) 5)))
        (should (equal (list (car down) (event-click-count down)) (list 'down-mouse-1 count)))
        ;; A drag has its count behind its two ends.
        (should (equal (if (= count 3) (list (car up) (nth 3 up)) (list (car up) (event-click-count up)))
                       (list (if (= count 3) 'drag-mouse-1 'mouse-1) count)))))
    ;; A panel that tells them apart does; a third is then a second.
    (setq romacs--pointer-last nil)
    (dolist (name '(mouse-9 double-mouse-9 double-mouse-9))
      (pointer 'down-mouse-9 5 5)
      (should (eq (car (pointer 'mouse-9 5 5)) name)))))

(ert-deftest romacs-panel-click-with-another-button-down-is-none ()
  (romacs-panel-click-tests--on 'passive (define-keymap "<down-mouse-1>" #'ignore "<mouse-1>" #'ignore)
    (cl-flet ((chosen ()
                (romacs-gesture-hold (pointer 'down-mouse-1 5 5) 1 '(rows))
                (romacs-gesture-choose-p (pointer 'mouse-1 5 5) 1 1 '(rows))))
      (pointer 'down-mouse-3 5 25)
      (should-not (chosen))
      (pointer 'mouse-3 5 25)
      (should (chosen)))))

(ert-deftest romacs-panel-click-a-drag-ends-as-it-began ()
  "With a modifier held by then: the global map has a command for that."
  (romacs-panel-click-tests--on 'focusable (define-keymap :parent romacs-floater-text-mouse-map "<down-mouse-9>" #'ignore)
    (let ((track-mouse t) (romacs--reading-command-keys t))
      (pointer 'down-mouse-1 5 5)
      (should (eq (car (pointer 'mouse-1 5 5 0 nil 'M-)) 'mouse-1))
      (pointer 'down-mouse-1 5 5)
      (should (eq (car (pointer 'mouse-1 25 5 0 nil 'M-)) 'drag-mouse-1))
      ;; With no command here either, it only ends.
      (pointer 'down-mouse-9 5 5)
      (should (eq (car (pointer 'mouse-9 5 5)) 'mouse-cancel)))))

;;;; A press used up

(ert-deftest romacs-panel-click-a-used-up-press-counts-for-nothing ()
  "The click that closes a menu begins no double click where it was, a
newer press of the button keeps its release, and any button closes one."
  (let ((romacs--pointer-pressed nil) (romacs--pointer-last nil))
    (cl-flet ((event (base)
                ;; Read, an event's name is taken apart.
                (event-modifiers base)
                (romacs--pointer-event (list 'romacs-pointer nil base 1 1 0 0 nil nil))))
      (should (romacs-floater-spend-click (event 'down-mouse-1)))
      (should-not (event 'mouse-1))
      (let ((old (event 'down-mouse-1)))
        (should (eq (car old) 'down-mouse-1))
        (event 'mouse-1)
        (setq romacs--pointer-last nil)
        (event 'down-mouse-1)
        (setcar (nthcdr 3 (event-start old)) 0)
        (should (romacs-floater-spend-click old))
        (should (event 'mouse-1)))
      (should (romacs-floater-spend-click (event 'down-mouse-8)))
      (should-not (event 'mouse-8)))))

(ert-deftest romacs-panel-click-a-used-up-press-still-holds-its-button ()
  "The right button that opened a menu is down: the left one is no click."
  (romacs-panel-click-tests--on 'passive (define-keymap "<down-mouse-1>" #'ignore "<mouse-1>" #'ignore "<down-mouse-3>" #'ignore)
    (cl-flet ((chosen ()
                (romacs-gesture-hold (pointer 'down-mouse-1 5 5) 1 '(rows))
                (romacs-gesture-choose-p (pointer 'mouse-1 5 5) 1 1 '(rows))))
      (romacs--pointer-spend (pointer 'down-mouse-3 5 5))
      (should-not (chosen))
      (should-not (pointer 'mouse-3 5 5))
      (should (chosen)))))

;;;; The menu's own

(ert-deftest romacs-panel-click-a-submenu-asks-where-it-was-opened ()
  "Its items' `:enable', filters and keys are about the text clicked."
  (with-temp-buffer
    (save-window-excursion
      (switch-to-buffer (current-buffer))
      (let* ((here (current-buffer))
             (menu (define-keymap "<more>" `(menu-item "More" ,(define-keymap "<paste>" `(menu-item "Paste" ignore :enable (eq (current-buffer) ,here)))))))
        (should (equal (romacs-panel-click-tests--choose (lambda (_) (list 'right ?\r)) menu) '(more paste)))
        ;; Its place is gone: so is the menu.
        (setq here (get-buffer-create "*scratch*"))
        (should-not (romacs-panel-click-tests--choose
                     (lambda (_) (set-window-buffer nil here) (list 'right ?\r))
                     (define-keymap "<more>" `(menu-item "More" ,(define-keymap "<paste>" '(menu-item "Paste" ignore))))))))))

(ert-deftest romacs-panel-click-a-macro-gets-the-choice ()
  "Not the way to it through the menu; and nothing of a menu closed."
  (let* ((click (list 'down-mouse-3 (list (selected-window) 1 '(0 . 0) 0))) (map (define-keymap "<item>" #'ignore))
         (defining-kbd-macro t) (current-prefix-arg nil) (prefix-arg nil) unread-command-events)
    (cl-flet ((recorded (chosen &rest walk)
                (setq romacs--kbd-macro-events (list click ?a) romacs--kbd-macro-end 1 unread-command-events nil)
                (cl-letf (((symbol-function 'key-binding) (lambda (&rest _) map))
                          ((symbol-function 'romacs-click-menu-read)
                           (lambda (&rest _)
                             (mapc #'store-kbd-macro-event walk)
                             ;; A key the menu does not take closes it, and goes on.
                             (unless chosen (push (cons 'no-record ?x) unread-command-events))
                             (and chosen (list chosen)))))
                  (romacs-click-menu click))
                (reverse romacs--kbd-macro-events)))
      (should (equal (recorded '(item) 'down ?\r) (list ?a click 'item)))
      (should (equal unread-command-events (list (cons 'no-record click) '(no-record . item))))
      (should (equal (recorded nil 'down ?x) (list ?a ?x))))))

(ert-deftest romacs-panel-click-menu-at-the-pointer-on-a-nested-panel ()
  "A menu at the pointer and one at the same explicit pixel agree on the root."
  (let* ((root (selected-frame))
         (panel (romacs--create-frame `((parent-frame . ,root) (left . 83) (top . 41))))
         (inner (romacs--create-frame `((parent-frame . ,panel) (left . 21) (top . 22))))
         place)
    (unwind-protect
        (cl-letf (((symbol-function 'romacs--pointer-over) (lambda () (cons inner '(13 . 12)))))
          (dolist (position (list t (list '(13 12) inner)))
            (setq place nil)
            (romacs-panel-click-tests--answer
             (lambda (window)
               (setq place (buffer-local-value 'romacs-click-menu--place (window-buffer window)))
               (list ?\r))
             (lambda () (x-popup-menu position romacs-panel-click-tests--copy-or-move)))
            (should (equal place '(117 . 75))))
          ;; Batch frames have one-pixel cells.  Round only on the root.
          (cl-letf (((symbol-function 'frame-char-width) (lambda (frame) (if (eq frame root) 10 8)))
                    ((symbol-function 'frame-char-height) (lambda (frame) (if (eq frame root) 20 16)))
                    ((symbol-function 'frame-internal-border-width) (lambda (_) 2)))
            (should (equal (mouse-position-in-root-frame) '(11 . 3)))))
      (delete-frame inner t)
      (delete-frame panel t))))

(ert-deftest romacs-panel-click-a-question-s-letters-answer-it ()
  "Dropped on Dired or Org, a file's question is answered by a letter,
which its row shows."
  (require 'dired) (require 'org)
  (let (shown)
    (cl-flet ((answer (key ask)
                (romacs-panel-click-tests--answer
                 (lambda (window)
                   (setq shown (with-current-buffer (window-buffer window) (buffer-substring-no-properties (point-min) (point-max))))
                   (list key))
                 ask)))
      (cl-letf (((symbol-function 'dired-dnd-handle-local-file) (lambda (_ action) action)))
        (dolist (each '((?c . copy) (?m . move) (?l . link)))
          (should (eq (answer (car each) (lambda () (dired-dnd-do-ask-action "file:///a"))) (cdr each)))))
      (should (string-match-p "Copy here +c *\n.*Move here +m *\n.*Link here +l *\n *─+ *\n.*Cancel" shown))
      (cl-letf (((symbol-function 'use-dialog-box-p) #'always))
        (should (equal (answer ?o (lambda () (org--dnd-rmc "What to do with file?" '((?a "attach" attach) (?o "open" open)))))
                       'open)))
      (should (string-match-p "Attach +a *\n.*Open +o" shown)))))

(ert-deftest romacs-panel-click-a-dialog-s-keys-are-each-one-s ()
  "The key an item brings is its, whichever item comes first."
  (let (asked typed)
    (cl-letf (((symbol-function 'display-graphic-p) #'always)
              ((symbol-function 'read-char-from-minibuffer) (lambda (prompt keys) (setq asked (cons (substring-no-properties prompt) keys)) typed)))
      (cl-flet ((answer (key)
                  (setq typed key)
                  (x-popup-dialog t `("Save?" ("Yes" . act) ("No" . skip) ,(romacs-menu-answer ?n "Note It" 'note)))))
        (should (eq (answer ?n) 'note))
        (should (eq (answer ?o) 'skip))
        (should (equal (string-trim-right (string-replace "\u00a0" " " (car asked))) "Save?  y Yes · o No · n Note It"))
        (should (equal (sort (cdr asked) #'<) '(?n ?o ?y)))))))

(ert-deftest romacs-panel-click-no-display-no-menu ()
  (cl-letf (((symbol-function 'display-graphic-p) #'ignore)
            ((symbol-function 'make-frame) (lambda (&rest _) (error "A frame"))))
    (should-not (x-popup-menu t romacs-panel-click-tests--copy-or-move))
    (should-not (x-popup-dialog t '("Really?" ("Yes" . t))))))

(ert-deftest romacs-panel-click-the-card-scrolls ()
  "The wheel scrolls the card and drops a choice that leaves the screen."
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (insert "/")
      (cl-letf (((symbol-function 'romacs-capf--room) (lambda () '(0 600 40 3 20 1)))
                ((symbol-function 'romacs-popup-show) #'always)
                ((symbol-function 'romacs-popup-hide) #'ignore))
        (unwind-protect
            (cl-flet ((wheel (name times)
                        (dotimes (_ times)
                          (funcall (lookup-key romacs-capf--mouse-map (vector name))
                                   (list name (list (selected-window) 1 '(0 . 0) 0))))
                        (with-current-buffer romacs-capf--card
                          (list romacs-complete--scroll romacs-complete--index))))
              (completion-region-offer 1 (mapcar (lambda (n) (list (format "/%d" n) "")) (number-sequence 0 9))
                                       #'ignore #'ignore)
              (put 'wheel-up 'event-kind 'mouse-click) (put 'wheel-down 'event-kind 'mouse-click)
              (should (equal (wheel 'wheel-down 2) '(2 -1)))
              (should (equal (wheel 'wheel-down 20) '(7 -1)))
              (should (equal (wheel 'wheel-up 20) '(0 -1))))
          (romacs-capf-cancel))))))

(provide 'romacs-panel-click-tests)
;;; romacs-panel-click-tests.el ends here
