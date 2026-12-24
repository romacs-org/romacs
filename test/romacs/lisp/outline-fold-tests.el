;;; outline-fold-tests.el --- What outline hides, and where  -*- lexical-binding: t -*-

(require 'ert)
(require 'outline)

(defun outline-fold-tests--folds ()
  "The outline folds of the whole buffer, in order: (START END . PROPERTIES)."
  (save-restriction
    (widen)
    (sort (delq nil (mapcar (lambda (o)
                              (and (eq (overlay-get o 'invisible) 'outline)
                                   (cons (overlay-start o)
                                         (cons (overlay-end o) (overlay-properties o)))))
                            (overlays-in (point-min) (point-max))))
          (lambda (a b) (< (car a) (car b))))))

(ert-deftest outline-fold-org-and-lisp-buffers-of-one-session ()
  "Org folds its own way in its buffers alone."
  (require 'org)
  (with-temp-buffer
    (insert "* A\nbody\n** B\nmore\n* C\n")
    (org-mode)
    (goto-char (point-min))
    (outline-flag-region 4 19 t)
    (should (org-fold-folded-p 6 'headline))
    (should-not (org-fold-folded-p 20 'headline))
    (should-not (outline-fold-tests--folds))
    (outline-flag-region 4 19 nil)
    (should-not (org-fold-folded-p 6 'headline)))
  (with-temp-buffer
    (insert "(defun a ()\n  1)\n(defun b ()\n  2)\n")
    (emacs-lisp-mode)
    (outline-minor-mode 1)
    (outline-hide-body)
    (should (equal (mapcar (lambda (fold) (cons (car fold) (cadr fold)))
                           (outline-fold-tests--folds))
                   '((12 . 17) (29 . 34))))))

;;; outline-fold-tests.el ends here
