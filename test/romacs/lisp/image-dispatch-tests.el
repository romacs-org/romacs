;;; image-dispatch-tests.el --- File associations for image decoders -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'ert)
(require 'image)
(require 'image-converter)
(require 'cl-lib)

(defun image-dispatch-tests--mode (name)
  (with-temp-buffer
    (setq buffer-file-name (expand-file-name name))
    (cl-letf (((symbol-function 'image-mode) (lambda () (setq major-mode 'image-mode))))
      (set-auto-mode)
      major-mode)))

(ert-deftest image-dispatch-native-and-optional ()
  (let ((image-use-external-converter nil)
        (image-converter 'imagemagick)
        (image-converter-regexp "\\.bmp\\'"))
    (should (eq (image-dispatch-tests--mode "picture.png") 'image-mode))
    (should-not (eq (image-dispatch-tests--mode "picture.bmp") 'image-mode))
    (let ((image-use-external-converter t)
          (auto-mode-case-fold t))
      (should (eq (image-dispatch-tests--mode "picture.BMP") 'image-mode))
      (should-not (eq (image-dispatch-tests--mode "picture") 'image-mode))
      (should-not (eq (image-dispatch-tests--mode "picture.avif") 'image-mode))
      (let ((auto-mode-alist (cons '("\\.bmp\\'" . text-mode) auto-mode-alist)))
        (should (eq (image-dispatch-tests--mode "picture.bmp") 'text-mode))))))

(ert-deftest image-dispatch-filter-converter-probe ()
  (let ((auto-mode-alist (cons '("\\.pdb\\'" . text-mode) auto-mode-alist)))
    (should (equal (image-converter--filter-formats '("bmp" "png" "pdb" "txt"))
                   '("bmp" "png")))))

(ert-deftest image-dispatch-unavailable-converter ()
  (let ((image-use-external-converter t)
        (image-converter 'imagemagick)
        (image-converter-regexp nil))
    (cl-letf (((symbol-function 'image-converter--probe) #'ignore))
      (should-not (eq (image-dispatch-tests--mode "picture.bmp") 'image-mode)))))

(provide 'image-dispatch-tests)
;;; image-dispatch-tests.el ends here
