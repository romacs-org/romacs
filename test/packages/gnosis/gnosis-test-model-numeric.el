;;; gnosis-test-model-numeric.el --- Stable surface arithmetic -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; The arithmetic itself is tested in crates/romacs-model; these cover the
;; import and publish paths that carry its values.

;;; Code:
(require 'ert)
(require 'gnosis-model-test-support)

(ert-deftest gnosis-test-model-numeric-import-accepts-only-real-surfaces ()
  (gnosis-test-with-db
    (let ((file (expand-file-name "triangle.obj" gnosis-dir)))
      (pcase-dolist (`(,name ,accepted ,a ,b ,c ,face)
                     '(("thin" t "0 0 0" "1 0 0" "1 0.000000001 0" "2 3 1")
                       ("tiny scale" t "0 0 0" "1e-200 0 0" "1e-200 1e-209 0" "1 2 3")
                       ("oblique collinear" nil "0 0 0" "5617 1732 9116" "28085 8660 45580" "1 2 3")
                       ("duplicate vertex" nil "0 0 0" "1 0 0" "1 0 0" "1 2 3")
                       ("bad index" nil "0 0 0" "1 0 0" "1 1 0" "1 2 4")
                       ("not a number" nil "NaN 0 0" "1 0 0" "1 1 0" "1 2 3")
                       ("out of bounds" nil "1000001 0 0" "1 0 0" "1 1 0" "1 2 3")))
        (with-temp-file file (insert (format "v %s\nv %s\nv %s\nf %s\n" a b c face)))
        (ert-info (name)
          (should (eq accepted
                      (condition-case nil
                          (stringp (gnosis-model-import-objects
                                    (list (cons file "Triangle")) "CC0" "Synthetic"))
                        (error nil)))))))))

(defun gnosis-test-model-numeric-oblique-triangle ()
  "Return the finite binary64 cancellation regression triangle."
  (let ((e (ldexp 1.0 -27)))
    (list '(0.0 0.0 0.0) (list 1.0 (+ 1.0 e) 0.0)
          (list (+ 1.0 e) (+ 1.0 (* 2 e)) 0.0))))

(defun gnosis-test-model-numeric-obj (triangle face)
  "Return OBJ text with TRIANGLE vertices in the given FACE order."
  (concat (mapconcat (lambda (vertex)
                       (concat "v " (mapconcat (lambda (x) (format "%.17g" x)) vertex " ")))
                     triangle "\n")
          "\nf " face "\n"))

(ert-deftest gnosis-test-model-numeric-oblique-author-save-reopen ()
  "Exact target weights survive publishing, saving and reopening."
  (let* ((fixture (symbol-function 'gnosis-test-model-targets--fixture))
         (triangle (gnosis-test-model-numeric-oblique-triangle))
         (e (ldexp 1.0 -27))
         ;; The point and its weights are exactly representable.
         (point (list (+ 0.75 (* 0.5 e)) (+ 0.75 (* 1.25 e)) 0.0)))
    (cl-letf (((symbol-function 'gnosis-test-model-targets--fixture)
               (lambda ()
                 (let ((file (funcall fixture)))
                   (with-temp-file (expand-file-name "surface.obj" (file-name-directory file))
                     (insert (gnosis-test-model-numeric-obj triangle "1 2 3")
                             ;; Keep the fixture's region face 1 valid.
                             "f 1 2 3\n"))
                   file))))
      (gnosis-test-model-targets--author-roundtrip
       (lambda ()
         (interactive)
         (setf (plist-get canvas-3d--selection :point) (nth 1 triangle))
         (call-interactively #'gnosis-model-author-point)
         (setf (plist-get canvas-3d--selection :point) point)
         (call-interactively #'gnosis-model-author-move)
         (let* ((context gnosis-model--author-context)
                (target (gnosis-model-target (plist-get context :scene) (plist-get context :target))))
           (should (equal "landmark-1" (alist-get 'id target)))
           (should (equal (alist-get 'barycentric target) '(0.25 0.25 0.5)))))
       "model-name"))))

(provide 'gnosis-test-model-numeric)
;;; gnosis-test-model-numeric.el ends here
