;;; romacs-eshell-columns-tests.el --- Tests for Eshell ls column layout  -*- lexical-binding: t; -*-

(require 'ert)
(require 'em-ls)

(defun romacs-eshell-columns-tests--layout (width names)
  "Lay out NAMES as Eshell ls entries in a window WIDTH columns wide."
  (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) width)))
    (eshell-ls-find-column-lengths (mapcar #'list names))))

(ert-deftest romacs-eshell-columns-fills-columns-down-rows ()
  (let* ((files (mapcar #'list '("a" "bbb" "cc" "dddd" "e")))
         (result (cl-letf (((symbol-function 'window-body-width)
                            (lambda (&rest _) 10)))
                   (eshell-ls-find-column-lengths files))))
    (should (equal (car result) [5 6]))
    (should (equal (cdr result) '(("a") ("dddd") ("bbb") ("e") ("cc") nil)))
    (should (eq (nth 0 (cdr result)) (nth 0 files)))
    (should (eq (nth 1 (cdr result)) (nth 3 files)))))

(ert-deftest romacs-eshell-columns-empty-and-too-wide-keep-files ()
  (let ((files nil))
    (should (equal (romacs-eshell-columns-tests--layout 10 files) '([12]))))
  (let* ((files (list (list "a-name-wider-than-the-window")))
         (result (cl-letf (((symbol-function 'window-body-width)
                            (lambda (&rest _) 10)))
                   (eshell-ls-find-column-lengths files))))
    (should (equal (car result) [12]))
    (should (eq (cdr result) files))))

(ert-deftest romacs-eshell-columns-large-listing-keeps-every-entry ()
  (let* ((names (mapcar (lambda (i) (format "file-%06d" i))
                        (number-sequence 1 20000)))
         (result (romacs-eshell-columns-tests--layout 80 names))
         (cols (length (car result)))
         (rows (/ (length (cdr result)) cols)))
    (should (equal (car result) (make-vector cols 13)))
    (should (= (* rows cols) (length (cdr result))))
    (should (equal (sort (mapcar #'car (delq nil (cdr result))) #'string<)
                   names))
    (should (equal (car (nth 1 (cdr result))) (nth rows names)))))

(ert-deftest romacs-eshell-columns-signals-on-malformed-entries ()
  (should-error (eshell-ls-find-column-lengths '("plain")) :type 'wrong-type-argument))

;;; romacs-eshell-columns-tests.el ends here
