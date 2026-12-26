;;; romacs-complete-mouse-tests.el --- The mouse on the panel's rows  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'romacs-complete)

(defmacro romacs-complete-mouse-tests--with (total &rest body)
  "BODY in a prompt's buffer over TOTAL candidates, their rows drawn in
`window'.  (mouse NAME ROW) sends an event there, (rows) are the indices
shown and `entered' counts what RET ran."
  (declare (indent 1))
  `(let ((window (split-window)) (rows-buffer (generate-new-buffer " *rows*")) (entered 0))
     (set-window-buffer window rows-buffer)
     (with-temp-buffer
       (use-local-map (define-keymap "RET" (lambda () (interactive) (incf entered))))
       (set-window-buffer nil (current-buffer))
       (setq romacs-complete--candidates (make-vector ,total "candidate") romacs-complete--total ,total
             romacs-complete--index 0)
       (cl-letf* (((symbol-function 'active-minibuffer-window) #'selected-window)
                  ((symbol-function 'romacs-complete--update) #'ignore)
                  ((symbol-function 'romacs-complete--rows) (lambda () 5))
                  (romacs-complete-count 5) (romacs-complete-scroll-margin 1)
                  ((symbol-function 'romacs-complete--window-width) (lambda () 40)))
         (cl-labels ((draw ()
                       (let ((lines (romacs-complete--arrange-candidates)) (shown romacs-complete--candidates))
                         (with-current-buffer rows-buffer
                           (setq romacs-complete--shown shown)
                           (erase-buffer) (apply #'insert lines))))
                     (rows ()
                       (with-current-buffer rows-buffer
                         (mapcar (lambda (row) (get-text-property (1+ (* 10 row)) 'romacs-complete-index))
                                 (number-sequence 0 4))))
                     (mouse (name row)
                       (let ((command (lookup-key romacs-complete-mouse-map (vector name))))
                         (romacs--pointer-name nil 1 (symbol-name name))
                         (setq this-command command)
                         (romacs-complete--prepare)
                         (funcall command (list name (list window (+ 3 (* 10 row)) '(0 . 0) 0)))
                         (draw))))
           (unwind-protect (progn (draw) ,@body)
             (delete-window window)
             (kill-buffer rows-buffer)))))))

(ert-deftest romacs-complete-mouse-a-pressed-row-stays-under-the-pointer ()
  (romacs-complete-mouse-tests--with 20
    ;; The last row is inside the scroll margin: a key there would scroll.
    (mouse 'down-mouse-1 4)
    (should (equal (list romacs-complete--index (rows)) '(4 (0 1 2 3 4))))
    (mouse 'mouse-1 3)
    (should (= entered 0))
    (mouse 'down-mouse-1 3)
    (let ((row (nth 3 (rows))))
      (mouse 'mouse-1 3)
      (should (equal (list entered romacs-complete--index) (list 1 row))))))

(ert-deftest romacs-complete-mouse-chooses-nothing-once-the-rows-changed ()
  (romacs-complete-mouse-tests--with 20
    (mouse 'down-mouse-1 2)
    (setq romacs-complete--candidates (make-vector 20 "another!!"))
    (draw)
    (mouse 'mouse-1 2)
    ;; Rows still shown for candidates that are gone.
    (setq romacs-complete--candidates (make-vector 20 "candidate"))
    (mouse 'down-mouse-1 2)
    (mouse 'mouse-1 2)
    (should (= entered 0))))

(ert-deftest romacs-complete-mouse-wheel-scrolls-and-keeps-the-selection-shown ()
  (romacs-complete-mouse-tests--with 20
    (dotimes (_ 3) (mouse 'wheel-down 2))
    (should (equal (list romacs-complete--index (rows)) '(4 (3 4 5 6 7))))
    (dotimes (_ 40) (mouse 'wheel-down 2))
    (should (equal (rows) '(15 16 17 18 19)))
    (dotimes (_ 40) (mouse 'wheel-up 2))
    (should (equal (rows) '(0 1 2 3 4)))))

(provide 'romacs-complete-mouse-tests)
;;; romacs-complete-mouse-tests.el ends here
