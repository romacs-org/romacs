;;; romacs-tree-tests.el --- Trees, and a hierarchy shown as one  -*- lexical-binding: t -*-

(require 'ert)
(require 'romacs-tree)
(require 'hierarchy)

(defun romacs-tree-tests--shown ()
  "The buffer's visible text."
  (let ((pos (point-min)) (parts nil))
    (while (< pos (point-max))
      (let ((next (next-single-char-property-change pos 'invisible)))
        (unless (invisible-p pos) (push (buffer-substring-no-properties pos next) parts))
        (setq pos next)))
    (apply #'concat (nreverse parts))))

(defun romacs-tree-tests--key (key)
  "Run what KEY runs here, not typed with the mouse."
  (setq last-nonmenu-event nil)
  (call-interactively (key-binding (kbd key))))

(defmacro romacs-tree-tests--with-hierarchy (hierarchy labelfn &rest body)
  "Evaluate BODY in the tree of HIERARCHY labelled by LABELFN."
  (declare (indent 2) (debug t))
  `(let ((buffer (hierarchy-tree-display ,hierarchy ,labelfn)))
     (unwind-protect (with-current-buffer buffer ,@body)
       (kill-buffer buffer))))

(defun romacs-tree-tests--label (item _indent)
  "Insert ITEM, a symbol, as its label."
  (insert (symbol-name item)))

(defun romacs-tree-tests--animals ()
  "Two roots, one with a child and a grandchild."
  (let ((animals (hierarchy-new)) (parents '((bird . animal) (dove . bird))))
    (hierarchy-add-trees animals '(dove rock) (lambda (item) (alist-get item parents)))
    (hierarchy-sort animals #'string<)
    animals))

(ert-deftest hierarchy-tree-display-opens-every-root-and-folds-the-rest ()
  (romacs-tree-tests--with-hierarchy (romacs-tree-tests--animals) #'romacs-tree-tests--label
    (should (equal (romacs-tree-tests--shown) "▾ animal\n  ▸ bird\n· rock\n"))
    (should buffer-read-only)
    (romacs-tree-tests--key "n")
    (romacs-tree-tests--key "RET")
    (should (equal (romacs-tree-tests--shown) "▾ animal\n  ▾ bird\n    · dove\n· rock\n"))
    (romacs-tree-tests--key "TAB")
    (should (equal (romacs-tree-tests--shown) "▾ animal\n  ▸ bird\n· rock\n"))
    (romacs-tree-tests--key "TAB")
    (romacs-tree-tests--key "g")
    (should (equal (romacs-tree-tests--shown) "▾ animal\n  ▸ bird\n· rock\n"))))

(ert-deftest hierarchy-tree-display-discovers-delayed-children-as-they-open ()
  (let ((numbers (hierarchy-new)) (asked nil))
    (hierarchy-add-tree numbers 1 nil
                        (lambda (n) (push n asked) (and (< n 4) (list (* 2 n)))) nil t)
    (romacs-tree-tests--with-hierarchy numbers (lambda (n _) (insert (number-to-string n)))
      (should (equal asked '(1)))
      (romacs-tree-tests--key "n")
      (romacs-tree-tests--key "TAB")
      (should (equal asked '(2 1)))
      (romacs-tree-tests--key "n")
      (should (equal (romacs-tree-tests--shown) "▾ 1\n  ▾ 2\n    ▸ 4\n"))
      ;; What proves to have none is a leaf.
      (romacs-tree-tests--key "TAB")
      (should (equal (romacs-tree-tests--shown) "▾ 1\n  ▾ 2\n    · 4\n"))
      (romacs-tree-tests--key "TAB")
      (should (equal (romacs-tree-tests--shown) "▾ 1\n  ▾ 2\n    · 4\n")))))

(ert-deftest romacs-tree-open-pushes-the-line-s-button ()
  (let ((pushed nil))
    (romacs-tree-tests--with-hierarchy (romacs-tree-tests--animals)
        (hierarchy-labelfn-button #'romacs-tree-tests--label (lambda (item _) (push item pushed)))
      (romacs-tree-tests--key "RET")
      (should (equal pushed '(animal)))
      (should (string-prefix-p "▾ animal" (romacs-tree-tests--shown))))))

;;; romacs-tree-tests.el ends here
