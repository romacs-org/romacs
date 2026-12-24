;;; gnosis-test-model-numeric.el --- Stable surface arithmetic -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

(require 'ert)
(require 'gnosis-model-test-support)

(defun gnosis-test-model-numeric-record (key value)
  (princ (format "%s=%S\n" key value)))

(ert-deftest gnosis-test-model-numeric-candidate-repeat-and-equivalence ()
  (gnosis-test-with-db
    (let* ((file (gnosis-test-model-targets--fixture))
           (scene (gnosis-model--scene file))
           (tri (romacs-model-obj-triangle
                 (expand-file-name "surface.obj" (file-name-directory file)) 0))
           (geometry (list (cons "mesh" (vector tri))))
           (tip (gnosis-model-target scene "tip"))
           (targets (cl-loop for (id bary) in '(("c" (0.1 0.5 0.4)) ("b" (0.2 0.4 0.4)) ("a" (0.3 0.3 0.4)))
                             collect (let ((target (copy-tree tip)))
                                       (setf (alist-get 'id target) id
                                             (alist-get 'barycentric target) bary
                                             (alist-get 'tolerance target) 10)
                                       target)))
           (get-point (symbol-function 'gnosis-model--point)) results)
      (setf (alist-get 'targets scene) targets)
      (let ((points (mapcar (lambda (target) (cons (alist-get 'id target) (gnosis-model--point target (cdar geometry)))) targets))
            (original (copy-tree scene)))
        (dolist (verified '(nil t))
          (let ((coordinate-calls 0) winner)
            (cl-letf (((symbol-function 'gnosis-model--point)
                       (lambda (&rest args) (cl-incf coordinate-calls) (apply get-point args))))
              (setq winner (gnosis-model--candidate scene (unless verified geometry) "c"
                                                    '(:mesh "mesh" :face 0 :point (8.1 4 0))
                                                    (and verified points))))
            (should (equal winner "b"))
            ;; Bound coordinate reconstruction, not the arithmetic used to
            ;; compare distances: verified points require no reconstruction.
            (should (= coordinate-calls (if verified 0 (length targets))))
            (should (equal original scene))
            (push (list :verified-points verified :coordinate-calls coordinate-calls :winner winner) results)))
        (dolist (reversed '(nil t))
          (let ((ordered (copy-tree scene)))
            (when reversed (setf (alist-get 'targets ordered) (reverse (alist-get 'targets ordered))))
            (dolist (verified '(nil t))
              (should (equal "b" (gnosis-model--candidate ordered (unless verified geometry) "c"
                                                         '(:mesh "mesh" :face 0 :point (8.5 4 0)) (and verified points)))))))
        (gnosis-test-model-numeric-record 'candidate-counts (nreverse results))))))

(ert-deftest gnosis-test-model-numeric-candidate-policy-and-values ()
  (gnosis-test-with-db
    (let* ((file (gnosis-test-model-targets--fixture))
           (validated (gnosis-model--scene file nil nil t))
           (scene (plist-get validated :manifest))
           (tri (romacs-model-obj-triangle
                 (expand-file-name "surface.obj" (file-name-directory file)) 0))
           (geometry (list (cons "mesh" (vector tri))))
           (points (plist-get validated :points))
           (before (copy-tree (list scene geometry points) t)))
      (dolist (verified '(nil t))
        (dolist (case '(("whole" (:mesh "mesh" :face 0) "whole")
                        ("whole" (:mesh "other" :face 0) nil)
                        ("patch" (:mesh "mesh" :face 1) "patch")
                        ("patch" (:mesh "mesh" :face 0) nil)
                        ("tip" (:mesh "mesh" :face 0 :point (9 4 0)) "tip")
                        ("tip" (:mesh "mesh" :face 0 :point (9.01 4 0)) nil)
                        ("tip" (:mesh "other" :face 0 :point (8 4 0)) nil)
                        ("tip" (:mesh "mesh" :face 0) nil)
                        ("tip" nil nil)))
          (should (equal (nth 2 case)
                         (gnosis-model--candidate scene (unless verified geometry)
                                                  (car case) (cadr case) (and verified points))))))
      (should (equal before (list scene geometry points))))))

(ert-deftest gnosis-test-model-numeric-thin-author-point-move-save-reopen ()
  (let ((fixture (symbol-function 'gnosis-test-model-targets--fixture)))
    (dolist (face '("1 2 3" "2 3 1" "3 1 2"))
      (dolist (type '("model" "model-name"))
        (cl-letf (((symbol-function 'gnosis-test-model-targets--fixture)
                   (lambda ()
                     (let ((file (funcall fixture)))
                       (with-temp-file (expand-file-name "surface.obj" (file-name-directory file))
                         (insert (format "v 0 0 0\nv 1 0 0\nv 1 1e-9 0\nv 0 1e-9 0\nf %s\nf 1 3 4\n" face)))
                       file))))
          (gnosis-test-model-targets--author-roundtrip
           (lambda ()
             (interactive)
             (setf (plist-get canvas-3d--selection :point) '(0.6 2e-10 0))
             (call-interactively #'gnosis-model-author-point)
             (setf (plist-get canvas-3d--selection :point) '(0.8 4e-10 0))
             (call-interactively #'gnosis-model-author-move)
             (let* ((context gnosis-model--author-context)
                    (target (gnosis-model-target (plist-get context :scene) (plist-get context :target)))
                    (tri (gnosis-model--author-triangle context (alist-get 'mesh target)
                                                        (alist-get 'face target)))
                    (point (gnosis-model--point target (vector tri))))
               (should (equal "landmark-1" (alist-get 'id target)))
               (should (= 0 (alist-get 'face target)))
               (should (= 2 (alist-get 'tolerance target)))
               (cl-mapc (lambda (a b) (should (< (abs (- a b)) 1e-15))) point '(0.8 4e-10 0))))
           type))))))

(provide 'gnosis-test-model-numeric)
;;; gnosis-test-model-numeric.el ends here
