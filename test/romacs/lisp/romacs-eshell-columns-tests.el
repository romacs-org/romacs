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
  (should-error (eshell-ls-find-column-lengths '("plain")) :type 'wrong-type-argument)
  (should (equal (romacs-eshell-columns-tests--layout 10 []) '([12])))
  (let ((files [("a") ("b")]))
    (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) 1)))
      (should (eq (cdr (eshell-ls-find-column-lengths files)) files))))
  (should (equal (should-error (eshell-ls-find-column-lengths [("a") ("b")]))
                 '(wrong-type-argument listp [("a") ("b")]))))

(defvar romacs-eshell-columns-tests--steps 0
  "Cons cells walked by indexed list lookups in the instrumented layout.")

(defun romacs-eshell-columns-tests--nthcdr (n list)
  "Count N steps, then return `nthcdr' N of LIST."
  (setq romacs-eshell-columns-tests--steps
        (+ romacs-eshell-columns-tests--steps n))
  (nthcdr n list))

(defun romacs-eshell-columns-tests--nth (n list)
  "Count N steps, then return `nth' N of LIST."
  (car (romacs-eshell-columns-tests--nthcdr n list)))

(defun romacs-eshell-columns-tests--instrumented ()
  "Return the layout from em-ls.el source with counted list lookups."
  (let* ((file (file-name-with-extension
                (symbol-file 'eshell-ls-find-column-lengths 'defun) "el"))
         (form (with-temp-buffer
                 (insert-file-contents file)
                 (search-forward "(defun eshell-ls-find-column-lengths ")
                 (goto-char (match-beginning 0))
                 (read (current-buffer)))))
    (setq form (cl-subst 'romacs-eshell-columns-tests--nth 'nth
                         (cl-subst 'romacs-eshell-columns-tests--nthcdr
                                   'nthcdr form)))
    (eval (cons 'lambda (cddr form)) t)))

(ert-deftest romacs-eshell-columns-walks-no-list-per-slot ()
  (let ((layout (romacs-eshell-columns-tests--instrumented))
        (files (mapcar (lambda (i) (list (format "file-%06d" i)))
                       (number-sequence 1 512)))
        (romacs-eshell-columns-tests--steps 0))
    (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) 80)))
      (should (equal (funcall layout files)
                     (eshell-ls-find-column-lengths files))))
    (should (< romacs-eshell-columns-tests--steps (length files)))))

;;; romacs-eshell-columns-tests.el ends here
