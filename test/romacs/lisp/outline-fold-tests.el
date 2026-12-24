;;; outline-fold-tests.el --- What outline hides, and where  -*- lexical-binding: t -*-

(require 'cl-lib)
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

;; Hiding every body lists the headings once where nothing else is asked for
;; each.  The loop calling `outline-flag-region' is the reference.

(defconst outline-fold-tests--texts
  '(";;; a\n\n;;;; b\ntext\n\n\n(defun c ()\n  \"doc\n(not a heading)\n;;; nor this\"\n  1)\n\n(defvar d 2)"
    "\n\n;;; a\n;;; b\n;;; c\n\n"
    "lead\n(a)\n\n(b\n #|\n(c)\n|# 1)\n(d)\n"
    "no heading\nhere\n"
    "")
  "Lisp texts with headings side by side, in strings, in comments and absent.")

(defmacro outline-fold-tests--in-lisp (text &rest body)
  "Evaluate BODY in a Lisp buffer of TEXT with `outline-minor-mode'."
  (declare (indent 1))
  `(with-temp-buffer
     (insert ,text)
     (emacs-lisp-mode)
     (outline-minor-mode 1)
     (buffer-enable-undo)
     ,@body))

(defun outline-fold-tests--hidden (text blank narrow)
  "What hiding the bodies of TEXT leaves: folds, point, hook runs, changes.
BLANK is `outline-blank-line'.  NARROW cuts a character off both ends."
  (outline-fold-tests--in-lisp text
    (let* ((outline-blank-line blank) (runs 0)
           (outline-view-change-hook (list (lambda () (setq runs (1+ runs)))))
           (tick (buffer-modified-tick)))
      (goto-char (/ (point-max) 2))
      (when (and narrow (> (buffer-size) 2))
        (narrow-to-region (1+ (point-min)) (1- (point-max))))
      (outline-hide-body)
      (list (outline-fold-tests--folds) (point) runs buffer-undo-list
            (= tick (buffer-modified-tick)) (point-min) (point-max)))))

(ert-deftest outline-fold-one-listing-hides-the-same ()
  "One listing of the headings folds as asking for each does."
  (let ((flag (symbol-function 'outline-flag-region)))
    (dolist (text outline-fold-tests--texts)
      (dolist (blank '(nil t))
        (dolist (narrow '(nil t))
          (let ((once (outline-fold-tests--hidden text blank narrow))
                (each (cl-letf (((symbol-function 'outline-flag-region)
                                 (lambda (&rest args) (apply flag args))))
                        (outline-fold-tests--hidden text blank narrow))))
            (should (equal once each))))))))

(ert-deftest outline-fold-lisp-buffers-take-one-listing ()
  "The loaded Lisp, prepared image included, still takes the listing.
An identity lost on the way to an image would fold right and cost much."
  (outline-fold-tests--in-lisp ";;; a\nx\n(b)\nc\n"
    (should (eq (outline--headings-function) 'elisp--outline-headings))
    (should (outline--folds-plain-p))
    (cl-letf (((symbol-function 'elisp--outline-headings) #'ignore))
      (outline-hide-body)
      ;; Told of no heading, it hides (b) as well.
      (should (equal (mapcar #'cadr (outline-fold-tests--folds)) '(14))))))

(ert-deftest outline-fold-calls-what-was-replaced ()
  "Another search function, or advice on this one, decides what is hidden."
  (let ((text ";;; a\nx\n;;; b\ny\n") calls)
    (cl-flet ((count (&rest _) (setq calls (1+ calls))))
      (outline-fold-tests--in-lisp text
        (setq calls 0)
        (let ((search outline-search-function))
          (setq-local outline-search-function
                      (lambda (&rest args) (count) (apply search args))))
        (outline-hide-body)
        (should (> calls 0)))
      (dolist (function '(elisp-outline-search outline-next-preface outline-flag-region))
        (outline-fold-tests--in-lisp text
          (setq calls 0)
          (unwind-protect
              (progn (advice-add function :before #'count '((name . fold-count)))
                     (outline-hide-body))
            (advice-remove function 'fold-count))
          (should (> calls 0)))))))

(ert-deftest outline-fold-indirect-buffer-alone ()
  "Hiding the bodies of an indirect buffer leaves its base as it was."
  (outline-fold-tests--in-lisp ";;; a\nx\n;;; b\ny\n"
    (let ((indirect (make-indirect-buffer (current-buffer) " *fold*" t)))
      (unwind-protect
          (progn (with-current-buffer indirect
                   (outline-hide-body)
                   (should (= 2 (length (outline-fold-tests--folds)))))
                 (should-not (outline-fold-tests--folds)))
        (kill-buffer indirect)))))

(ert-deftest outline-fold-hide-body-shows-hidden-headings ()
  "Headings hidden with their subtree are visible after hiding the bodies."
  (outline-fold-tests--in-lisp ";;; a\nx\n;;;; b\ny\n;;; c\nz\n"
    (goto-char (point-min))
    (outline-hide-subtree)
    (goto-char (+ 3 (search-forward "\n;")))
    (should (outline-invisible-p))
    (let* ((runs 0)
           (outline-view-change-hook (list (lambda () (setq runs (1+ runs))))))
      (outline-hide-body)
      (should (= runs 1)))
    (should-not (outline-invisible-p))
    (should (= 3 (length (outline-fold-tests--folds))))))

;;; outline-fold-tests.el ends here
