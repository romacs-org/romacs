;;; romacs-fontify-worker.el --- What a Font Lock job runs in its worker  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Lambda forms, not symbols: a worker's world does not hold this module.

;;; Code:

(require 'romacs-fontify-setup)

(autoload 'romacs-ui-unbox-code "romacs-ui-card")

(defconst romacs-fontify--job-shippable
  '(lambda (plist)
     (let ((ok t)
           (plain (lambda (v)
                    (or (symbolp v) (numberp v)
                        (and (stringp v) (null (text-properties-at 0 v))
                             (null (next-property-change 0 v)))))))
       (while (and ok plist)
         ;; A box behind text is data all through, nested as it is.
         (let ((value (and (not (eq (car plist) 'romacs-block)) (nth 1 plist))) (n 0))
           (when (or (keymapp value) (and (consp value) (functionp value)))
             (setq ok nil value nil))
           (if (consp value)
               (while (and ok value)
                 (if (and (consp value) (< n 32))
                     (setq ok (funcall plain (car value)) value (cdr value) n (1+ n))
                   (setq ok (funcall plain value) value nil)))
             (setq ok (and ok (funcall plain value)))))
         (setq plist (nthcdr 2 plist)))
       ok))
  "Worker form: non-nil when PLIST holds only plain shippable property values.")

(defconst romacs-fontify--job-scan
  '(lambda (from to)
     ;; A deferred chunk would be found again for ever.
     (let ((pos from) (jit-lock-defer-timer nil) (jit-lock-budget nil))
       (while (and pos (< pos to))
         (setq pos (text-property-not-all pos to 'fontified t))
         (when pos (jit-lock-function pos)))))
  "Worker form: fontify unfontified chunks in FROM..TO via `jit-lock-function'.")

(defconst romacs-fontify--job-top-info
  '(lambda (end limit block)
     (when (memq major-mode '(emacs-lisp-mode lisp-data-mode lisp-interaction-mode))
       (let* ((ppss (syntax-ppss end)) (top (or (nth 8 ppss) (car (nth 9 ppss)))))
         (when top
           (cons top
                 (and (null (nth 8 ppss))
                      (save-excursion
                        (let* ((bound (min limit (+ end block)))
                               (target (- (car ppss) (length (nth 9 ppss))))
                               (_ (syntax-propertize bound))
                               (res (parse-partial-sexp end bound target nil ppss)))
                          (and (null (nth 9 res)) (null (nth 8 res)) (point))))))))))
  "Worker form: enclosing (TOP-START . TOP-END) crossing END in Lisp modes.")

(provide 'romacs-fontify-worker)
;;; romacs-fontify-worker.el ends here
