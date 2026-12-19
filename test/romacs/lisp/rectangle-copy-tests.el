;;; rectangle-copy-tests.el --- Copying tabbed rectangles  -*- lexical-binding: t -*-

(require 'ert)
(require 'rect)

(ert-deftest rectangle-copy-tabbed-read-only-rows ()
  (with-temp-buffer
    (setq tab-width 4)
    (insert (propertize "α\t\tb" 'face 'bold) "\nshort\n123456789")
    (setq buffer-read-only t)
    (let ((rows (extract-rectangle (point-min) (point-max))))
      (should (equal rows '("α       b" "short    " "123456789")))
      (should (eq (get-text-property 0 'face (car rows)) 'bold))
      (should-not (get-text-property 1 'face (car rows)))
      (should (eq (get-text-property 8 'face (car rows)) 'bold))
      (should (= (point) (point-max))))))

(ert-deftest rectangle-copy-from-inside-tab ()
  (with-temp-buffer
    (setq tab-width 4)
    (insert "12345678\n\tx\t\n12345678")
    (should (equal (extract-rectangle (+ (point-min) 2) (point-max))
                   '("345678" "  x   " "345678")))))

;;; rectangle-copy-tests.el ends here
